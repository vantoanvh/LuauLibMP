--!strict
--!native
--!optimize 2

--[[
	Read-only views of the FlatBuffers tables and structs LibMP returns, with the getter
	methods of the official generated types (LibMpTypes), and Unpack, which turns a view into
	the plain table the Fetch* methods return.

	Ports: mp_api/flatbuffer_types/mp_types.fbs (layouts), the official wrapper's wrapTable,
	wrapStruct and Unpack, flatbuffers_compat.luau (table, string and vector access).
]]

const U32Range = 2 ^ 32

const StructU8 = 1
const StructU32 = 2
const StructI32 = 3
const StructU64 = 4
const StructBool = 5
const StructF32 = 6
const StructF64 = 7
const StructNested = 8
const TableU8 = 9
const TableU32 = 10
const TableU64 = 11
const TableBool = 12
const TableString = 13
const TableStructs = 14

export type View = {
	Buffer: buffer,
	Position: number,
	Class: Class,
}

export type Accessor = (View, number?) -> unknown

export type Class = { [string]: Accessor }

type Field = {
	Name: string,
	Kind: number,
	Offset: number,
	Element: Class?,
	Stride: number,
}

type Schema = {
	Names: { string },
	Kinds: { number },
	Offsets: { number },
	Elements: { Class | false },
	Strides: { number },
	Template: { [string]: unknown },
}

const Schemas: { [Class]: Schema } = {}

const function TableField(Self: View, Slot: number): number
	const Data = Self.Buffer
	const Position = Self.Position
	const VTable = Position - buffer.readi32(Data, Position)

	if Slot >= buffer.readu16(Data, VTable) then
		return 0
	end

	const Offset = buffer.readu16(Data, VTable + Slot)

	return if Offset == 0 then 0 else Position + Offset
end

const function TableVector(Self: View, Slot: number): (number, number)
	const Position = TableField(Self, Slot)

	if Position == 0 then
		return 0, 0
	end

	const VectorPosition = Position + buffer.readu32(Self.Buffer, Position)

	return VectorPosition + 4, buffer.readu32(Self.Buffer, VectorPosition)
end

const function New(Class: Class, Data: buffer, Position: number): View
	const Self = (table.clone(Class) :: unknown) :: View

	Self.Buffer = Data
	Self.Position = Position
	Self.Class = Class

	return Self
end

const function UnpackData(Class: Class, Data: buffer, Position: number): { [string]: unknown }
	const Schema = Schemas[Class]
	const Result = table.clone(Schema.Template)
	const Names = Schema.Names
	const Kinds = Schema.Kinds
	const Offsets = Schema.Offsets
	local VTable = 0
	local VTableSize = 0

	if Kinds[1] >= TableU8 then
		VTable = Position - buffer.readi32(Data, Position)
		VTableSize = buffer.readu16(Data, VTable)
	end

	for Index = 1, #Names do
		const Kind = Kinds[Index]
		const Offset = Offsets[Index]

		if Kind >= TableU8 then
			local At = 0

			if Offset < VTableSize then
				const Relative = buffer.readu16(Data, VTable + Offset)

				if Relative ~= 0 then
					At = Position + Relative
				end
			end

			if Kind == TableU32 then
				Result[Names[Index]] = if At == 0 then 0 else buffer.readu32(Data, At)
			elseif Kind == TableString then
				if At == 0 then
					Result[Names[Index]] = nil
				else
					const StringPosition = At + buffer.readu32(Data, At)

					Result[Names[Index]] = buffer.readstring(Data, StringPosition + 4, buffer.readu32(Data, StringPosition))
				end
			elseif Kind == TableBool then
				Result[Names[Index]] = At ~= 0 and buffer.readu8(Data, At) ~= 0
			elseif Kind == TableU8 then
				Result[Names[Index]] = if At == 0 then 0 else buffer.readu8(Data, At)
			elseif Kind == TableU64 then
				Result[Names[Index]] = if At == 0 then 0 else buffer.readu32(Data, At) + buffer.readu32(Data, At + 4) * U32Range
			else
				local Length = 0
				local First = 0

				if At ~= 0 then
					const VectorPosition = At + buffer.readu32(Data, At)

					First = VectorPosition + 4
					Length = buffer.readu32(Data, VectorPosition)
				end

				const Element = Schema.Elements[Index] :: Class
				const Stride = Schema.Strides[Index]
				const List = table.create(Length)

				for Item = 1, Length do
					List[Item] = UnpackData(Element, Data, First + (Item - 1) * Stride)
				end

				Result[Names[Index]] = List
			end
		else
			const At = Position + Offset

			if Kind == StructU32 then
				Result[Names[Index]] = buffer.readu32(Data, At)
			elseif Kind == StructU64 then
				Result[Names[Index]] = buffer.readu32(Data, At) + buffer.readu32(Data, At + 4) * U32Range
			elseif Kind == StructBool then
				Result[Names[Index]] = buffer.readu8(Data, At) ~= 0
			elseif Kind == StructU8 then
				Result[Names[Index]] = buffer.readu8(Data, At)
			elseif Kind == StructI32 then
				Result[Names[Index]] = buffer.readi32(Data, At)
			elseif Kind == StructF32 then
				Result[Names[Index]] = buffer.readf32(Data, At)
			elseif Kind == StructF64 then
				Result[Names[Index]] = buffer.readf64(Data, At)
			else
				Result[Names[Index]] = UnpackData(Schema.Elements[Index] :: Class, Data, At)
			end
		end
	end

	return Result
end

const function Unpack(Self: View?): { [string]: unknown }?
	if not Self then
		return nil
	end

	return UnpackData(Self.Class, Self.Buffer, Self.Position)
end

const function Getter(Field: Field): Accessor
	const Kind = Field.Kind
	const Offset = Field.Offset

	if Kind == StructU8 then
		return function(Self: View): number
			return buffer.readu8(Self.Buffer, Self.Position + Offset)
		end
	elseif Kind == StructU32 then
		return function(Self: View): number
			return buffer.readu32(Self.Buffer, Self.Position + Offset)
		end
	elseif Kind == StructI32 then
		return function(Self: View): number
			return buffer.readi32(Self.Buffer, Self.Position + Offset)
		end
	elseif Kind == StructU64 then
		return function(Self: View): number
			const At = Self.Position + Offset

			return buffer.readu32(Self.Buffer, At) + buffer.readu32(Self.Buffer, At + 4) * U32Range
		end
	elseif Kind == StructBool then
		return function(Self: View): boolean
			return buffer.readu8(Self.Buffer, Self.Position + Offset) ~= 0
		end
	elseif Kind == StructF32 then
		return function(Self: View): number
			return buffer.readf32(Self.Buffer, Self.Position + Offset)
		end
	elseif Kind == StructF64 then
		return function(Self: View): number
			return buffer.readf64(Self.Buffer, Self.Position + Offset)
		end
	elseif Kind == StructNested then
		const Element = Field.Element :: Class

		return function(Self: View): View
			return New(Element, Self.Buffer, Self.Position + Offset)
		end
	elseif Kind == TableU8 then
		return function(Self: View): number
			const At = TableField(Self, Offset)

			return if At == 0 then 0 else buffer.readu8(Self.Buffer, At)
		end
	elseif Kind == TableU32 then
		return function(Self: View): number
			const At = TableField(Self, Offset)

			return if At == 0 then 0 else buffer.readu32(Self.Buffer, At)
		end
	elseif Kind == TableU64 then
		return function(Self: View): number
			const At = TableField(Self, Offset)

			return if At == 0 then 0 else buffer.readu32(Self.Buffer, At) + buffer.readu32(Self.Buffer, At + 4) * U32Range
		end
	elseif Kind == TableBool then
		return function(Self: View): boolean
			const At = TableField(Self, Offset)

			return At ~= 0 and buffer.readu8(Self.Buffer, At) ~= 0
		end
	elseif Kind == TableString then
		return function(Self: View): string?
			const At = TableField(Self, Offset)

			if At == 0 then
				return nil
			end

			const StringPosition = At + buffer.readu32(Self.Buffer, At)

			return buffer.readstring(Self.Buffer, StringPosition + 4, buffer.readu32(Self.Buffer, StringPosition))
		end
	end

	const Element = Field.Element :: Class
	const Stride = Field.Stride

	return function(Self: View, Index: number?): View?
		const First = TableVector(Self, Offset)

		if First == 0 then
			return nil
		end

		return New(Element, Self.Buffer, First + ((Index :: number) - 1) * Stride)
	end
end

const function VectorLength(Offset: number): Accessor
	return function(Self: View): number
		const First, Length = TableVector(Self, Offset)

		return if First == 0 then 0 else Length
	end
end

const function F(Name: string, Kind: number, Offset: number, Element: Class?, Stride: number?): Field
	return { Name = Name, Kind = Kind, Offset = Offset, Element = Element, Stride = Stride or 0 }
end

const function Define(Fields: { Field }): Class
	const Class: Class = {}
	const Schema = {
		Names = {} :: { string },
		Kinds = {} :: { number },
		Offsets = {} :: { number },
		Elements = {} :: { Class | false },
		Strides = {} :: { number },
		Template = {} :: { [string]: unknown },
	}

	for Index, Field in Fields do
		Class[Field.Name] = Getter(Field)

		if Field.Kind == TableStructs then
			Class[`{Field.Name}Length`] = VectorLength(Field.Offset)
		end

		Schema.Names[Index] = Field.Name
		Schema.Kinds[Index] = Field.Kind
		Schema.Offsets[Index] = Field.Offset
		Schema.Elements[Index] = Field.Element or false
		Schema.Strides[Index] = Field.Stride
		Schema.Template[Field.Name] = false
	end

	const Slots = (Class :: unknown) :: { [string]: unknown }

	Slots.Buffer = false
	Slots.Position = 0
	Slots.Class = false
	Schemas[Class] = Schema

	return Class
end

const function CustomDataFields(): { Field }
	const Fields: { Field } = {}

	for Index = 0, 15 do
		Fields[Index + 1] = F(`B{Index}`, StructU8, Index)
	end

	return Fields
end

const ThreadLogDescr = Define({
	F("ThreadId", StructU32, 0),
	F("LogEntriesNum", StructU32, 4),
	F("LogStartLocator", StructU64, 8),
	F("IsRemoved", StructBool, 16),
})

const CustomData16b = Define(CustomDataFields())

const GlobalDesc = Define({
	F("TickToMsCpu", StructF32, 0),
	F("TickToMsGpu", StructF32, 4),
})

const GeneralInfo = Define({
	F("PlatformInfoJson", TableString, 4),
})

const GroupDesc = Define({
	F("GroupId", TableU32, 4),
	F("GroupName", TableString, 6),
	F("Color", TableU32, 8),
	F("IsGpu", TableBool, 10),
})

const TimerDesc = Define({
	F("TimerId", TableU32, 4),
	F("TimerName", TableString, 6),
	F("GroupId", TableU32, 8),
	F("Color", TableU32, 10),
	F("IsUserTimer", TableBool, 12),
})

const CounterDesc = Define({
	F("CounterId", TableU32, 4),
	F("CounterName", TableString, 6),
	F("Parent", TableU32, 8),
	F("Sibling", TableU32, 10),
	F("FirstChild", TableU32, 12),
	F("Level", TableU8, 14),
})

const ThreadDesc = Define({
	F("ThreadId", TableU32, 4),
	F("ThreadName", TableString, 6),
	F("BufferSize", TableU32, 8),
	F("IsGpu", TableBool, 10),
})

const FrameDesc = Define({
	F("FrameId", TableU32, 4),
	F("FrameAbsoluteId", TableU32, 6),
	F("TickStartCpu", TableU64, 8),
	F("TickEndCpu", TableU64, 10),
	F("TickStartGpu", TableU64, 12),
	F("TickEndGpu", TableU64, 14),
	F("LabelOffsetMin", TableU64, 16),
	F("LabelOffsetMax", TableU64, 18),
	F("IsPaused", TableBool, 20),
	F("IsIncomplete", TableBool, 22),
	F("ThreadLogs", TableStructs, 24, ThreadLogDescr, 24),
})

const LabelBufferRegion = Define({
	F("StartOffset", StructU64, 0),
	F("EndOffset", StructU64, 8),
	F("BufferStartLocator", StructU64, 16),
})

const CounterSample = Define({
	F("FrameId", StructU32, 0),
	F("Value", StructF64, 8),
})

const U64Sample = Define({
	F("FrameId", StructU32, 0),
	F("Value", StructU64, 8),
})

const TrackDesc = Define({
	F("TimestampStart", StructU64, 0),
	F("TimestampStop", StructU64, 8),
	F("AppType", StructU8, 16),
})

const SegmentDesc = Define({
	F("TimestampStart", StructU64, 0),
	F("TimestampStop", StructU64, 8),
	F("FrameIdBegin", StructU32, 16),
	F("FrameIdEnd", StructU32, 20),
	F("FrameAbsoluteIdBegin", StructU32, 24),
	F("Markers", StructU32, 28),
})

const LogIteratorThreadStackState = Define({
	F("Depth", StructU32, 0),
	F("DepthAbsolute", StructI32, 4),
	F("DepthAbsoluteMin", StructI32, 8),
	F("IsUnderflowed", StructBool, 12),
	F("IsOverflowed", StructBool, 13),
	F("WasOverflowed", StructBool, 14),
})

const LogIteratorState = Define({
	F("Started", StructBool, 0),
	F("Finished", StructBool, 1),
	F("ThreadStackDepth", StructU32, 4),
	F("ThreadStackIsUnderflowed", StructBool, 8),
	F("ThreadStackIsOverflowed", StructBool, 9),
	F("ThreadStackWasOverflowed", StructBool, 10),
	F("ThreadPrevTimestamp", StructU64, 16),
	F("FrameId", StructU32, 24),
	F("FrameAbsoluteId", StructU32, 28),
	F("FrameDescLocator", StructU64, 32),
	F("ThreadId", StructU32, 40),
	F("IsGpuThread", StructBool, 44),
	F("IsFrameStitching", StructBool, 45),
	F("FrameChanged", StructBool, 46),
	F("ThreadChanged", StructBool, 47),
	F("EntryLocator", StructU64, 48),
	F("TimerId", StructU32, 56),
	F("Timestamp", StructU64, 64),
	F("TimestampGpu", StructU64, 72),
	F("EntryTypeRaw", StructU32, 80),
	F("EventType", StructU32, 84),
	F("IsUnknown", StructBool, 88),
	F("IsEnter", StructBool, 89),
	F("IsExit", StructBool, 90),
	F("IsLabel", StructBool, 91),
	F("IsEvent", StructBool, 92),
	F("IsThreadFrameEnd", StructBool, 93),
	F("IsFrameBoundary", StructBool, 94),
})

const LogIteratorThreadStackElement = Define({
	F("EnterFrameId", StructU32, 0),
	F("EnterTimerId", StructU32, 4),
	F("EnterEntryLocator", StructU64, 8),
	F("EnterTimestamp", StructU64, 16),
	F("EnterTimestampFrameLocal", StructU64, 24),
	F("CustomData", StructNested, 32, CustomData16b),
})

const CounterIteratorState = Define({
	F("Started", StructBool, 0),
	F("Finished", StructBool, 1),
	F("CounterId", StructU32, 4),
	F("ParentId", StructU32, 8),
	F("Level", StructU32, 12),
	F("RelativeLevel", StructU32, 16),
	F("RootLevel", StructU32, 20),
	F("IndexInSiblings", StructU32, 24),
	F("IsLeaf", StructBool, 28),
	F("HierarchyChanged", StructBool, 29),
	F("CounterStackIsOverflowed", StructBool, 30),
})

const ExperimentalStreamStatus = Define({
	F("Active", StructBool, 0),
	F("StreamFrameId", StructU32, 4),
	F("AbsoluteFrameId", StructU32, 8),
	F("MarkerMask", StructU32, 12),
	F("RecordedSizeKb", StructU32, 16),
	F("MaxSizeKb", StructU32, 20),
	F("ElapsedMs", StructU32, 24),
})

return {
	New = New,
	Unpack = Unpack,
	UnpackData = UnpackData,
	TableField = TableField,
	TableVector = TableVector,
	GlobalDesc = GlobalDesc,
	GeneralInfo = GeneralInfo,
	GroupDesc = GroupDesc,
	TimerDesc = TimerDesc,
	CounterDesc = CounterDesc,
	ThreadDesc = ThreadDesc,
	FrameDesc = FrameDesc,
	LabelBufferRegion = LabelBufferRegion,
	CounterSample = CounterSample,
	U64Sample = U64Sample,
	TrackDesc = TrackDesc,
	SegmentDesc = SegmentDesc,
	LogIteratorThreadStackState = LogIteratorThreadStackState,
	LogIteratorState = LogIteratorState,
	LogIteratorThreadStackElement = LogIteratorThreadStackElement,
	CounterIteratorState = CounterIteratorState,
	ExperimentalStreamStatus = ExperimentalStreamStatus,
}
