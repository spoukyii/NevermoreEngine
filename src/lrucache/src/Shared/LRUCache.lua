--!strict
-- lua-lru, LRU cache in Lua
-- Copyright (c) 2015 Boris Nagaev
--[[

The MIT License (MIT)

Copyright (c) 2015 Boris Nagaev

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
]]

local LRUCache = {}
LRUCache.ClassName = "LRUCache"
LRUCache.__index = LRUCache

-- indices of tuple: value, prev, next, key, bytes
local VALUE = 1
local PREV = 2
local NEXT = 3
local KEY = 4
local BYTES = 5

export type LRUCache = typeof(setmetatable(
	{} :: {
		_maxSize: number,
		_maxBytes: number?,
		_size: number,
		_bytesUsed: number,
		_map: { [any]: { any } },
		_newest: { any }?,
		_oldest: { any }?,
		_removedTuple: { any }?,
	},
	LRUCache
))

local function cut(self: LRUCache, tuple: { any })
	local tuplePrev = tuple[PREV]
	local tupleNext = tuple[NEXT]
	tuple[PREV] = nil
	tuple[NEXT] = nil
	if tuplePrev and tupleNext then
		tuplePrev[NEXT] = tupleNext
		tupleNext[PREV] = tuplePrev
	elseif tuplePrev then
		tuplePrev[NEXT] = nil
		self._oldest = tuplePrev
	elseif tupleNext then
		tupleNext[PREV] = nil
		self._newest = tupleNext
	else
		self._newest = nil
		self._oldest = nil
	end
end

local function setNewest(self: LRUCache, tuple: { any })
	local newest = self._newest
	if not newest then
		self._newest = tuple
		self._oldest = tuple
	else
		tuple[NEXT] = newest
		newest[PREV] = tuple
		self._newest = tuple
	end
end

local function del(self: LRUCache, key: any, tuple: { any })
	self._map[key] = nil
	cut(self, tuple)
	self._size -= 1
	self._bytesUsed -= (tuple[BYTES] or 0)
	self._removedTuple = tuple
end

function LRUCache.get(self: LRUCache, key: any): any
	local tuple = self._map[key]
	if not tuple then
		return nil
	end
	if tuple ~= self._newest then
		cut(self, tuple)
		setNewest(self, tuple)
	end
	return tuple[VALUE]
end

function LRUCache.set(self: LRUCache, key: any, value: any, bytes: number?): ()
	local map = self._map
	local tuple = map[key]
	if value == nil then
		if tuple then
			del(self, key, tuple)
			self._removedTuple = nil
		else
			assert(key ~= nil, "Key may not be nil")
		end
		return
	end

	local maxBytes = self._maxBytes
	local computedBytes = if maxBytes then (bytes or #(value :: any)) else 0
	if tuple then
		local oldBytes = tuple[BYTES] or 0
		if maxBytes and computedBytes ~= oldBytes then
			self._bytesUsed -= oldBytes
			while self._bytesUsed + computedBytes > maxBytes do
				local oldest = self._oldest
				if oldest == tuple then
					oldest = tuple[PREV]
				end
				assert(oldest, "not enough storage for cache")
				del(self, oldest[KEY], oldest)
			end
			self._removedTuple = nil
			self._bytesUsed += computedBytes
			tuple[BYTES] = computedBytes
		end
		tuple[VALUE] = value
		if tuple ~= self._newest then
			cut(self, tuple)
			setNewest(self, tuple)
		end
		return
	end

	local maxSize = self._maxSize
	while self._size + 1 > maxSize or (maxBytes and self._bytesUsed + computedBytes > maxBytes) do
		local oldest = self._oldest
		assert(oldest, "not enough storage for cache")
		del(self, oldest[KEY], oldest)
	end

	local tuple1 = self._removedTuple
	if tuple1 then
		self._removedTuple = nil
		tuple1[PREV] = nil
		tuple1[NEXT] = nil
	else
		tuple1 = table.create(5)
	end
	map[key] = tuple1
	tuple1[VALUE] = value
	tuple1[KEY] = key
	tuple1[BYTES] = if maxBytes then computedBytes else false
	self._size += 1
	self._bytesUsed += computedBytes
	setNewest(self, tuple1)
end

function LRUCache.delete(self: LRUCache, key: any): ()
	self:set(key, nil)
end

local function mynext(self: LRUCache, prevKey: any): (any, any)
	local tuple = if prevKey then self._map[prevKey][NEXT] else self._newest
	if tuple then
		return tuple[KEY], tuple[VALUE]
	end
	return nil
end

function LRUCache.pairs(self: LRUCache): ((any, any?) -> (any, any), any, any)
	return mynext :: any, self, nil
end

LRUCache.__pairs = LRUCache.pairs

function LRUCache.new(maxSize: number, maxBytes: number?): LRUCache
	assert(maxSize >= 1, "maxSize must be >= 1")
	assert(not maxBytes or maxBytes >= 1, "maxBytes must be >= 1")

	return setmetatable({
		_maxSize = maxSize,
		_maxBytes = maxBytes,
		_size = 0,
		_bytesUsed = 0,
		_map = {},
		_newest = nil,
		_oldest = nil,
		_removedTuple = nil,
	}, LRUCache) :: any
end

return LRUCache
