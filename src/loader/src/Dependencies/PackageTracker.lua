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

local function invalidateDependents(self: PackageTracker)
	local dependents = self._dependentCounts
	if dependents then
		for dependent in dependents do
			dependent._subpackageModuleIndex = nil
		end
	end
end

function PackageTracker.new(packageTrackerProvider: PackageTrackerProvider, packageRoot: Instance): PackageTracker
	assert(packageTrackerProvider, "No packageTrackerProvider")
	assert(typeof(packageRoot) == "Instance", "Bad packageRoot")

	return setmetatable({
		_maid = Maid.new(),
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
	local moduleScript: ModuleScript? = nil
	if self._packageRoot:IsA("ModuleScript") then
		moduleScript = self._packageRoot
	end

	if moduleScript ~= nil then
		-- Module script children don't get to be observed
		self._maid:GiveTask(self:_trackModuleScript(moduleScript, ReplicationType.SHARED))
	else
		local root = self._packageRoot :: Instance
		self._maid:GiveTask(self:_trackChildren(root, ReplicationType.SHARED))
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

	local maid = Maid.new()

	local lastReplicationType: ReplicationType.ReplicationType =
		ReplicationTypeUtils.getFolderReplicationType(parent.Name, ancestorReplicationType)

	maid:GiveTask(parent:GetPropertyChangedSignal("Name"):Connect(function()
		local newReplicationType: ReplicationType.ReplicationType =
			ReplicationTypeUtils.getFolderReplicationType(parent.Name, ancestorReplicationType)
		if newReplicationType ~= lastReplicationType then
			maid._current = self:_trackChildren(parent, newReplicationType)
			lastReplicationType = newReplicationType
		end
	end))

	maid._current = self:_trackChildren(parent, lastReplicationType)

	return maid
end

function PackageTracker._trackChildren(
	self: PackageTracker,
	parent: Instance,
	ancestorReplicationType: ReplicationType.ReplicationType
): Maid.Maid
	assert(typeof(parent) == "Instance", "Bad parent")
	assert(ReplicationTypeUtils.isReplicationType(ancestorReplicationType), "Bad ancestorReplicationType")

	local maid = Maid.new()

	maid:GiveTask(parent.ChildAdded:Connect(function(child)
		self:_handleChildAdded(maid, child, ancestorReplicationType)
	end))
	maid:GiveTask(parent.ChildRemoved:Connect(function(child)
		self:_handleChildRemoved(maid, child)
	end))
	for _, child in parent:GetChildren() do
		self:_handleChildAdded(maid, child, ancestorReplicationType)
	end

	return maid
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

	if child:IsA("ModuleScript") then
		parentMaid[child] = self:_trackModuleScript(child, ancestorReplicationType)
	elseif child:IsA("Folder") then
		parentMaid[child] = self:_trackFolder(child, ancestorReplicationType)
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
)
	assert(typeof(child) == "Instance", "Bad child")
	assert(ReplicationTypeUtils.isReplicationType(ancestorReplicationType), "Bad ancestorReplicationType")

	local maid = Maid.new()
	local isNodeModules = child.Name == "node_modules"
	local lastReplicationType: ReplicationType.ReplicationType = if isNodeModules
		then ancestorReplicationType
		else ReplicationTypeUtils.getFolderReplicationType(child.Name, ancestorReplicationType)

	maid:GiveTask(child:GetPropertyChangedSignal("Name"):Connect(function()
		local name = child.Name
		if name == "node_modules" then
			if not isNodeModules then
				isNodeModules = true
				maid._current = self:_trackMainNodeModuleFolder(child)
			end
		else
			local newReplicationType: ReplicationType.ReplicationType =
				ReplicationTypeUtils.getFolderReplicationType(name, ancestorReplicationType)
			if isNodeModules or newReplicationType ~= lastReplicationType then
				isNodeModules = false
				lastReplicationType = newReplicationType
				maid._current = self:_trackChildren(child, newReplicationType)
			end
		end
	end))

	if isNodeModules then
		maid._current = self:_trackMainNodeModuleFolder(child)
	else
		maid._current = self:_trackChildren(child, lastReplicationType)
	end

	return maid
end

function PackageTracker._trackModuleScript(
	self: PackageTracker,
	child: ModuleScript,
	ancestorReplicationType: ReplicationType.ReplicationType
): Maid.Maid
	assert(typeof(child) == "Instance", "Bad child")
	assert(ReplicationTypeUtils.isReplicationType(ancestorReplicationType), "Bad ancestorReplicationType")

	local maid = Maid.new()
	local currentName: string? = nil
	local currentData: ModuleScriptInfo? = nil
	local moduleMap = self._packageModuleScriptMap

	local function removeCurrent()
		if currentName ~= nil then
			if moduleMap[currentName] == currentData then
				moduleMap[currentName] = nil
				invalidateDependents(self)
			end
			currentName = nil
			currentData = nil
		end
	end

	local function update()
		removeCurrent()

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
			invalidateDependents(self)
		end
	end

	maid:GiveTask(child:GetPropertyChangedSignal("Name"):Connect(update))
	maid:GiveTask(child:GetPropertyChangedSignal("Archivable"):Connect(update))
	maid:GiveTask(removeCurrent)

	update()

	return maid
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

function PackageTracker._trackMainNodeModuleFolder(self: PackageTracker, parent: Instance): Maid.Maid
	local maid = Maid.new()

	maid:GiveTask(parent.ChildAdded:Connect(function(child)
		self:_handleNodeModulesChildAdded(maid, child)
	end))
	maid:GiveTask(parent.ChildRemoved:Connect(function(child)
		self:_handleNodeModulesChildRemoved(maid, child)
	end))
	for _, child in parent:GetChildren() do
		self:_handleNodeModulesChildAdded(maid, child)
	end

	return maid
end

function PackageTracker._handleNodeModulesChildAdded(self: PackageTracker, parentMaid: Maid.Maid, child: Instance)
	assert(Maid.isMaid(parentMaid), "Bad maid")
	assert(typeof(child) == "Instance", "Bad child")

	if child:IsA("ObjectValue") then
		-- Assume symlinked package
		parentMaid[child] = self:_trackNodeModulesObjectValue(child)
	elseif child:IsA("Folder") then
		parentMaid[child] = self:_trackNodeModulesChildFolder(child)
	elseif child:IsA("ModuleScript") then
		parentMaid[child] = self:_trackAddPackage(child)
	end
end

function PackageTracker._handleNodeModulesChildRemoved(_self: PackageTracker, parentMaid: Maid.Maid, child: Instance)
	assert(Maid.isMaid(parentMaid), "Bad maid")
	assert(typeof(child) == "Instance", "Bad child")

	parentMaid[child] = nil
end

function PackageTracker._trackNodeModulesChildFolder(self: PackageTracker, child: Instance): Maid.Maid
	assert(typeof(child) == "Instance", "Bad child")

	local maid = Maid.new()

	local function update(): Maid.MaidTask
		local childName = child.Name

		-- like @quenty
		if DependencyUtils.isPackageGroup(childName) then
			return self:_trackScopedChildFolder(childName, child)
		else
			return self:_tryStorePackage(childName, child)
		end
	end

	maid:GiveTask(child:GetPropertyChangedSignal("Name"):Connect(function()
		maid._current = update()
	end))

	maid._current = update()

	return maid
end

function PackageTracker._trackNodeModulesObjectValue(self: PackageTracker, objectValue: ObjectValue): Maid.Maid
	assert(typeof(objectValue) == "Instance", "Bad objectValue")

	local maid = Maid.new()

	maid:GiveTask(objectValue:GetPropertyChangedSignal("Name"):Connect(function()
		maid._current = self:_tryStorePackage(objectValue.Name, objectValue.Value)
	end))
	maid:GiveTask(objectValue:GetPropertyChangedSignal("Value"):Connect(function()
		maid._current = self:_tryStorePackage(objectValue.Name, objectValue.Value)
	end))

	maid._current = self:_tryStorePackage(objectValue.Name, objectValue.Value)

	return maid
end

function PackageTracker._trackScopedChildFolder(self: PackageTracker, scopeName: string, parent: Instance): Maid.Maid
	assert(type(scopeName) == "string", "Bad scopeName")
	assert(typeof(parent) == "Instance", "Bad parent")

	local maid = Maid.new()

	maid:GiveTask(parent.ChildAdded:Connect(function(child)
		self:_handleScopedModulesChildAdded(scopeName, maid, child)
	end))
	maid:GiveTask(parent.ChildRemoved:Connect(function(child)
		self:_handleScopedModulesChildRemoved(maid, child)
	end))
	for _, child in parent:GetChildren() do
		self:_handleScopedModulesChildAdded(scopeName, maid, child)
	end

	return maid
end

function PackageTracker._handleScopedModulesChildAdded(
	self: PackageTracker,
	scopeName: string,
	parentMaid: Maid.Maid,
	child: Instance
)
	assert(type(scopeName) == "string", "Bad scopeName")
	assert(Maid.isMaid(parentMaid), "Bad maid")
	assert(typeof(child) == "Instance", "Bad child")

	if child:IsA("ObjectValue") then
		parentMaid[child] = self:_trackScopedNodeModulesObjectValue(scopeName, child)
	elseif child:IsA("Folder") or child:IsA("ModuleScript") then
		parentMaid[child] = self:_trackAddScopedPackage(scopeName, child)
	end
end

function PackageTracker._trackScopedNodeModulesObjectValue(
	self: PackageTracker,
	scopeName: string,
	objectValue: ObjectValue
)
	assert(type(scopeName) == "string", "Bad scopeName")
	assert(typeof(objectValue) == "Instance", "Bad objectValue")

	local maid = Maid.new()

	maid:GiveTask(objectValue:GetPropertyChangedSignal("Name"):Connect(function()
		maid._current = self:_tryStorePackage(scopeName .. "/" .. objectValue.Name, objectValue.Value)
	end))
	maid:GiveTask(objectValue:GetPropertyChangedSignal("Value"):Connect(function()
		maid._current = self:_tryStorePackage(scopeName .. "/" .. objectValue.Name, objectValue.Value)
	end))

	maid._current = self:_tryStorePackage(scopeName .. "/" .. objectValue.Name, objectValue.Value)

	return maid
end

function PackageTracker._handleScopedModulesChildRemoved(_self: PackageTracker, parentMaid: Maid.Maid, child: Instance)
	assert(Maid.isMaid(parentMaid), "Bad maid")
	assert(typeof(child) == "Instance", "Bad child")

	parentMaid[child] = nil
end

function PackageTracker._trackAddScopedPackage(self: PackageTracker, scopeName: string, child: Instance)
	assert(type(scopeName) == "string", "Bad scopeName")
	assert(typeof(child) == "Instance", "Bad child")

	local maid = Maid.new()

	maid:GiveTask(child:GetPropertyChangedSignal("Name"):Connect(function()
		maid._current = self:_tryStorePackage(scopeName .. "/" .. child.Name, child)
	end))

	maid._current = self:_tryStorePackage(scopeName .. "/" .. child.Name, child)

	return maid
end

function PackageTracker._trackAddPackage(self: PackageTracker, child: Instance)
	assert(typeof(child) == "Instance", "Bad child")

	local maid = Maid.new()

	maid:GiveTask(child:GetPropertyChangedSignal("Name"):Connect(function()
		maid._current = self:_tryStorePackage(child.Name, child)
	end))

	maid._current = self:_tryStorePackage(child.Name, child)

	return maid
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
	self._maid:DoCleaning()
	setmetatable(self :: any, nil)
end

return PackageTracker
