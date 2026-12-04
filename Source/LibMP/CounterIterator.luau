--!strict
--!native
--!optimize 2

--[[
	The public CounterIterator class: a depth-first walk of the counter hierarchy from its
	roots (every parentless counter, or the configured RootCounterIds).

	Ports: mp_api/c_api_iterators.cpp (MpCounterIterator, MpCreateCounterIterator,
	MpDeleteCounterIterator, MpConfigureCounterIterator, MpStepCounterIterator,
	MpRewindCounterIterator, MpGetCounterIteratorState, MpGetCounterIteratorStackElement),
	the official wrapper's CounterIterator class.
]]

const Capture = require("./Capture")
const IteratorConfig = require("./IteratorConfig")
const Views = require("./Views")

const PublicStackDepth = 20
const StackDepthLimit = 2 ^ 31 - 1

const StateSize = 32
const StateStarted = 0
const StateFinished = 1
const StateCounterId = 4
const StateParentId = 8
const StateLevel = 12
const StateRelativeLevel = 16
const StateRootLevel = 20
const StateIndexInSiblings = 24
const StateIsLeaf = 28
const StateHierarchyChanged = 29
const StateStackIsOverflowed = 30

export type CounterIterator = {
	Capture: Capture.Capture?,
	Disposed: boolean,

	CustomConfig: boolean,
	ConfigApplied: boolean,
	RootCounterIds: { number }?,
	Roots: { number },
	CounterCount: number,

	StackIds: { number },
	StackFirstChild: { number },
	StackSibling: { number },
	StackIndex: { number },
	StackSize: number,
	CurrentRootIndex: number,
	BaseStackDepth: number,
	PrevLevel: number,

	State: buffer,
	PublicStack: { number },
}

type Class = { [string]: unknown }

const Class: Class = {}

const CounterView = { Buffer = buffer.create(0), Position = 0, Class = Views.CounterDesc }

const function LoadDesc(C: Capture.Capture, CounterId: number): boolean
	const Data, Position = Capture.CounterDesc(C, CounterId)

	if not Data then
		return false
	end

	CounterView.Buffer = Data
	CounterView.Position = Position

	return true
end

const function DescLinks(): (number, number, number)
	const Desc = Views.CounterDesc

	return Desc.Parent(CounterView) :: number, Desc.FirstChild(CounterView) :: number, Desc.Sibling(CounterView) :: number
end

const function Rewind(Self: CounterIterator)
	buffer.writeu8(Self.State, StateStarted, 0)
	buffer.writeu8(Self.State, StateFinished, 0)
end

const function Finish(Self: CounterIterator)
	Rewind(Self)
	buffer.writeu8(Self.State, StateFinished, 1)
end

const function Detach(Iterator: unknown)
	const Self = Iterator :: CounterIterator

	Rewind(Self)
	Self.Capture = nil
end

const function ResetState(Self: CounterIterator)
	Self.StackSize = 0
	Self.CurrentRootIndex = 0
	Self.BaseStackDepth = 0
	Self.PrevLevel = -1
	buffer.fill(Self.State, 0, 0)
end

const function PreprocessConfig(Self: CounterIterator, C: Capture.Capture)
	Self.Roots = {}

	if Self.CustomConfig then
		if const Roots = Self.RootCounterIds then
			if #Roots > 0 then
				Self.CounterCount = Capture.CounterIdsCount(C)
				Self.Roots = table.clone(Roots)

				return
			end
		end
	end

	const Ids = Capture.CounterIds(C)

	Self.CounterCount = Ids.Count

	for Index = 0, Ids.Count - 1 do
		const Id = Capture.IdAt(Ids, Index)

		if LoadDesc(C, Id) and Views.CounterDesc.Parent(CounterView) == 0 then
			table.insert(Self.Roots, Id)
		end
	end
end

const function ConfigureAndStart(Self: CounterIterator, C: Capture.Capture)
	ResetState(Self)

	if not Self.ConfigApplied then
		PreprocessConfig(Self, C)
		Self.ConfigApplied = true
	end
end

const function SetEntry(Self: CounterIterator, Level: number, CounterId: number, FirstChild: number, Sibling: number, IndexInSiblings: number)
	Self.StackIds[Level] = CounterId
	Self.StackFirstChild[Level] = FirstChild
	Self.StackSibling[Level] = Sibling
	Self.StackIndex[Level] = IndexInSiblings
end

const function PushToStack(Self: CounterIterator, CounterId: number, FirstChild: number, Sibling: number, IndexInSiblings: number): boolean
	if Self.StackSize >= Self.CounterCount or Self.StackSize >= StackDepthLimit then
		return false
	end

	Self.StackSize += 1
	SetEntry(Self, Self.StackSize, CounterId, FirstChild, Sibling, IndexInSiblings)

	return true
end

const function RebuildStackToParent(Self: CounterIterator, C: Capture.Capture, FirstParentId: number): boolean
	if FirstParentId == 0 then
		return true
	end

	const StartSize = Self.StackSize
	local ParentId = FirstParentId
	local Visited = 0

	repeat
		if Visited >= Self.CounterCount or Self.StackSize >= StackDepthLimit or not LoadDesc(C, ParentId) then
			Self.StackSize = StartSize

			return false
		end

		Self.StackSize += 1
		SetEntry(Self, Self.StackSize, ParentId, 0, 0, 0)
		Visited += 1
		ParentId = Views.CounterDesc.Parent(CounterView) :: number
	until ParentId == 0

	local Low = StartSize + 1
	local High = Self.StackSize

	while Low < High do
		const Ids = Self.StackIds

		Ids[Low], Ids[High] = Ids[High], Ids[Low]
		Low += 1
		High -= 1
	end

	return true
end

const function UpdatePublicState(Self: CounterIterator, CounterId: number, ParentId: number, FirstChild: number, FullStackUpdate: boolean)
	const State = Self.State
	const Depth = Self.StackSize
	const Level = Depth - 1
	const RelativeLevel = if Depth > Self.BaseStackDepth then Depth - Self.BaseStackDepth - 1 else 0
	const HierarchyChanged = Level ~= Self.PrevLevel

	Self.PrevLevel = Level

	buffer.writeu32(State, StateCounterId, CounterId)
	buffer.writeu32(State, StateParentId, ParentId)
	buffer.writeu32(State, StateLevel, math.max(Level, 0))
	buffer.writeu32(State, StateRelativeLevel, RelativeLevel)
	buffer.writeu32(State, StateIndexInSiblings, Self.StackIndex[Depth])
	buffer.writeu8(State, StateIsLeaf, if FirstChild == 0 then 1 else 0)
	buffer.writeu8(State, StateHierarchyChanged, if HierarchyChanged then 1 else 0)
	buffer.writeu8(State, StateStackIsOverflowed, if Depth > PublicStackDepth then 1 else 0)

	const First = if FullStackUpdate then 1 else Depth

	for Index = First, math.min(Depth, PublicStackDepth) do
		Self.PublicStack[Index] = Self.StackIds[Index]
	end
end

const function NextRoot(Self: CounterIterator, C: Capture.Capture): boolean
	const Roots = Self.Roots

	while Self.CurrentRootIndex < #Roots do
		const RootId = Roots[Self.CurrentRootIndex + 1]

		if not LoadDesc(C, RootId) then
			Self.CurrentRootIndex += 1

			continue
		end

		const ParentId, FirstChild, Sibling = DescLinks()

		Self.StackSize = 0

		if not RebuildStackToParent(Self, C, ParentId) then
			Self.CurrentRootIndex += 1

			continue
		end

		Self.BaseStackDepth = Self.StackSize
		buffer.writeu32(Self.State, StateRootLevel, Self.BaseStackDepth)

		if not PushToStack(Self, RootId, FirstChild, Sibling, 0) then
			Self.CurrentRootIndex += 1

			continue
		end

		UpdatePublicState(Self, RootId, ParentId, FirstChild, true)

		return true
	end

	return false
end

const function NextNode(Self: CounterIterator, C: Capture.Capture, CounterId: number, IndexInSiblings: number): boolean
	if CounterId == 0 or not LoadDesc(C, CounterId) then
		return false
	end

	const ParentId, FirstChild, Sibling = DescLinks()

	if not PushToStack(Self, CounterId, FirstChild, Sibling, IndexInSiblings) then
		return false
	end

	UpdatePublicState(Self, CounterId, ParentId, FirstChild, false)

	return true
end

const function StepTraversal(Self: CounterIterator, C: Capture.Capture): boolean
	if buffer.readu8(Self.State, StateStarted) == 0 then
		ConfigureAndStart(Self, C)

		if NextRoot(Self, C) then
			buffer.writeu8(Self.State, StateStarted, 1)

			return true
		end

		Finish(Self)

		return false
	end

	if NextNode(Self, C, Self.StackFirstChild[Self.StackSize], 0) then
		return true
	end

	while Self.StackSize > Self.BaseStackDepth do
		const Sibling = Self.StackSibling[Self.StackSize]
		const IndexInSiblings = Self.StackIndex[Self.StackSize]

		Self.StackSize -= 1

		if Self.StackSize == Self.BaseStackDepth then
			break
		end

		if NextNode(Self, C, Sibling, IndexInSiblings + 1) then
			return true
		end
	end

	Self.CurrentRootIndex += 1

	if NextRoot(Self, C) then
		return true
	end

	Finish(Self)

	return false
end

const function New(C: Capture.Capture): CounterIterator
	Capture.CheckSync(C)

	const Self = (table.clone(Class) :: unknown) :: CounterIterator

	Self.Capture = C
	Self.Disposed = false
	Self.CustomConfig = false
	Self.ConfigApplied = false
	Self.RootCounterIds = nil
	Self.Roots = {}
	Self.CounterCount = 0
	Self.StackIds = {}
	Self.StackFirstChild = {}
	Self.StackSibling = {}
	Self.StackIndex = {}
	Self.StackSize = 0
	Self.CurrentRootIndex = 0
	Self.BaseStackDepth = 0
	Self.PrevLevel = -1
	Self.State = buffer.create(StateSize)
	Self.PublicStack = table.create(PublicStackDepth, 0)
	C.Iterators[Self] = Detach

	return Self
end

const function SyncCheck(Self: CounterIterator)
	if const C = Self.Capture then
		Capture.CheckSync(C)
	end
end

-- from libmp_api.luau:CounterIterator.new
function Class.new(Session: { CreateCounterIterator: (unknown) -> CounterIterator }): CounterIterator
	return Session:CreateCounterIterator()
end

function Class.Dispose(Self: CounterIterator)
	if Self.Disposed then
		return
	end

	if const C = Self.Capture then
		Capture.CheckSync(C)
		C.Iterators[Self] = nil
	end

	Self.Disposed = true
	Self.Capture = nil
end

function Class.Configure(Self: CounterIterator, Config: { [string]: unknown })
	const RootCounterIds = IteratorConfig.Ids("RootCounterIds", Config.RootCounterIds)

	if Self.Disposed then
		return
	end

	Self.RootCounterIds = RootCounterIds

	if const C = Self.Capture then
		Capture.CheckSync(C)
		Self.CustomConfig = true
		Self.ConfigApplied = false
		Rewind(Self)
	end
end

function Class.Step(Self: CounterIterator): boolean
	if Self.Disposed then
		return false
	end

	if const C = Self.Capture then
		Capture.CheckSync(C)

		return StepTraversal(Self, C)
	end

	return false
end

function Class.Rewind(Self: CounterIterator)
	if Self.Disposed then
		return
	end

	SyncCheck(Self)
	Rewind(Self)
end

function Class.GetState(Self: CounterIterator): Views.View?
	if Self.Disposed then
		return nil
	end

	SyncCheck(Self)

	return Views.New(Views.CounterIteratorState, Self.State, 0)
end

function Class.GetStackElement(Self: CounterIterator, StackLevel: number): number
	if Self.Disposed then
		return 0
	end

	SyncCheck(Self)

	if StackLevel < 0 or StackLevel >= PublicStackDepth then
		return 0
	end

	return Self.PublicStack[StackLevel + 1]
end

return {
	Class = Class,
	New = New,
}
