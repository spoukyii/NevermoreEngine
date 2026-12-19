--!strict
--[=[
	Unified add, remove, and move span tracker that computes effective changed spans after a series of mutations.

	@class UnifiedChangedSpanTracker
]=]

local require = require(script.Parent.loader).load(script)

local BinarySearchUtils = require("BinarySearchUtils")

local UnifiedChangedSpanTracker = {}
UnifiedChangedSpanTracker.ClassName = "UnifiedChangedSpanTracker"
UnifiedChangedSpanTracker.__index = UnifiedChangedSpanTracker

export type ChangedSpanType = "add" | "remove" | "move"
export type ChangedSpan = {
	startIndex: number,
	endIndex: number,
	type: ChangedSpanType,
}

export type UnifiedChangedSpanTracker = typeof(setmetatable(
	{} :: {
		_opTypes: { ChangedSpanType },
		_opStarts: { number },
		_opEnds: { number },
		_opCount: number,
	},
	{} :: typeof({ __index = UnifiedChangedSpanTracker })
))

--[=[
	Constructs a new UnifiedChangedSpanTracker.

	@return UnifiedChangedSpanTracker
]=]
function UnifiedChangedSpanTracker.new(): UnifiedChangedSpanTracker
	local self: UnifiedChangedSpanTracker = setmetatable({} :: any, UnifiedChangedSpanTracker)

	self._opTypes = {}
	self._opStarts = {}
	self._opEnds = {}
	self._opCount = 0

	return self
end

--[=[
	Discards all logged mutations without computing spans.
]=]
function UnifiedChangedSpanTracker.Clear(self: UnifiedChangedSpanTracker)
	if self._opCount > 0 then
		table.clear(self._opTypes)
		table.clear(self._opStarts)
		table.clear(self._opEnds)
		self._opCount = 0
	end
end

--[=[
	Logs a removal at the given index.

	@param index number
]=]
function UnifiedChangedSpanTracker.LogRemove(self: UnifiedChangedSpanTracker, index: number)
	local n = self._opCount + 1
	self._opCount = n
	self._opTypes[n] = "remove"
	self._opStarts[n] = index
	self._opEnds[n] = index
end

--[=[
	Logs an addition at the given index.

	@param index number
]=]
function UnifiedChangedSpanTracker.LogAdd(self: UnifiedChangedSpanTracker, index: number)
	local n = self._opCount + 1
	self._opCount = n
	self._opTypes[n] = "add"
	self._opStarts[n] = index
	self._opEnds[n] = index
end

--[=[
	Logs a move from oldIndex to newIndex (an existing node changing position).

	@param oldIndex number
	@param newIndex number
]=]
function UnifiedChangedSpanTracker.LogMove(self: UnifiedChangedSpanTracker, oldIndex: number, newIndex: number)
	local n = self._opCount + 1
	self._opCount = n
	self._opTypes[n] = "move"
	self._opStarts[n] = oldIndex
	self._opEnds[n] = newIndex
end

--[=[
	Computes the effective changed spans and clears internal state.

	Also returns, for each final position, the index that item had before the mutations
	(0 for a newly added item). Nil when nothing was logged or when `needOriginalIndexes`
	is explicitly false. Negative-index observers use this: slot -k changed iff the item
	now at that slot is not the item that was there before.

	@param previousCount number -- List count before mutations
	@param currentCount number -- List count after mutations
	@param needOriginalIndexes boolean? -- Defaults to true; pass false when no negative-index observer exists
	@return { ChangedSpanTracker.ChangedSpan }
	@return { number }? -- originalIndexes
]=]
function UnifiedChangedSpanTracker.ComputeEffectiveSpans(
	self: UnifiedChangedSpanTracker,
	previousCount: number,
	currentCount: number,
	needOriginalIndexes: boolean?
): ({ ChangedSpan }, { number }?)
	local opCount = self._opCount
	if opCount == 0 then
		return {}, nil
	end

	local opTypes = self._opTypes
	local opStarts = self._opStarts
	local opEnds = self._opEnds
	self._opCount = 0
	local wantOriginals = needOriginalIndexes ~= false

	-- Track running count and lowest touched index so fast paths stay exact even on edge inputs.
	local running = previousCount
	local minIdx = math.huge
	local boundsOk = true
	for k = 1, opCount do
		local kind = opTypes[k]
		local s = opStarts[k]
		local e = opEnds[k]
		if s < minIdx then
			minIdx = s
		end
		if kind == "add" then
			if s < 1 or s > running + 1 then
				boundsOk = false
			end
			running += 1
		elseif kind == "remove" then
			if s < 1 or s > running then
				boundsOk = false
			end
			running -= 1
		else
			if e < minIdx then
				minIdx = e
			end
			if s < 1 or s > running or e < 1 or e > running then
				boundsOk = false
			end
		end
	end

	-- Fast O(1) span path for empty->filled or filled->empty transitions (avoids O(N^2) table.insert/remove).
	if boundsOk and previousCount == 0 and running == currentCount then
		table.clear(opTypes)
		table.clear(opStarts)
		table.clear(opEnds)
		local spans: { ChangedSpan } = if currentCount > 0
			then { table.freeze({ startIndex = 1, endIndex = currentCount, type = "move" :: ChangedSpanType }) }
			else {}
		return spans, if wantOriginals then table.create(currentCount, 0) else nil
	end
	if boundsOk and currentCount == 0 and running == 0 then
		table.clear(opTypes)
		table.clear(opStarts)
		table.clear(opEnds)
		local spans: { ChangedSpan } = if previousCount > 0
			then { table.freeze({ startIndex = 1, endIndex = previousCount, type = "move" :: ChangedSpanType }) }
			else {}
		return spans, if wantOriginals then {} else nil
	end

	-- Fast O(1) span path for a single mutation when no caller needs the originalIndexes array.
	if boundsOk and opCount == 1 and not wantOriginals and running == currentCount then
		local kind = opTypes[1]
		local s = opStarts[1]
		local e = opEnds[1]
		table.clear(opTypes)
		table.clear(opStarts)
		table.clear(opEnds)
		local lo, hi
		if kind == "add" then
			lo, hi = s, currentCount
		elseif kind == "remove" then
			lo, hi = s, previousCount
		else
			lo = if s < e then s else e
			hi = if s > e then s else e
		end
		local spans: { ChangedSpan } = if lo <= hi
			then { table.freeze({ startIndex = lo, endIndex = hi, type = "move" :: ChangedSpanType }) }
			else {}
		return spans, nil
	end

	-- Simulate only from minIdx onward when originalIndexes is not requested (indices 1..offset are invariant).
	local offset = if boundsOk
			and not wantOriginals
			and minIdx > 1
			and minIdx <= previousCount + 1
		then minIdx - 1
		else 0
	local simPrev = previousCount - offset
	local simMax = math.max(previousCount, currentCount) - offset

	local items = table.create(simPrev)
	for i = 1, simPrev do
		items[i] = offset + i
	end

	local dirty = table.create(simMax, false)

	for k = 1, opCount do
		local kind = opTypes[k]
		local s = opStarts[k] - offset
		if kind == "remove" then
			table.remove(items, s)
		elseif kind == "add" then
			table.insert(items, s, 0)
		elseif kind == "move" then
			local e = opEnds[k] - offset
			local lo = if s < e then s else e
			local hi = if s > e then s else e
			for i = lo, hi do
				dirty[i] = true
			end
			local item: any = table.remove(items, s)
			table.insert(items, e, item)
		end
	end

	table.clear(opTypes)
	table.clear(opStarts)
	table.clear(opEnds)

	-- Also mark any position where the item differs from the original
	local finalCount = #items
	for i = 1, simMax do
		if not dirty[i] then
			dirty[i] = i > finalCount or items[i] ~= offset + i
		end
	end

	-- Convert dirty positions to spans
	local result: { ChangedSpan } = {}
	local spanStart: number? = nil

	for i = 1, simMax do
		if dirty[i] then
			if not spanStart then
				spanStart = offset + i
			end
		else
			if spanStart then
				table.insert(
					result,
					table.freeze({
						startIndex = spanStart,
						endIndex = offset + i - 1,
						type = "move" :: ChangedSpanType,
					})
				)
				spanStart = nil
			end
		end
	end

	if spanStart then
		table.insert(
			result,
			table.freeze({
				startIndex = spanStart,
				endIndex = offset + simMax,
				type = "move" :: ChangedSpanType,
			})
		)
	end

	return result, if wantOriginals then items else nil
end

--[=[
	Returns whether the value observed at a negative index changed, given the originalIndexes
	from [ComputeEffectiveSpans].

	@param originalIndexes { number }?
	@param previousCount number
	@param negativeIndex number
	@return boolean
]=]
function UnifiedChangedSpanTracker.isNegativeIndexChanged(
	originalIndexes: { number }?,
	previousCount: number,
	negativeIndex: number
): boolean
	assert(negativeIndex < 0, "Bad negativeIndex")

	if not originalIndexes then
		return false
	end

	local index = #originalIndexes + negativeIndex + 1
	local previousIndex = previousCount + negativeIndex + 1

	if index >= 1 then
		local originalIndex = originalIndexes[index]
		return originalIndex == 0 or originalIndex ~= previousIndex
	else
		-- Slot fell off the front of the list
		return previousIndex >= 1
	end
end

function UnifiedChangedSpanTracker.isIndexInSpan(sortedSpans: { ChangedSpan }, index: number): boolean
	-- Binary search
	local low, high = BinarySearchUtils.spanSearchNodes(sortedSpans, "startIndex", index)

	if low then
		local candidateSpan = sortedSpans[low]
		if candidateSpan.startIndex <= index and candidateSpan.endIndex >= index then
			return true
		end
	end

	if high then
		local candidateSpan = sortedSpans[high]
		if candidateSpan.startIndex <= index and candidateSpan.endIndex >= index then
			return true
		end
	end

	return false
end

function UnifiedChangedSpanTracker.spanOverlaps(spanA: ChangedSpan, spanB: ChangedSpan): boolean
	return spanA.startIndex <= spanB.endIndex and spanA.endIndex >= spanB.startIndex
end

function UnifiedChangedSpanTracker.spansTouches(spanA: ChangedSpan, spanB: ChangedSpan): boolean
	return spanA.startIndex - 1 <= spanB.endIndex and spanA.endIndex + 1 >= spanB.startIndex
end

return UnifiedChangedSpanTracker
