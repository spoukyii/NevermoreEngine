--!strict
--[=[
	Promises, but without error handling as this screws with stack traces, using Roblox signals

	See: https://promisesaplus.com/

	@class Promise
]=]

local HttpService = game:GetService("HttpService")

-- Turns out debug.traceback() is slow
local ENABLE_TRACEBACK = false
local _emptyRejectedPromise = nil
local _emptyFulfilledPromise = nil
local EMPTY_PACKED_TUPLE = table.freeze({ n = 0 })
-- Shared sentinel for a pending promise with no attached continuations yet (avoids allocating `{}` per Promise.new).
local PENDING_EMPTY: any = table.freeze({})
-- Internal markers inside the flat stride-3 _pendingExecuteList array ({ a, b, c, ... })
-- so Wait/Yield and Resolve(pendingPromise) avoid allocating wrapper closures and child Promises.
local WAIT_MARKER: any = table.freeze({})
local FORWARD_MARKER: any = table.freeze({})

local Promise = {}
Promise.ClassName = "Promise"
Promise.__index = Promise

export type Resolve<T...> = (T...) -> ()
export type Reject = (...any) -> ()
export type ResolveReject<T...> = (Resolve<T...>, Reject) -> ()

export type Promise<T...> = typeof(setmetatable(
	{} :: {
		_fulfilled: any?,
		_rejected: any?,
		_unconsumedException: boolean,
		_pendingExecuteList: { any }?,
		_source: string,
	},
	{} :: typeof({ __index = Promise })
))

local function enqueuePending(self: any, a: any, b: any, c: any)
	local list = self._pendingExecuteList
	if list == PENDING_EMPTY then
		self._pendingExecuteList = { a, b, c }
	else
		local n = #list
		list[n + 1] = a
		list[n + 2] = b
		list[n + 3] = c
	end
end

--[=[
	Determines whether a value is a promise or not.

	@param value any
	@return boolean
]=]
function Promise.isPromise(value: any): boolean
	return type(value) == "table" and value.ClassName == "Promise"
end

--[=[
	Constructs a new promise.

	:::warning
	Do not yield within this func callback, as it will yield on the
	main thread. This is a performance optimization.
	:::

	@param func (resolve: (...) -> (), reject: (...) -> ()) -> ()?
	@return Promise<T...>
]=]
function Promise.new<T...>(func: ResolveReject<T...>?): Promise<T...>
	local self = setmetatable({
		_pendingExecuteList = PENDING_EMPTY,
		_unconsumedException = true,
		_source = if ENABLE_TRACEBACK then debug.traceback("Promise.new()", 2) else "",
	}, Promise)

	if type(func) == "function" then
		func(self:_getResolveReject())
	end

	return self
end

--[=[
	Initializes a new promise with the given function in a spawn wrapper.

	@param func (resolve: (...) -> (), reject: (...) -> ()) -> ()?
	@return Promise<T...>
]=]
function Promise.spawn<T...>(func: ResolveReject<T...>): Promise<T...>
	local self = Promise.new()

	task.spawn(func, self:_getResolveReject())

	return self
end

--[=[
	Initializes a new promise with the given function in a delay wrapper.

	@param seconds number
	@param func (resolve: (...) -> (), reject: (...) -> ()) -> ()?
	@return Promise<T...>
]=]
function Promise.delay<T...>(seconds: number, func: ResolveReject<T...>): Promise<T...>
	assert(type(seconds) == "number", "Bad seconds")
	assert(type(func) == "function", "Bad func")

	local self = Promise.new()

	task.delay(seconds, func, self:_getResolveReject())

	return self
end

--[=[
	Initializes a new promise with the given function in a deferred wrapper.

	@param func (resolve: (...) -> (), reject: (...) -> ()) -> ()?
	@return Promise<T...>
]=]
function Promise.defer<T...>(func: ResolveReject<T...>): Promise<T...>
	local self = Promise.new()

	-- Just the function part of the resolve/reject protocol!
	task.defer(func, self:_getResolveReject())

	return self
end

--[=[
	Returns a resolved promise with the following values

	@param ... Values to resolve to
	@return Promise<T...>
]=]
function Promise.resolved<T...>(...: T...): Promise<T...>
	local n = select("#", ...)
	if n == 0 then
		-- Reuse promise here to save on calls to Promise.resolved()
		return _emptyFulfilledPromise
	elseif n == 1 then
		local first = select(1, ...) :: any
		local t = type(first)
		if t == "table" and first.ClassName == "Promise" then
			local promise = first :: Promise<...any>

			-- Resolving to promise that is already resolved. Just return the promise!
			if not promise._pendingExecuteList then
				return promise
			end
		elseif t ~= "function" then
			return setmetatable({
				_fulfilled = { first, n = 1 },
				_unconsumedException = true,
				_source = if ENABLE_TRACEBACK then debug.traceback("Promise.new()", 2) else "",
			}, Promise) :: any
		end
	end

	local promise: Promise<T...> = Promise.new()
	promise:Resolve(...)
	return promise
end

--[=[
	Returns a rejected promise with the following values

	@param ... Values to reject to
	@return Promise<T...>
]=]
function Promise.rejected<T...>(...): Promise<T...>
	local n = select("#", ...)
	if n == 0 then
		-- Reuse promise here to save on calls to Promise.rejected()
		return _emptyRejectedPromise
	end

	local promise = Promise.new()
	promise:_reject(if n == 1 then { select(1, ...), n = 1 } else table.pack(...))
	return promise
end

--[=[
	Returns whether or not the promise is pending

	@return bool -- True if pending, false otherwise
]=]
function Promise.IsPending<T...>(self: Promise<T...>): boolean
	return self._pendingExecuteList ~= nil
end

--[=[
	Returns whether or not the promise is fulfilled

	@return bool -- True if fulfilled
]=]
function Promise.IsFulfilled<T...>(self: Promise<T...>): boolean
	return self._fulfilled ~= nil
end

--[=[
	Returns whether or not the promise is rejected

	@return bool -- True if rejected
]=]
function Promise.IsRejected<T...>(self: Promise<T...>): boolean
	return self._rejected ~= nil
end

--[=[
	Yields until the promise is complete, and errors if an error
	exists, otherwise returns the fulfilled results. Raising the rejection to the caller consumes it —
	no uncaught-exception warning fires for a rejection surfaced here.

	@yields
	@return T
]=]
function Promise.Wait<T...>(self: Promise<T...>): T...
	local fulfilled = self._fulfilled
	if fulfilled then
		local n = fulfilled.n
		if n == 1 then
			return fulfilled[1]
		elseif n == 0 then
			return
		end
		return table.unpack(fulfilled, 1, n)
	elseif self._rejected then
		self._unconsumedException = false
		error(tostring(self._rejected[1]), 2)
	else
		self._unconsumedException = false
		enqueuePending(self, coroutine.running(), false, WAIT_MARKER)

		coroutine.yield()

		if self._rejected then
			local msg = self._rejected[1]
			if msg == nil then
				msg = "Promise rejected with no error message"
			else
				msg = tostring(msg)
			end
			error(msg, 2)
		elseif self._fulfilled then
			local result = self._fulfilled
			local n = result.n
			if n == 1 then
				return result[1]
			elseif n == 0 then
				return
			end
			return table.unpack(result, 1, n)
		else
			error("Bad state")
		end
	end
end

--[=[
	Yields until the promise is complete, then returns a boolean indicating
	the result, followed by the values from the promise. Reading the outcome consumes a rejection — the
	caller has inspected it, so no uncaught-exception warning fires for it.

	@yields
	@return boolean, T
]=]
function Promise.Yield<T...>(self: Promise<T...>): (boolean, T...)
	local fulfilled = self._fulfilled
	if fulfilled then
		local n = fulfilled.n
		if n == 1 then
			return true, fulfilled[1]
		elseif n == 0 then
			return true
		end
		return true, table.unpack(fulfilled, 1, n)
	elseif self._rejected then
		self._unconsumedException = false
		local rejected = self._rejected
		local n = rejected.n
		if n == 1 then
			return false, rejected[1]
		elseif n == 0 then
			return false
		end
		return false, table.unpack(rejected, 1, n)
	else
		self._unconsumedException = false
		enqueuePending(self, coroutine.running(), false, WAIT_MARKER)

		coroutine.yield()

		if self._fulfilled then
			local result = self._fulfilled
			local n = result.n
			if n == 1 then
				return true, result[1]
			elseif n == 0 then
				return true
			end
			return true, table.unpack(result, 1, n)
		elseif self._rejected then
			local rejected = self._rejected
			local n = rejected.n
			if n == 1 then
				return false, rejected[1]
			elseif n == 0 then
				return false
			end
			return false, table.unpack(rejected, 1, n)
		else
			error("Bad state")
		end
	end
end

--[=[
	Promise resolution procedure, resolves the given values

	@param ... T
]=]
function Promise:Resolve<T...>(...: T...): ()
	if not self._pendingExecuteList then
		return
	end

	local len = select("#", ...)
	local first = select(1, ...) :: any
	if len == 0 then
		self:_fulfill(EMPTY_PACKED_TUPLE)
	elseif self == first then
		self:Reject("TypeError: Resolved to self")
	else
		local firstType = type(first)
		if firstType == "table" and first.ClassName == "Promise" then
			if len > 1 then
				local message =
					string.format("When resolving a promise, extra arguments are discarded! See:\n\n%s", self._source)
				warn(message)
			end

			local promise2 = first
			if promise2._pendingExecuteList then -- pending
				promise2._unconsumedException = false
				enqueuePending(promise2, FORWARD_MARKER, false, self)
			elseif promise2._rejected then -- rejected
				promise2._unconsumedException = false
				self:_reject(promise2._rejected)
			elseif promise2._fulfilled then -- fulfilled
				self:_fulfill(promise2._fulfilled)
			else
				error("[Promise.Resolve] - Bad promise2 state")
			end
		elseif firstType == "function" then
			if len > 1 then
				local message =
					string.format("When resolving a function, extra arguments are discarded! See:\n\n%s", self._source)
				warn(message)
			end

			first(self:_getResolveReject())
		elseif len == 1 then
			self:_fulfill({ first, n = 1 })
		else
			-- TODO: Handle thenable promises!
			-- Problem: Lua has :andThen() and also :Then() as two methods in promise
			-- implementations.
			self:_fulfill(table.pack(...))
		end
	end
end

--[[
	Fulfills the promise with the value
	@param values { T } -- Params to fulfil with
	@private
]]
function Promise._fulfill<T...>(self: Promise<T...>, values: { n: number, [number]: any }): ()
	if not self._pendingExecuteList then
		return
	end

	self._fulfilled = values

	local list = self._pendingExecuteList
	self._pendingExecuteList = nil
	if list ~= PENDING_EMPTY then
		local count = values.n
		for i = 1, #list, 3 do
			local a = list[i]
			local p2 = list[i + 2]
			if type(a) == "function" then
				if p2 then
					if count == 1 then
						p2:Resolve(a(values[1]))
					elseif count == 0 then
						p2:Resolve(a())
					else
						p2:Resolve(a(table.unpack(values, 1, count)))
					end
				else
					self:_executeThen(a, list[i + 1], nil)
				end
			elseif p2 == WAIT_MARKER then
				task.spawn(a)
			elseif a == FORWARD_MARKER then
				p2:_fulfill(values)
			elseif p2 then
				p2:_fulfill(values)
			end
		end
	end
end

--[=[
	Rejects the promise with the values given
	@param ... T -- Params to reject with
]=]
function Promise.Reject<T...>(self: Promise<T...>, ...: any): ()
	if not self._pendingExecuteList then
		return
	end

	local n = select("#", ...)
	if n == 0 then
		self:_reject(EMPTY_PACKED_TUPLE)
	elseif n == 1 then
		self:_reject({ select(1, ...), n = 1 })
	else
		self:_reject(table.pack(...))
	end
end

function Promise._reject<T...>(self: Promise<T...>, values: { n: number, [number]: any }): ()
	if not self._pendingExecuteList then
		return
	end

	self._rejected = values

	local list = self._pendingExecuteList
	self._pendingExecuteList = nil
	if list ~= PENDING_EMPTY then
		for i = 1, #list, 3 do
			local a = list[i]
			local p2 = list[i + 2]
			if p2 == WAIT_MARKER then
				task.spawn(a)
			elseif a == FORWARD_MARKER then
				p2:_reject(values)
			else
				self:_executeThen(a, list[i + 1], if p2 then p2 else nil)
			end
		end
	end

	-- Check for uncaught exceptions
	if self._unconsumedException and self:_isReportableRejection(values) then
		task.defer(function()
			-- Yield to end of frame, giving control back to Roblox.
			-- This is the equivalent of giving something back to a task manager.
			if self._unconsumedException then
				local errOutput = self:_toHumanReadable(values[1])

				if ENABLE_TRACEBACK then
					warn(
						string.format("[Promise] - Uncaught exception in promise\n\n%q\n\n%s", errOutput, self._source)
					)
				else
					warn(string.format("[Promise] - Uncaught exception in promise: %q", errOutput))
				end
			end
		end)
	end
end

-- A rejection is only worth reporting if it carries information. Rejecting with no values at all
-- (what Destroy() and cancellation produce), with values that are all nil, or with a single empty
-- table (aggregators may reject with an empty results table) says nothing a warning could relay.
function Promise._isReportableRejection<T...>(_self: Promise<T...>, values: { n: number, [number]: any }): boolean
	if values.n == 1 and type(values[1]) == "table" and next(values[1]) == nil then
		return false
	end

	for index = 1, values.n do
		if values[index] ~= nil then
			return true
		end
	end

	return false
end

function Promise._toHumanReadable<T...>(_self: Promise<T...>, data: any): string
	if type(data) == "table" then
		-- A custom __tostring is the best human-readable form; only address-form tables
		-- ("table: 0x...") fall through to JSON encoding.
		local converted = tostring(data)
		if string.sub(converted, 1, 9) ~= "table: 0x" then
			return converted
		end

		local errOutput
		local ok = pcall(function()
			errOutput = HttpService:JSONEncode(data)
		end)
		if not ok then
			errOutput = tostring(data)
		end
		return errOutput
	else
		return tostring(data)
	end
end

--[=[
	Handles if/when promise is fulfilled/rejected. It takes up to two arguments, callback functions
	for the success and failure cases of the Promise. May return the same promise if certain behavior
	is met.

	:::info
	We do not comply with 2.2.4 (onFulfilled or onRejected must not be called until the execution context stack
	contains only platform code). This means promises may stack overflow, however, it also makes promises a lot cheaper
	:::

	If/when promise is rejected, all respective onRejected callbacks must execute in the order of their
	originating calls to then.

	If/when promise is fulfilled, all respective onFulfilled callbacks must execute in the order of their
	originating calls to then.

	@param onFulfilled function -- Called if/when fulfilled with parameters
	@param onRejected function -- Called if/when rejected with parameters
	@return Promise<T...>
]=]
function Promise.Then<T...>(
	self: Promise<T...>,
	onFulfilled: ((T...) -> ...any)?,
	onRejected: ((...any) -> ...any)?
): Promise<...any>
	if self._pendingExecuteList then
		-- Attaching any continuation delegates this promise's rejection to the returned
		-- child promise, which becomes the new carrier of the unconsumed exception. So the
		-- parent is consumed even without an onRejected here: a rejection flowing through a
		-- handler-less Then is forwarded, not dropped, and the warning surfaces only at the
		-- tail of the chain if nobody ever handles it.
		self._unconsumedException = false

		local promise: Promise<T...> = setmetatable({
			_pendingExecuteList = PENDING_EMPTY,
			_unconsumedException = true,
			_source = if ENABLE_TRACEBACK then debug.traceback("Promise.new()", 2) else "",
		}, Promise)
		local list = self._pendingExecuteList
		if list == PENDING_EMPTY then
			self._pendingExecuteList = { onFulfilled or false, onRejected or false, promise }
		else
			local n = #list
			list[n + 1] = onFulfilled or false
			list[n + 2] = onRejected or false
			list[n + 3] = promise
		end
		return promise
	else
		-- Already settled: _executeThen returns self when there is no matching handler, so
		-- self stays the carrier. Only an actual onRejected consumes the rejection here.
		if type(onRejected) == "function" then
			self._unconsumedException = false
		end

		return self:_executeThen(onFulfilled, onRejected, nil)
	end
end

--[=[
	Like then, but the value passed down the chain is the resolved value of the promise, not
	the value returned from onFulfilled or onRejected

	Will still yield for the result if a promise is returned, but will discard the result.

	@param onFulfilled function
	@param onRejected function
	@return Promise<T...> -- Returns self
]=]
function Promise.Tap<T...>(self: Promise<T...>, onFulfilled: ((T...) -> ())?, onRejected: ((...any) -> ())?): Promise<T...>
	-- Run immediately like then, but we return something safer!
	local result = self:Then(onFulfilled, onRejected)
	if result == self then
		return result
	end

	-- Most of the time we can just return the same
	-- promise. But sometimes we need to yield
	-- for the result to finish, and then resolve that result to a new result
	if result._fulfilled then
		return self
	elseif result._rejected then
		return self
	elseif result._pendingExecuteList then
		-- Definitely the most expensive case, might be able to make this better over time
		local function returnSelf()
			return self
		end

		return result:Then(returnSelf, returnSelf)
	else
		error("Bad result state")
	end
end

--[=[
	Executes upon pending stop

	@param func function
	@return Promise<T...>
]=]
function Promise.Finally<T...>(self: Promise<T...>, func: ((...any) -> ...any)?): Promise<T...>
	return self:Then(func, func)
end

--[=[
	Catch errors from the promise

	@param onRejected function
	@return Promise<T...>
]=]
function Promise.Catch<T...>(self: Promise<T...>, onRejected: ((...any) -> ...any)?): Promise<...any>
	return self:Then(nil, onRejected)
end

--[=[
	Rejects the current promise. Utility left for Maid task
]=]
function Promise.Destroy<T...>(self: Promise<T...>): ()
	self:_reject(EMPTY_PACKED_TUPLE)
end

--[=[
	Returns the results from the promise. Reading the outcome consumes a rejection — the caller has
	inspected it, so no uncaught-exception warning fires for it.

	:::warning
	This API surface will error if the promise is still pending.
	:::

	@return boolean -- true if resolved, false otherwise.
	@return any
]=]
function Promise.GetResults<T...>(self: Promise<T...>): (boolean, T...)
	local rejected = self._rejected
	if rejected then
		self._unconsumedException = false
		local n = rejected.n
		if n == 1 then
			return false, rejected[1]
		elseif n == 0 then
			return false
		end
		return false, table.unpack(rejected, 1, n)
	end
	local fulfilled = self._fulfilled
	if fulfilled then
		local n = fulfilled.n
		if n == 1 then
			return true, fulfilled[1]
		elseif n == 0 then
			return true
		end
		return true, table.unpack(fulfilled, 1, n)
	else
		error("Still pending")
	end
end

function Promise._getResolveReject<T...>(self: Promise<T...>): (Resolve<T...>, Reject)
	return function(...)
		self:Resolve(...)
	end, function(...)
		self:Reject(...)
	end
end

local function wrapThenResult(...: any): Promise<...any>
	local n = select("#", ...)
	if n == 0 then
		return _emptyFulfilledPromise
	elseif n == 1 then
		local first = select(1, ...) :: any
		local t = type(first)
		if t == "table" and first.ClassName == "Promise" then
			return first
		elseif t ~= "function" then
			return setmetatable({
				_fulfilled = { first, n = 1 },
				_unconsumedException = true,
				_source = if ENABLE_TRACEBACK then debug.traceback("Promise.new()", 2) else "",
			}, Promise) :: any
		end
	end

	local promise = Promise.new()
	-- Technically undefined behavior from A+, but we'll resolve to nil like ES6 promises
	promise:Resolve(...)
	return promise
end

--[=[
	@private

	@param onFulfilled function?
	@param onRejected function?
	@param promise2 Promise<T...>? -- May be nil. If it is, then we have the option to return self
	@return Promise
]=]
function Promise._executeThen<T...>(
	self: Promise<T...>,
	onFulfilled: any,
	onRejected: any,
	promise2: Promise<T...>?
): Promise<...any>
	local fulfilled = self._fulfilled
	if fulfilled then
		if type(onFulfilled) == "function" then
			local count = fulfilled.n
			-- If either onFulfilled or onRejected returns a value x, run
			-- the Promise Resolution Procedure [[Resolve]](promise2, x).
			if promise2 then
				if count == 0 then
					promise2:Resolve(onFulfilled())
				elseif count == 1 then
					promise2:Resolve(onFulfilled(fulfilled[1]))
				else
					promise2:Resolve(onFulfilled(table.unpack(fulfilled, 1, count)))
				end
				return promise2
			else
				if count == 0 then
					return wrapThenResult(onFulfilled())
				elseif count == 1 then
					return wrapThenResult(onFulfilled(fulfilled[1]))
				else
					return wrapThenResult(onFulfilled(table.unpack(fulfilled, 1, count)))
				end
			end
		else
			-- If onFulfilled is not a function, it must be ignored.
			-- If onFulfilled is not a function and promise1 is fulfilled,
			-- promise2 must be fulfilled with the same value as promise1.
			if promise2 then
				promise2:_fulfill(fulfilled)
				return promise2
			else
				return self
			end
		end
	end

	local rejected = self._rejected
	if rejected then
		if type(onRejected) == "function" then
			local count = rejected.n
			-- If either onFulfilled or onRejected returns a value x, run
			-- the Promise Resolution Procedure [[Resolve]](promise2, x).
			if promise2 then
				if count == 0 then
					promise2:Resolve(onRejected())
				elseif count == 1 then
					promise2:Resolve(onRejected(rejected[1]))
				else
					promise2:Resolve(onRejected(table.unpack(rejected, 1, count)))
				end
				return promise2
			else
				if count == 0 then
					return wrapThenResult(onRejected())
				elseif count == 1 then
					return wrapThenResult(onRejected(rejected[1]))
				else
					return wrapThenResult(onRejected(table.unpack(rejected, 1, count)))
				end
			end
		else
			-- If onRejected is not a function, it must be ignored.
			-- If onRejected is not a function and promise1 is rejected, promise2 must be
			-- rejected with the same reason as promise1.
			if promise2 then
				promise2:_reject(rejected)

				return promise2
			else
				return self
			end
		end
	else
		error("Internal error: still pending")
	end
end

-- Initialize promise values
_emptyFulfilledPromise = Promise.new()
_emptyFulfilledPromise:_fulfill(EMPTY_PACKED_TUPLE)

_emptyRejectedPromise = Promise.new()
_emptyRejectedPromise:_reject(EMPTY_PACKED_TUPLE)

return Promise
