--!strict
--[=[
	Monitors dependencies primarily for replication. Handles the following scenarios.

	This system dynamically replicates whatever state exists in the tree except we
	filter out server-specific assets while any client-side assets are still replicated
	even if deeper in the tree.

	By separating out the replication component of the loader from the loading logic
	we can more easily support hot reloading and future loading scenarios.

	Repliation rules:
	1. Replicate the whole tree, including any changes
	2. Module scripts named Server are replaced with a folder
	3. Module scripts that are in server mode won't replicate unless a client dependency is needed or found.
	4. Once we hit a "Template" object we stop trying to be smart since Mesh parts are not API accessible.
	5. References are preserved for ObjectValues.

	This system is designed to minimize changes such that hot reloading can be easily
	implemented.

	Right now it fails to be performance friendly with module scripts under another
	module script.

	@class Replicator
]=]

local loader = script.Parent.Parent

local LoaderScheduler = require(loader.Timing.LoaderScheduler)
local LoaderValueObject = require(loader.Helpers.LoaderValueObject)
local ReplicationType = require(loader.Replication.ReplicationType)
local ReplicationTypeUtils = require(loader.Replication.ReplicationTypeUtils)
local ReplicatorReferences = require(loader.Replication.ReplicatorReferences)

local CLIENT = ReplicationType.CLIENT
local SERVER = ReplicationType.SERVER
local SHARED = ReplicationType.SHARED
local getFolderReplicationType = ReplicationTypeUtils.getFolderReplicationType

local KIND_ROOT = 0
local KIND_MODULE = 1
local KIND_FOLDER = 2
local KIND_OBJECT_VALUE = 3
local KIND_OTHER = 4

local Replicator = {}
Replicator.ClassName = "Replicator"
Replicator.__index = Replicator

type Node = {
	replicator: Replicator,
	parent: Node?,
	instance: Instance,
	kind: number,
	replicationType: ReplicationType.ReplicationType,
	target: Instance?,
	copy: Instance?,
	descendantCount: number,
	hasSelfCount: boolean,
	inServerMode: boolean,
	rendered: boolean,
	alive: boolean,
	renderGen: number,
	children: { [Instance]: Node }?,
	archivableConn: RBXScriptConnection?,
	childAddedConn: RBXScriptConnection?,
	childRemovedConn: RBXScriptConnection?,
	nameConn: RBXScriptConnection?,
	changedConn: RBXScriptConnection?,
	attrConn: RBXScriptConnection?,
	valueConn: RBXScriptConnection?,
	refUnsub: (() -> ())?,
}

export type Replicator = typeof(setmetatable(
	{} :: {
		_replicationStarted: boolean,
		_references: ReplicatorReferences.ReplicatorReferences,
		_scheduler: LoaderScheduler.LoaderScheduler,
		_rootNode: Node,
		_replicatedDescendantCount: LoaderValueObject.LoaderValueObject<number>?,
		_hasReplicatedDescendants: LoaderValueObject.LoaderValueObject<boolean>?,
		-- Held as a plain string the same way the old StringValue was -- read sites
		-- narrow it back to a ReplicationType.
		_replicationType: LoaderValueObject.LoaderValueObject<string>?,
		_replicationTypeConn: any?,
	},
	{} :: typeof({ __index = Replicator })
))

local startNodeRenderAsync: (node: Node) -> ()
local setNodeReplicationType: (node: Node, newType: ReplicationType.ReplicationType) -> ()
local replicateChildrenAsync: (node: Node, gen: number) -> ()

local function syncTags(child: Instance, copy: Instance)
	local ourTagSet: { [string]: true } = {}
	for _, tag in copy:GetTags() do
		ourTagSet[tag] = true
	end

	for _, tag in child:GetTags() do
		if not ourTagSet[tag] then
			copy:AddTag(tag)
		end

		ourTagSet[tag] = nil
	end

	for tag in ourTagSet do
		copy:RemoveTag(tag)
	end
end

local function setNodeTarget(node: Node, target: Instance?)
	if node.target == target then
		return
	end

	node.target = target
	local children = node.children
	if children then
		for _, childNode in children do
			local copy = childNode.copy
			if copy then
				copy.Parent = target
			end
		end
	end
end

local function destroyNodeCopy(node: Node, keepFolderNameConn: boolean)
	if not keepFolderNameConn or node.kind ~= KIND_FOLDER then
		local nameConn = node.nameConn
		if nameConn then
			node.nameConn = nil
			nameConn:Disconnect()
		end
	end

	local changedConn = node.changedConn
	if changedConn then
		node.changedConn = nil
		changedConn:Disconnect()
	end

	local attrConn = node.attrConn
	if attrConn then
		node.attrConn = nil
		attrConn:Disconnect()
	end

	local valueConn = node.valueConn
	if valueConn then
		node.valueConn = nil
		valueConn:Disconnect()
	end

	local refUnsub = node.refUnsub
	if refUnsub then
		node.refUnsub = nil
		refUnsub()
	end

	local copy = node.copy
	if copy then
		node.copy = nil
		if node.target == copy then
			setNodeTarget(node, nil)
		end
		node.replicator._references:UnsetReference(node.instance, copy)
		copy:Destroy()
	end
end

local function ensureServerCopy(node: Node)
	if node.copy then
		return
	end

	local child = node.instance
	-- Always a folder to prevent information from leaking...
	local copy = Instance.new("Folder")
	node.copy = copy

	local childName = child.Name
	if childName ~= "Folder" then
		copy.Name = childName
	end

	if node.kind ~= KIND_FOLDER then
		node.nameConn = child:GetPropertyChangedSignal("Name"):Connect(function()
			local currentCopy = node.copy
			if currentCopy then
				currentCopy.Name = child.Name
			end
		end)
	end

	local parent = node.parent
	local parentTarget = if parent then parent.target else nil
	if parentTarget ~= nil then
		copy.Parent = parentTarget
	end

	node.replicator._references:SetReference(child, copy)
	setNodeTarget(node, copy)
end

local function addDescendantCount(startNode: Node?, delta: number)
	if delta == 0 then
		return
	end

	local current = startNode
	while current do
		if not current.alive then
			return
		end

		local prevCount = current.descendantCount
		local nextCount = prevCount + delta
		current.descendantCount = nextCount

		if current.inServerMode then
			if prevCount <= 0 and nextCount > 0 then
				ensureServerCopy(current)
			elseif prevCount > 0 and nextCount <= 0 then
				destroyNodeCopy(current, true)
			end
		elseif current.kind == KIND_ROOT then
			local replicator = current.replicator
			local countValue = replicator._replicatedDescendantCount
			if countValue then
				countValue.Value = nextCount
			end
			if current.alive then
				local hasValue = replicator._hasReplicatedDescendants
				if hasValue then
					local hasNow = nextCount > 0
					if (prevCount > 0) ~= hasNow then
						hasValue.Value = hasNow
					end
				end
			end
		end

		current = current.parent
	end
end

local function populateStandardCopy(node: Node, child: Instance, copy: Instance)
	for key, value in child:GetAttributes() do
		copy:SetAttribute(key, value)
	end

	for _, tag in child:GetTags() do
		copy:AddTag(tag)
	end

	local childName = child.Name
	if copy.Name ~= childName then
		copy.Name = childName
	end

	local parent = node.parent
	local parentTarget = if parent then parent.target else nil
	if parentTarget ~= nil then
		copy.Parent = parentTarget
	end

	node.replicator._references:SetReference(child, copy)
	setNodeTarget(node, copy)
end

local function attachClientListeners(node: Node, child: Instance, watchSource: boolean)
	if node.kind ~= KIND_FOLDER then
		node.nameConn = child:GetPropertyChangedSignal("Name"):Connect(function()
			local currentCopy = node.copy
			if currentCopy then
				currentCopy.Name = child.Name
			end
		end)
	end

	node.attrConn = child.AttributeChanged:Connect(function(attribute)
		local currentCopy = node.copy
		if currentCopy then
			currentCopy:SetAttribute(attribute, child:GetAttribute(attribute))
		end
	end)

	if watchSource then
		node.changedConn = child.Changed:Connect(function(property)
			if property == "Source" then
				local gen = node.renderGen
				local oldCopy = node.copy
				if oldCopy then
					node.copy = nil
					if node.target == oldCopy then
						setNodeTarget(node, nil)
					end
					node.replicator._references:UnsetReference(child, oldCopy)
					oldCopy:Destroy()
				end
				if not node.alive or not node.rendered or node.renderGen ~= gen or node.inServerMode then
					return
				end
				-- selene: allow(incorrect_standard_library_use)
				local newCopy = Instance.fromExisting(child)
				node.copy = newCopy
				populateStandardCopy(node, child, newCopy)
			elseif property == "Tags" then
				local currentCopy = node.copy
				if currentCopy then
					syncTags(child, currentCopy)
				end
			end
		end)
	else
		node.changedConn = child.Changed:Connect(function(property)
			if property == "Tags" then
				local currentCopy = node.copy
				if currentCopy then
					syncTags(child, currentCopy)
				end
			end
		end)
	end
end

local function updateObjectValue(node: Node, child: Instance)
	local prevUnsub = node.refUnsub
	if prevUnsub then
		node.refUnsub = nil
		prevUnsub()
	end

	local copy = node.copy
	if not copy then
		return
	end

	local childValue: Instance? = (child :: any).Value
	if childValue then
		local gen = node.renderGen
		node.refUnsub = node.replicator._references:ObserveReferenceChanged(childValue, function(newValue)
			local currentCopy = node.copy
			if currentCopy == copy and node.renderGen == gen then
				if newValue then
					(currentCopy :: any).Value = newValue
				else
					-- Fall back to original value (pointing outside of tree)
					(currentCopy :: any).Value = childValue
				end
			end
		end)
	else
		(copy :: any).Value = nil
	end
end

local function setupNodeMode(node: Node)
	local replicationType = node.replicationType
	if replicationType == SERVER then
		node.inServerMode = true
		if node.descendantCount > 0 then
			ensureServerCopy(node)
		end
	elseif replicationType == SHARED or replicationType == CLIENT then
		local child = node.instance
		local kind = node.kind
		if kind == KIND_MODULE then
			-- Track count before cloning so Source changes never flicker descendant counts.
			node.hasSelfCount = true
			local gen = node.renderGen
			addDescendantCount(node.parent, 1)
			if
				not node.alive
				or not node.rendered
				or node.renderGen ~= gen
				or node.replicationType ~= replicationType
			then
				return
			end

			-- selene: allow(incorrect_standard_library_use)
			local copy = Instance.fromExisting(child)
			node.copy = copy
			attachClientListeners(node, child, true)
			populateStandardCopy(node, child, copy)
		elseif kind == KIND_FOLDER then
			local copy = Instance.new("Folder")
			node.copy = copy
			attachClientListeners(node, child, false)
			populateStandardCopy(node, child, copy)
		elseif kind == KIND_OBJECT_VALUE then
			local copy = Instance.new("ObjectValue")
			node.copy = copy
			node.valueConn = child:GetPropertyChangedSignal("Value"):Connect(function()
				updateObjectValue(node, child)
			end)
			updateObjectValue(node, child)
			attachClientListeners(node, child, false)
			populateStandardCopy(node, child, copy)
		else
			-- selene: allow(incorrect_standard_library_use)
			local copy = Instance.fromExisting(child)
			node.copy = copy

			-- TODO: Maybe do better
			node.hasSelfCount = true
			local gen = node.renderGen
			addDescendantCount(node.parent, 1)
			if
				not node.alive
				or not node.rendered
				or node.renderGen ~= gen
				or node.replicationType ~= replicationType
			then
				return
			end

			attachClientListeners(node, child, false)
			populateStandardCopy(node, child, copy)
		end
	else
		error("[Replicator] - Unknown replicationType")
	end
end

local function teardownNodeMode(node: Node, propagateCount: boolean)
	node.inServerMode = false
	if node.hasSelfCount then
		node.hasSelfCount = false
		if propagateCount then
			addDescendantCount(node.parent, -1)
		end
	end
	destroyNodeCopy(node, true)
end

local function clearNodeRender(node: Node, propagateCount: boolean)
	if not node.rendered then
		return
	end

	node.rendered = false
	node.renderGen += 1
	node.inServerMode = false

	local childAddedConn = node.childAddedConn
	if childAddedConn then
		node.childAddedConn = nil
		childAddedConn:Disconnect()
	end

	local childRemovedConn = node.childRemovedConn
	if childRemovedConn then
		node.childRemovedConn = nil
		childRemovedConn:Disconnect()
	end

	local totalSub = node.descendantCount
	if node.hasSelfCount then
		node.hasSelfCount = false
		totalSub += 1
	end
	node.descendantCount = 0

	local children = node.children
	if children then
		node.children = nil
		for _, childNode in children do
			childNode.alive = false
			local archConn = childNode.archivableConn
			if archConn then
				childNode.archivableConn = nil
				archConn:Disconnect()
			end
			clearNodeRender(childNode, false)
		end
	end

	destroyNodeCopy(node, false)

	if propagateCount and totalSub ~= 0 then
		addDescendantCount(node.parent, -totalSub)
	end
end

local function destroyChildNode(childNode: Node, propagateCount: boolean)
	childNode.alive = false
	local archConn = childNode.archivableConn
	if archConn then
		childNode.archivableConn = nil
		archConn:Disconnect()
	end
	clearNodeRender(childNode, propagateCount)
end

setNodeReplicationType = function(node: Node, newType: ReplicationType.ReplicationType)
	if node.replicationType == newType then
		return
	end

	node.replicationType = newType

	if node.kind ~= KIND_ROOT then
		teardownNodeMode(node, true)
	end

	local gen = node.renderGen
	local children = node.children
	if children then
		for _, childNode in children do
			if childNode.alive and childNode.rendered then
				local childType = if childNode.kind == KIND_FOLDER
					then getFolderReplicationType(childNode.instance.Name, newType)
					else newType
				setNodeReplicationType(childNode, childType)
			end
		end
	end

	if
		node.kind ~= KIND_ROOT
		and node.alive
		and node.rendered
		and node.renderGen == gen
		and node.replicationType == newType
	then
		setupNodeMode(node)
	end
end

local function handleChildAddedAsync(parent: Node, child: Instance)
	if not parent.alive or not parent.rendered then
		return
	end

	local children = parent.children
	if not children then
		children = {}
		parent.children = children
	else
		local existing = children[child]
		if existing then
			children[child] = nil
			destroyChildNode(existing, true)
			if not parent.alive or not parent.rendered or parent.children ~= children then
				return
			end
		end
	end

	local className = child.ClassName
	local kind = KIND_OTHER
	if className == "ModuleScript" then
		kind = KIND_MODULE
	elseif className == "Folder" then
		kind = KIND_FOLDER
	elseif className == "ObjectValue" then
		kind = KIND_OBJECT_VALUE
	end

	local node: Node = {
		replicator = parent.replicator,
		parent = parent,
		instance = child,
		kind = kind,
		replicationType = parent.replicationType,
		target = nil,
		copy = nil,
		descendantCount = 0,
		hasSelfCount = false,
		inServerMode = false,
		rendered = false,
		alive = true,
		renderGen = 0,
		children = nil,
		archivableConn = nil,
		childAddedConn = nil,
		childRemovedConn = nil,
		nameConn = nil,
		changedConn = nil,
		attrConn = nil,
		valueConn = nil,
		refUnsub = nil,
	}
	children[child] = node

	node.archivableConn = child:GetPropertyChangedSignal("Archivable"):Connect(function()
		if not node.alive then
			return
		end

		if child.Archivable then
			if not node.rendered then
				startNodeRenderAsync(node)
			end
		else
			clearNodeRender(node, true)
		end
	end)

	if child.Archivable then
		startNodeRenderAsync(node)
	end
end

startNodeRenderAsync = function(node: Node)
	local parent = node.parent
	if not parent or not node.alive or node.rendered then
		return
	end

	local child = node.instance
	node.rendered = true
	node.renderGen += 1
	local gen = node.renderGen

	if node.kind == KIND_FOLDER then
		node.replicationType = getFolderReplicationType(child.Name, parent.replicationType)
		node.nameConn = child:GetPropertyChangedSignal("Name"):Connect(function()
			if not node.alive or node.renderGen ~= gen then
				return
			end

			local newName = child.Name
			local newType = getFolderReplicationType(newName, parent.replicationType)
			if newType ~= node.replicationType then
				setNodeReplicationType(node, newType)
			else
				local currentCopy = node.copy
				if currentCopy then
					currentCopy.Name = newName
				end
			end
		end)
	else
		node.replicationType = parent.replicationType
	end

	setupNodeMode(node)
	if not node.alive or not node.rendered or node.renderGen ~= gen then
		return
	end

	replicateChildrenAsync(node, gen)
end

replicateChildrenAsync = function(node: Node, gen: number)
	local scheduler = node.replicator._scheduler
	scheduler:YieldIfNeededAsync()

	-- We may have been superseded or destroyed while we were yielded
	if not node.alive or not node.rendered or node.renderGen ~= gen then
		return
	end

	local inst = node.instance
	node.childAddedConn = inst.ChildAdded:Connect(function(child)
		if node.alive and node.rendered and node.renderGen == gen then
			handleChildAddedAsync(node, child)
		end
	end)
	node.childRemovedConn = inst.ChildRemoved:Connect(function(child)
		local children = node.children
		if not children then
			return
		end

		local childNode = children[child]
		if childNode then
			children[child] = nil
			destroyChildNode(childNode, true)
		end
	end)

	local yieldsBefore = scheduler._totalYields
	for _, child in inst:GetChildren() do
		if not node.alive or not node.rendered or node.renderGen ~= gen then
			return
		end

		if scheduler._totalYields ~= yieldsBefore then
			if child.Parent ~= inst then
				continue
			end
			local children = node.children
			if children and children[child] then
				continue
			end
		end

		handleChildAddedAsync(node, child)
	end
end

--[=[
	Constructs a new Replicator which will do the syncing.

	@param references ReplicatorReferences
	@param scheduler LoaderScheduler
	@return Replicator
]=]
function Replicator.new(
	references: ReplicatorReferences.ReplicatorReferences,
	scheduler: LoaderScheduler.LoaderScheduler
): Replicator
	assert(ReplicatorReferences.isReplicatorReferences(references), "Bad references")
	assert(LoaderScheduler.isLoaderScheduler(scheduler), "Bad scheduler")

	local self: Replicator = setmetatable({
		_replicationStarted = false,
		_references = references,
		_scheduler = scheduler,
		_rootNode = nil :: any,
		_replicatedDescendantCount = nil :: LoaderValueObject.LoaderValueObject<number>?,
		_hasReplicatedDescendants = nil :: LoaderValueObject.LoaderValueObject<boolean>?,
		_replicationType = nil :: LoaderValueObject.LoaderValueObject<string>?,
		_replicationTypeConn = nil :: any?,
	}, Replicator)

	self._rootNode = {
		replicator = self,
		parent = nil,
		instance = nil :: any,
		kind = KIND_ROOT,
		replicationType = SHARED,
		target = nil,
		copy = nil,
		descendantCount = 0,
		hasSelfCount = false,
		inServerMode = false,
		rendered = true,
		alive = true,
		renderGen = 0,
		children = nil,
		archivableConn = nil,
		childAddedConn = nil,
		childRemovedConn = nil,
		nameConn = nil,
		changedConn = nil,
		attrConn = nil,
		valueConn = nil,
		refUnsub = nil,
	}

	return self
end

--[=[
	Replicates children from the given root

	@param root Instance
]=]
function Replicator.ReplicateFromAsync(self: Replicator, root: Instance)
	assert(typeof(root) == "Instance", "Bad root")
	if self._replicationStarted then
		(error :: any)("[Replicator] - Replication already started")
	end
	self._replicationStarted = true

	local rootNode = self._rootNode
	rootNode.instance = root
	replicateChildrenAsync(rootNode, rootNode.renderGen)
end

--[=[
	Returns true if the argument is a replicator

	@param replicator any?
	@return boolean
]=]
function Replicator.isReplicator(replicator: any): boolean
	return type(replicator) == "table" and getmetatable(replicator :: any) == Replicator
end

--[=[
	Returns the replicated descendant count value.
	@return LoaderValueObject<number>
]=]
function Replicator.GetReplicatedDescendantCountValue(self: Replicator): LoaderValueObject.LoaderValueObject<number>
	local valueObj = self._replicatedDescendantCount
	if not valueObj then
		valueObj = LoaderValueObject.new(self._rootNode.descendantCount)
		self._replicatedDescendantCount = valueObj
	end
	return valueObj
end

--[=[
	Sets the replication type for this replicator

	@param replicationType ReplicationType
]=]
function Replicator.SetReplicationType(self: Replicator, replicationType: ReplicationType.ReplicationType)
	assert(ReplicationTypeUtils.isReplicationType(replicationType), "Bad replicationType")

	setNodeReplicationType(self._rootNode, replicationType)
	local valueObj = self._replicationType
	if valueObj and valueObj.Value ~= replicationType then
		valueObj.Value = replicationType
	end
end

--[=[
	Sets the target for the replicator where the results will be parented.

	@param target Instance?
]=]
function Replicator.SetTarget(self: Replicator, target: Instance?)
	assert(typeof(target) == "Instance" or target == nil, "Bad target")

	setNodeTarget(self._rootNode, target)
end

--[=[
	Gets the current target for the replicator.

	@return Instance?
]=]
function Replicator.GetTarget(self: Replicator): Instance?
	return self._rootNode.target
end

--[=[
	Gets a value representing if there's any replicated children. Used to
	avoid leaking more server-side information than needed for the user.

	@return LoaderValueObject<boolean>
]=]
function Replicator.GetHasReplicatedChildrenValue(self: Replicator): LoaderValueObject.LoaderValueObject<boolean>
	local valueObj = self._hasReplicatedDescendants
	if not valueObj then
		valueObj = LoaderValueObject.new(self._rootNode.descendantCount > 0)
		self._hasReplicatedDescendants = valueObj
	end
	return valueObj
end

function Replicator.GetReplicationTypeValue(self: Replicator): LoaderValueObject.LoaderValueObject<string>
	local valueObj = self._replicationType
	if not valueObj then
		local created = LoaderValueObject.new(self._rootNode.replicationType :: string)
		self._replicationType = created
		self._replicationTypeConn = created.Changed:Connect(function()
			if self._rootNode.alive then
				self:SetReplicationType(created.Value :: ReplicationType.ReplicationType)
			end
		end)
		valueObj = created
	end
	return valueObj
end

--[=[
	Cleans up the replicator disconnecting all events and cleaning up
	created instances.
]=]
function Replicator.Destroy(self: Replicator)
	local rootNode = self._rootNode
	rootNode.alive = false
	clearNodeRender(rootNode, false)

	local replConn = self._replicationTypeConn
	if replConn then
		self._replicationTypeConn = nil
		replConn:Disconnect()
	end

	local countValue = self._replicatedDescendantCount
	if countValue then
		self._replicatedDescendantCount = nil
		countValue:Destroy()
	end

	local hasValue = self._hasReplicatedDescendants
	if hasValue then
		self._hasReplicatedDescendants = nil
		hasValue:Destroy()
	end

	local replValue = self._replicationType
	if replValue then
		self._replicationType = nil
		replValue:Destroy()
	end

	setmetatable(self :: any, nil)
end

return Replicator
