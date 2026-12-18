--!strict
--[=[
	@class ConvexHull2DUtils
]=]

local ConvexHull2DUtils = {}

--[=[
	Computes a convex hull using the gift wrapping algorithm.

	https://en.wikipedia.org/wiki/Gift_wrapping_algorithm
]=]
function ConvexHull2DUtils.convexHull(points: { Vector2 }): { Vector2 }
	local n = #points
	if n == 0 then
		return {}
	end
	table.sort(points, function(a, b)
		return a.X < b.X or (a.X == b.X and a.Y < b.Y)
	end)
	if n == 1 then
		return { points[1] }
	end

	-- Andrew's monotone chain (O(n log n)) emitted in the same CCW order starting from the
	-- leftmost point as the original gift-wrapping loop (which picks the rightmost candidate
	-- per step via isClockWiseTurn(pointOnHull, endpoint, point)).
	local lower = table.create(n)
	local lLen = 0
	for i = 1, n do
		local p = points[i]
		local px, py = p.X, p.Y
		while lLen >= 2 do
			local a = lower[lLen - 1]
			local b = lower[lLen]
			-- Cross product (b - a) x (p - a): <= 0 is CW/collinear (pop to keep strictly CCW lower hull)
			if (b.X - a.X) * (py - a.Y) - (b.Y - a.Y) * (px - a.X) <= 0 then
				lLen -= 1
			else
				break
			end
		end
		lLen += 1
		lower[lLen] = p
	end

	local upper = table.create(n)
	local uLen = 0
	for i = n, 1, -1 do
		local p = points[i]
		local px, py = p.X, p.Y
		while uLen >= 2 do
			local a = upper[uLen - 1]
			local b = upper[uLen]
			if (b.X - a.X) * (py - a.Y) - (b.Y - a.Y) * (px - a.X) <= 0 then
				uLen -= 1
			else
				break
			end
		end
		uLen += 1
		upper[uLen] = p
	end

	if lLen == 1 and uLen == 1 then
		return { lower[1] }
	end
	if lLen == 2 and lower[1] == lower[2] then
		return { lower[1] }
	end

	local hull = table.create(lLen + uLen - 2)
	local out = 0
	for i = 1, lLen - 1 do
		out += 1
		hull[out] = lower[i]
	end
	for i = 1, uLen - 1 do
		out += 1
		hull[out] = upper[i]
	end
	return hull
end

--[=[
	Returns whether these 3 points are in a clockwise turn
]=]
function ConvexHull2DUtils.isClockWiseTurn(p1: Vector2, p2: Vector2, p3: Vector2): boolean
	return (p3.Y - p1.Y) * (p2.X - p1.X) < (p2.Y - p1.Y) * (p3.X - p1.X)
end

--[=[
	Computes line intersection between vectors
]=]
function ConvexHull2DUtils.lineIntersect(a: Vector2, b: Vector2, c: Vector2, d: Vector2): Vector2?
	local r = b - a
	local s = d - c
	local dot = r.X * s.Y - r.Y * s.X
	local u = ((c.X - a.X) * r.Y - (c.Y - a.Y) * r.X) / dot
	local t = ((c.X - a.X) * s.Y - (c.Y - a.Y) * s.X) / dot
	return (0 <= u and u <= 1 and 0 <= t and t <= 1) and a + t * r or nil
end

--[=[
	Raycasts from `from` to `to` against the convex hull.
]=]
function ConvexHull2DUtils.raycast(from: Vector2, to: Vector2, hull: { Vector2 }): (Vector2?, Vector2?, Vector2?)
	local n = #hull
	if n == 0 then
		return nil, nil, nil
	end

	local fx, fy = from.X, from.Y
	local sx, sy = to.X - fx, to.Y - fy
	local closestPoint: Vector2? = nil
	local closestStart: Vector2? = nil
	local closestFinish: Vector2? = nil
	local closestDistSq = math.huge

	for i = 1, n do
		local current = hull[i]
		local after = hull[if i == n then 1 else i + 1]
		local ax, ay = current.X, current.Y
		local rx, ry = after.X - ax, after.Y - ay
		local dot = rx * sy - ry * sx
		local cax, cay = fx - ax, fy - ay
		local u = (cax * ry - cay * rx) / dot
		local t = (cax * sy - cay * sx) / dot
		if 0 <= u and u <= 1 and 0 <= t and t <= 1 then
			local px = ax + t * rx
			local py = ay + t * ry
			local dx = px - fx
			local dy = py - fy
			local distSq = dx * dx + dy * dy
			if distSq < closestDistSq then
				closestDistSq = distSq
				closestPoint = Vector2.new(px, py)
				closestStart = current
				closestFinish = after
			end
		end
	end

	return closestPoint, closestStart, closestFinish
end

return ConvexHull2DUtils
