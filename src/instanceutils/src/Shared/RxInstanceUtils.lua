--!strict
--[=[
	Utility functions to observe the state of Roblox. This is a very powerful way to query
	Roblox's state.

	:::tip
	Use RxInstanceUtils to program streaming enabled games, and make it easy to debug. This API surface
	lets you use Roblox as a source-of-truth which is very valuable.
	:::

	@class RxInstanceUtils
]=]

local require = require(script.Parent.loader).load(script)

local Brio = require("Brio")
local Maid = require("Maid")
local Observable = require("Observable")
local Rx = require("Rx")
local Symbol = require("Symbol")

local UNSET_VALUE = Symbol.named("unsetValue")

local RxInstanceUtils = {}

--[=[
	Observes an instance's property

	@param instance Instance
	@param propertyName string
	@return Observable<T>
]=]
function RxInstanceUtils.observeProperty(instance: Instance, propertyName: string): Observable.Observable<any>
	assert(typeof(instance) == "Instance", "'instance' should be of type Instance")
	assert(type(propertyName) == "string", "'propertyName' should be of type string")

	return Observable.new(function(sub)
		local connection = instance:GetPropertyChangedSignal(propertyName):Connect(function()
			sub:Fire((instance :: any)[propertyName], instance)
		end)
		sub:Fire((instance :: any)[propertyName], instance)

		return connection
	end)
end

--[=[
	Observes an instance's ancestry

	@param instance Instance
	@return Observable<Instance>
]=]
function RxInstanceUtils.observeAncestry(instance: Instance): Observable.Observable<Instance>
	local startWithParent = Rx.start(function()
		return instance, instance.Parent
	end)

	return startWithParent(Rx.fromSignal(instance.AncestryChanged)) :: any
end

--[=[
	Observes an instance's ancestry with a brio

	@param instance Instance
	@param className string
	@return Observable<Brio<Instance>>
]=]
function RxInstanceUtils.observeFirstAncestorBrio(
	instance: Instance,
	className: string
): Observable.Observable<Brio.Brio<Instance>>
	assert(typeof(instance) == "Instance", "Bad instance")
	assert(type(className) == "string", "Bad className")

	return Observable.new(function(sub)
		local lastFound: Instance? = nil
		local currentBrio: any = nil
		local function handleAncestryChanged()
			local found = instance:FindFirstAncestorWhichIsA(className)

			if found then
				if found ~= lastFound then
					lastFound = found
					local brio = Brio.new(found)
					local prev = currentBrio
					currentBrio = brio
					if prev then
						prev:Kill()
					end
					sub:Fire(brio)
				end
			elseif lastFound then
				lastFound = nil
				local prev = currentBrio
				currentBrio = nil
				if prev then
					prev:Kill()
				end
			end
		end

		local conn = instance.AncestryChanged:Connect(handleAncestryChanged)
		handleAncestryChanged()

		return function()
			conn:Disconnect()
			local prev = currentBrio
			if prev then
				currentBrio = nil
				prev:Kill()
			end
		end
	end) :: any
end

--[=[
	Observes the parent of the instance as long as it exists. This is very common when
	initializing parent interfaces or other behaviors using binders.

	@param instance Instance
	@return Observable<Brio<Instance>>
]=]
function RxInstanceUtils.observeParentBrio(instance: Instance): Observable.Observable<Brio.Brio<Instance>>
	return RxInstanceUtils.observePropertyBrio(instance, "Parent", function(parent)
		return parent ~= nil
	end) :: any
end

--[=[
	Observes an instance's ancestry

	@param instance Instance
	@param className string
	@return Observable<Instance?>
]=]
function RxInstanceUtils.observeFirstAncestor(instance: Instance, className: string): Observable.Observable<Instance?>
	assert(typeof(instance) == "Instance", "Bad instance")
	assert(type(className) == "string", "Bad className")

	return Observable.new(function(sub)
		local lastFound = UNSET_VALUE
		local function handleAncestryChanged()
			local found = instance:FindFirstAncestorWhichIsA(className)
			if found ~= lastFound then
				lastFound = found
				sub:Fire(found)
			end
		end

		local connection = instance.AncestryChanged:Connect(handleAncestryChanged)
		handleAncestryChanged()

		return connection
	end)
end

--[=[
	Returns a brio of the property value

	@param instance Instance
	@param propertyName string
	@param predicate ((value: T) -> boolean)? -- Optional filter
	@return Observable<Brio<T>>
]=]
function RxInstanceUtils.observePropertyBrio(
	instance: Instance,
	propertyName: string,
	predicate: Rx.Predicate<any>?
): Observable.Observable<Brio.Brio<any>>
	assert(typeof(instance) == "Instance", "Bad instance")
	assert(type(propertyName) == "string", "Bad propertyName")
	assert(type(predicate) == "function" or predicate == nil, "Bad predicate")

	return Observable.new(function(sub)
		local lastValue = UNSET_VALUE
		local lastBrio: any = nil

		local function handlePropertyChanged()
			local propertyValue = (instance :: any)[propertyName]

			-- Deferred events can cause multiple values to be queued at once
			-- but we operate at this post-deferred layer, so lets only output
			-- reflected values.
			if lastValue ~= propertyValue then
				lastValue = propertyValue

				if not predicate or predicate(propertyValue) then
					local brio = Brio.new((instance :: any)[propertyName])
					local prev = lastBrio
					lastBrio = brio
					if prev then
						prev:Kill()
					end

					-- The above line can cause us to be overwritten so make sure before firing.
					if lastBrio == brio then
						sub:Fire(brio)
					end
				else
					local prev = lastBrio
					if prev then
						lastBrio = nil
						prev:Kill()
					end
				end
			end
		end

		local conn = instance:GetPropertyChangedSignal(propertyName):Connect(handlePropertyChanged)
		handlePropertyChanged()

		return function()
			conn:Disconnect()
			local prev = lastBrio
			if prev then
				lastBrio = nil
				prev:Kill()
			end
		end
	end) :: any
end

function RxInstanceUtils._toPredicate(className: string | Rx.Predicate<Instance>): Rx.Predicate<Instance>
	if type(className) == "string" then
		return function(instance: Instance)
			return instance:IsA(className)
		end
	else
		return className
	end
end

--[=[
	Observes the last child with a specific name.
]=]
function RxInstanceUtils.observeLastNamedChildBrio(
	parent: Instance,
	className: string | Rx.Predicate<Instance>,
	name: string
): Observable.Observable<Brio.Brio<Instance>>
	assert(typeof(parent) == "Instance", "Bad parent")
	local isStringClass = type(className) == "string"
	assert(isStringClass or type(className) == "function", "Bad className")
	assert(type(name) == "string", "Bad name")

	local predicate: Rx.Predicate<Instance>? = if isStringClass then nil else className :: Rx.Predicate<Instance>
	local classNameStr: string = if isStringClass then className :: string else ""

	return Observable.new(function(sub)
		local nameConns: { [Instance]: RBXScriptConnection }? = nil
		local singleMatch: Instance? = nil
		local validChildren: { [Instance]: true }? = nil
		local lastEmittedChild: any = UNSET_VALUE
		local lastBrio: any = nil

		local function emit(current: Instance?)
			if current == lastEmittedChild then
				return
			end

			lastEmittedChild = current
			if current ~= nil then
				local brio = Brio.new(current)
				local prev = lastBrio
				lastBrio = brio
				if prev then
					prev:Kill()
				end
				sub:Fire(brio)
			else
				local prev = lastBrio
				if prev then
					lastBrio = nil
					prev:Kill()
				end
			end
		end

		local function addMatch(child: Instance)
			if validChildren then
				validChildren[child] = true
				emit(next(validChildren))
			elseif singleMatch == nil or singleMatch == child then
				singleMatch = child
				emit(child)
			else
				validChildren = {
					[singleMatch] = true,
					[child] = true,
				}
				singleMatch = nil
				emit(next(validChildren))
			end
		end

		local function removeMatch(child: Instance)
			if validChildren then
				validChildren[child] = nil
				if lastEmittedChild == child then
					emit(next(validChildren))
				end
			elseif singleMatch == child then
				singleMatch = nil
				if lastEmittedChild == child then
					emit(nil)
				end
			end
		end

		local function handleChild(child: Instance)
			if predicate then
				if not predicate(child) then
					return
				end
			elseif not child:IsA(classNameStr) then
				return
			end

			local conn = child:GetPropertyChangedSignal("Name"):Connect(function()
				if child.Name == name then
					addMatch(child)
				else
					removeMatch(child)
				end
			end)
			if not nameConns then
				nameConns = { [child] = conn }
			else
				local prev = nameConns[child]
				if prev then
					prev:Disconnect()
				end
				nameConns[child] = conn
			end

			if child.Name == name then
				addMatch(child)
			end
		end

		local addedConn = parent.ChildAdded:Connect(handleChild)
		local removedConn = parent.ChildRemoved:Connect(function(child)
			if nameConns then
				local conn = nameConns[child]
				if conn then
					nameConns[child] = nil
					conn:Disconnect()
				end
			end
			removeMatch(child)
		end)

		for _, child in parent:GetChildren() do
			handleChild(child)
		end

		return function()
			addedConn:Disconnect()
			removedConn:Disconnect()
			if nameConns then
				local conns = nameConns
				nameConns = nil
				for _, conn in conns do
					conn:Disconnect()
				end
			end
			local prev = lastBrio
			if prev then
				lastBrio = nil
				prev:Kill()
			end
		end
	end) :: any
end

--[=[
	Observes the children with a specific name.
]=]
function RxInstanceUtils.observeChildrenOfNameBrio(
	parent: Instance,
	className: string | Rx.Predicate<Instance>,
	name: string
): Observable.Observable<Brio.Brio<Instance>>
	assert(typeof(parent) == "Instance", "Bad parent")
	assert(type(className) == "string" or type(className) == "function", "Bad className")
	assert(type(name) == "string", "Bad name")

	local predicate = RxInstanceUtils._toPredicate(className)

	return Observable.new(function(sub)
		local topMaid = Maid.new()

		local function handleChild(child: Instance)
			if not predicate(child) then
				return
			end

			local maid = Maid.new()

			local function handleNameChanged()
				if child.Name == name then
					local brio = Brio.new(child)
					maid._brio = brio

					sub:Fire(brio)
				else
					maid._brio = nil
				end
			end

			topMaid[child] = maid

			maid:GiveTask(child:GetPropertyChangedSignal("Name"):Connect(handleNameChanged))
			handleNameChanged()
		end

		topMaid:GiveTask(parent.ChildAdded:Connect(handleChild))
		topMaid:GiveTask(parent.ChildRemoved:Connect(function(child)
			topMaid[child] = nil
		end))

		for _, child in parent:GetChildren() do
			handleChild(child)
		end

		return topMaid
	end) :: any
end

--[=[
	Observes all children of a specific class
]=]
function RxInstanceUtils.observeChildrenOfClassBrio(
	parent: Instance,
	className: string
): Observable.Observable<Brio.Brio<Instance>>
	assert(typeof(parent) == "Instance", "Bad parent")
	assert(type(className) == "string", "Bad className")

	return RxInstanceUtils.observeChildrenBrio(parent, function(child)
		return child:IsA(className)
	end)
end

--[=[
	Observes all children

	@param parent Instance
	@param predicate ((value: Instance) -> boolean)? -- Optional filter
	@return Observable<Brio<Instance>>
]=]
function RxInstanceUtils.observeChildrenBrio(
	parent: Instance,
	predicate: Rx.Predicate<Instance>?
): Observable.Observable<Brio.Brio<Instance>>
	assert(typeof(parent) == "Instance", "Bad parent")
	assert(type(predicate) == "function" or predicate == nil, "Bad predicate")

	return Observable.new(function(sub)
		local brios: { [Instance]: any }? = nil

		local function handleChild(child: Instance)
			if not predicate or predicate(child) then
				local value = Brio.new(child)
				if not brios then
					brios = { [child] = value }
				else
					local prev = brios[child]
					brios[child] = value
					if prev then
						prev:Kill()
					end
				end
				sub:Fire(value)
			end
		end

		local addedConn = parent.ChildAdded:Connect(handleChild)
		local removedConn = parent.ChildRemoved:Connect(function(child)
			if brios then
				local prev = brios[child]
				if prev then
					brios[child] = nil
					prev:Kill()
				end
			end
		end)

		for _, child in parent:GetChildren() do
			handleChild(child)
		end

		return function()
			addedConn:Disconnect()
			removedConn:Disconnect()
			if brios then
				local map = brios
				brios = nil
				for _, brio in map do
					brio:Kill()
				end
			end
		end
	end) :: any
end

--[=[
	Observes all descendants that match a predicate

	@param parent Instance
	@param predicate ((value: Instance) -> boolean)? -- Optional filter
	@return Observable<Instance, boolean>
]=]
function RxInstanceUtils.observeDescendants(
	parent: Instance,
	predicate: Rx.Predicate<Instance>?
): Observable.Observable<Instance, boolean>
	assert(typeof(parent) == "Instance", "Bad parent")
	assert(type(predicate) == "function" or predicate == nil, "Bad predicate")

	return Observable.new(function(sub)
		local maid = Maid.new()
		local added = {}

		local function handleDescendant(child)
			if not predicate or predicate(child) then
				added[child] = true
				sub:Fire(child, true)
			end
		end

		maid:GiveTask(parent.DescendantAdded:Connect(handleDescendant))
		maid:GiveTask(parent.DescendantRemoving:Connect(function(child)
			if added[child] then
				added[child] = nil
				sub:Fire(child, false)
			end
		end))

		for _, descendant in parent:GetDescendants() do
			handleDescendant(descendant)
		end

		return maid
	end) :: any
end

--[=[
	Observes all descendants that match a predicate as a brio

	@param parent Instance
	@param predicate ((value: Instance) -> boolean)? -- Optional filter
	@return Observable<Brio<Instance>>
]=]
function RxInstanceUtils.observeDescendantsBrio(
	parent: Instance,
	predicate: Rx.Predicate<Instance>?
): Observable.Observable<Brio.Brio<Instance>>
	assert(typeof(parent) == "Instance", "Bad parent")
	assert(type(predicate) == "function" or predicate == nil, "Bad predicate")

	return Observable.new(function(sub)
		local maid = Maid.new()

		local function handleDescendant(descendant)
			if not predicate or predicate(descendant) then
				local value = Brio.new(descendant)
				maid[descendant] = value
				sub:Fire(value)
			end
		end

		maid:GiveTask(parent.DescendantAdded:Connect(handleDescendant))
		maid:GiveTask(parent.DescendantRemoving:Connect(function(descendant)
			maid[descendant] = nil
		end))

		for _, descendant in parent:GetDescendants() do
			handleDescendant(descendant)
		end

		return maid
	end) :: any
end

--[=[
	Observes all descendants and self that match a predicate as a brio

	@param parent Instance
	@param predicate ((value: Instance) -> boolean)? -- Optional filter
	@return Observable<Brio<Instance>>
]=]
function RxInstanceUtils.observeDescendantsAndSelfBrio(
	parent: Instance,
	predicate: Rx.Predicate<Instance>?
): Observable.Observable<Brio.Brio<Instance>>
	assert(typeof(parent) == "Instance", "Bad parent")
	assert(type(predicate) == "function" or predicate == nil, "Bad predicate")

	return Observable.new(function(sub)
		local maid = Maid.new()

		if not predicate or predicate(parent) then
			local value = Brio.new(parent)
			maid[parent] = value
			sub:Fire(value)
		end

		maid:GiveTask(RxInstanceUtils.observeDescendantsBrio(parent, predicate):Subscribe(sub:GetFireFailComplete()))

		return maid
	end) :: any
end

--[=[
	Observes all descendants of a specific class

	@param parent Instance
	@param className string
	@return Observable<Instance>
]=]
function RxInstanceUtils.observeDescendantsOfClassBrio(
	parent: Instance,
	className: string
): Observable.Observable<Brio.Brio<Instance>>
	assert(typeof(parent) == "Instance", "Bad parent")
	assert(type(className) == "string", "Bad className")

	return RxInstanceUtils.observeDescendantsBrio(parent, function(child: Instance)
		return child:IsA(className)
	end)
end

return RxInstanceUtils
