--!strict
--[=[
	Utility functions involving [ReplicationType]
	@class ReplicationTypeUtils
]=]

local RunService = game:GetService("RunService")

local ReplicationType = require(script.Parent.ReplicationType)

local SHARED = ReplicationType.SHARED
local CLIENT = ReplicationType.CLIENT
local SERVER = ReplicationType.SERVER
local PLUGIN = ReplicationType.PLUGIN

local VALID_REPLICATION_TYPES: { [any]: true } = table.freeze({
	[SHARED] = true,
	[CLIENT] = true,
	[SERVER] = true,
	[PLUGIN] = true,
})

local ReplicationTypeUtils = {}

--[=[
	Returns true if the data is a replicationType
	@param replicationType any
	@return boolean
]=]
function ReplicationTypeUtils.isReplicationType(replicationType: any): boolean
	return VALID_REPLICATION_TYPES[replicationType] == true
end

function ReplicationTypeUtils.getFolderReplicationType(
	folderName: string,
	ancestorReplicationType: ReplicationType.ReplicationType
): ReplicationType.ReplicationType
	assert(type(folderName) == "string", "Bad folderName")
	assert(type(ancestorReplicationType) == "string", "Bad ancestorReplicationType")

	if folderName == "Shared" then
		return SHARED
	elseif folderName == "Client" then
		return CLIENT
	elseif folderName == "Server" then
		return SERVER
	else
		return ancestorReplicationType
	end
end

function ReplicationTypeUtils.inferReplicationType(): ReplicationType.ReplicationType
	if (not RunService:IsRunning()) and (RunService:IsStudio() or ReplicationTypeUtils.isOpenCloud()) then
		return ReplicationType.PLUGIN
	elseif RunService:IsServer() then
		return ReplicationType.SERVER
	elseif RunService:IsClient() then
		return ReplicationType.CLIENT
	else
		error("Unknown ReplicationType state")
	end
end

local isOpenCloudCached: boolean? = nil
function ReplicationTypeUtils.isOpenCloud(): boolean
	if isOpenCloudCached ~= nil then
		return isOpenCloudCached
	end

	local success, _ = pcall(function()
		return game:GetService("OpenCloudService")
	end)

	isOpenCloudCached = success
	return success
end

function ReplicationTypeUtils.isAllowed(
	replicationType: ReplicationType.ReplicationType,
	requestedReplicationType: ReplicationType.ReplicationType
): boolean
	assert(VALID_REPLICATION_TYPES[replicationType], "Bad replicationType")
	assert(VALID_REPLICATION_TYPES[requestedReplicationType], "Bad requestedReplicationType")

	if requestedReplicationType == PLUGIN then
		return true
	elseif requestedReplicationType == SHARED then
		-- NOTE: We could allow replication from shared in either direction...

		return replicationType == SHARED
	elseif requestedReplicationType == CLIENT then
		return replicationType ~= SERVER
	elseif requestedReplicationType == SERVER then
		return replicationType ~= CLIENT
	else
		error("Unknown requestedReplicationType")
	end
end

return ReplicationTypeUtils
