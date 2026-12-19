--!strict
--[=[
	@class PackageTrackerProvider
]=]

local loader = script.Parent.Parent

local Maid = require(loader.Maid)
local PackageTracker = require(loader.Dependencies.PackageTracker)

local PackageTrackerProvider = {}
PackageTrackerProvider.ClassName = "PackageTrackerProvider"
PackageTrackerProvider.__index = PackageTrackerProvider

export type PackageTrackerProvider = typeof(setmetatable(
	{} :: {
		_packageTrackersRoots: { [Instance]: PackageTracker.PackageTracker },
		_maid: Maid.Maid,
	},
	{} :: typeof({ __index = PackageTrackerProvider })
))

function PackageTrackerProvider.new(): PackageTrackerProvider
	local self = setmetatable({}, PackageTrackerProvider)

	self._maid = Maid.new()
	self._packageTrackersRoots = {}

	return self
end

function PackageTrackerProvider.AddPackageRoot(
	self: PackageTrackerProvider,
	instance: Instance
): PackageTracker.PackageTracker
	assert(typeof(instance) == "Instance", "Bad instance")

	local roots = self._packageTrackersRoots
	local existing = roots[instance]
	if existing then
		return existing
	end

	local packageTracker = PackageTracker.new(self :: any, instance)
	roots[instance] = packageTracker
	self._maid[instance] = packageTracker

	packageTracker:StartTracking()

	-- TODO: Provide cleanup mechanism

	return roots[instance]
end

function PackageTrackerProvider.FindPackageTracker(
	self: PackageTrackerProvider,
	instance: Instance
): PackageTracker.PackageTracker?
	assert(typeof(instance) == "Instance", "Bad instance")

	local roots = self._packageTrackersRoots
	local current: Instance? = instance
	while current do
		local found = roots[current]
		if found then
			return found
		end

		current = current.Parent
	end

	return nil
end

function PackageTrackerProvider.Destroy(self: PackageTrackerProvider)
	self._maid:DoCleaning()
	setmetatable(self :: any, nil)
end

return PackageTrackerProvider
