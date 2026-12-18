--!strict
--[=[
	Adds the loader instance so script.Parent.loader works.

	@class LoaderLinkCreator
]=]

local loader = script.Parent.Parent
local LoaderLinkUtils = require(loader.LoaderLink.LoaderLinkUtils)
local LoaderScheduler = require(loader.Timing.LoaderScheduler)
local ReplicatorReferences = require(loader.Replication.ReplicatorReferences)

local LoaderLinkCreator = {}
LoaderLinkCreator.ClassName = "LoaderLinkCreator"
LoaderLinkCreator.__index = LoaderLinkCreator

type FolderNode = {
	creator: LoaderLinkCreator,
	root: Instance,
	childRequiresLoaderCount: number,
	hasLoaderCount: number,
	provideLoader: boolean,
	rendered: boolean,
	trackingLoader: boolean,
	isPresent: boolean,
	alive: boolean,
	watchedLoader: Instance?,
	neededLoaderSet: { [Instance]: true }?,
	hasLoaderSet: { [Instance]: true }?,
	children: { [Instance]: FolderNode }?,
	childAddedConn: RBXScriptConnection?,
	childRemovedConn: RBXScriptConnection?,
	loaderLink: ModuleScript?,
	loaderLinkTarget: Instance?,
	lastProvidedLoader: Instance?,
}

type ParentWatcher = {
	conn: RBXScriptConnection,
	currentParent: Instance?,
	byParent: { [Instance]: FolderNode },
	byParentMulti: { [Instance]: { [FolderNode]: true } }?,
	count: number,
}

export type LoaderLinkCreator = typeof(setmetatable(
	{} :: {
		_references: ReplicatorReferences.ReplicatorReferences?,
		_scheduler: LoaderScheduler.LoaderScheduler,
		_rootNode: FolderNode,
		_isDestroyed: boolean,
		_refSubscribed: boolean,
		_refUnsub: (() -> ())?,
		_replicatedLoader: Instance?,
	},
	{} :: typeof({ __index = LoaderLinkCreator })
))

-- Shared watcher per tracked loader Instance (never weak-keyed; entries are removed when count reaches 0)
-- so hundreds of folders do not each attach their own Parent property signal to the same loader ModuleScript.
local parentWatchers: { [Instance]: ParentWatcher } = {}

local function createFolderNode(creator: LoaderLinkCreator, root: Instance, isRoot: boolean?): FolderNode
	return {
		creator = creator,
		root = root,
		childRequiresLoaderCount = if isRoot then 1 else 0,
		hasLoaderCount = 0,
		provideLoader = false,
		rendered = false,
		trackingLoader = false,
		isPresent = false,
		alive = true,
		watchedLoader = nil,
		neededLoaderSet = nil,
		hasLoaderSet = nil,
		children = nil,
		childAddedConn = nil,
		childRemovedConn = nil,
		loaderLink = nil,
		loaderLinkTarget = nil,
		lastProvidedLoader = nil,
	}
end

local function destroyNodeLoaderLink(node: FolderNode)
	local existing = node.loaderLink
	if existing then
		node.loaderLink = nil
		node.loaderLinkTarget = nil
		existing:Destroy()
	end
end

local function ensureNodeLoaderLink(node: FolderNode, value: Instance?)
	if node.loaderLinkTarget == value then
		return
	end

	destroyNodeLoaderLink(node)
	if value and node.alive and not node.creator._isDestroyed then
		local loaderLink = LoaderLinkUtils.create(value, loader.Name)
		node.lastProvidedLoader = loaderLink
		node.loaderLink = loaderLink
		node.loaderLinkTarget = value
		loaderLink.Parent = node.root
	end
end

local function updateNodeProviderLoader(node: FolderNode)
	if not node.alive or not node.rendered or node.creator._isDestroyed then
		return
	end

	local shouldProvide = node.childRequiresLoaderCount > 0 and node.hasLoaderCount <= 0
	if shouldProvide == node.provideLoader then
		return
	end

	node.provideLoader = shouldProvide
	if shouldProvide then
		local creator = node.creator
		local target = if creator._references then creator._replicatedLoader else loader
		ensureNodeLoaderLink(node, target)
	else
		destroyNodeLoaderLink(node)
	end
end

local function setNodeLoaderPresent(node: FolderNode, present: boolean)
	if node.isPresent == present then
		return
	end

	node.isPresent = present
	if present then
		node.hasLoaderCount += 1
	else
		node.hasLoaderCount -= 1
	end
	updateNodeProviderLoader(node)
end

local function notifyParentBucket(watcher: ParentWatcher, parent: Instance?, present: boolean)
	if not parent then
		return
	end

	local multiMap = watcher.byParentMulti
	if multiMap then
		local bucket = multiMap[parent]
		if bucket then
			for node in table.clone(bucket) do
				if bucket[node] then
					setNodeLoaderPresent(node, present)
				end
			end
			return
		end
	end

	local single = watcher.byParent[parent]
	if single then
		setNodeLoaderPresent(single, present)
	end
end

local function unwatchLoaderParent(node: FolderNode, updatePresence: boolean)
	local robloxInst = node.watchedLoader
	if not robloxInst then
		return
	end
	node.watchedLoader = nil

	local watcher = parentWatchers[robloxInst]
	if watcher then
		local root = node.root
		local multiMap = watcher.byParentMulti
		local bucket = if multiMap then multiMap[root] else nil
		if bucket then
			bucket[node] = nil
			if next(bucket) == nil and multiMap then
				multiMap[root] = nil
			end
		elseif watcher.byParent[root] == node then
			watcher.byParent[root] = nil
		end

		watcher.count -= 1
		if watcher.count == 0 then
			watcher.conn:Disconnect()
			if parentWatchers[robloxInst] == watcher then
				parentWatchers[robloxInst] = nil
			end
		end
	end

	if updatePresence then
		setNodeLoaderPresent(node, false)
	else
		node.isPresent = false
	end
end

local function watchLoaderParent(node: FolderNode, robloxInst: Instance)
	if node.watchedLoader == robloxInst then
		return
	end

	if node.watchedLoader ~= nil then
		unwatchLoaderParent(node, true)
	end

	local watcher = parentWatchers[robloxInst]
	if not watcher then
		local newWatcher: ParentWatcher
		newWatcher = {
			conn = robloxInst:GetPropertyChangedSignal("Parent"):Connect(function()
				local oldParent = newWatcher.currentParent
				local newParent = robloxInst.Parent
				if oldParent == newParent then
					return
				end
				newWatcher.currentParent = newParent
				notifyParentBucket(newWatcher, oldParent, false)
				if newWatcher.currentParent == newParent then
					notifyParentBucket(newWatcher, newParent, true)
				end
			end),
			currentParent = robloxInst.Parent,
			byParent = {},
			byParentMulti = nil,
			count = 0,
		}
		parentWatchers[robloxInst] = newWatcher
		watcher = newWatcher
	end

	local root = node.root
	local multiMap = watcher.byParentMulti
	local bucket = if multiMap then multiMap[root] else nil
	if bucket then
		bucket[node] = true
	else
		local existing = watcher.byParent[root]
		if existing and existing ~= node then
			if not multiMap then
				multiMap = {}
				watcher.byParentMulti = multiMap
			end
			watcher.byParent[root] = nil
			(multiMap :: { [Instance]: { [FolderNode]: true } })[root] = {
				[existing] = true,
				[node] = true,
			}
		else
			watcher.byParent[root] = node
		end
	end

	watcher.count += 1
	node.watchedLoader = robloxInst

	if watcher.currentParent == root then
		setNodeLoaderPresent(node, true)
	end
end

local function destroyFolderNode(node: FolderNode)
	node.alive = false

	local addedConn = node.childAddedConn
	if addedConn then
		node.childAddedConn = nil
		addedConn:Disconnect()
	end

	local removedConn = node.childRemovedConn
	if removedConn then
		node.childRemovedConn = nil
		removedConn:Disconnect()
	end

	unwatchLoaderParent(node, false)
	destroyNodeLoaderLink(node)

	local children = node.children
	if children then
		node.children = nil
		for _, childNode in children do
			destroyFolderNode(childNode)
		end
	end
end

local function handleChildAdded(node: FolderNode, child: Instance): FolderNode?
	local className = child.ClassName
	if className == "ModuleScript" then
		if child.Name == "loader" then
			if child ~= node.lastProvidedLoader then
				local hasSet = node.hasLoaderSet
				if not hasSet then
					hasSet = {}
					node.hasLoaderSet = hasSet
				end
				if not hasSet[child] then
					hasSet[child] = true
					node.hasLoaderCount += 1
					updateNodeProviderLoader(node)
				end
			end
		else
			local neededSet = node.neededLoaderSet
			if not neededSet then
				neededSet = {}
				node.neededLoaderSet = neededSet
			end
			if not neededSet[child] then
				neededSet[child] = true
				node.childRequiresLoaderCount += 1
				updateNodeProviderLoader(node)
			end
		end
	elseif className == "Folder" then
		-- TODO: Maybe add to children with node_modules explicitly in its list.
		local children = node.children
		if not children then
			children = {}
			node.children = children
		else
			local existing = children[child]
			if existing then
				children[child] = nil
				destroyFolderNode(existing)
			end
		end

		local childNode = createFolderNode(node.creator, child, false)
		children[child] = childNode
		return childNode
	end

	return nil
end

local function handleChildRemoved(node: FolderNode, child: Instance)
	local neededSet = node.neededLoaderSet
	if neededSet and neededSet[child] then
		neededSet[child] = nil
		node.childRequiresLoaderCount -= 1
		updateNodeProviderLoader(node)
		return
	end

	local hasSet = node.hasLoaderSet
	if hasSet and hasSet[child] then
		hasSet[child] = nil
		node.hasLoaderCount -= 1
		updateNodeProviderLoader(node)
		return
	end

	local children = node.children
	if children then
		local childNode = children[child]
		if childNode then
			children[child] = nil
			destroyFolderNode(childNode)
		end
	end
end

local function renderNodeAsync(node: FolderNode)
	local creator = node.creator
	creator._scheduler:YieldIfNeededAsync()

	-- Our root may have been removed while we were yielded, which destroys us
	if not node.alive or creator._isDestroyed then
		return
	end

	local root = node.root
	node.childAddedConn = root.ChildAdded:Connect(function(child)
		if not node.alive or creator._isDestroyed then
			return
		end
		local childNode = handleChildAdded(node, child)
		if childNode then
			renderNodeAsync(childNode)
		end
	end)
	node.childRemovedConn = root.ChildRemoved:Connect(function(child)
		handleChildRemoved(node, child)
	end)

	for _, child in root:GetChildren() do
		local childNode = handleChildAdded(node, child)
		if childNode then
			renderNodeAsync(childNode)

			if not node.alive or creator._isDestroyed then
				return
			end
		end
	end

	if not node.alive or creator._isDestroyed then
		return
	end

	-- Need to do this AFTER child added loop
	node.trackingLoader = true
	if creator._references then
		local replicatedLoader = creator._replicatedLoader
		if replicatedLoader and replicatedLoader ~= loader then
			watchLoaderParent(node, replicatedLoader)
		end
	else
		watchLoaderParent(node, loader)
	end

	node.rendered = true
	updateNodeProviderLoader(node)
end

local function updateReplicatedLoaderSubtree(node: FolderNode, replicatedLoader: Instance?, targetToWatch: Instance?)
	if not node.alive then
		return
	end

	if node.trackingLoader then
		if targetToWatch then
			watchLoaderParent(node, targetToWatch)
		else
			unwatchLoaderParent(node, true)
		end
	end

	if node.provideLoader then
		ensureNodeLoaderLink(node, replicatedLoader)
	end

	local children = node.children
	if children then
		for _, childNode in children do
			updateReplicatedLoaderSubtree(childNode, replicatedLoader, targetToWatch)
		end
	end
end

function LoaderLinkCreator.new(
	root: Instance,
	references: ReplicatorReferences.ReplicatorReferences?,
	isRoot: boolean?,
	scheduler: LoaderScheduler.LoaderScheduler
): LoaderLinkCreator
	assert(typeof(root) == "Instance", "Bad root")
	assert(ReplicatorReferences.isReplicatorReferences(references) or references == nil, "Bad references")
	assert(LoaderScheduler.isLoaderScheduler(scheduler), "Bad scheduler")

	local self: LoaderLinkCreator = setmetatable({
		_references = references,
		_scheduler = scheduler,
		_rootNode = nil :: any,
		_isDestroyed = false,
		_refSubscribed = false,
		_refUnsub = nil :: (() -> ())?,
		_replicatedLoader = nil :: Instance?,
	}, LoaderLinkCreator)

	self._rootNode = createFolderNode(self, root, isRoot)
	return self
end

--[=[
	Renders the loader links for this root. Split out of the constructor so
	the caller controls when the (potentially yielding) render pass happens.
]=]
function LoaderLinkCreator.RenderAsync(self: LoaderLinkCreator)
	local references = self._references
	if references and not self._refSubscribed then
		self._refSubscribed = true
		self._refUnsub = references:ObserveReferenceChanged(loader, function(replicatedLoader: Instance?)
			if self._isDestroyed or self._replicatedLoader == replicatedLoader then
				return
			end
			self._replicatedLoader = replicatedLoader
			local targetToWatch = if replicatedLoader and replicatedLoader ~= loader then replicatedLoader else nil
			updateReplicatedLoaderSubtree(self._rootNode, replicatedLoader, targetToWatch)
		end)
	end

	renderNodeAsync(self._rootNode)
end

--[=[
	Cleans up the replicator disconnecting all events and cleaning up
	created instances.
]=]
function LoaderLinkCreator.Destroy(self: LoaderLinkCreator)
	self._isDestroyed = true

	local refUnsub = self._refUnsub
	if refUnsub then
		self._refUnsub = nil
		refUnsub()
	end

	destroyFolderNode(self._rootNode)
	setmetatable(self :: any, nil)
end

return LoaderLinkCreator
