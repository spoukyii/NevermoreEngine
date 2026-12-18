--!strict
--[=[
	Utility methods involving maids and tasks.
	@class MaidTaskUtils
]=]

--[=[
	An object that can have the method :Destroy() called on it
	@type Destructable Instance | { Destroy: function }
	@within MaidTaskUtils
]=]
export type Destructable = any

--[=[
	An object that can be cleaned up
	@type MaidTask function | thread | Destructable | RBXScriptConnection
	@within MaidTaskUtils
]=]
export type MaidTask = (() -> ()) | Instance | thread | Destructable | RBXScriptConnection | nil

local MaidTaskUtils = {}

--[=[
	Returns whether a task is a valid job.

	@param job any
	@return boolean
]=]
function MaidTaskUtils.isValidTask(job: any): boolean
	local jobType = type(job)
	if jobType == "function" or jobType == "thread" then
		return true
	elseif jobType == "table" then
		return type(job.Destroy) == "function"
	elseif jobType == "userdata" then
		local rbxType = typeof(job)
		return rbxType == "RBXScriptConnection" or rbxType == "Instance"
	end

	return false
end

--[=[
	Executes the task as requested.

	@param job MaidTask -- Task to execute
]=]
function MaidTaskUtils.doTask(job: MaidTask): ()
	local jobType = type(job)
	if jobType == "function" then
		(job :: any)()
	elseif jobType == "table" then
		if type((job :: any).Destroy) == "function" then
			(job :: any):Destroy()
		end
	elseif jobType == "thread" then
		local cancelled
		if coroutine.running() ~= job then
			cancelled = pcall(task.cancel, job)
		end

		if not cancelled then
			task.defer(task.cancel, job)
		end
	elseif jobType == "userdata" then
		local rbxType = typeof(job)
		if rbxType == "Instance" then
			(job :: any):Destroy()
		elseif rbxType == "RBXScriptConnection" then
			(job :: any):Disconnect()
		else
			error(string.format("[MaidTaskUtils.doTask] - Bad job of type %q", rbxType))
		end
	else
		error(string.format("[MaidTaskUtils.doTask] - Bad job of type %q", typeof(job)))
	end
end

--[=[
	Executes the task delayed after some time.

	```lua
	-- delays cleanup by 5 seconds
	maid:GiveTask(MaidTaskUtils.delayed(5, gui))
	```

	@param time number -- Time in seconds
	@param job MaidTask -- Job to delay execution
	@return () -> () -- function that will execute the job delayed
]=]
function MaidTaskUtils.delayed(time: number, job: MaidTask): () -> ()
	assert(type(time) == "number", "Bad time")
	assert(MaidTaskUtils.isValidTask(job), "Bad job")

	return function(): ()
		task.delay(time, MaidTaskUtils.doTask, job)
	end
end

return MaidTaskUtils
