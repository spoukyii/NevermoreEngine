--!strict
--[=[
	Provide a variety of utility table operations
	@class Table
]=]

local Table = {}

export type Array<T> = { [number]: T }
export type Map<Key, Value> = { [Key]: Value }

--[=[
	Concats `target` with `source` in-place, modifying the target

	@param target table -- Table to append to
	@param source table -- Table read from
	@return table -- parameter table
]=]
function Table.append<T>(target: Array<T>, source: Array<T>): Array<T>
	local sourceLen = #source
	if sourceLen > 0 then
		table.move(source, 1, sourceLen, #target + 1, target)
	end

	return target
end

--[=[
	Shallow merges two tables without modifying either.

	@param orig table -- Original table
	@param new table -- Result
	@return table
]=]
function Table.merge<T, U, T2, U2>(orig: Map<T, U>, new: Map<T2, U2>): Map<T | T2, U | U2>
	local result = table.clone(orig)
	for key, val in new do
		result[key :: any] = val :: any
	end
	return result
end

--[=[
	Reverses the list and returns the reversed copy

	@param orig table -- Original table
	@return table
]=]
function Table.reverse<T>(orig: Array<T>): Array<T>
	local n = #orig
	local new = table.create(n)
	for i = 1, n do
		new[i] = orig[n - i + 1]
	end
	return new
end

--[=[
	Returns a list of all of the values that a table has.

	@param source table -- Table source to extract values from
	@return table -- A list with all the values the table has
]=]
function Table.values<T>(source: Map<any, T>): Array<T>
	local new = {}
	for _, val in source do
		table.insert(new, val)
	end
	return new
end

--[=[
	Returns a list of all of the keys that a table has. (In order of pairs)

	@param source table -- Table source to extract keys from
	@return table -- A list with all the keys the table has
]=]
function Table.keys<T>(source: Map<T, any>): Array<T>
	local new = {}
	for key, _ in source do
		table.insert(new, key)
	end
	return new
end

--[=[
	Shallow merges two lists without modifying either.

	@param orig table -- Original table
	@param new table -- Result
	@return table
]=]
function Table.mergeLists<T, U>(orig: Array<T>, new: Array<U>): Array<T | U>
	local n1 = #orig
	local n2 = #new
	local _table: Array<T | U> = table.create(n1 + n2)
	if n1 > 0 then
		table.move(orig, 1, n1, 1, _table :: any)
	end
	if n2 > 0 then
		table.move(new, 1, n2, n1 + 1, _table :: any)
	end
	return _table
end

--[=[
	Swaps keys with values, overwriting additional values if duplicated.

	@param orig table -- Original table
	@return table
]=]
function Table.swapKeyValue<Key, Value>(orig: Map<Key, Value>): Map<Value, Key>
	local tab = {}
	for key, val in orig do
		tab[val] = key
	end
	return tab
end

--[=[
	Converts a table to a list.

	@param _table table -- Table to convert to a list
	@return table
]=]
function Table.toList<T>(_table: Map<any, T>): Array<T>
	local list = {}
	for _, item in _table do
		table.insert(list, item)
	end
	return list
end

--[=[
	Counts the number of items in `_table`.
	Useful since `__len` on table in Lua 5.2 returns just the array length.

	@param _table table -- Table to count
	@return number -- count
]=]
function Table.count(_table: Map<any, any>): number
	local count = 0
	for _, _ in _table do
		count = count + 1
	end
	return count
end

--[=[
	Shallow copies a table from target into a new table

	@function Table.copy
	@param target table -- Table to copy
	@return table -- Result
	@within Table
]=]
Table.copy = table.clone

--[=[
	Deep copies a table including metatables

	@param target table -- Table to deep copy
	@param _deepCopyContext table? -- Context to deepCopy the value in
	@return table -- Result
]=]
function Table.deepCopy<T>(target: T, _deepCopyContext: any?): T
	if type(target) ~= "table" then
		return target
	end

	local context = _deepCopyContext or {}
	local cached = context[target]
	if cached ~= nil then
		return cached
	end

	local new = {}
	context[target] = new
	for index, value in target do
		local copiedKey = if type(index) == "table" then Table.deepCopy(index, context) else index
		local copiedValue = if type(value) == "table" then Table.deepCopy(value, context) else value
		new[copiedKey] = copiedValue
	end
	local mt = getmetatable(target :: any)
	if mt ~= nil then
		return setmetatable(new, Table.deepCopy(mt, context) :: any) :: any
	end
	return new :: any
end

--[=[
	Overwrites a table's value
	@param target table -- Target table
	@param source table -- Table to read from
	@return table -- target
]=]
function Table.deepOverwrite<K0, K1, V0, V1>(target: Map<K0, V0>, source: Map<K1, V1>): Map<K0 | K1, V0 | V1>
	for index: any, value: any in source do
		if type(target[index]) == "table" and type(value) == "table" then
			target[index] = Table.deepOverwrite(target[index] :: any, value) :: any
		else
			target[index] = value
		end
	end
	return target
end

--[=[
	Gets an index by value, returning `nil` if no index is found.
	@param haystack table -- To search in
	@param needle Value to search for
	@return The index of the value, if found
	@return nil -- if not found
]=]
function Table.getIndex<T>(haystack: Array<T>, needle: T): number?
	assert(needle ~= nil, "Needle cannot be nil")

	for index, item in haystack do
		if needle == item then
			return index
		end
	end

	return nil
end

--[=[
	Recursively prints the table. Does not handle recursive tables.

	@param _table table -- Table to stringify
	@param indent number? -- Indent level
	@param output string? -- Output string, used recursively
	@return string -- The table in string form
]=]
local function stringifyInto<Key, Value>(_table: Map<Key, Value>, indent: number, parts: { string })
	local prefix = "\n" .. string.rep("  ", indent)
	local count = #parts
	for key, value in _table do
		count += 1
		parts[count] = prefix .. tostring(key) .. ": "
		if type(value) == "table" then
			stringifyInto(value :: any, indent + 1, parts)
			count = #parts
		else
			parts[count] = parts[count] .. tostring(value)
		end
	end
end

function Table.stringify<Key, Value>(_table: Map<Key, Value>, indent: number?, output: string?): string
	local parts = { output or tostring(_table) }
	stringifyInto(_table, indent or 0, parts)
	return table.concat(parts)
end

--[=[
	Returns whether `value` is within `table`

	@param _table table -- To search in for value
	@param value any -- Value to search for
	@return boolean -- `true` if within, `false` otherwise
]=]
function Table.contains<T>(_table: { T }, value: T): boolean
	for _, item in _table do
		if item == value then
			return true
		end
	end

	return false
end

--[=[
	Overwrites an existing table with the source values.

	@param target table -- Table to overwite
	@param source table -- Source table to read from
	@return table -- target
]=]
function Table.overwrite(target, source)
	for index, item in source do
		target[index] = item
	end

	return target
end

--[=[
	Deep equivalent comparison of a table assuming keys are indexable in the same way.

	@param target table -- Table to check
	@param source table -- Other table to check
	@return boolean
]=]
function Table.deepEquivalent(target, source): boolean
	if target == source then
		return true
	end

	if type(target) ~= type(source) then
		return false
	end

	if type(target) == "table" then
		for key, value in target do
			if not Table.deepEquivalent(value, source[key]) then
				return false
			end
		end

		for key, _ in source do
			if target[key] == nil then
				return false
			end
		end

		return true
	else
		-- target == source should do it.
		return false
	end
end

--[=[
	Takes `count` entries from the table. If the table does not have
	that many entries, will return up to the number the table has to
	provide.

	@param source table -- Source table to retrieve values from
	@param count number -- Number of entries to take
	@return table -- List with the entries retrieved
]=]
function Table.take<T>(source: Array<T>, count: number): Array<T>
	local n = math.min(#source, count)
	if n <= 0 then
		return {}
	end
	local newTable = table.create(n)
	table.move(source, 1, n, 1, newTable)
	return newTable
end

local function errorOnIndex(_, index)
	error(string.format("Bad index %q", tostring(index)), 2)
end

local READ_ONLY_METATABLE = {
	__index = errorOnIndex,
	__newindex = errorOnIndex,
}

--[=[
	Sets a metatable on a table such that it errors when
	indexing a nil value

	@param target table -- Table to error on indexing
	@return table -- The same table, with the metatable set to readonly
]=]
function Table.readonly<T>(target: T): T
	return table.freeze(setmetatable(target :: any, READ_ONLY_METATABLE)) :: any
end

--[=[
	Sets a metatable on a table such that it errors when
	indexing a nil value

	@param target table -- Table to error on indexing
	@return table -- The same table, with the target set to error on nil
]=]
function Table.errorOnNilIndex<T>(target: T): T
	return setmetatable(target :: any, READ_ONLY_METATABLE)
end

--[=[
	Recursively sets the table as ReadOnly

	@param target table -- Table to error on indexing
	@return table -- The same table
]=]
function Table.deepReadonly<T>(target: T): T
	for _, item in target :: any do
		if type(item) == "table" then
			Table.deepReadonly(item)
		end
	end

	return Table.readonly(target)
end

--[=[
	Reduces a table into a single value.

	@param target table -- Table to reduce
	@param reducer function -- Reducer function
	@param initial any -- Initial value
	@return any -- Result
]=]
function Table.reduce<T, U>(target: T, reducer: (U, T) -> U, initial: U): U
	local result = initial
	for _, item in target :: any do
		result = reducer(result, item)
	end
	return result
end

return Table
