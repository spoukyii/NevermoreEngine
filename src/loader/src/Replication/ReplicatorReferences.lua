--!strict
--[=[
	Handles mapping of references to the new value.

	@class ReplicatorReferences
]=]

local ReplicatorReferences = {}
ReplicatorReferences.ClassName = "ReplicatorReferences"
ReplicatorReferences.__index = ReplicatorReferences

export type ListenerCallback = (Instance?) -> ()

type ListenerNode = {
	callback: ListenerCallback,
	prev: ListenerNode?,
	next: ListenerNode?,
	active: boolean,
}

type ListenerList = {
	head: ListenerNode?,
	tail: ListenerNode?,
}

export type ReplicatorReferences = typeof(setmetatable(
	{} :: {
		_lookup: { [Instance]: Instance },
		_listeners: { [Instance]: ListenerList },
	},
	{} :: typeof({ __index = ReplicatorReferences })
))

function ReplicatorReferences.new(): ReplicatorReferences
	local self = setmetatable({}, ReplicatorReferences)

	self._lookup = {}
	self._listeners = {} --[orig] = { callback }

	return self
end

--[=[
	Returns true if the argument is a replicator references

	@param replicatorReferences any?
	@return boolean
]=]
function ReplicatorReferences.isReplicatorReferences(replicatorReferences: any): boolean
	return type(replicatorReferences) == "table" and getmetatable(replicatorReferences :: any) == ReplicatorReferences
end

function ReplicatorReferences.SetReference(self: ReplicatorReferences, orig: Instance, replicated: Instance)
	assert(typeof(orig) == "Instance", "Bad orig")
	assert(typeof(replicated) == "Instance", "Bad replicated")

	if self._lookup[orig] ~= replicated then
		self._lookup[orig] = replicated
		local list = self._listeners[orig]
		if list then
			self:_fireSubs(list, replicated)
		end
	end
end

function ReplicatorReferences.UnsetReference(self: ReplicatorReferences, orig: Instance, replicated: Instance)
	assert(typeof(orig) == "Instance", "Bad orig")
	assert(typeof(replicated) == "Instance", "Bad replicated")

	if self._lookup[orig] == replicated then
		self._lookup[orig] = nil
		local list = self._listeners[orig]
		if list then
			self:_fireSubs(list, nil)
		end
	end
end

function ReplicatorReferences.GetReference(self: ReplicatorReferences, orig: Instance): Instance?
	return self._lookup[orig]
end

function ReplicatorReferences._fireSubs(_self: ReplicatorReferences, list: ListenerList, newValue: Instance?)
	local node = list.head
	while node do
		local nextNode = node.next
		if node.active then
			task.spawn(node.callback, newValue)
		end
		node = if node.active then node.next else nextNode
	end
end

--[=[
	Observes when a reference changes. Discount Rx observable since we're
	the loader and don't want a whole copy of Rx.

	@param orig Instance
	@param callback function
	@return () -> () -- Call to disconnect
]=]
function ReplicatorReferences.ObserveReferenceChanged(
	self: ReplicatorReferences,
	orig: Instance,
	callback: ListenerCallback
): () -> ()
	assert(typeof(orig) == "Instance", "Bad orig")
	assert(type(callback) == "function", "Bad callback")

	-- register in O(1) using an intrusive doubly-linked list so unregister is also O(1)
	local list = self._listeners[orig]
	if not list then
		list = { head = nil, tail = nil }
		self._listeners[orig] = list
	end

	local tail = list.tail
	local node: ListenerNode = {
		callback = callback,
		prev = tail,
		next = nil,
		active = true,
	}
	if tail then
		tail.next = node
	else
		list.head = node
	end
	list.tail = node

	task.spawn(callback, self._lookup[orig])

	-- Unregister
	return function()
		if not node.active then
			return
		end
		node.active = false

		local prevNode = node.prev
		local nextNode = node.next
		if prevNode then
			prevNode.next = nextNode
		else
			list.head = nextNode
		end
		if nextNode then
			nextNode.prev = prevNode
		else
			list.tail = prevNode
		end
		node.prev = nil
		node.next = nil

		if list.head == nil and self._listeners[orig] == list then
			self._listeners[orig] = nil
		end
	end
end

return ReplicatorReferences
