--!strict
--[=[
	The lua implementation of the fzy string matching algorithm. This algorithm
	is optimized for matching stuff on the terminal, but should serve well as a
	baseline search algorithm within a game too.

	See:
	* https://github.com/swarn/fzy-lua
	* https://github.com/jhawthorn/fzy/blob/master/ALGORITHM.md

	Modified from the initial code to fit this codebase. While this
	definitely messes with some naming which may have been better, it
	also keeps usage of this library consistent with other libraries.

	Notes:
	* A higher score is better than a lower score
	* Scoring time is `O(n*m)` where `n` is the length of the needle
	  and `m` is the length of the haystack.
	* Scoring memory is also `O(n*m)`
	* Should do quite well with small lists

	TODO: Support UTF8

	@class Fzy
]=]

--[[
The MIT License (MIT)

Copyright (c) 2020 Seth Warn

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.
]]

local MAX_SCORE = math.huge
local MIN_SCORE = -math.huge

local Fzy = {}

--[=[
	Configuration for Fzy. See [Fzy.createConfig] for details. This affects scoring
	and how the matching is done.

	@interface FzyConfig
	.caseSensitive boolean
	.gapLeadingScore number
	.gapTrailingScore number
	.gapInnerScore number
	.consecutiveMatchScore number
	.slashMatchScore number
	.wordMatchScore number
	.capitalMatchScore number
	.dotMatchScore number
	.maxMatchLength number
	@within Fzy
]=]
export type FzyConfig = {
	caseSensitive: boolean,
	gapLeadingScore: number,
	gapTrailingScore: number,
	gapInnerScore: number,
	consecutiveMatchScore: number,
	slashMatchScore: number,
	wordMatchScore: number,
	capitalMatchScore: number,
	dotMatchScore: number,
	maxMatchLength: number,
}

--[=[
	Creates a new configuration for Fzy.

	@param config table
	@return FzyConfig
]=]
function Fzy.createConfig(config: any): FzyConfig
	assert(type(config) == "table" or config == nil, "Bad config")

	config = config or {}

	if config.caseSensitive == nil then
		config.caseSensitive = false
	elseif type(config.caseSensitive) ~= "boolean" then
		error("Bad config.caseSensitive")
	end

	-- These numbers are from the Fzy, algorithm but may be adjusted
	config.gapLeadingScore = config.gapLeadingScore or -0.005
	config.gapTrailingScore = config.gapTrailingScore or -0.005
	config.gapInnerScore = config.gapInnerScore or -0.01
	config.consecutiveMatchScore = config.consecutiveMatchScore or 1.0
	config.slashMatchScore = config.slashMatchScore or 0.9
	config.wordMatchScore = config.wordMatchScore or 0.8
	config.capitalMatchScore = config.capitalMatchScore or 0.7
	config.dotMatchScore = config.dotMatchScore or 0.6
	config.maxMatchLength = config.maxMatchLength or 1024

	return config
end

--[=[
	Returns true if it is a config

	@param config any
	@return boolean
]=]
function Fzy.isFzyConfig(config: any): boolean
	return type(config) == "table"
		and type(config.gapLeadingScore) == "number"
		and type(config.gapTrailingScore) == "number"
		and type(config.gapInnerScore) == "number"
		and type(config.consecutiveMatchScore) == "number"
		and type(config.slashMatchScore) == "number"
		and type(config.wordMatchScore) == "number"
		and type(config.capitalMatchScore) == "number"
		and type(config.dotMatchScore) == "number"
		and type(config.maxMatchLength) == "number"
		and type(config.caseSensitive) == "boolean"
end

--[=[
	Check if `needle` is a subsequence of the `haystack`.

	Usually called before [Fzy.score] or [Fzy.positions].

	@param config FzyConfig
	@param needle string
	@param haystack string
	@return boolean
]=]
local function hasMatchPrepared(needleChars: { string }, n: number, lowerHaystack: string): boolean
	local j = 1
	local sfind = string.find
	for i = 1, n do
		local found = sfind(lowerHaystack, needleChars[i], j, true)
		if not found then
			return false
		end
		j = found + 1
	end
	return true
end

function Fzy.hasMatch(config: FzyConfig, needle: string, haystack: string): boolean
	local n = #needle
	if n > #haystack then
		return false
	end
	if n == 0 then
		return true
	end

	if not config.caseSensitive then
		needle = string.lower(needle)
		haystack = string.lower(haystack)
	end

	local j = 1
	local sfind = string.find
	local ssub = string.sub
	for i = 1, n do
		local found = sfind(haystack, ssub(needle, i, i), j, true)
		if not found then
			return false
		end
		j = found + 1
	end

	return true
end

local function precomputeBonus(config: FzyConfig, hBuf: buffer, m: number, matchBonus: { number })
	local slashScore = config.slashMatchScore
	local wordScore = config.wordMatchScore
	local dotScore = config.dotMatchScore
	local capitalScore = config.capitalMatchScore
	local readu8 = buffer.readu8

	local lastByte = 47 -- '/'
	for i = 0, m - 1 do
		local thisByte = readu8(hBuf, i)
		if lastByte == 47 or lastByte == 92 then -- '/' or '\'
			matchBonus[i + 1] = slashScore
		elseif lastByte == 45 or lastByte == 95 or lastByte == 32 then -- '-', '_', ' '
			matchBonus[i + 1] = wordScore
		elseif lastByte == 46 then -- '.'
			matchBonus[i + 1] = dotScore
		elseif lastByte >= 97 and lastByte <= 122 and thisByte >= 65 and thisByte <= 90 then
			matchBonus[i + 1] = capitalScore
		else
			matchBonus[i + 1] = 0
		end

		lastByte = thisByte
	end
end

local function scoreLowered(config: FzyConfig, nBuf: buffer, n: number, haystack: string): number
	local m = #haystack
	local hOrig = buffer.fromstring(haystack)
	local matchBonus = table.create(m, 0)
	precomputeBonus(config, hOrig, m, matchBonus)

	local hBuf = if config.caseSensitive then hOrig else buffer.fromstring(string.lower(haystack))
	local readu8 = buffer.readu8
	local gapLeading = config.gapLeadingScore
	local gapInner = config.gapInnerScore
	local gapTrailing = config.gapTrailingScore
	local consecutiveScore = config.consecutiveMatchScore

	local prevD = table.create(m, MIN_SCORE)
	local prevM = table.create(m, MIN_SCORE)
	local currD = table.create(m, MIN_SCORE)
	local currM = table.create(m, MIN_SCORE)

	for i = 1, n do
		local prevScore = MIN_SCORE
		local gapScore = if i == n then gapTrailing else gapInner
		local needleByte = readu8(nBuf, i - 1)

		for j = 1, m do
			if needleByte == readu8(hBuf, j - 1) then
				local score = MIN_SCORE
				if i == 1 then
					score = ((j - 1) * gapLeading) + matchBonus[j]
				elseif j > 1 then
					local a = prevM[j - 1] + matchBonus[j]
					local b = prevD[j - 1] + consecutiveScore
					score = if a >= b then a else b
				end
				currD[j] = score
				local nextPrev = prevScore + gapScore
				prevScore = if score >= nextPrev then score else nextPrev
				currM[j] = prevScore
			else
				currD[j] = MIN_SCORE
				prevScore += gapScore
				currM[j] = prevScore
			end
		end

		prevD, currD = currD, prevD
		prevM, currM = currM, prevM
	end

	return prevM[m]
end

local function positionsLowered(
	config: FzyConfig,
	nBuf: buffer,
	n: number,
	haystack: string,
	normHaystack: string?
): ({ number }, number)
	local m = #haystack
	local hOrig = buffer.fromstring(haystack)
	local matchBonus = table.create(m, 0)
	precomputeBonus(config, hOrig, m, matchBonus)

	local hBuf = if config.caseSensitive then hOrig else buffer.fromstring(normHaystack or string.lower(haystack))
	local readu8 = buffer.readu8
	local gapLeading = config.gapLeadingScore
	local gapInner = config.gapInnerScore
	local gapTrailing = config.gapTrailingScore
	local consecutiveScore = config.consecutiveMatchScore

	local total = n * m
	local D = table.create(total, MIN_SCORE)
	local M = table.create(total, MIN_SCORE)

	for i = 1, n do
		local prevScore = MIN_SCORE
		local gapScore = if i == n then gapTrailing else gapInner
		local needleByte = readu8(nBuf, i - 1)
		local rowOff = (i - 1) * m
		local prevOff = rowOff - m

		for j = 1, m do
			local idx = rowOff + j
			if needleByte == readu8(hBuf, j - 1) then
				local score = MIN_SCORE
				if i == 1 then
					score = ((j - 1) * gapLeading) + matchBonus[j]
				elseif j > 1 then
					local a = M[prevOff + j - 1] + matchBonus[j]
					local b = D[prevOff + j - 1] + consecutiveScore
					score = if a >= b then a else b
				end
				D[idx] = score
				local nextPrev = prevScore + gapScore
				prevScore = if score >= nextPrev then score else nextPrev
				M[idx] = prevScore
			else
				prevScore += gapScore
				M[idx] = prevScore
			end
		end
	end

	local positions = table.create(n, 0)
	local match_required = false
	local j = m
	for i = n, 1, -1 do
		local rowOff = (i - 1) * m
		local prevOff = rowOff - m
		while j >= 1 do
			local dij = D[rowOff + j]
			local mij = M[rowOff + j]
			if dij ~= MIN_SCORE and (match_required or dij == mij) then
				match_required = (i ~= 1) and (j ~= 1) and (mij == D[prevOff + j - 1] + consecutiveScore)
				positions[i] = j
				j -= 1
				break
			else
				j -= 1
			end
		end
	end

	return positions, M[total]
end

--[=[
	Computes whether a needle or haystack are a perfect match or not

	@param config FzyConfig
	@param needle string -- must be a subequence of `haystack`, or the result is undefined.
	@param haystack string
	@return boolean
]=]
function Fzy.isPerfectMatch(config: FzyConfig, needle: string, haystack: string): boolean
	if #needle ~= #haystack then
		return false
	elseif config.caseSensitive then
		return needle == haystack
	else
		return string.lower(needle) == string.lower(haystack)
	end
end

--[=[
	Compute a matching score.

	@param config FzyConfig
	@param needle string -- must be a subequence of `haystack`, or the result is undefined.
	@param haystack string
	@return number -- higher scores indicate better matches. See also [Fzy.getMinScore] and [Fzy.getMaxScore].
]=]
function Fzy.score(config: FzyConfig, needle: string, haystack: string): number
	local n = #needle
	local m = #haystack

	if n == 0 or m == 0 or m > config.maxMatchLength or n > m then
		return MIN_SCORE
	end
	local caseSensitive = config.caseSensitive
	local normNeedle = if caseSensitive then needle else string.lower(needle)
	if n == m and normNeedle == (if caseSensitive then haystack else string.lower(haystack)) then
		return MAX_SCORE
	end
	return scoreLowered(config, buffer.fromstring(normNeedle), n, haystack)
end

--[=[
	Compute the locations where fzy matches a string.

	Determine where each character of the `needle` is matched to the `haystack`
	in the optimal match.

	@param config FzyConfig
	@param needle string -- must be a subequence of `haystack`, or the result is undefined.
	@param haystack string
	@return { int } -- indices, where `indices[n]` is the location of the `n`th character of `needle` in `haystack`.
	@return number -- the same matching score returned by `score`
]=]
function Fzy.positions(config: FzyConfig, needle: string, haystack: string): ({ number }, number)
	local n = #needle
	local m = #haystack

	if n == 0 or m == 0 or m > config.maxMatchLength or n > m then
		return {}, MIN_SCORE
	end
	local caseSensitive = config.caseSensitive
	local normNeedle = if caseSensitive then needle else string.lower(needle)
	if n == m and normNeedle == (if caseSensitive then haystack else string.lower(haystack)) then
		local consecutive = table.create(n, 0)
		for i = 1, n do
			consecutive[i] = i
		end
		return consecutive, MAX_SCORE
	end

	return positionsLowered(config, buffer.fromstring(normNeedle), n, haystack)
end

--[=[
	Apply [Fzy.hasMatch] and [Fzy.positions] to an array of haystacks.

	Returns an array with one entry per matching line in `haystacks`,
	each entry giving the index of the line in `haystacks` as well as
	the equivalent to the return value of `positions` for that line.

	@param config FzyConfig
	@param needle string
	@param haystacks { string }
	@return {{idx, positions, score}, ...}
]=]
function Fzy.filter(config: FzyConfig, needle: string, haystacks: { string }): { any }
	local result: { any } = {}
	local n = #needle
	local caseSensitive = config.caseSensitive
	local maxLen = config.maxMatchLength
	local normNeedle = if caseSensitive then needle else string.lower(needle)
	local needleChars = table.create(n, "")
	for i = 1, n do
		needleChars[i] = string.sub(normNeedle, i, i)
	end
	local nBuf = buffer.fromstring(normNeedle)
	local slower = string.lower
	local outCount = 0

	for i = 1, #haystacks do
		local line = haystacks[i]
		local m = #line
		if n > m then
			continue
		end
		local normLine = if caseSensitive then line else slower(line)
		if n == 0 or hasMatchPrepared(needleChars, n, normLine) then
			local p: { number }
			local s: number
			if n == 0 or m == 0 or m > maxLen then
				p, s = {}, MIN_SCORE
			elseif n == m and normNeedle == normLine then
				local consecutive = table.create(n, 0)
				for k = 1, n do
					consecutive[k] = k
				end
				p, s = consecutive, MAX_SCORE
			else
				p, s = positionsLowered(config, nBuf, n, line, normLine)
			end
			outCount += 1
			result[outCount] = { i, p, s } :: { any }
		end
	end

	return result
end

--[=[
	The lowest value returned by `score`.

	In two special cases:
	 - an empty `needle`, or
	 - a `needle` or `haystack` larger than than [Fzy.getMaxLength],

	the [Fzy.score] function will return this exact value, which can be used as a
	sentinel. This is the lowest possible score.

	@return number
]=]
function Fzy.getMinScore(): number
	return MIN_SCORE
end

--[=[
	The score returned for exact matches. This is the highest possible score.

	@return number
]=]
function Fzy.getMaxScore(): number
	return MAX_SCORE
end

--[=[
	The maximum size for which `fzy` will evaluate scores.

	@param config FzyConfig
	@return number
]=]
function Fzy.getMaxLength(config: FzyConfig): number
	assert(Fzy.isFzyConfig(config), "Bad config")

	return config.maxMatchLength
end

--[=[
	The minimum score returned for normal matches.

	For matches that don't return [Fzy.getMinScore], their score will be greater
	than this value.

	@param config FzyConfig
	@return number
]=]
function Fzy.getScoreFloor(config: FzyConfig): number
	assert(Fzy.isFzyConfig(config), "Bad config")

	return config.maxMatchLength * config.gapInnerScore
end

--[=[
	The maximum score for non-exact matches.

	For matches that don't return [Fzy.getMaxScore], their score will be less than
	this value.

	@param config FzyConfig
	@return number
]=]
function Fzy.getScoreCeiling(config: FzyConfig): number
	assert(Fzy.isFzyConfig(config), "Bad config")

	return config.maxMatchLength * config.consecutiveMatchScore
end

return Fzy
