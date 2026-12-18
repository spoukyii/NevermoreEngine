--!strict
--[=[
	For each package, track subdependent packages and packages

	@class PackageTracker
]=]

local loader = script.Parent.Parent
local DependencyUtils = require(loader.Dependencies.DependencyUtils)
local Maid = require(loader.Maid)
local ReplicationType = require(loader.Replication.ReplicationType)
local ReplicationTypeUtils = require(loader.Replication.ReplicationTypeUtils)

local PackageTracker = {}
PackageTracker.ClassName = "PackageTracker"
PackageTracker.__index = PackageTracker

export type ModuleScriptInfo = {
	moduleScript: ModuleScript,
	replicationType: ReplicationType.ReplicationType,
}

export type PackageTrackerProvider = {
	FindPackageTracker: (self: PackageTrackerProvider, instance: Instance) -> PackageTracker?,
	AddPackageRoot: (self: PackageTrackerProvider, instance: Instance) -> PackageTracker,
}

export type PackageTracker = typeof(setmetatable(
	{} :: {
		_maid: Maid.Maid,
		_rootEntry: any?,
		_packageTrackerProvider: PackageTrackerProvider,
		_packageRoot: Instance,
		_subpackagesMap: { [string]: Instance },
		_subpackagesTrackerList: { PackageTracker },
		_packageModuleScriptMap: { [string]: ModuleScriptInfo },
		_subpackageModuleIndex: { [string]: ModuleScriptInfo }?,
		_dependentCounts: { [PackageTracker]: number }?,
	},
	{} :: typeof({ __index = PackageTracker })
))

local SUBPACKAGE_INDEX_THRESHOLD = 3
local ENTRY_MODULE = 1
local ENTRY_FOLDER = 2
local ENTRY_NODE_MODULES = 3
local ENTRY_SCOPED_FOLDER = 4
local getFolderReplicationType = ReplicationTypeUtils.getFolderReplicationType
local isPackageGroup = DependencyUtils.isPackageGroup

type ModuleEntry = {
	kind: number,
	tracker: PackageTracker,
	child: ModuleScript,
	replicationType: ReplicationType.ReplicationType,
	currentName: string?,
	currentData: ModuleScriptInfo?,
	nameConn: RBXScriptConnection,
	archConn: RBXScriptConnection,
}

type FolderEntry = {
	kind: number,
	tracker: PackageTracker,
	folder: Instance,
	isNodeModules: boolean,
	replicationType: ReplicationType.ReplicationType,
	nameConn: RBXScriptConnection?,
	childAddedConn: RBXScriptConnection?,
	childRemovedConn: RBXScriptConnection?,
	children: { [Instance]: any }?,
	nodeModulesEntry: any?,
}

local function invalidateDependents(self: PackageTracker)
	local dependents = self._dependentCounts
	if dependents then
		for dependent in dependents do
			dependent._subpackageModuleIndex = nil
		end
	end
end

local function removeModuleEntry(entry: ModuleEntry)
	local currentName = entry.currentName
	if currentName ~= nil then
		local tracker = entry.tracker
		local moduleMap = tracker._packageModuleScriptMap
		if moduleMap[currentName] == entry.currentData then
			moduleMap[currentName] = nil
			if tracker._dependentCounts then
				invalidateDependents(tracker)
			end
		end
		entry.currentName = nil
		entry.currentData = nil
	end
end

local function cleanupEntry(entry: any)
	if not entry then
		return
	end
	if type(entry) == "function" then
		entry()
		return
	end
	local kind = entry.kind
	if kind == ENTRY_MODULE then
		entry.nameConn:Disconnect()
		entry.archConn:Disconnect()
		removeModuleEntry(entry)
	elseif kind == ENTRY_FOLDER then
		local nameConn = entry.nameConn
		if nameConn then
			entry.nameConn = nil
			nameConn:Disconnect()
		end
		local addedConn = entry.childAddedConn
		if addedConn then
			entry.childAddedConn = nil
			addedConn:Disconnect()
		end
		local removedConn = entry.childRemovedConn
		if removedConn then
			entry.childRemovedConn = nil
			removedConn:Disconnect()
		end
		local children = entry.children
		if children then
			entry.children = nil
			for _, childEntry in children do
				cleanupEntry(childEntry)
			end
		end
		local nmEntry = entry.nodeModulesEntry
		if nmEntry then
			entry.nodeModulesEntry = nil
			cleanupEntry(nmEntry)
		end
	elseif kind == ENTRY_NODE_MODULES or kind == ENTRY_SCOPED_FOLDER then
		entry.childAddedConn:Disconnect()
		entry.childRemovedConn:Disconnect()
		local children = entry.children
		if children then
			entry.children = nil
			for _, childEntry in children do
				cleanupEntry(childEntry)
			end
		end
	end
end

function PackageTracker.new(packageTrackerProvider: PackageTrackerProvider, packageRoot: Instance): PackageTracker
	assert(packageTrackerProvider, "No packageTrackerProvider")
	assert(typeof(packageRoot) == "Instance", "Bad packageRoot")

	return setmetatable({
		_maid = Maid.new(),
		_rootEntry = nil :: any?,
		_packageTrackerProvider = packageTrackerProvider,
		_packageRoot = packageRoot,
		_subpackagesMap = {} :: { [string]: Instance },
		_subpackagesTrackerList = {} :: { PackageTracker },
		_packageModuleScriptMap = {} :: { [string]: ModuleScriptInfo },
		_subpackageModuleIndex = nil :: { [string]: ModuleScriptInfo }?,
		_dependentCounts = nil :: { [PackageTracker]: number }?,
	}, PackageTracker)
end

function PackageTracker.StartTracking(self: PackageTracker)
	if self._rootEntry ~= nil then
		cleanupEntry(self._rootEntry)
		self._rootEntry = nil
	end

	local root = self._packageRoot
	if root.ClassName == "ModuleScript" then
		-- Module script children don't get to be observed
		self._rootEntry = self:_trackModuleScript(root :: ModuleScript, ReplicationType.SHARED)
	else
		self._rootEntry = self:_trackChildren(root, ReplicationType.SHARED)
	end
end

local function findAllowed(found: ModuleScriptInfo?, replicationType: ReplicationType.ReplicationType): ModuleScript?
	if found and ReplicationTypeUtils.isAllowed(found.replicationType, replicationType) then
		return found.moduleScript
	end

	return nil
end

function PackageTracker.ResolveDependency(
	self: PackageTracker,
	request: string,
	replicationType: ReplicationType.ReplicationType
): ModuleScript?
	assert(type(request) == "string", "Bad request")
	assert(ReplicationTypeUtils.isReplicationType(replicationType), "Bad replicationType")

	local packageModuleScript = findAllowed(self._packageModuleScriptMap[request], replicationType)
	if packageModuleScript then
		return packageModuleScript
	end

	local subpackageModuleScript = self:_findSubpackageModuleScript(request, replicationType)
	if subpackageModuleScript then
		return subpackageModuleScript
	end

	return self:_findImplicitParentModuleScript(request, replicationType)
end

function PackageTracker._findImplicitParentModuleScript(
	self: PackageTracker,
	request: string,
	replicationType: ReplicationType.ReplicationType
): ModuleScript?
	local provider = self._packageTrackerProvider
	local current: PackageTracker = self

	while true do
		local packageRootParent = current._packageRoot.Parent
		if not packageRootParent then
			return nil
		end

		local parentProvider = provider:FindPackageTracker(packageRootParent)
		if not parentProvider then
			return nil
		end

		local subpackageModuleScript = parentProvider:_findSubpackageModuleScript(request, replicationType)
		if subpackageModuleScript then
			return subpackageModuleScript
		end

		current = parentProvider
	end
end

function PackageTracker.FindImplicitParentModuleScript(
	self: PackageTracker,
	request: string,
	replicationType: ReplicationType.ReplicationType
): ModuleScript?
	assert(type(request) == "string", "Bad request")
	assert(ReplicationTypeUtils.isReplicationType(replicationType), "Bad replicationType")

	return self:_findImplicitParentModuleScript(request, replicationType)
end

function PackageTracker.FindPackageModuleScript(
	self: PackageTracker,
	moduleScriptName: string,
	replicationType: ReplicationType.ReplicationType
): ModuleScript?
	assert(type(moduleScriptName) == "string", "Bad moduleScriptName")
	assert(ReplicationTypeUtils.isReplicationType(replicationType), "Bad replicationType")

	return findAllowed(self._packageModuleScriptMap[moduleScriptName], replicationType)
end

function PackageTracker._findSubpackageModuleScript(
	self: PackageTracker,
	moduleScriptName: string,
	replicationType: ReplicationType.ReplicationType
): ModuleScript?
	local list = self._subpackagesTrackerList
	local count = #list
	if count == 0 then
		return nil
	end

	if count < SUBPACKAGE_INDEX_THRESHOLD then
		for i = 1, count do
			local found = list[i]._packageModuleScriptMap[moduleScriptName]
			if found then
				return findAllowed(found, replicationType)
			end
		end
		return nil
	end

	local index = self._subpackageModuleIndex
	if not index then
		index = {}
		-- Walk backwards so earlier entries in _subpackagesTrackerList win on duplicate names.
		for i = count, 1, -1 do
			for name, info in list[i]._packageModuleScriptMap do
				index[name] = info
			end
		end
		self._subpackageModuleIndex = index
	end

	return findAllowed(index[moduleScriptName], replicationType)
end

function PackageTracker.FindSubpackageModuleScript(
	self: PackageTracker,
	moduleScriptName: string,
	replicationType: ReplicationType.ReplicationType
): ModuleScript?
	assert(type(moduleScriptName) == "string", "Bad moduleScriptName")
	assert(ReplicationTypeUtils.isReplicationType(replicationType), "Bad replicationType")

	return self:_findSubpackageModuleScript(moduleScriptName, replicationType)
end

function PackageTracker._trackChildrenAndReplicationType(
	self: PackageTracker,
	parent: Instance,
	ancestorReplicationType: ReplicationType.ReplicationType
)
	assert(typeof(parent) == "Instance", "Bad parent")
	assert(ReplicationTypeUtils.isReplicationType(ancestorReplicationType), "Bad ancestorReplicationType")

	local lastReplicationType: ReplicationType.ReplicationType =
		getFolderReplicationType(parent.Name, ancestorReplicationType)
	local current: any = self:_trackChildren(parent, lastReplicationType)

	local nameConn = parent:GetPropertyChangedSignal("Name"):Connect(function()
		local newReplicationType: ReplicationType.ReplicationType =
			getFolderReplicationType(parent.Name, ancestorReplicationType)
		if newReplicationType ~= lastReplicationType then
			local prev = current
			lastReplicationType = newReplicationType
			current = self:_trackChildren(parent, newReplicationType)
			cleanupEntry(prev)
		end
	end)

	return function()
		nameConn:Disconnect()
		local prev = current
		current = nil
		cleanupEntry(prev)
	end
end

local function clearFolderChildren(entry: FolderEntry)
	local addedConn = entry.childAddedConn
	if addedConn then
		entry.childAddedConn = nil
		addedConn:Disconnect()
	end
	local removedConn = entry.childRemovedConn
	if removedConn then
		entry.childRemovedConn = nil
		removedConn:Disconnect()
	end
	local children = entry.children
	if children then
		entry.children = nil
		for _, childEntry in children do
			cleanupEntry(childEntry)
		end
	end
	local nmEntry = entry.nodeModulesEntry
	if nmEntry then
		entry.nodeModulesEntry = nil
		cleanupEntry(nmEntry)
	end
end

local function attachFolderChildren(
	self: PackageTracker,
	entry: FolderEntry,
	parent: Instance,
	replicationType: ReplicationType.ReplicationType
)
	local function addChild(child: Instance)
		local className = child.ClassName
		local childEntry: any = nil
		if className == "ModuleScript" then
			childEntry = self:_trackModuleScript(child :: ModuleScript, replicationType)
		elseif className == "Folder" then
			childEntry = self:_trackFolder(child, replicationType)
		else
			return
		end

		local children = entry.children
		if not children then
			children = {}
			entry.children = children
		else
			local prev = children[child]
			if prev then
				children[child] = nil
				cleanupEntry(prev)
			end
		end
		children[child] = childEntry
	end

	entry.childAddedConn = parent.ChildAdded:Connect(addChild)
	entry.childRemovedConn = parent.ChildRemoved:Connect(function(child)
		local children = entry.children
		if children then
			local prev = children[child]
			if prev then
				children[child] = nil
				cleanupEntry(prev)
			end
		end
	end)

	for _, child in parent:GetChildren() do
		addChild(child)
	end
end

function PackageTracker._trackChildren(
	self: PackageTracker,
	parent: Instance,
	ancestorReplicationType: ReplicationType.ReplicationType
): any
	local entry: FolderEntry = {
		kind = ENTRY_FOLDER,
		tracker = self,
		folder = parent,
		isNodeModules = false,
		replicationType = ancestorReplicationType,
		nameConn = nil,
		childAddedConn = nil,
		childRemovedConn = nil,
		children = nil,
		nodeModulesEntry = nil,
	}
	attachFolderChildren(self, entry, parent, ancestorReplicationType)
	return entry
end

function PackageTracker._handleChildAdded(
	self: PackageTracker,
	parentMaid: Maid.Maid,
	child: Instance,
	ancestorReplicationType: ReplicationType.ReplicationType
)
	assert(Maid.isMaid(parentMaid), "Bad maid")
	assert(typeof(child) == "Instance", "Bad child")
	assert(ReplicationTypeUtils.isReplicationType(ancestorReplicationType), "Bad ancestorReplicationType")

	if child.ClassName == "ModuleScript" then
		local entry = self:_trackModuleScript(child :: ModuleScript, ancestorReplicationType)
		parentMaid[child] = function()
			cleanupEntry(entry)
		end
	elseif child.ClassName == "Folder" then
		local entry = self:_trackFolder(child, ancestorReplicationType)
		parentMaid[child] = function()
			cleanupEntry(entry)
		end
	end
end

function PackageTracker._handleChildRemoved(_self: PackageTracker, parentMaid: Maid.Maid, child: Instance)
	assert(Maid.isMaid(parentMaid), "Bad maid")
	assert(typeof(child) == "Instance", "Bad child")

	parentMaid[child] = nil
end

function PackageTracker._trackFolder(
	self: PackageTracker,
	child: Instance,
	ancestorReplicationType: ReplicationType.ReplicationType
): any
	local initialName = child.Name
	local isNodeModules = initialName == "node_modules"
	local lastReplicationType: ReplicationType.ReplicationType = if isNodeModules
		then ancestorReplicationType
		else getFolderReplicationType(initialName, ancestorReplicationType)

	local entry: FolderEntry = {
		kind = ENTRY_FOLDER,
		tracker = self,
		folder = child,
		isNodeModules = isNodeModules,
		replicationType = lastReplicationType,
		nameConn = nil,
		childAddedConn = nil,
		childRemovedConn = nil,
		children = nil,
		nodeModulesEntry = nil,
	}

	entry.nameConn = child:GetPropertyChangedSignal("Name"):Connect(function()
		local name = child.Name
		if name == "node_modules" then
			if not entry.isNodeModules then
				entry.isNodeModules = true
				clearFolderChildren(entry)
				entry.nodeModulesEntry = self:_trackMainNodeModuleFolder(child)
			end
		else
			local newReplicationType: ReplicationType.ReplicationType =
				getFolderReplicationType(name, ancestorReplicationType)
			if entry.isNodeModules or newReplicationType ~= entry.replicationType then
				entry.isNodeModules = false
				entry.replicationType = newReplicationType
				clearFolderChildren(entry)
				attachFolderChildren(self, entry, child, newReplicationType)
			end
		end
	end)

	if isNodeModules then
		entry.nodeModulesEntry = self:_trackMainNodeModuleFolder(child)
	else
		attachFolderChildren(self, entry, child, lastReplicationType)
	end

	return entry
end

function PackageTracker._trackModuleScript(
	self: PackageTracker,
	child: ModuleScript,
	ancestorReplicationType: ReplicationType.ReplicationType
): any
	local moduleMap = self._packageModuleScriptMap
	local currentName: string? = nil
	local currentData: ModuleScriptInfo? = nil

	if child.Archivable then
		local moduleScriptName = child.Name
		if moduleMap[moduleScriptName] then
			warn(string.format("[PackageTracker] - Overwriting moduleScript with name %q", moduleScriptName))
		end

		local data: ModuleScriptInfo = {
			moduleScript = child,
			replicationType = ancestorReplicationType,
		}
		moduleMap[moduleScriptName] = data
		currentName = moduleScriptName
		currentData = data
		if self._dependentCounts then
			invalidateDependents(self)
		end
	end

	local entry: ModuleEntry
	local function update()
		removeModuleEntry(entry)

		if child.Archivable then
			local moduleScriptName = child.Name
			if moduleMap[moduleScriptName] then
				warn(string.format("[PackageTracker] - Overwriting moduleScript with name %q", moduleScriptName))
			end

			local data: ModuleScriptInfo = {
				moduleScript = child,
				replicationType = ancestorReplicationType,
			}
			moduleMap[moduleScriptName] = data
			entry.currentName = moduleScriptName
			entry.currentData = data
			if self._dependentCounts then
				invalidateDependents(self)
			end
		end
	end

	entry = {
		kind = ENTRY_MODULE,
		tracker = self,
		child = child,
		replicationType = ancestorReplicationType,
		currentName = currentName,
		currentData = currentData,
		nameConn = child:GetPropertyChangedSignal("Name"):Connect(update),
		archConn = child:GetPropertyChangedSignal("Archivable"):Connect(update),
	}

	return entry
end

function PackageTracker._storeModuleScript(
	self: PackageTracker,
	moduleScriptName: string,
	child: ModuleScript,
	ancestorReplicationType: ReplicationType.ReplicationType
): () -> ()
	assert(type(moduleScriptName) == "string", "Bad moduleScriptName")
	assert(typeof(child) == "Instance", "Bad child")
	assert(ReplicationTypeUtils.isReplicationType(ancestorReplicationType), "Bad ancestorReplicationType")

	if self._packageModuleScriptMap[moduleScriptName] then
		warn(string.format("[PackageTracker] - Overwriting moduleScript with name %q", moduleScriptName))
	end

	local data: ModuleScriptInfo = {
		moduleScript = child,
		replicationType = ancestorReplicationType,
	}
	self._packageModuleScriptMap[moduleScriptName] = data
	invalidateDependents(self)

	return function()
		if self._packageModuleScriptMap[moduleScriptName] == data then
			self._packageModuleScriptMap[moduleScriptName] = nil
			invalidateDependents(self)
		end
	end
end

function PackageTracker._trackMainNodeModuleFolder(self: PackageTracker, parent: Instance): any
	local entry = {
		kind = ENTRY_NODE_MODULES,
		childAddedConn = nil :: any,
		childRemovedConn = nil :: any,
		children = nil :: { [Instance]: any }?,
	}

	local function addChild(child: Instance)
		local className = child.ClassName
		local childEntry: any = nil
		if className == "ObjectValue" then
			-- Assume symlinked package
			childEntry = self:_trackNodeModulesObjectValue(child :: ObjectValue)
		elseif className == "Folder" then
			childEntry = self:_trackNodeModulesChildFolder(child)
		elseif className == "ModuleScript" then
			childEntry = self:_trackAddPackage(child)
		else
			return
		end

		local children = entry.children
		if not children then
			children = {}
			entry.children = children
		else
			local prev = children[child]
			if prev then
				children[child] = nil
				cleanupEntry(prev)
			end
		end
		children[child] = childEntry
	end

	entry.childAddedConn = parent.ChildAdded:Connect(addChild)
	entry.childRemovedConn = parent.ChildRemoved:Connect(function(child)
		local children = entry.children
		if children then
			local prev = children[child]
			if prev then
				children[child] = nil
				cleanupEntry(prev)
			end
		end
	end)

	for _, child in parent:GetChildren() do
		addChild(child)
	end

	return entry
end

function PackageTracker._trackNodeModulesChildFolder(self: PackageTracker, child: Instance): () -> ()
	local function update(): any
		local childName = child.Name

		-- like @quenty
		if isPackageGroup(childName) then
			return self:_trackScopedChildFolder(childName, child)
		else
			return self:_tryStorePackage(childName, child)
		end
	end

	local current = update()
	local nameConn = child:GetPropertyChangedSignal("Name"):Connect(function()
		local prev = current
		current = update()
		cleanupEntry(prev)
	end)

	return function()
		nameConn:Disconnect()
		local prev = current
		current = nil
		cleanupEntry(prev)
	end
end

function PackageTracker._trackNodeModulesObjectValue(self: PackageTracker, objectValue: ObjectValue): () -> ()
	local current: (() -> ())? = self:_tryStorePackage(objectValue.Name, objectValue.Value)
	local function update()
		local prev = current
		current = self:_tryStorePackage(objectValue.Name, objectValue.Value)
		if prev then
			prev()
		end
	end

	local nameConn = objectValue:GetPropertyChangedSignal("Name"):Connect(update)
	local valueConn = objectValue:GetPropertyChangedSignal("Value"):Connect(update)

	return function()
		nameConn:Disconnect()
		valueConn:Disconnect()
		local prev = current
		current = nil
		if prev then
			prev()
		end
	end
end

function PackageTracker._trackScopedChildFolder(self: PackageTracker, scopeName: string, parent: Instance): any
	local entry = {
		kind = ENTRY_SCOPED_FOLDER,
		childAddedConn = nil :: any,
		childRemovedConn = nil :: any,
		children = nil :: { [Instance]: any }?,
	}

	local function addChild(child: Instance)
		local className = child.ClassName
		local childEntry: any = nil
		if className == "ObjectValue" then
			childEntry = self:_trackScopedNodeModulesObjectValue(scopeName, child :: ObjectValue)
		elseif className == "Folder" or className == "ModuleScript" then
			childEntry = self:_trackAddScopedPackage(scopeName, child)
		else
			return
		end

		local children = entry.children
		if not children then
			children = {}
			entry.children = children
		else
			local prev = children[child]
			if prev then
				children[child] = nil
				cleanupEntry(prev)
			end
		end
		children[child] = childEntry
	end

	entry.childAddedConn = parent.ChildAdded:Connect(addChild)
	entry.childRemovedConn = parent.ChildRemoved:Connect(function(child)
		local children = entry.children
		if children then
			local prev = children[child]
			if prev then
				children[child] = nil
				cleanupEntry(prev)
			end
		end
	end)

	for _, child in parent:GetChildren() do
		addChild(child)
	end

	return entry
end

function PackageTracker._trackScopedNodeModulesObjectValue(
	self: PackageTracker,
	scopeName: string,
	objectValue: ObjectValue
): () -> ()
	local current: (() -> ())? = self:_tryStorePackage(scopeName .. "/" .. objectValue.Name, objectValue.Value)
	local function update()
		local prev = current
		current = self:_tryStorePackage(scopeName .. "/" .. objectValue.Name, objectValue.Value)
		if prev then
			prev()
		end
	end

	local nameConn = objectValue:GetPropertyChangedSignal("Name"):Connect(update)
	local valueConn = objectValue:GetPropertyChangedSignal("Value"):Connect(update)

	return function()
		nameConn:Disconnect()
		valueConn:Disconnect()
		local prev = current
		current = nil
		if prev then
			prev()
		end
	end
end

function PackageTracker._trackAddScopedPackage(self: PackageTracker, scopeName: string, child: Instance): () -> ()
	local current: (() -> ())? = self:_tryStorePackage(scopeName .. "/" .. child.Name, child)
	local nameConn = child:GetPropertyChangedSignal("Name"):Connect(function()
		local prev = current
		current = self:_tryStorePackage(scopeName .. "/" .. child.Name, child)
		if prev then
			prev()
		end
	end)

	return function()
		nameConn:Disconnect()
		local prev = current
		current = nil
		if prev then
			prev()
		end
	end
end

function PackageTracker._trackAddPackage(self: PackageTracker, child: Instance): () -> ()
	local current: (() -> ())? = self:_tryStorePackage(child.Name, child)
	local nameConn = child:GetPropertyChangedSignal("Name"):Connect(function()
		local prev = current
		current = self:_tryStorePackage(child.Name, child)
		if prev then
			prev()
		end
	end)

	return function()
		nameConn:Disconnect()
		local prev = current
		current = nil
		if prev then
			prev()
		end
	end
end

function PackageTracker._tryStorePackage(
	self: PackageTracker,
	fullPackageName: string,
	packageInst: Instance?
): (() -> ())?
	assert(type(fullPackageName) == "string", "Bad fullPackageName")

	if not packageInst then
		return nil
	end

	self._subpackagesMap[fullPackageName] = packageInst

	local packageTracker = self._packageTrackerProvider:AddPackageRoot(packageInst)
	table.insert(self._subpackagesTrackerList, packageTracker)
	self._subpackageModuleIndex = nil

	local dependents = packageTracker._dependentCounts
	if not dependents then
		dependents = {}
		packageTracker._dependentCounts = dependents
	end
	dependents[self] = (dependents[self] or 0) + 1

	return function()
		local index = table.find(self._subpackagesTrackerList, packageTracker)
		if index then
			table.remove(self._subpackagesTrackerList, index)
			self._subpackageModuleIndex = nil
		end

		local currentDependents = packageTracker._dependentCounts
		if currentDependents then
			local remaining = (currentDependents[self] or 0) - 1
			if remaining <= 0 then
				currentDependents[self] = nil
			else
				currentDependents[self] = remaining
			end
		end

		if self._subpackagesMap[fullPackageName] == packageInst then
			self._subpackagesMap[fullPackageName] = nil
		end
	end
end

function PackageTracker.Destroy(self: PackageTracker)
	local rootEntry = self._rootEntry
	if rootEntry ~= nil then
		self._rootEntry = nil
		cleanupEntry(rootEntry)
	end
	self._maid:DoCleaning()
	setmetatable(self :: any, nil)
end

return PackageTracker
