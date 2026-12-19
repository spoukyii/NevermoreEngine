--!strict
--[=[
	Utility methods for promise
	@class PromiseUtils
]=]

local require = require(script.Parent.loader).load(script)

local Promise = require("Promise")
local Signal = require("Signal")

local PromiseUtils = {}

local function resolveEmpty(resolve)
	resolve()
end

local function invertFulfilled(...)
	return Promise.rejected(...)
end

local function invertRejected(...)
	return Promise.resolved(...)
end

local function invertResults(ok: boolean, ...: any): Promise.Promise<...any>
	if ok then
		return Promise.rejected(...)
	else
		return Promise.resolved(...)
	end
end

--[=[
	Settles with the first of the given promises to settle, resolving if it resolved or rejecting if
	it rejected. Also available as [PromiseUtils.race].

	@param promises { Promise<T...> }
	@return Promise<T...> -- Promise that settles with the first result
]=]
function PromiseUtils.any<T...>(promises: { Promise.Promise<T...> }): Promise.Promise<T...>
	local returnPromise = Promise.new()

	local function resolve(...)
		returnPromise:Resolve(...)
	end

	local function reject(...)
		returnPromise:Reject(...)
	end

	for _, promise: any in promises do
		promise:Then(resolve, reject)
	end

	return returnPromise
end

--[=[
	Alias for [PromiseUtils.any]. Settles with the first of the given promises to settle, resolving
	if it resolved or rejecting if it rejected.

	@function race
	@within PromiseUtils
	@param promises { Promise<T...> }
	@return Promise<T...>
]=]
PromiseUtils.race = PromiseUtils.any

--[=[
	Returns a promise that will resolve after the set amount of seconds

	@param seconds number
	@return Promise
]=]
function PromiseUtils.delayed(seconds: number): Promise.Promise<()>
	assert(type(seconds) == "number", "Bad seconds")

	return Promise.delay(seconds, resolveEmpty)
end

--[=[
	Executes all promises. If any fails, the result will be rejected. However, it yields until
	every promise is complete.

	:::warning
	Passing in a spare array (i.e. {nil, promise}) will result in undefined behavior here.
	:::

	@param promises { Promise<T> }
	@return Promise<T>
]=]
function PromiseUtils.all<T>(promises: { Promise.Promise<T> }): Promise.Promise<...T>
	local count = #promises
	if count == 0 then
		return Promise.resolved()
	elseif count == 1 then
		return promises[1]
	end

	local remainingCount = 0
	local returnPromise: Promise.Promise<...T>? = nil
	local results = table.create(count)
	local allFulfilled = true
	local loopDone = false

	local function synchronize(index: number, isFulfilled: boolean)
		return function(value)
			allFulfilled = allFulfilled and isFulfilled
			results[index] = value
			remainingCount -= 1
			if remainingCount == 0 and loopDone then
				if allFulfilled then
					(returnPromise :: any):Resolve(table.unpack(results, 1, count))
				else
					(returnPromise :: any):Reject(table.unpack(results, 1, count))
				end
			end
		end
	end

	for index = 1, count do
		local promise: any = promises[index]
		if promise:IsPending() then
			if not returnPromise then
				returnPromise = Promise.new()
			end
			remainingCount += 1
			promise:Then(synchronize(index, true), synchronize(index, false))
		else
			local ok, value = promise:GetResults()
			allFulfilled = allFulfilled and ok
			results[index] = value
		end
	end

	loopDone = true
	if remainingCount == 0 then
		if returnPromise then
			if allFulfilled then
				(returnPromise :: any):Resolve(table.unpack(results, 1, count))
			else
				(returnPromise :: any):Reject(table.unpack(results, 1, count))
			end
			return returnPromise
		elseif allFulfilled then
			return Promise.resolved(table.unpack(results, 1, count))
		else
			return Promise.rejected(table.unpack(results, 1, count))
		end
	end

	return returnPromise :: Promise.Promise<...T>
end

--[=[
	Keeps on trying promises until one of them succeeds, or reports
	the last failure.

	@param promises { Promise<T> }
]=]
function PromiseUtils.firstSuccessOrLastFailure<T...>(promises: { Promise.Promise<T...> }): Promise.Promise<T...>
	local count = #promises
	if count == 0 then
		return Promise.resolved()
	elseif count == 1 then
		return promises[1]
	end

	local remainingCount: number = count
	local returnPromise: Promise.Promise<T...> = Promise.new()

	local function onFulfilled(...)
		remainingCount -= 1
		return returnPromise:Resolve(...)
	end

	local function onRejected(...)
		remainingCount -= 1
		if remainingCount == 0 then
			return returnPromise:Reject(...)
		end
		return
	end

	for index = 1, count do
		local promise: any = promises[index]
		promise:Then(onFulfilled, onRejected)
	end

	return returnPromise
end

--[=[
	Combines the result of promises together

	On failure, rejects with the results table when any input rejected with a value (the
	error is stored under that input's key). When every failing input rejected with no
	values (i.e. was cancelled), rejects with no values so the cancellation stays a
	cancellation instead of becoming a valued rejection of partial results.

	@param stateTable any
	@return Promise<any>
]=]
function PromiseUtils.combine(stateTable: any): Promise.Promise<any>
	assert(type(stateTable) == "table", "Bad stateTable")

	local sawPromise = false
	local remainingCount = 0
	local allFulfilled = true
	local sawRejectionValue = false
	local results = {}
	local pendingKeys: { any }? = nil

	local function recordSettled(key: any, ok: boolean, value: any, ...)
		allFulfilled = allFulfilled and ok
		if not ok and (value ~= nil or select("#", ...) > 0) then
			sawRejectionValue = true
		end
		results[key] = value
	end

	for key, value in stateTable do
		if Promise.isPromise(value) then
			sawPromise = true
			if (value :: any):IsPending() then
				remainingCount += 1
				if not pendingKeys then
					pendingKeys = { key }
				else
					pendingKeys[#pendingKeys + 1] = key
				end
			else
				recordSettled(key, (value :: any):GetResults())
			end
		else
			results[key] = value
		end
	end

	if not sawPromise then
		return Promise.resolved(stateTable)
	end

	if remainingCount == 0 then
		if allFulfilled then
			return Promise.resolved(results)
		elseif sawRejectionValue then
			return Promise.rejected(results)
		else
			return Promise.rejected()
		end
	end

	local returnPromise = Promise.new()
	local loopDone = false

	local function synchronize(key, isFulfilled)
		return function(value, ...)
			recordSettled(key, isFulfilled, value, ...)
			remainingCount -= 1

			if remainingCount == 0 and loopDone then
				if allFulfilled then
					returnPromise:Resolve(results)
				elseif sawRejectionValue then
					returnPromise:Reject(results)
				else
					returnPromise:Reject()
				end
			end
		end
	end

	for _, key in pendingKeys :: { any } do
		stateTable[key]:Then(synchronize(key, true), synchronize(key, false))
	end

	loopDone = true
	if remainingCount == 0 then
		if allFulfilled then
			returnPromise:Resolve(results)
		elseif sawRejectionValue then
			returnPromise:Reject(results)
		else
			returnPromise:Reject()
		end
	end

	return returnPromise
end

--[=[
	Inverts the result of a promise, turning a resolved promise
	into a rejected one, and a rejected one into a resolved one.

	@param promise Promise<T>
	@return Promise<T>
]=]
function PromiseUtils.invert<T...>(promise: Promise.Promise<T...>): Promise.Promise<T...>
	if promise:IsPending() then
		return promise:Then(invertFulfilled, invertRejected)
	else
		return invertResults(promise:GetResults())
	end
end

--[=[
	Creates a promise from a signal

	@param signal Signal<T>
	@return Promise<T>
]=]
function PromiseUtils.fromSignal<T...>(signal: Signal.Signal<T...>): Promise.Promise<T...>
	local promise = Promise.new()
	local conn: Signal.Connection<T...>?

	promise:Finally(function()
		if conn then
			conn:Disconnect()
		end
		conn = nil
	end)

	conn = signal:Connect(function(...)
		promise:Resolve(...)
	end)

	return promise
end

--[=[
	Creates a new promise from the given promise that will
	reject after the given `timeoutTime`

	@param timeoutTime number
	@param fromPromise Promise<T>
	@return Promise<T>
]=]
function PromiseUtils.timeout<T...>(timeoutTime: number, fromPromise: Promise.Promise<T...>): Promise.Promise<T...>
	assert(type(timeoutTime) == "number", "Bad timeoutTime")
	assert(fromPromise, "Bad fromPromise")

	if not fromPromise:IsPending() then
		return fromPromise
	end

	local promise = Promise.new()

	promise:Resolve(fromPromise)

	task.delay(timeoutTime, function()
		promise:Reject()
	end)

	return promise
end

return PromiseUtils
