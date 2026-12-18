--!strict
--[=[
	Adds the loader instance so script.Parent.loader works.

	@class LoaderLinkCreator
]=]

local loader = script.Parent.Parent
local LoaderLinkUtils = require(loader.LoaderLink.LoaderLinkUtils)
local LoaderScheduler = require(loader.Timing.LoaderScheduler)
local Maid = require(loader.Maid)
local ReplicatorReferences = require(loader.Replication.ReplicatorReferences)

local LoaderLinkCreator = {}
LoaderLinkCreator.ClassName = "LoaderLinkCreator"
LoaderLinkCreator.__index = LoaderLinkCreator

type ParentMatchCallback = (boolean) -> ()

type ParentWatcher = {
	conn: RBXScriptConnection,
	currentParent: Instance?,
	byParent: { [Instance]: { [ParentMatchCallback]: true } },
	count: number,
}

-- Shared watcher per tracked loader Instance (never weak-keyed; entries are removed when count reaches 0)
-- so hundreds of folders do not each attach their own Parent property signal to the same loader ModuleScript.
local parentWatchers: { [Instance]: ParentWatcher } = {}

local function notifyParentBucket(
	byParent: { [Instance]: { [ParentMatchCallback]: true } },
	parent: Instance?,
	present: boolean
)
	if not parent then
		return
	end
	local bucket = byParent[parent]
	if not bucket then
		return
	end
	for callback in table.clone(bucket) do
		if bucket[callback] then
			callback(present)
		end
	end
end

export type LoaderLinkCreator = typeof(setmetatable(
	{} :: {
		_maid: Maid.Maid,
		_root: Instance,
		_references: ReplicatorReferences.ReplicatorReferences?,
		_scheduler: LoaderScheduler.LoaderScheduler,
		_hasLoaderCount: number,
		_childRequiresLoaderCount: number,
		_provideLoader: boolean,
		_rendered: boolean,
		_isDestroyed: boolean,
		_neededLoaderSet: { [Instance]: true }?,
		_hasLoaderSet: { [Instance]: true }?,
		_lastProvidedLoader: Instance?,
	},
	{} :: typeof({ __index = LoaderLinkCreator })
))

function LoaderLinkCreator.new(
	root: Instance,
	references: ReplicatorReferences.ReplicatorReferences?,
	isRoot: boolean?,
	scheduler: LoaderScheduler.LoaderScheduler
): LoaderLinkCreator
	assert(typeof(root) == "Instance", "Bad root")
	assert(ReplicatorReferences.isReplicatorReferences(references) or references == nil, "Bad references")
	assert(LoaderScheduler.isLoaderScheduler(scheduler), "Bad scheduler")

	return setmetatable({
		_maid = Maid.new(),
		_root = root,
		_references = references,
		_scheduler = scheduler,
		_childRequiresLoaderCount = if isRoot then 1 else 0,
		_hasLoaderCount = 0,
		_provideLoader = false,
		_rendered = false,
		_isDestroyed = false,
		_neededLoaderSet = nil :: { [Instance]: true }?,
		_hasLoaderSet = nil :: { [Instance]: true }?,
		_lastProvidedLoader = nil :: Instance?,
	}, LoaderLinkCreator)
end

--[=[
	Renders the loader links for this root. Split out of the constructor so
	the caller controls when the (potentially yielding) render pass happens.
]=]
function LoaderLinkCreator.RenderAsync(self: LoaderLinkCreator)
	self._scheduler:YieldIfNeededAsync()

	-- Our root may have been removed while we were yielded, which destroys us
	if not self.Destroy then
		return
	end

	self:_setupEventTrackingAsync()
	self:_setupRendering()
end

function LoaderLinkCreator._setupEventTrackingAsync(self: LoaderLinkCreator)
	self._maid:GiveTask(self._root.ChildAdded:Connect(function(child)
		local loaderLinkCreator = self:_handleChildAdded(child)
		if loaderLinkCreator then
			loaderLinkCreator:RenderAsync()
		end
	end))
	self._maid:GiveTask(self._root.ChildRemoved:Connect(function(child)
		self:_handleChildRemoved(child)
	end))

	for _, child in self._root:GetChildren() do
		local loaderLinkCreator = self:_handleChildAdded(child)
		if loaderLinkCreator then
			loaderLinkCreator:RenderAsync()

			if not self.Destroy then
				return
			end
		end
	end

	if not self.Destroy then
		return
	end

	-- Need to do this AFTER child added loop
	if self._references then
		self._maid:GiveTask(self._references:ObserveReferenceChanged(loader, function(replicatedLoader: Instance?)
			if replicatedLoader and replicatedLoader ~= loader then
				self._maid._trackFakeLoader = (self :: any):_countLoaderReferences(replicatedLoader)
			else
				self._maid._trackFakeLoader = nil
			end
		end))
	else
		self._maid:GiveTask(self:_countLoaderReferences(loader))
	end
end

function LoaderLinkCreator._setupRendering(self: LoaderLinkCreator)
	if self._isDestroyed then
		return
	end

	self._rendered = true
	self:_updateProviderLoader()
end

function LoaderLinkCreator._updateProviderLoader(self: LoaderLinkCreator)
	if self._isDestroyed or not self._rendered then
		return
	end

	local shouldProvide = self._childRequiresLoaderCount > 0 and self._hasLoaderCount <= 0
	if shouldProvide == self._provideLoader then
		return
	end

	self._provideLoader = shouldProvide
	if shouldProvide then
		local references = self._references
		if references then
			self._maid._loader = self:_renderLoaderWithReferences(references)
		else
			self._maid._loader = self:_doLoaderRender(loader)
		end
	else
		self._maid._loader = nil
	end
end

function LoaderLinkCreator._handleChildRemoved(self: LoaderLinkCreator, child: Instance)
	local neededSet = self._neededLoaderSet
	if neededSet and neededSet[child] then
		neededSet[child] = nil
		self._childRequiresLoaderCount -= 1
		self:_updateProviderLoader()
		return
	end

	local hasSet = self._hasLoaderSet
	if hasSet and hasSet[child] then
		hasSet[child] = nil
		self._hasLoaderCount -= 1
		self:_updateProviderLoader()
		return
	end

	self._maid[child] = nil
end

function LoaderLinkCreator._handleChildAdded(self: LoaderLinkCreator, child: Instance): LoaderLinkCreator?
	assert(typeof(child) == "Instance", "Bad child")

	if child:IsA("ModuleScript") then
		if child.Name == "loader" then
			if child ~= self._lastProvidedLoader then
				local hasSet = self._hasLoaderSet
				if not hasSet then
					hasSet = {}
					self._hasLoaderSet = hasSet
				end
				if not hasSet[child] then
					hasSet[child] = true
					self._hasLoaderCount += 1
					self:_updateProviderLoader()
				end
			end
		else
			local neededSet = self._neededLoaderSet
			if not neededSet then
				neededSet = {}
				self._neededLoaderSet = neededSet
			end
			if not neededSet[child] then
				neededSet[child] = true
				self._childRequiresLoaderCount += 1
				self:_updateProviderLoader()
			end
		end
	elseif child:IsA("Folder") then
		-- TODO: Maybe add to children with node_modules explicitly in its list.
		local linkCreator = LoaderLinkCreator.new(child, self._references, false, self._scheduler)
		self._maid[child] = linkCreator

		return linkCreator
	end

	return nil
end

function LoaderLinkCreator._renderLoaderWithReferences(
	self: LoaderLinkCreator,
	references: ReplicatorReferences.ReplicatorReferences
): Maid.Maid
	local maid = Maid.new()

	maid:GiveTask(references:ObserveReferenceChanged(loader, function(value: Instance?)
		if value then
			maid._current = self:_doLoaderRender(value)
		else
			maid._current = nil
		end
	end))

	return maid
end

function LoaderLinkCreator._doLoaderRender(self: LoaderLinkCreator, value: Instance)
	local loaderLink = LoaderLinkUtils.create(value, loader.Name)
	self._lastProvidedLoader = loaderLink

	loaderLink.Parent = self._root

	return loaderLink
end

function LoaderLinkCreator._countLoaderReferences(self: LoaderLinkCreator, robloxInst: Instance): () -> ()
	assert(typeof(robloxInst) == "Instance", "Bad robloxInst")

	local root = self._root
	local watcher = parentWatchers[robloxInst]
	if not watcher then
		local byParent: { [Instance]: { [ParentMatchCallback]: true } } = {}
		local newWatcher: ParentWatcher
		newWatcher = {
			conn = robloxInst:GetPropertyChangedSignal("Parent"):Connect(function()
				local oldParent = newWatcher.currentParent
				local newParent = robloxInst.Parent
				if oldParent == newParent then
					return
				end
				newWatcher.currentParent = newParent
				notifyParentBucket(byParent, oldParent, false)
				if newWatcher.currentParent == newParent then
					notifyParentBucket(byParent, newParent, true)
				end
			end),
			currentParent = robloxInst.Parent,
			byParent = byParent,
			count = 0,
		}
		parentWatchers[robloxInst] = newWatcher
		watcher = newWatcher
	end

	local isPresent = false
	local function setPresent(present: boolean)
		if isPresent == present then
			return
		end
		isPresent = present
		if present then
			self._hasLoaderCount += 1
		else
			self._hasLoaderCount -= 1
		end
		self:_updateProviderLoader()
	end

	local bucket = watcher.byParent[root]
	if not bucket then
		bucket = {}
		watcher.byParent[root] = bucket
	end
	bucket[setPresent] = true
	watcher.count += 1

	if watcher.currentParent == root then
		setPresent(true)
	end

	local active = true
	return function()
		if not active then
			return
		end
		active = false

		local currentBucket = watcher.byParent[root]
		if currentBucket then
			currentBucket[setPresent] = nil
			if next(currentBucket) == nil then
				watcher.byParent[root] = nil
			end
		end

		watcher.count -= 1
		if watcher.count == 0 then
			watcher.conn:Disconnect()
			if parentWatchers[robloxInst] == watcher then
				parentWatchers[robloxInst] = nil
			end
		end

		setPresent(false)
	end
end

--[=[
	Cleans up the replicator disconnecting all events and cleaning up
	created instances.
]=]
function LoaderLinkCreator.Destroy(self: LoaderLinkCreator)
	self._isDestroyed = true
	self._maid:DoCleaning()
	setmetatable(self :: any, nil)
end

return LoaderLinkCreator
