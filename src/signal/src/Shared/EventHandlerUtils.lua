--!strict
--[=[
	Utility methods to fire an event in a free thread, reusing threads

	@class EventHandlerUtils
]=]

local EventHandlerUtils = {}

-- The currently idle thread to run the next handler on
local freeThreads = setmetatable({} :: { [string]: thread }, { __mode = "kv" })

-- Separate call frame so handler arguments ("...") are popped from the coroutine
-- stack before the runner loops back to coroutine.yield() and rests in freeThreads.
local function callHandler<T...>(fn: (T...) -> (), ...: T...): ()
	fn(...)
end

-- Coroutine runner keyed by memoryCategory. Both memoryCategory and selfThread are
-- invariant for the lifetime of the thread, so EventHandlerUtils.fire only has to
-- forward (callback, ...) across task.spawn / coroutine.yield.
local function initializeThread(memoryCategory: string): ()
	if memoryCategory == "" then
		debug.setmemorycategory("signal_unknown")
	else
		debug.setmemorycategory(memoryCategory)
	end

	local selfThread = coroutine.running()
	while true do
		callHandler(coroutine.yield())
		freeThreads[memoryCategory] = selfThread
	end
end

-- Function which acquires the currently idle handler runner thread, runs the
-- function fn on it, and then releases the thread, returning it to being the
-- currently idle one.
-- If there was a currently idle runner thread already, that's okay, that old
-- one will just get thrown and eventually GCed.
function EventHandlerUtils._fireEvent<T...>(memoryCategory: string, fn: (T...) -> (), ...: T...): ()
	local acquiredRunnerThread = freeThreads[memoryCategory]
	freeThreads[memoryCategory] = nil
	fn(...)
	freeThreads[memoryCategory] = acquiredRunnerThread
end

EventHandlerUtils._initializeThread = initializeThread

--[=[
	Safely fires an event in the given memory category we're in
]=]
function EventHandlerUtils.fire<T...>(memoryCategory: string, callback: (T...) -> (), ...: T...): ()
	assert(type(memoryCategory) == "string", "Bad memoryCategory")
	assert(type(callback) == "function", "Bad callback")

	local thread = freeThreads[memoryCategory]
	if thread then
		freeThreads[memoryCategory] = nil
	else
		thread = coroutine.create(initializeThread)
		coroutine.resume(thread, memoryCategory)
	end

	task.spawn(thread, callback, ...)
end

return EventHandlerUtils
