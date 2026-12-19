--!strict
--[=[
	Octree implementation. An octree is a data structure that allows for quick spatial
	data queries of static objects. For example, trees can be stored in an octree, and
	nearby trees could be found near the player.

	Octrees exists as a grid of nodes, which are subdivided in half in each axis, which
	results in 8 different regions. This recursively happens to a set depth.

	This allows for O(n) data storage and log(n) retrieval of nearby objects. With a large
	quantity of items in the octree, this can make data retrieval significantly faster.

	See also: https://en.wikipedia.org/wiki/Octree

	```lua
	local octree = Octree.new()
	octree:CreateNode(Vector3.zero, "A")
	octree:CreateNode(Vector3.zero, "B")
	octree:CreateNode(Vector3.zero, workspace)
	octree:CreateNode(Vector3.new(0, 0, 1000), "C")
	print(octree:RadiusSearch(Vector3.zero, 100)) --> { "A", "B", workspace }
	```

	:::tip
	Octrees are best for static objects in the world, and not objects moving around, since then
	data can be statically cached.

	Sometimes using Roblox's spatial hash using the region API is faster than using an octree. However,
	for data that is centralized, or static, an octree can be a very efficient spatial query mechanism.

	That said, it is totally fine to track the objects that DO move around using octree, as long as you
	apply proper optimizations. The main performance cost of doing this comes down to tracking and
	updating the position of the objects, which is fine if:
		1) You have a way to detect the movement without having to loop through all the moving
		objects to update the position
		2) You can tolerate some inaccuracy with positions and smear this update
		3) You have less than 1000 objects to track, in this case looping through everything
		shouldn't be too costly.
	:::

	@class Octree
]=]

local require = require(script.Parent.loader).load(script)

local OctreeNode = require("OctreeNode")
local OctreeRegionUtils = require("OctreeRegionUtils")

local EPSILON = 1e-9

local Octree = {}
Octree.ClassName = "Octree"
Octree.__index = Octree

export type Octree<T> = typeof(setmetatable(
	{} :: {
		_maxRegionSize: { number },
		_maxDepth: number,
		_regionHashMap: { [number]: any },
		_regionCount: number,
	},
	{} :: typeof({ __index = Octree })
))

--[=[
	Constructs a new Octree.

	@return Octree<T>
]=]
function Octree.new<T>(): Octree<T>
	local self: Octree<T> = setmetatable({} :: any, Octree)

	self._maxRegionSize = { 512, 512, 512 } -- these should all be the same number
	self._maxDepth = 4
	self._regionHashMap = {} -- [hash] = region
	self._regionCount = 0

	return self
end

--[=[
	Returns all octree nodes stored in the octree!

	```lua
	local octree = Octree.new()
	octree:CreateNode(Vector3.zero, "Hi")
	octree:CreateNode(Vector3.zero, "Bob")
	print(octree:GetAllNodes()) --> { "Hi", "Bob" }
	```

	Order is not guaranteed.

	:::warning
	If you have 100,000 nodes in your octree, this is going to be very slow.
	:::

	@return { OctreeNode<T> }
]=]
function Octree.GetAllNodes<T>(self: Octree<T>): { OctreeNode.OctreeNode<T> }
	local options = {}

	for _, regionList in self._regionHashMap do
		for _, region in regionList do
			for node, _ in region.nodes do
				options[#options + 1] = node
			end
		end
	end

	return options
end

--[=[
	Creates a new OctreeNode at the given position which can be retrieved

	:::tip
	Be sure to call :Destroy() on a node if the data becomes stale. Note that
	this is not necessary if the whole octree is removed from memory.
	:::

	```lua
	local octree = Octree.new()
	octree:CreateNode(Vector3.zero, "A")
	octree:CreateNode(Vector3.zero, "B")
	```

	@param position Vector3
	@param object T
	@return OctreeNode<T>
]=]
function Octree.CreateNode<T>(self: Octree<T>, position: Vector3, object: T): OctreeNode.OctreeNode<T>
	assert(typeof(position) == "Vector3", "Bad position value")
	assert(object, "Bad object value")

	local node = OctreeNode.new(self, object)

	node:SetPosition(position)

	return node
end

--[=[
	Searches at the position and radius for any objects that may be within
	this radius.

	```lua
	local octree = Octree.new()
	octree:CreateNode(Vector3.zero, "A")
	octree:CreateNode(Vector3.zero, "B")
	octree:CreateNode(Vector3.new(0, 0, 1000), "C")
	print(octree:RadiusSearch(Vector3.zero, 100)) --> { "A", "B" }
	```

	@param position Vector3
	@param radius number
	@return { T } -- Objects found
	@return { number } -- Distances squared
]=]
function Octree.RadiusSearch<T>(self: Octree<T>, position: Vector3, radius: number): ({ T }, { number })
	assert(typeof(position) == "Vector3", "Bad position")
	assert(type(radius) == "number", "Bad radius")

	local px, py, pz = position.X, position.Y, position.Z
	return self:_radiusSearch(px, py, pz, radius)
end

--[=[
	Searches at the position and radius for any objects that may be within
	this radius. Returns the knearest entries.

	The closest entities will be first in the list.

	@param position Vector3
	@param k number -- Number of objects to find
	@param radius number
	@return { any } -- Objects found
	@return { number } -- Distances squared
]=]
function Octree.KNearestNeighborsSearch<T>(
	self: Octree<T>,
	position: Vector3,
	k: number,
	radius: number
): ({ T }, { number })
	assert(typeof(position) == "Vector3", "Bad position")
	assert(type(radius) == "number", "Bad radius")

	local px, py, pz = position.X, position.Y, position.Z
	local objects, nodeDistances2 = self:_radiusSearch(px, py, pz, radius)
	local total = #nodeDistances2
	local limit = math.min(total, k)
	if limit <= 0 then
		return {}, {}
	end
	if limit == 1 then
		local bestIdx = 1
		local bestDist = nodeDistances2[1]
		for index = 2, total do
			local d = nodeDistances2[index]
			if d < bestDist then
				bestDist = d
				bestIdx = index
			end
		end
		return { objects[bestIdx] }, { bestDist }
	end
	if limit <= 32 and limit * 4 < total then
		-- Zero-wrapper partial selection into sorted parallel arrays of size `limit`.
		local knearest = table.create(limit)
		local knearestDist2 = table.create(limit)
		local count = 0
		for index = 1, total do
			local d = nodeDistances2[index]
			if count < limit then
				local pos = count
				while pos > 0 and d < knearestDist2[pos] do
					knearestDist2[pos + 1] = knearestDist2[pos]
					knearest[pos + 1] = knearest[pos]
					pos -= 1
				end
				knearestDist2[pos + 1] = d
				knearest[pos + 1] = objects[index]
				count += 1
			elseif d < knearestDist2[limit] then
				local pos = limit - 1
				while pos > 0 and d < knearestDist2[pos] do
					knearestDist2[pos + 1] = knearestDist2[pos]
					knearest[pos + 1] = knearest[pos]
					pos -= 1
				end
				knearestDist2[pos + 1] = d
				knearest[pos + 1] = objects[index]
			end
		end
		return knearest, knearestDist2
	end

	local indices = table.create(total)
	for index = 1, total do
		indices[index] = index
	end

	table.sort(indices, function(a, b)
		return nodeDistances2[a] < nodeDistances2[b]
	end)

	local knearest = table.create(limit)
	local knearestDist2 = table.create(limit)
	for i = 1, limit do
		local idx = indices[i]
		knearestDist2[i] = nodeDistances2[idx]
		knearest[i] = objects[idx]
	end

	return knearest, knearestDist2
end

--[=[
	Internal API to create lowest subregion

	@private
	@param px number
	@param py number
	@param pz number
	@return OctreeSubregion
]=]
function Octree.GetOrCreateLowestSubRegion<T>(
	self: Octree<T>,
	px: number,
	py: number,
	pz: number
): OctreeRegionUtils.OctreeRegion<T>
	local region = self:_getOrCreateRegion(px, py, pz)
	return OctreeRegionUtils.getOrCreateSubRegionAtDepth(region, px, py, pz, self._maxDepth)
end

function Octree._radiusSearch<T>(self: Octree<T>, px: number, py: number, pz: number, radius: number): ({ T }, { number })
	local objectsFound = {}
	local nodeDistances2 = {}

	local diameter = self._maxRegionSize[1]
	local searchRadiusSquared = OctreeRegionUtils.getSearchRadiusSquared(radius, diameter, EPSILON)
	local regionHashMap = self._regionHashMap
	local maxDepth = self._maxDepth

	if radius >= 0 and diameter > 0 then
		local invDiameter = 1 / diameter
		local padded = radius + EPSILON
		local minCx = math.floor((px - padded) * invDiameter + 0.5)
		local maxCx = math.floor((px + padded) * invDiameter + 0.5)
		local minCy = math.floor((py - padded) * invDiameter + 0.5)
		local maxCy = math.floor((py + padded) * invDiameter + 0.5)
		local minCz = math.floor((pz - padded) * invDiameter + 0.5)
		local maxCz = math.floor((pz + padded) * invDiameter + 0.5)
		local cellCount = (maxCx - minCx + 1) * (maxCy - minCy + 1) * (maxCz - minCz + 1)
		if cellCount <= self._regionCount then
			local getNeighbors = OctreeRegionUtils.getNeighborsWithinRadius
			for cx = minCx, maxCx do
				local rpx = diameter * cx
				local ox = px - rpx
				local ox2 = ox * ox
				local hx = cx * 73856093
				for cy = minCy, maxCy do
					local rpy = diameter * cy
					local oy = py - rpy
					local oxy2 = ox2 + oy * oy
					local hxy = hx + cy * 19351301
					for cz = minCz, maxCz do
						local regionList = regionHashMap[hxy + cz * 83492791]
						if regionList then
							local rpz = diameter * cz
							for _, region in regionList do
								local rpos = region.position
								if rpos[1] == rpx and rpos[2] == rpy and rpos[3] == rpz then
									local oz = pz - rpz
									if oxy2 + oz * oz <= searchRadiusSquared then
										getNeighbors(region, radius, px, py, pz, objectsFound, nodeDistances2, maxDepth)
									end
									break
								end
							end
						end
					end
				end
			end
			return objectsFound, nodeDistances2
		end
	end

	for _, regionList in regionHashMap do
		for _, region in regionList do
			local rpos = region.position
			local ox, oy, oz = px - rpos[1], py - rpos[2], pz - rpos[3]
			if ox * ox + oy * oy + oz * oz <= searchRadiusSquared then
				OctreeRegionUtils.getNeighborsWithinRadius(
					region,
					radius,
					px,
					py,
					pz,
					objectsFound,
					nodeDistances2,
					maxDepth
				)
			end
		end
	end

	return objectsFound, nodeDistances2
end

function Octree._getRegion<T>(self: Octree<T>, px: number, py: number, pz: number): OctreeRegionUtils.OctreeRegion<T>?
	return OctreeRegionUtils.findRegion(self._regionHashMap, self._maxRegionSize, px, py, pz)
end

function Octree._getOrCreateRegion<T>(
	self: Octree<T>,
	px: number,
	py: number,
	pz: number
): OctreeRegionUtils.OctreeRegion<T>
	local cx, cy, cz = OctreeRegionUtils.getTopLevelRegionCellIndex(self._maxRegionSize, px, py, pz)
	local hash = OctreeRegionUtils.getTopLevelRegionHash(cx, cy, cz)
	local existingList = self._regionHashMap[hash]
	local prevLen = if existingList then #existingList else 0
	local region = OctreeRegionUtils.getOrCreateRegion(self._regionHashMap, self._maxRegionSize, px, py, pz)
	local newList = self._regionHashMap[hash]
	if newList and #newList > prevLen then
		self._regionCount += 1
	end
	return region
end

return Octree
