--!strict
--[=[
	Subscriptions are used in the callback for an [Observable](/api/Observable). Standard usage
	is as follows.

	```lua
	-- Constucts an observable which will emit a, b, c via a subscription
	Observable.new(function(sub)
		sub:Fire("a")
		sub:Fire("b")
		sub:Fire("c")
		sub:Complete() -- ends stream
	end)
	```
	@class Subscription
]=]

local require = require(script.Parent.loader).load(script)

local MaidTaskUtils = require("MaidTaskUtils")

local ENABLE_STACK_TRACING = false

local Subscription = {}
Subscription.ClassName = "Subscription"
Subscription.__index = Subscription

export type SubscriptionState = "pending" | "failed" | "complete" | "cancelled"

export type FireCallback<T...> = (T...) -> ()
export type CompleteCallback = () -> ()
export type FailCallback = (...any) -> ()

export type Subscription<T...> = typeof(setmetatable(
	{} :: {
		_state: SubscriptionState,
		_cleanupTask: MaidTaskUtils.MaidTask?,
		_fireCallback: FireCallback<T...>?,
		_failCallback: FailCallback?,
		_completeCallback: CompleteCallback?,
		_forwardSub: Subscription<...any>?,
		_fireCountAfterDeath: number?,
		_source: string?,
		_observableSource: string?,
	},
	{} :: typeof({ __index = Subscription })
))

export type SubscriptionStateTypes = {
	PENDING: "pending",
	FAILED: "failed",
	COMPLETE: "complete",
	CANCELLED: "cancelled",
}

local STATE_PENDING: SubscriptionState = "pending"
local STATE_FAILED: SubscriptionState = "failed"
local STATE_COMPLETE: SubscriptionState = "complete"
local STATE_CANCELLED: SubscriptionState = "cancelled"

local function runCleanupTask(cleanupTask: any)
	local taskType = type(cleanupTask)
	if taskType == "function" then
		cleanupTask()
	elseif taskType == "table" then
		local destroy = cleanupTask.Destroy
		if type(destroy) == "function" then
			destroy(cleanupTask)
		end
	elseif MaidTaskUtils.isValidTask(cleanupTask) then
		MaidTaskUtils.doTask(cleanupTask)
	end
end

--[=[
	Constructs a new Subscription

	@param fireCallback function?
	@param failCallback function?
	@param completeCallback function?
	@param observableSource string?
	@return Subscription
]=]
function Subscription.new<T...>(
	fireCallback: FireCallback<T...>?,
	failCallback: FailCallback?,
	completeCallback: CompleteCallback?,
	observableSource: string?
): Subscription<T...>
	assert(type(fireCallback) == "function" or fireCallback == nil, "Bad fireCallback")
	assert(type(failCallback) == "function" or failCallback == nil, "Bad failCallback")
	assert(type(completeCallback) == "function" or completeCallback == nil, "Bad completeCallback")

	return setmetatable({
		_state = STATE_PENDING,
		_source = if ENABLE_STACK_TRACING then debug.traceback("Subscription.new()", 3) else nil,
		_observableSource = observableSource,
		_fireCallback = fireCallback,
		_failCallback = failCallback,
		_completeCallback = completeCallback,
	}, Subscription)
end

--[=[
	Constructs a child subscription whose Fail/Complete signals forward directly to `forwardSub`,
	avoiding allocating the two wrapper closures from `GetFailComplete()` on operator pipelines.

	@private
]=]
function Subscription._newForward<T...>(
	fireCallback: FireCallback<T...>?,
	forwardSub: Subscription<...any>,
	observableSource: string?
): Subscription<T...>
	return setmetatable({
		_state = STATE_PENDING,
		_source = if ENABLE_STACK_TRACING then debug.traceback("Subscription.new()", 3) else nil,
		_observableSource = observableSource,
		_fireCallback = fireCallback,
		_forwardSub = forwardSub,
	}, Subscription)
end

--[=[
	Fires the subscription

	@param ... any
]=]
function Subscription.Fire<T...>(self: Subscription<T...>, ...: T...)
	local state = self._state
	if state == STATE_PENDING then
		local fireCallback = self._fireCallback
		if fireCallback then
			fireCallback(...)
		end
	elseif state == STATE_CANCELLED then
		if self._fireCountAfterDeath then
			self._fireCountAfterDeath += 1
		else
			self._fireCountAfterDeath = 1
		end

		if self._fireCountAfterDeath > 1 then
			warn(
				debug.traceback(
					string.format(
						"Subscription:Fire(%s) called %d times after death. Be sure to disconnect all events.",
						(tostring :: any)(...),
						self._fireCountAfterDeath or -1
					),
					2
				)
			)

			if ENABLE_STACK_TRACING then
				print(self._observableSource)
				print(self._source)
			end
		end
	end
end

--[=[
	Fails the subscription, preventing anything else from emitting.
	@param ... any
]=]
function Subscription.Fail<T...>(self: Subscription<T...>, ...: any)
	if self._state ~= STATE_PENDING then
		return
	end

	self._state = STATE_FAILED

	local failCallback = self._failCallback
	if failCallback then
		failCallback(...)
	elseif self._forwardSub then
		self._forwardSub:Fail(...)
	end

	self:_doCleanup()
end

--[=[
	Returns a tuple of fire, fail and complete functions which
	can be chained into the the next subscription.

	```lua
	return function(source)
		return Observable.new(function(sub)
			sub:Fire("hi")

			return source:Subscribe(sub:GetFireFailComplete())
		end)
	end
	```

	@return function
	@return function
	@return function
]=]
function Subscription.GetFireFailComplete<T...>(
	self: Subscription<T...>
): (FireCallback<T...>, FailCallback, CompleteCallback)
	return function(...: T...)
		self:Fire(...)
	end, function(...)
		self:Fail(...)
	end, function(...)
		self:Complete(...)
	end
end

--[=[
	Returns a tuple of fail and complete functions which
	can be chained into the the next subscription.

	```lua
	return function(source)
		return Observable.new(function(sub)
			return source:Subscribe(function(result)
				sub:Fire(tostring(result))
			end, sub:GetFailComplete()) -- Reuse is easy here!
		end)
	end
	```

	@return function
	@return function
]=]
function Subscription.GetFailComplete<T...>(self: Subscription<T...>): (FailCallback, CompleteCallback)
	return function(...)
		self:Fail(...)
	end, function(...)
		self:Complete(...)
	end
end

--[=[
	Completes the subscription, preventing anything else from being
	emitted.

	@param ... any
]=]
function Subscription.Complete<T...>(self: Subscription<T...>, ...)
	if self._state ~= STATE_PENDING then
		return
	end

	self._state = STATE_COMPLETE
	local completeCallback = self._completeCallback
	if completeCallback then
		completeCallback(...)
	elseif self._forwardSub then
		self._forwardSub:Complete(...)
	end

	self:_doCleanup()
end

--[=[
	Returns whether the subscription is pending.
	@return boolean
]=]
function Subscription.IsPending<T...>(self: Subscription<T...>): boolean
	return self._state == STATE_PENDING
end

function Subscription._assignCleanup<T...>(self: Subscription<T...>, cleanupTask: MaidTaskUtils.MaidTask?)
	assert(self._cleanupTask == nil, "Already have _cleanupTask")

	if cleanupTask == nil then
		return
	end

	local taskType = type(cleanupTask)
	local isValid = taskType == "function"
		or (taskType == "table" and (getmetatable(cleanupTask :: any) == Subscription or type(
			(cleanupTask :: any).Destroy
		) == "function"))
		or MaidTaskUtils.isValidTask(cleanupTask)

	if isValid then
		if self._state ~= STATE_PENDING then
			runCleanupTask(cleanupTask)
			return
		end

		self._cleanupTask = cleanupTask
	else
		error("Bad cleanup cleanupTask")
	end
end

function Subscription._doCleanup<T...>(self: Subscription<T...>)
	local cleanupTask = self._cleanupTask
	if cleanupTask then
		self._cleanupTask = nil

		-- The validity can change
		runCleanupTask(cleanupTask)
	end

	self._fireCallback = nil
	self._failCallback = nil
	self._completeCallback = nil
	self._forwardSub = nil
end

--[=[
	Cleans up the subscription

	:::tip
	This will be invoked by the Observable automatically, and should not
	be called within the usage of a subscription.
	:::
]=]
function Subscription.Destroy<T...>(self: Subscription<T...>)
	if self._state == STATE_PENDING then
		self._state = STATE_CANCELLED
	end

	self:_doCleanup()
end

--[=[
	Alias for [Subscription.Destroy].

	@method Disconnect
	@within Subscription
]=]
Subscription.Disconnect = Subscription.Destroy

return Subscription
