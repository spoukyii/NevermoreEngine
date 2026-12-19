--!nonstrict
--[=[
	Primary loader which handles bootstrapping different scenarios quickly

	@class loader
]=]

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local DependencyUtils = require(script.Dependencies.DependencyUtils)
local LoaderLinkCreator = require(script.LoaderLink.LoaderLinkCreator)
local LoaderLinkUtils = require(script.LoaderLink.LoaderLinkUtils)
local LoaderOptionUtils = require(script.LoaderOptionUtils)
local LoaderScheduler = require(script.Timing.LoaderScheduler)
local Maid = require(script.Maid)
local ReplicationType = require(script.Replication.ReplicationType)
local ReplicationTypeUtils = require(script.Replication.ReplicationTypeUtils)
local Replicator = require(script.Replication.Replicator)
local ReplicatorReferences = require(script.Replication.ReplicatorReferences)

local GLOBAL_PACKAGE_TRACKER = require(script["GlobalPackageTracker.global"])

local Loader = {}
Loader.__index = Loader
Loader.ClassName = "Loader"

export type LoaderOptions = LoaderOptionUtils.PartialLoaderOptions

function Loader.new(packages: Instance, replicationType: ReplicationType.ReplicationType)
	assert(typeof(packages) == "Instance", "Bad packages")
	assert(ReplicationTypeUtils.isReplicationType(replicationType), "Bad replicationType")

	-- Initialize _maid to false (not nil) so reading it on Loader.load instances
	-- does not trigger Loader:__index, while avoiding allocating a Maid unless
	-- a bootstrap method actually registers cleanup tasks.
	return setmetatable({
		_maid = false,
		_replicationType = replicationType,
		_packages = packages,
	}, Loader)
end

function Loader.bootstrapGame(packages: Instance, options: LoaderOptions?)
	assert(typeof(packages) == "Instance", "Bad packages")

	local self = Loader.new(packages, ReplicationTypeUtils.inferReplicationType())
	local loaderOptions = LoaderOptionUtils.createOptions(options)

	if self._replicationType == ReplicationType.SERVER then
		local scheduler = self:_setupLoaderPopulationAsync(self._packages, loaderOptions)

		-- Trade off security for performance
		local replicateAsync
		if RunService:IsStudio() and not loaderOptions.skipStudioFastPath then
			replicateAsync = function()
				local replicationScheduler = self:_setupStudioFastPathAsync(loaderOptions, scheduler)

				scheduler:ClearBudget()
				replicationScheduler:ClearBudget()
			end
		else
			replicateAsync = function()
				local replicationScheduler = self:_setupClientReplicationAsync(loaderOptions, scheduler)

				scheduler:ClearBudget()
				replicationScheduler:ClearBudget()
			end
		end

		if loaderOptions.backgroundClientReplication then
			task.spawn(replicateAsync)
		else
			replicateAsync()
		end
	elseif self._replicationType == ReplicationType.PLUGIN then
		local scheduler = self:_setupLoaderPopulationAsync(self._packages, loaderOptions)
		scheduler:ClearBudget()
	end

	GLOBAL_PACKAGE_TRACKER:AddPackageRoot(packages)

	return self
end

function Loader.bootstrapPlugin(packages: Instance, options: LoaderOptions?)
	assert(typeof(packages) == "Instance", "Bad packages")

	local self = Loader.new(packages, ReplicationType.PLUGIN)
	local loaderOptions = LoaderOptionUtils.createOptions(options)

	local scheduler = self:_setupLoaderPopulationAsync(self._packages, loaderOptions)
	scheduler:ClearBudget()

	GLOBAL_PACKAGE_TRACKER:AddPackageRoot(packages)

	return self
end

function Loader.bootstrapStory(storyScript: Instance, options: LoaderOptions?)
	assert(typeof(storyScript) == "Instance", "Bad storyScript")

	-- Prepopulate global package roots
	local topNodeModules = storyScript
	for node_modules in DependencyUtils.iterNodeModulesUp(storyScript) do
		topNodeModules = node_modules
	end

	local self = Loader.new(storyScript, ReplicationType.PLUGIN)
	local loaderOptions = LoaderOptionUtils.createOptions(options)

	local root = topNodeModules.Parent

	if not LoaderLinkUtils.isPopulated(root, script.Name) then
		local scheduler = self:_setupLoaderPopulationAsync(root, loaderOptions)
		scheduler:ClearBudget()
	end

	-- Track the package root
	GLOBAL_PACKAGE_TRACKER:AddPackageRoot(root)

	return self
end

function Loader.load(packagesOrModuleScript: Instance)
	assert(typeof(packagesOrModuleScript) == "Instance", "Bad packagesOrModuleScript")

	-- Plugins keep running during play solo, where RunService would otherwise report server/client
	local replicationType = if packagesOrModuleScript:FindFirstAncestorWhichIsA("Plugin")
		then ReplicationType.PLUGIN
		else ReplicationTypeUtils.inferReplicationType()

	return Loader.new(packagesOrModuleScript, replicationType)
end

function Loader:__index(request)
	local member = Loader[request]
	if member ~= nil then
		return member
	end

	return Loader._findDependency(self, request)
end

function Loader:__call(request)
	if type(request) == "string" then
		return require(Loader._findDependency(self, request))
	else
		return require(request)
	end
end

function Loader:_findDependency(request: string)
	assert(type(request) == "string", "Bad request")

	local packageTracker = GLOBAL_PACKAGE_TRACKER:FindPackageTracker(self._packages)
	if packageTracker then
		local foundDependency = packageTracker:ResolveDependency(request, self._replicationType)
		if foundDependency then
			return foundDependency
		end

		-- Otherwise let's fail with an error acknowledging that the module exists
		if self._replicationType == ReplicationType.SERVER or self._replicationType == ReplicationType.SHARED then
			local foundClientDependency = packageTracker:ResolveDependency(request, ReplicationType.CLIENT)
			if foundClientDependency then
				error(string.format("[Loader] - %q is only available on the client", foundClientDependency.Name))
			end
		end

		if self._replicationType == ReplicationType.CLIENT or self._replicationType == ReplicationType.SHARED then
			local foundServerDependency = packageTracker:ResolveDependency(request, ReplicationType.SERVER)
			if foundServerDependency then
				error(string.format("[Loader] - %q is only available on the server", foundServerDependency.Name))
			end
		end
	end

	-- Just standard dependency search
	local foundBackup = DependencyUtils.findDependency(self._packages, request, self._replicationType)
	if foundBackup then
		if packageTracker then
			warn(
				string.format(
					"[Loader] - Failed to find package %q in package tracker of root %s\n%s",
					request,
					self._packages:GetFullName(),
					debug.traceback()
				)
			)
		else
			warn(
				string.format(
					"[Loader] - No package tracker for root %s (while loading %s)\n%s",
					self._packages:GetFullName(),
					request,
					debug.traceback()
				)
			)
		end

		-- Ensure hoarcekat story has a link to use
		-- TODO: Maybe add to global package cache instead...
		local parent = foundBackup.Parent
		if parent and not parent:FindFirstChild("loader") then
			local link = LoaderLinkUtils.create(script, "loader")
			link.Parent = parent
		end

		return foundBackup
	end

	-- TODO: Track location and provider install command
	error(
		string.format(
			"[Loader] - %q is not available. Please make this module or install it to the package requiring it.",
			request
		)
	)
	return nil
end

--[[
	Replication adopts whatever frame window the loader population walk left
	behind, so a walk that already spent the budget makes the caller's first
	yield fire instead of the frame being held for two budgets back to back.
]]
function Loader:_createReplicationScheduler(
	label: string,
	loaderOptions: LoaderOptionUtils.LoaderOptions,
	previousScheduler: LoaderScheduler.LoaderScheduler?
): LoaderScheduler.LoaderScheduler
	local scheduler = LoaderScheduler.new(label, loaderOptions.clientReplicationFrameBudget)
	scheduler:RestartBudget(if previousScheduler then previousScheduler:GetBudgetStartTime() else nil)

	return scheduler
end

function Loader:_setupStudioFastPathAsync(
	loaderOptions: LoaderOptionUtils.LoaderOptions,
	previousScheduler: LoaderScheduler.LoaderScheduler?
): LoaderScheduler.LoaderScheduler
	local scheduler = self:_createReplicationScheduler("studio fast path", loaderOptions, previousScheduler)
	scheduler:YieldIfNeededAsync()

	self._packages.Parent = ReplicatedStorage

	scheduler:YieldIfNeededAsync()
	return scheduler
end

function Loader:_getMaid()
	local maid = self._maid
	if not maid then
		maid = Maid.new()
		self._maid = maid
	end
	return maid
end

function Loader:_setupClientReplicationAsync(
	loaderOptions: LoaderOptionUtils.LoaderOptions,
	previousScheduler: LoaderScheduler.LoaderScheduler?
): LoaderScheduler.LoaderScheduler
	local scheduler = self:_createReplicationScheduler("client replication", loaderOptions, previousScheduler)
	scheduler:YieldIfNeededAsync()

	local maid = self:_getMaid()
	local copy = maid:Add(Instance.new("Folder"))
	copy.Name = self._packages.Name

	local references = ReplicatorReferences.new()
	local replicator = maid:Add(Replicator.new(references, scheduler))
	replicator:SetTarget(copy)
	replicator:ReplicateFromAsync(self._packages)

	scheduler:YieldIfNeededAsync()

	local loaderLinkCreator = maid:Add(LoaderLinkCreator.new(copy, references, true, scheduler))
	loaderLinkCreator:RenderAsync()

	scheduler:YieldIfNeededAsync()

	copy.Parent = ReplicatedStorage

	scheduler:YieldIfNeededAsync()
	return scheduler
end

function Loader:_setupLoaderPopulationAsync(
	root: Instance,
	loaderOptions: LoaderOptionUtils.LoaderOptions
): LoaderScheduler.LoaderScheduler
	local scheduler = LoaderScheduler.new("full loader", loaderOptions.bootstrapFrameBudget)
	scheduler:RestartBudget()

	local loaderLinkCreator = self:_getMaid():Add(LoaderLinkCreator.new(root, nil, true, scheduler))
	loaderLinkCreator:RenderAsync()

	scheduler:YieldIfNeededAsync()
	return scheduler
end

function Loader:Destroy()
	local maid = self._maid
	if maid then
		maid:DoCleaning()
	end
	setmetatable(self, nil)
end

return Loader
