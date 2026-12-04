--!strict
--!optimize 2

--[[
	Public array handles returned by Session:Get*: ScalarArray (ids), StructArray (tracks,
	segments, u64 samples, label regions) and CounterSampleArray.

	Ports: the official wrapper's ArrayBase, ScalarArray, StructArray and CounterSampleArray,
	mp_api/c_api.cpp (MpGetArraySize, element accessors).
]]

const Capture = require("./Capture")
const Views = require("./Views")

export type Owner = {
	Capture: Capture.Capture?,
}

export type Element = (Capture.Capture, Capture.Array?, number) -> Views.View?

export type Handle = {
	Owner: Owner,
	Records: Capture.Array?,
	Element: Element,
}

type Class = { [string]: (Handle, ...number) -> ...unknown }

const ScalarArray: Class = {}
const StructArray: Class = {}
const CounterSampleArray: Class = {}

const function NoElement(): Views.View?
	return nil
end

const function New(Class: Class, Owner: Owner, Records: Capture.Array?, Element: Element): Handle
	const Self = (table.clone(Class) :: unknown) :: Handle

	Self.Owner = Owner
	Self.Records = Records
	Self.Element = Element

	return Self
end

const function Dispose(Self: Handle)
	Self.Records = nil
end

const function Size(Self: Handle): number
	return if Self.Records then (Self.Records :: Capture.Array).Count else 0
end

const function ScalarGet(Self: Handle, Index: number): number
	return Capture.IdAt(Self.Records, Index)
end

const function ScalarFetchAll(Self: Handle): { number }
	const Count = Size(Self)
	const Result = table.create(Count) :: { number }

	for Index = 0, Count - 1 do
		Result[Index + 1] = Capture.IdAt(Self.Records, Index)
	end

	return Result
end

const function StructGet(Self: Handle, Index: number): Views.View?
	const Live = Self.Owner.Capture

	if not Live then
		return nil
	end

	return Self.Element(Live, Self.Records, Index)
end

const function StructFetch(Self: Handle, Index: number): { [string]: unknown }?
	return Views.Unpack(StructGet(Self, Index))
end

const function StructFetchAll(Self: Handle): { { [string]: unknown }? }
	const Count = Size(Self)
	const Result = table.create(Count) :: { { [string]: unknown }? }

	for Index = 0, Count - 1 do
		Result[Index + 1] = Views.Unpack(StructGet(Self, Index))
	end

	return Result
end

const function SampleFetch(Self: Handle, Index: number): { [string]: unknown }?
	const Live = Self.Owner.Capture

	if not Live then
		return nil
	end

	return Capture.CounterSampleTable(Live, Self.Records, Index)
end

const function SampleFetchAll(Self: Handle): { { [string]: unknown }? }
	const Count = Size(Self)
	const Result = table.create(Count) :: { { [string]: unknown }? }

	for Index = 0, Count - 1 do
		Result[Index + 1] = SampleFetch(Self, Index)
	end

	return Result
end

const function Scalars(Owner: Owner, Records: Capture.Array?): Handle
	return New(ScalarArray, Owner, Records, NoElement)
end

const function Structs(Owner: Owner, Records: Capture.Array?, Element: Element): Handle
	return New(StructArray, Owner, Records, Element)
end

const function CounterSamples(Owner: Owner, Records: Capture.Array?): Handle
	return New(CounterSampleArray, Owner, Records, Capture.CounterSampleAt)
end

ScalarArray.Dispose = Dispose
ScalarArray.Size = Size
ScalarArray.Get = ScalarGet
ScalarArray.Fetch = ScalarGet
ScalarArray.FetchAll = ScalarFetchAll

StructArray.Dispose = Dispose
StructArray.Size = Size
StructArray.Get = StructGet
StructArray.Fetch = StructFetch
StructArray.FetchAll = StructFetchAll

CounterSampleArray.Dispose = Dispose
CounterSampleArray.Size = Size
CounterSampleArray.Get = StructGet
CounterSampleArray.Fetch = SampleFetch
CounterSampleArray.FetchAll = SampleFetchAll

function CounterSampleArray.GetSampleByFrameId(Self: Handle, FrameId: number): Views.View?
	const Live = Self.Owner.Capture

	if not Live then
		return nil
	end

	return Capture.CounterSampleByFrameId(Live, Self.Records, FrameId)
end

function CounterSampleArray.FetchSampleByFrameId(Self: Handle, FrameId: number): { [string]: unknown }?
	const Live = Self.Owner.Capture

	if not Live or not Self.Records then
		return nil
	end

	const Index = Capture.CounterSampleIndexByFrameId(Self.Records :: Capture.Array, FrameId)

	return if Index then Capture.CounterSampleTable(Live, Self.Records, Index) else nil
end

function CounterSampleArray.GetLastSample(Self: Handle): Views.View?
	const Live = Self.Owner.Capture

	if not Live or not Self.Records then
		return nil
	end

	return Capture.CounterSampleAt(Live, Self.Records, (Self.Records :: Capture.Array).Count - 1)
end

function CounterSampleArray.FetchLastSample(Self: Handle): { [string]: unknown }?
	const Live = Self.Owner.Capture

	if not Live or not Self.Records then
		return nil
	end

	return Capture.CounterSampleTable(Live, Self.Records, (Self.Records :: Capture.Array).Count - 1)
end

for _, Class in { ScalarArray, StructArray, CounterSampleArray } do
	const Slots = (Class :: unknown) :: { [string]: unknown }

	Slots.Owner = false
	Slots.Records = false
	Slots.Element = false
end

return {
	Scalars = Scalars,
	Structs = Structs,
	CounterSamples = CounterSamples,
	ScalarFetchAll = ScalarFetchAll,
	StructFetchAll = StructFetchAll,
	SampleFetchAll = SampleFetchAll,
}
