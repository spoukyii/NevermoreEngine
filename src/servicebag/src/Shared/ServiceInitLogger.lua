--!strict
--[=[
	@class ServiceInitLogger
]=]

local EPSILON = 1e-6

local ServiceInitLogger = {}
ServiceInitLogger.ClassName = "ServiceInitLogger"
ServiceInitLogger.__index = ServiceInitLogger

type LogEntry = {
	name: string,
	children: { LogEntry },
	indent: number,
	timeUsed: number?,
	internalTimeUsed: number?,
	descendantCount: number?,
}

export type ServiceInitLogger = typeof(setmetatable(
	{} :: {
		_action: string,
		_rootNode: LogEntry,
		_stack: { LogEntry },
		_totalTimeUsed: number,
		_initIndent: number,
		_totalServices: number,
	},
	{} :: typeof({ __index = ServiceInitLogger })
))

function ServiceInitLogger.new(action: string): ServiceInitLogger
	local self = setmetatable({}, ServiceInitLogger)

	assert(type(action) == "string", "Bad action")

	self._action = action
	self._rootNode = {
		name = "ROOT",
		children = {},
		indent = 0,
	} :: LogEntry
	self._stack = { self._rootNode }
	self._totalTimeUsed = 0
	self._initIndent = 0
	self._totalServices = 0

	return self
end

function ServiceInitLogger.StartInitClock(self: ServiceInitLogger, serviceName: string)
	assert(type(serviceName) == "string", "serviceName")

	local startTime: number = os.clock()

	local initialIndent: number = self._initIndent
	local initialTotalTimeUsed: number = self._totalTimeUsed
	local initialTotalServices: number = self._totalServices

	self._initIndent = initialIndent + 1
	self._totalServices = self._totalServices + 1

	local parent: LogEntry = self._stack[#self._stack]
	local entry: LogEntry = {
		name = serviceName,
		children = {},
		indent = initialIndent,
	}
	parent.children[#parent.children + 1] = entry
	local stack = self._stack
	stack[#stack + 1] = entry

	return function()
		local top = #stack
		if stack[top] == entry then
			stack[top] = nil
		else
			for i = top - 1, 1, -1 do
				if stack[i] == entry then
					table.remove(stack, i)
					break
				end
			end
		end

		local timeUsed = (os.clock() - startTime)
		local otherServiceTime = self._totalTimeUsed - initialTotalTimeUsed
		local internalTimeUsed = timeUsed - otherServiceTime

		self._totalTimeUsed = self._totalTimeUsed + internalTimeUsed
		self._initIndent = self._initIndent - 1

		entry.timeUsed = timeUsed
		entry.internalTimeUsed = internalTimeUsed
		entry.descendantCount = self._totalServices - initialTotalServices - 1
	end
end

local function formatEntry(action: string, node: LogEntry): string
	local prefix = string.rep("  ", node.indent)
	local internalTimeUsed = node.internalTimeUsed
	local timeUsed = node.timeUsed
	if internalTimeUsed == nil or timeUsed == nil then
		return string.format("%s%sService is not loaded", prefix, node.name)
	elseif math.abs(internalTimeUsed - timeUsed) <= EPSILON then
		return string.format("%sService %s %s in %0.2f ms", prefix, node.name, action, 1000 * internalTimeUsed)
	else
		return string.format(
			"%sService %s %s in %0.2f ms (%0.2f ms total for %d descendants)",
			prefix,
			node.name,
			action,
			1000 * internalTimeUsed,
			1000 * timeUsed,
			node.descendantCount or 0
		)
	end
end

function ServiceInitLogger.Print(self: ServiceInitLogger)
	local action = self._action
	local function recurse(node: LogEntry)
		print(formatEntry(action, node))
		for _, childNode in node.children do
			recurse(childNode)
		end
	end

	for _, child in self._rootNode.children do
		recurse(child)
	end
end

return ServiceInitLogger
