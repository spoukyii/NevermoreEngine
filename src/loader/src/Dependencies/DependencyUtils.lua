--!strict
--[=[
	Very inefficient search utility function to find dependencies
	organized in node_modules structure.

	@class DependencyUtils
]=]

local loader = script.Parent.Parent
local ReplicationType = require(loader.Replication.ReplicationType)
local ReplicationTypeUtils = require(loader.Replication.ReplicationTypeUtils)

local DependencyUtils = {}

--[=[
	Iteratively searches for a dependency based upon packages and current modules using the node_modules
	dependency resolution algorithm.

	@param requester Instance
	@param moduleName string
	@param requestedReplicationType ReplicationType
	@return ModuleScript?
]=]
function DependencyUtils.findDependency(
	requester,
	moduleName: string,
	requestedReplicationType: ReplicationType.ReplicationType
): ModuleScript?
	assert(typeof(requester) == "Instance", "Bad requester")
	assert(type(moduleName) == "string", "Bad moduleName")
	assert(ReplicationTypeUtils.isReplicationType(requestedReplicationType), "Bad requestedReplicationType")

	for packageInst in DependencyUtils.iterPackages(requester) do
		for module: ModuleScript, replicationType: ReplicationType.ReplicationType in
			DependencyUtils.iterModules(packageInst, ReplicationType.SHARED)
		do
			if module.Name == moduleName then
				if ReplicationTypeUtils.isAllowed(replicationType, requestedReplicationType) then
					return module
				else
					error(
						string.format(
							"[DependencyUtils] - %q is not allowed in %q",
							moduleName,
							requestedReplicationType
						)
					)
				end
			end
		end
	end

	return nil
end

local function resolveObjectValue(item: Instance): Instance?
	local linked = (item :: ObjectValue).Value
	if linked then
		if linked:IsA("ModuleScript") or linked:IsA("Folder") then
			return linked
		else
			warn("[DependencyUtils] - Bad link value type")
		end
	else
		warn(string.format("[DependencyUtils] - Nothing linked on %s", item:GetFullName()))
	end
	return nil
end

function DependencyUtils.iterModules(
	packageInst: Instance,
	ancestorReplicationType: ReplicationType.ReplicationType
): () -> (ModuleScript, ReplicationType.ReplicationType)
	assert(typeof(packageInst) == "Instance", "Bad packageInst")
	assert(ReplicationTypeUtils.isReplicationType(ancestorReplicationType), "Bad ancestorReplicationType")

	if packageInst:IsA("ModuleScript") then
		local emitted = false
		return function(): any
			if emitted then
				return nil
			end
			emitted = true
			return packageInst, ancestorReplicationType
		end
	end

	local stackInst: { Instance } = { packageInst }
	local stackRepl: { ReplicationType.ReplicationType } = { ancestorReplicationType }
	local top = 1
	local getFolderReplicationType = ReplicationTypeUtils.getFolderReplicationType

	return function(): any
		while top > 0 do
			local current = stackInst[top]
			local repl = stackRepl[top]
			stackInst[top] = nil
			stackRepl[top] = nil
			top -= 1

			if current:IsA("ModuleScript") then
				return current, repl
			end

			local children = current:GetChildren()
			for i = #children, 1, -1 do
				local item = children[i]
				local itemName = item.Name
				if itemName ~= "node_modules" then
					top += 1
					stackInst[top] = item
					stackRepl[top] = getFolderReplicationType(itemName, repl)
				end
			end
		end

		return nil
	end
end

function DependencyUtils.iterPackages(requester: Instance): () -> Instance
	assert(typeof(requester) == "Instance", "Bad requester")

	local current: Instance? = requester
	local children: { Instance }? = nil
	local childIndex = 0
	local groupChildren: { Instance }? = nil
	local groupIndex = 0

	return function(): any
		while true do
			if groupChildren ~= nil then
				while groupIndex < #groupChildren do
					groupIndex += 1
					local child = groupChildren[groupIndex]
					if child:IsA("ModuleScript") or child:IsA("Folder") then
						return child
					elseif child:IsA("ObjectValue") then
						local linked = resolveObjectValue(child)
						if linked ~= nil then
							return linked
						end
					end
				end
				groupChildren = nil
			end

			if children ~= nil then
				while childIndex < #children do
					childIndex += 1
					local item = children[childIndex]
					if item:IsA("Folder") then
						if string.byte(item.Name, 1) == 64 then
							groupChildren = item:GetChildren()
							groupIndex = 0
							break
						else
							return item
						end
					elseif item:IsA("ModuleScript") then
						return item
					elseif item:IsA("ObjectValue") then
						local linked = resolveObjectValue(item)
						if linked ~= nil then
							return linked
						end
					end
				end
				if groupChildren ~= nil then
					continue
				end
				children = nil
			end

			while current ~= nil do
				local node = current
				current = node.Parent
				local found = node:FindFirstChild("node_modules")
				if found and found:IsA("Folder") then
					children = found:GetChildren()
					childIndex = 0
					return found.Parent
				end
			end

			return nil
		end
	end
end

function DependencyUtils.iterNodeModulesUp(module: Instance): () -> Instance
	assert(typeof(module) == "Instance", "Bad module")

	local current: Instance? = module
	return function(): any
		while current ~= nil do
			local node = current
			current = node.Parent
			local found = node:FindFirstChild("node_modules")
			if found and found:IsA("Folder") then
				return found
			end
		end
		return nil
	end
end

function DependencyUtils.iterPackagesInModuleModules(nodeModules: Instance): () -> Instance
	local children = nodeModules:GetChildren()
	local childIndex = 0
	local groupChildren: { Instance }? = nil
	local groupIndex = 0

	return function(): any
		while true do
			if groupChildren ~= nil then
				while groupIndex < #groupChildren do
					groupIndex += 1
					local child = groupChildren[groupIndex]
					if child:IsA("ModuleScript") or child:IsA("Folder") then
						return child
					elseif child:IsA("ObjectValue") then
						local linked = resolveObjectValue(child)
						if linked ~= nil then
							return linked
						end
					end
				end
				groupChildren = nil
			end

			while childIndex < #children do
				childIndex += 1
				local item = children[childIndex]
				if item:IsA("Folder") then
					if string.byte(item.Name, 1) == 64 then
						groupChildren = item:GetChildren()
						groupIndex = 0
						break
					else
						return item
					end
				elseif item:IsA("ModuleScript") then
					return item
				elseif item:IsA("ObjectValue") then
					local linked = resolveObjectValue(item)
					if linked ~= nil then
						return linked
					end
				end
			end

			if groupChildren == nil then
				return nil
			end
		end
	end
end

function DependencyUtils.isPackageGroup(itemName: string): boolean
	return string.byte(itemName, 1) == 64
end

return DependencyUtils
