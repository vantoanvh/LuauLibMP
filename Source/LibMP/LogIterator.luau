--!strict
--!native
--!optimize 2

--[[
	The public LogIterator class: steps through the thread logs of a frame range, frame by
	frame and thread by thread, keeping a scope stack per thread and reporting each entry,
	frame boundary and thread frame end through a persistent state struct.

	Ports: mp_api/c_api_iterators.cpp (MpLogIterator and the MpLogIterator C API functions),
	log_entry.h, log_event.h (entry and event decoding), the official wrapper's LogIterator
	class.
]]

const Capture = require("./Capture")
const Container = require("./Container")
const Find = require("./Find")
const IteratorConfig = require("./IteratorConfig")
const LabelText = require("./LabelText")
const Views = require("./Views")

const StackDepthMax = 50
const ScopeLabelMax = 16
const StackDepthLimit = 2 ^ 31 - 1

const U32Range = 2 ^ 32
const EntrySize = 8
const DataAlignment = 8

const LogLeave = 0
const LogEnter = 1
const LogLabel = 3
const LogLabelLiteral = 5
const LogEvent = 6
const EventSizeInvalid = 3

const FrameTickStartCpu = 8
const FrameTickEndCpu = 10
const FrameTickStartGpu = 12
const FrameTickEndGpu = 14
const FrameThreadLogs = 24
const ThreadLogSize = 24

const StateSize = 96
const StateStarted = 0
const StateFinished = 1
const StateStackDepth = 4
const StateStackIsUnderflowed = 8
const StateStackIsOverflowed = 9
const StateStackWasOverflowed = 10
const StatePrevTimestamp = 16
const StateFrameId = 24
const StateFrameAbsoluteId = 28
const StateFrameDescLocator = 32
const StateThreadId = 40
const StateIsGpuThread = 44
const StateIsFrameStitching = 45
const StateFrameChanged = 46
const StateThreadChanged = 47
const StateEntryLocator = 48
const StateTimerId = 56
const StateTimestamp = 64
const StateTimestampGpu = 72
const StateEntryTypeRaw = 80
const StateEventType = 84
const StateIsUnknown = 88
const StateIsEnter = 89
const StateIsExit = 90
const StateIsLabel = 91
const StateIsEvent = 92
const StateIsThreadFrameEnd = 93
const StateIsFrameBoundary = 94

const StackStateSize = 16
const StackDepth = 0
const StackDepthAbsolute = 4
const StackDepthAbsoluteMin = 8
const StackIsUnderflowed = 12
const StackIsOverflowed = 13
const StackWasOverflowed = 14

const ElementSize = 48
const ElementFrameId = 0
const ElementTimerId = 4
const ElementEntryLocator = 8
const ElementTimestamp = 16
const ElementTimestampFrameLocal = 24

export type Config = {
	StartFrameId: number,
	EndFrameId: number,
	ThreadIds: { number }?,
	GroupIds: { number }?,
	TimerIds: { number }?,
	SkipTimerIds: { number }?,
	SkipGpuThreads: boolean,
	SkipEvents: boolean,
	SkipPausedFrames: boolean,
	SkipFrameBoundaries: boolean,
	SkipTimestampNormalization: boolean,
	SkipThreadStackResume: boolean,
	SkipThreadStackDepthSync: boolean,
	EmitThreadFrameEnd: boolean,
	TrackScopeLabels: boolean,
}

type IdSet = { [number]: boolean }

type ThreadStack = {
	State: buffer,
	Elements: buffer,
	ScopeLabels: buffer,
	ScopeLabelCounts: buffer,
	PrevLow: number,
	PrevHigh: number,
}

type Epoch = {
	StartLow: number,
	StartHigh: number,
	High16: number,
	IsSafe: boolean,
	ForceSkipNormalization: boolean,
}

export type LogIterator = {
	Session: LabelText.Owner,
	Capture: Capture.Capture?,
	Disposed: boolean,

	CustomConfig: boolean,
	ConfigApplied: boolean,
	Config: Config,

	StartFrameId: number,
	EndFrameId: number,
	GpuThreadId: number,
	ThreadIdSet: IdSet?,
	TimerIdSet: IdSet?,
	SkipTimerIdSet: IdSet?,
	OverrideFrameRange: boolean,
	OverrideStartFrameId: number,
	OverrideEndFrameId: number,
	ProcessedFinalFrameId: number,
	ProcessedLastFrameAbsId: number,

	LockDepth: number,
	State: buffer,
	ThreadStacks: { [number]: ThreadStack },

	LoadedFrameId: number,
	FrameId: number,
	LastFrameAbsId: number,
	LoadedFramePostprocessed: boolean,
	FrameStitch: boolean,
	LoadedThreadNum: number,
	ThreadNum: number,
	EntryNum: number,
	ReportsCounter: number,

	FrameData: buffer,
	ThreadLogsPosition: number,
	ThreadLogCount: number,
	FrameAbsoluteId: number,
	FrameIsPaused: boolean,
	TickStartCpuLow: number,
	TickStartCpuHigh: number,
	TickEndCpuLow: number,
	TickEndCpuHigh: number,
	TickStartGpuLow: number,
	TickStartGpuHigh: number,
	TickEndGpuLow: number,
	TickEndGpuHigh: number,

	EpochGpu: Epoch,
	EpochCpu: Epoch,
	CurrentEpoch: Epoch,
	CurrentSkipNormalization: boolean,
	ThreadId: number,
	LogEntriesNum: number,
	LogStartLow: number,
	LogStartHigh: number,

	Portion: buffer?,
	PortionPosition: number,
	PortionOffset: number,
	PortionSize: number,
	CurrentStack: ThreadStack?,

	StepEntriesCount: number,
	EventSize: number,
	EventHasComment: boolean,
	EventType: number,
	WasEventEntry: boolean,
	ThreadChanged: boolean,
	FrameChanged: boolean,
	IsFastPath: boolean,
	PreFinish: boolean,
	ThreadFrameEndFired: boolean,
	SkipStep: boolean,
}

type Class = { [string]: unknown }

const Class: Class = {}

const EmptyBuffer = buffer.create(0)

const function Bool(Value: boolean): number
	return if Value then 1 else 0
end

const function WriteU64(Data: buffer, Offset: number, Low: number, High: number)
	buffer.writeu32(Data, Offset, Low)
	buffer.writeu32(Data, Offset + 4, High)
end

const function FieldU64(Frame: Views.View, Slot: number): (number, number)
	const Position = Views.TableField(Frame, Slot)

	if Position == 0 then
		return 0, 0
	end

	return buffer.readu32(Frame.Buffer, Position), buffer.readu32(Frame.Buffer, Position + 4)
end

const function LabelOffset(Low: number, High: number): number
	if bit32.rshift(High, 29) ~= LogLabel then
		return 0
	end

	return Low + bit32.band(High, 0xFFFF) * U32Range
end

const function ParseConfig(Config: { [string]: unknown }): Config
	const Flag = IteratorConfig.Flag
	const Ids = IteratorConfig.Ids

	return {
		StartFrameId = IteratorConfig.U32(Config.StartFrameId),
		EndFrameId = IteratorConfig.U32(Config.EndFrameId),
		ThreadIds = Ids("ThreadIds", Config.ThreadIds),
		GroupIds = Ids("GroupIds", Config.GroupIds),
		TimerIds = Ids("TimerIds", Config.TimerIds),
		SkipTimerIds = Ids("SkipTimerIds", Config.SkipTimerIds),
		SkipGpuThreads = Flag(Config.SkipGpuThreads),
		SkipEvents = Flag(Config.SkipEvents),
		SkipPausedFrames = Flag(Config.SkipPausedFrames),
		SkipFrameBoundaries = Flag(Config.SkipFrameBoundaries),
		SkipTimestampNormalization = Flag(Config.SkipTimestampNormalization),
		SkipThreadStackResume = Flag(Config.SkipThreadStackResume),
		SkipThreadStackDepthSync = Flag(Config.SkipThreadStackDepthSync),
		EmitThreadFrameEnd = Flag(Config.EmitThreadFrameEnd),
		TrackScopeLabels = Flag(Config.TrackScopeLabels),
	}
end

const DefaultConfig = ParseConfig({})

const function AddIds(Set: IdSet?, Ids: { number }?): IdSet?
	if not Ids or #Ids == 0 then
		return Set
	end

	const Result = Set or {}

	for _, Id in Ids do
		Result[Id] = true
	end

	return Result
end

const function NewEpoch(): Epoch
	return {
		StartLow = 0,
		StartHigh = 0,
		High16 = 0,
		IsSafe = false,
		ForceSkipNormalization = false,
	}
end

const function ResetEpoch(Self: Epoch)
	Self.StartLow = 0
	Self.StartHigh = 0
	Self.High16 = 0
	Self.IsSafe = false
	Self.ForceSkipNormalization = false
end

const function InitEpoch(Self: Epoch, StartLow: number, StartHigh: number, EndHigh: number)
	const StartTop16 = bit32.rshift(StartHigh, 16)
	const EndTop16 = bit32.rshift(EndHigh, 16)

	Self.StartLow = StartLow
	Self.StartHigh = StartHigh
	Self.High16 = bit32.lshift(StartTop16, 16)
	Self.IsSafe = StartTop16 == EndTop16
	Self.ForceSkipNormalization = StartTop16 == 0 and EndTop16 == 0
end

const function NewThreadStack(): ThreadStack
	return {
		State = buffer.create(StackStateSize),
		Elements = buffer.create(StackDepthMax * ElementSize),
		ScopeLabels = buffer.create(StackDepthMax * ScopeLabelMax * EntrySize),
		ScopeLabelCounts = buffer.create(StackDepthMax),
		PrevLow = 0,
		PrevHigh = 0,
	}
end

const function CappedDepth(Stack: ThreadStack): number
	return math.min(buffer.readu32(Stack.State, StackDepth), StackDepthMax)
end

const function ResetThreadStacks(Self: LogIterator)
	Self.ProcessedFinalFrameId = 0
	Self.ProcessedLastFrameAbsId = 0

	for _, Stack in Self.ThreadStacks do
		buffer.fill(Stack.State, 0, 0)
		Stack.PrevLow = 0
		Stack.PrevHigh = 0
	end
end

const function MarkCrossFrameThreadStacks(Self: LogIterator)
	for ThreadId, Stack in Self.ThreadStacks do
		const Depth = CappedDepth(Stack)

		if Depth == 0 then
			continue
		end

		const IsGpu = ThreadId == Self.GpuThreadId
		const Low = if IsGpu then Self.TickStartGpuLow else Self.TickStartCpuLow
		const High = if IsGpu then Self.TickStartGpuHigh else Self.TickStartCpuHigh

		for Level = 0, Depth - 1 do
			WriteU64(Stack.Elements, Level * ElementSize + ElementTimestampFrameLocal, Low, High)
		end
	end
end

const function ClearEntryKind(State: buffer)
	buffer.writeu8(State, StateIsEnter, 0)
	buffer.writeu8(State, StateIsExit, 0)
	buffer.writeu8(State, StateIsLabel, 0)
	buffer.writeu8(State, StateIsEvent, 0)
	buffer.writeu8(State, StateIsUnknown, 0)
end

const function UpdateFrameAndThreadChanged(Self: LogIterator)
	buffer.writeu8(Self.State, StateFrameChanged, Bool(Self.FrameChanged))
	buffer.writeu8(Self.State, StateThreadChanged, Bool(Self.ThreadChanged))
	Self.FrameChanged = false
	Self.ThreadChanged = false
end

const function UpdateThreadStackState(Self: LogIterator, StackState: buffer)
	const State = Self.State

	buffer.writeu32(State, StateStackDepth, buffer.readu32(StackState, StackDepth))
	buffer.writeu8(State, StateStackIsUnderflowed, buffer.readu8(StackState, StackIsUnderflowed))
	buffer.writeu8(State, StateStackIsOverflowed, buffer.readu8(StackState, StackIsOverflowed))
	buffer.writeu8(State, StateStackWasOverflowed, buffer.readu8(StackState, StackWasOverflowed))
end

const function MarkFrameBoundary(Self: LogIterator, IsFrameStitch: boolean)
	const State = Self.State

	Self.StepEntriesCount = 0
	buffer.writeu8(State, StateIsFrameBoundary, 1)
	buffer.writeu8(State, StateIsFrameStitching, Bool(IsFrameStitch))
	buffer.writeu8(State, StateIsThreadFrameEnd, 0)
	ClearEntryKind(State)
	Self.SkipStep = true
end

const function MarkThreadFrameEnd(Self: LogIterator)
	const State = Self.State
	const IsGpu = buffer.readu8(State, StateIsGpuThread) ~= 0

	Self.StepEntriesCount = 0
	buffer.writeu8(State, StateIsFrameBoundary, 0)
	buffer.writeu8(State, StateIsFrameStitching, 0)
	buffer.writeu8(State, StateIsThreadFrameEnd, 1)
	ClearEntryKind(State)

	if IsGpu then
		WriteU64(State, StateTimestamp, Self.TickEndGpuLow, Self.TickEndGpuHigh)
	else
		WriteU64(State, StateTimestamp, Self.TickEndCpuLow, Self.TickEndCpuHigh)
	end

	UpdateFrameAndThreadChanged(Self)
	Self.SkipStep = true
end

const function UnlockLogData(Self: LogIterator, KeepOffset: boolean)
	if Self.Portion then
		Self.Portion = nil

		if not KeepOffset then
			Self.PortionOffset = 0
			Self.PortionSize = 0
			Self.CurrentStack = nil
			Self.EntryNum = 0
			Self.ReportsCounter = 0
		end
	end

	while Self.LockDepth > 0 do
		Capture.PopDataLock(Self.Capture :: Capture.Capture)
		Self.LockDepth -= 1
	end
end

const function AdvanceLogData(Self: LogIterator, C: Capture.Capture, EntriesCount: number, StartEntryNum: number?): boolean
	UnlockLogData(Self, true)

	if StartEntryNum then
		Self.PortionOffset = StartEntryNum
	else
		Self.PortionOffset += Self.PortionSize
	end

	const LocatorSum = Self.LogStartLow + Self.PortionOffset
	const ElementIndex = LocatorSum % U32Range
	const BlockId = (Self.LogStartHigh + LocatorSum // U32Range) % U32Range

	Capture.PushDataLock(C)
	Self.LockDepth += 1

	local Data: buffer? = nil
	local Position = 0
	local Size = 0

	if ElementIndex ~= 0 or BlockId ~= 0 then
		if const Block = C.Container.BlockById[BlockId] then
			const Offset = ElementIndex * DataAlignment % U32Range

			Data, Position = Container.Locate(C.Container, Block, Offset, EntriesCount * EntrySize)

			if Data then
				Size = (Block.VirtualStart + Block.UncompressedSize - Offset) // EntrySize
			end
		end
	end

	Self.Portion = Data
	Self.PortionPosition = Position
	Self.PortionSize = Size

	return Data ~= nil
end

const function Rewind(Self: LogIterator, KeepThreadStacks: boolean)
	buffer.writeu8(Self.State, StateStarted, 0)
	buffer.writeu8(Self.State, StateFinished, 0)
	Self.IsFastPath = false
	UnlockLogData(Self, false)

	if not KeepThreadStacks then
		ResetThreadStacks(Self)
	end
end

const function Finish(Self: LogIterator, IsError: boolean)
	if IsError then
		Rewind(Self, false)
	else
		Rewind(Self, true)
		Self.ProcessedFinalFrameId = Self.FrameId
		Self.ProcessedLastFrameAbsId = Self.LastFrameAbsId
	end

	buffer.writeu8(Self.State, StateFinished, 1)
end

const function Detach(Iterator: unknown)
	const Self = Iterator :: LogIterator

	Self.LockDepth = 0
	Rewind(Self, false)
	Self.Capture = nil
end

const function PreprocessFrameRange(Self: LogIterator, C: Capture.Capture)
	const Start = if Self.OverrideFrameRange then Self.OverrideStartFrameId else Self.Config.StartFrameId
	const End = if Self.OverrideFrameRange then Self.OverrideEndFrameId else Self.Config.EndFrameId
	const FrameIdMin = Capture.FrameIdMin(C)
	const FrameIdMax = Capture.FrameIdMax(C)

	Self.StartFrameId = if Start > 0 and Start >= FrameIdMin then Start else FrameIdMin
	Self.EndFrameId = if End > 0 and End <= FrameIdMax then End else FrameIdMax
end

const function SetFrameRangeOverride(Self: LogIterator, C: Capture.Capture, UseOverride: boolean, Start: number, End: number)
	Self.OverrideFrameRange = UseOverride
	Self.OverrideStartFrameId = Start
	Self.OverrideEndFrameId = End

	if Self.ConfigApplied then
		PreprocessFrameRange(Self, C)
	end
end

const function PreprocessConfig(Self: LogIterator, C: Capture.Capture)
	const Config = Self.Config

	PreprocessFrameRange(Self, C)
	Self.GpuThreadId = Capture.ThreadIdGpu(C)

	local ThreadIdSet = AddIds(nil, Config.ThreadIds)

	if Config.SkipGpuThreads and not ThreadIdSet then
		const Ids = Capture.ThreadIds(C)
		const Others: { number } = {}

		for Index = 0, Ids.Count - 1 do
			const Id = Capture.IdAt(Ids, Index)

			if Id ~= Self.GpuThreadId then
				table.insert(Others, Id)
			end
		end

		ThreadIdSet = AddIds(nil, Others)
	end

	local TimerIdSet = AddIds(nil, Config.TimerIds)

	if const GroupIds = Config.GroupIds then
		for _, GroupId in GroupIds do
			const Timers = Find.TimerIdsByGroupId(C, GroupId)

			TimerIdSet = AddIds(TimerIdSet, Timers.Entries)
		end
	end

	Self.ThreadIdSet = ThreadIdSet
	Self.TimerIdSet = TimerIdSet
	Self.SkipTimerIdSet = AddIds(nil, Config.SkipTimerIds)
end

const function ResetPrivateState(Self: LogIterator)
	Self.LoadedFrameId = 0
	Self.FrameId = 0
	Self.LastFrameAbsId = 0
	Self.LoadedFramePostprocessed = false
	Self.FrameStitch = false
	Self.LoadedThreadNum = -1
	Self.ThreadNum = 0
	Self.EntryNum = 0
	Self.ReportsCounter = 0
	Self.FrameData = EmptyBuffer
	Self.ThreadLogsPosition = 0
	Self.ThreadLogCount = 0
	Self.FrameAbsoluteId = 0
	Self.FrameIsPaused = false
	Self.TickStartCpuLow = 0
	Self.TickStartCpuHigh = 0
	Self.TickEndCpuLow = 0
	Self.TickEndCpuHigh = 0
	Self.TickStartGpuLow = 0
	Self.TickStartGpuHigh = 0
	Self.TickEndGpuLow = 0
	Self.TickEndGpuHigh = 0
	ResetEpoch(Self.EpochGpu)
	ResetEpoch(Self.EpochCpu)
	Self.CurrentEpoch = Self.EpochCpu
	Self.CurrentSkipNormalization = false
	Self.ThreadId = 0
	Self.LogEntriesNum = 0
	Self.LogStartLow = 0
	Self.LogStartHigh = 0
	Self.Portion = nil
	Self.PortionPosition = 0
	Self.PortionOffset = 0
	Self.PortionSize = 0
	Self.CurrentStack = nil
	Self.StepEntriesCount = 0
	Self.EventSize = 0
	Self.EventHasComment = false
	Self.EventType = 0
	Self.WasEventEntry = false
	Self.ThreadChanged = false
	Self.FrameChanged = false
	Self.IsFastPath = false
	Self.PreFinish = false
	Self.ThreadFrameEndFired = false
	Self.SkipStep = false
end

const function ConfigureAndStart(Self: LogIterator, C: Capture.Capture): boolean
	UnlockLogData(Self, false)
	ResetPrivateState(Self)
	buffer.fill(Self.State, 0, 0)
	buffer.writeu8(Self.State, StateStarted, 1)

	if not Self.ConfigApplied then
		if not Self.CustomConfig then
			Self.Config = DefaultConfig
		end

		PreprocessConfig(Self, C)
		Self.ConfigApplied = true
	end

	if Self.ProcessedFinalFrameId > 0 then
		if Self.ProcessedFinalFrameId ~= Self.StartFrameId or Self.Config.SkipThreadStackResume then
			ResetThreadStacks(Self)
		end
	end

	Self.LastFrameAbsId = Self.ProcessedLastFrameAbsId
	Self.ProcessedFinalFrameId = 0
	Self.ProcessedLastFrameAbsId = 0
	Self.FrameId = Self.StartFrameId

	return Self.StartFrameId ~= 0 and Self.EndFrameId ~= 0 and Self.StartFrameId <= Self.EndFrameId
end

const function LoadFrame(Self: LogIterator, Frame: Views.View)
	const First, Length = Views.TableVector(Frame, FrameThreadLogs)

	Self.FrameData = Frame.Buffer
	Self.ThreadLogsPosition = First
	Self.ThreadLogCount = if First == 0 then 0 else Length
	Self.FrameAbsoluteId = Views.FrameDesc.FrameAbsoluteId(Frame) :: number
	Self.FrameIsPaused = Views.FrameDesc.IsPaused(Frame) :: boolean
	Self.TickStartCpuLow, Self.TickStartCpuHigh = FieldU64(Frame, FrameTickStartCpu)
	Self.TickEndCpuLow, Self.TickEndCpuHigh = FieldU64(Frame, FrameTickEndCpu)
	Self.TickStartGpuLow, Self.TickStartGpuHigh = FieldU64(Frame, FrameTickStartGpu)
	Self.TickEndGpuLow, Self.TickEndGpuHigh = FieldU64(Frame, FrameTickEndGpu)
end

const function CheckState(Self: LogIterator, C: Capture.Capture): boolean
	const State = Self.State

	while true do
		if not Self.IsFastPath then
			if buffer.readu8(State, StateFinished) ~= 0 then
				return false
			end

			if buffer.readu8(State, StateStarted) == 0 and not ConfigureAndStart(Self, C) then
				Finish(Self, true)

				return false
			end

			const Config = Self.Config

			if Self.FrameId > Self.EndFrameId then
				if not Config.SkipFrameBoundaries and Self.LoadedFrameId > 0 and not Self.PreFinish then
					Self.PreFinish = true
					buffer.writeu32(State, StateFrameId, Self.FrameId)
					WriteU64(State, StateTimestamp, Self.TickEndCpuLow, Self.TickEndCpuHigh)
					WriteU64(State, StateTimestampGpu, Self.TickEndGpuLow, Self.TickEndGpuHigh)
					MarkFrameBoundary(Self, false)

					return true
				end

				Finish(Self, false)

				return false
			end

			if Self.FrameId ~= Self.LoadedFrameId then
				Self.LoadedFrameId = Self.FrameId
				Self.LoadedFramePostprocessed = false

				const Frame = Capture.FrameDesc(C, Self.FrameId)

				if not Frame then
					Finish(Self, true)

					return false
				end

				LoadFrame(Self, Frame)
				Self.FrameChanged = true

				if not Config.SkipTimestampNormalization then
					InitEpoch(Self.EpochGpu, Self.TickStartGpuLow, Self.TickStartGpuHigh, Self.TickEndGpuHigh)
					InitEpoch(Self.EpochCpu, Self.TickStartCpuLow, Self.TickStartCpuHigh, Self.TickEndCpuHigh)
				end

				const IsFrameDropped = Self.LastFrameAbsId > 0 and Self.FrameAbsoluteId ~= (Self.LastFrameAbsId + 1) % U32Range
				const IsFramePaused = Self.FrameIsPaused and Config.SkipPausedFrames

				Self.FrameStitch = IsFrameDropped or IsFramePaused
				Self.LastFrameAbsId = Self.FrameAbsoluteId
				buffer.writeu32(State, StateFrameId, Self.FrameId)
				buffer.writeu32(State, StateFrameAbsoluteId, Self.LastFrameAbsId)
				WriteU64(State, StateFrameDescLocator, C.ObjectLocatorIndex, C.ObjectLocatorBlockId)

				if not Config.SkipFrameBoundaries then
					WriteU64(State, StateTimestamp, Self.TickStartCpuLow, Self.TickStartCpuHigh)
					WriteU64(State, StateTimestampGpu, Self.TickStartGpuLow, Self.TickStartGpuHigh)
					MarkFrameBoundary(Self, Self.FrameStitch)

					return true
				end
			end

			if not Self.LoadedFramePostprocessed then
				Self.LoadedFramePostprocessed = true

				if Self.FrameStitch then
					ResetThreadStacks(Self)
				end

				if not Config.SkipThreadStackDepthSync then
					for _, Stack in Self.ThreadStacks do
						const Depth = buffer.readu32(Stack.State, StackDepth)

						if Depth > StackDepthLimit then
							Finish(Self, true)

							return false
						end

						buffer.writei32(Stack.State, StackDepthAbsolute, Depth)
						buffer.writei32(Stack.State, StackDepthAbsoluteMin, 0)
					end
				end

				if Self.FrameIsPaused and Config.SkipPausedFrames then
					Self.FrameId += 1

					continue
				end

				MarkCrossFrameThreadStacks(Self)
			end

			if Self.ThreadNum >= Self.ThreadLogCount then
				Self.FrameId += 1
				Self.ThreadNum = 0
				Self.LoadedThreadNum = -1
				UnlockLogData(Self, false)

				continue
			end

			if Self.ThreadNum ~= Self.LoadedThreadNum then
				const Frame = Self.FrameData
				const Log = Self.ThreadLogsPosition + Self.ThreadNum * ThreadLogSize
				const EntriesNum = buffer.readu32(Frame, Log + 4)
				const ThreadId = buffer.readu32(Frame, Log)

				Self.ThreadId = ThreadId

				if (EntriesNum == 0 and not Config.EmitThreadFrameEnd) or buffer.readu8(Frame, Log + 16) ~= 0 or (Self.ThreadIdSet and not (Self.ThreadIdSet :: IdSet)[ThreadId]) then
					Self.ThreadNum += 1

					continue
				end

				Self.LoadedThreadNum = Self.ThreadNum
				Self.LogStartLow = buffer.readu32(Frame, Log + 8)
				Self.LogStartHigh = buffer.readu32(Frame, Log + 12)
				Self.LogEntriesNum = EntriesNum

				const Stack = Self.ThreadStacks[ThreadId] or NewThreadStack()
				const IsGpu = ThreadId == Self.GpuThreadId

				Self.ThreadStacks[ThreadId] = Stack
				Self.CurrentStack = Stack
				Self.ThreadFrameEndFired = false
				Self.ThreadChanged = true
				Self.CurrentEpoch = if IsGpu then Self.EpochGpu else Self.EpochCpu
				Self.CurrentSkipNormalization = Config.SkipTimestampNormalization or Self.CurrentEpoch.ForceSkipNormalization

				UpdateThreadStackState(Self, Stack.State)
				WriteU64(State, StatePrevTimestamp, Stack.PrevLow, Stack.PrevHigh)
				buffer.writeu32(State, StateThreadId, ThreadId)
				buffer.writeu8(State, StateIsGpuThread, Bool(IsGpu))
				buffer.writeu8(State, StateIsFrameBoundary, 0)
				buffer.writeu8(State, StateIsFrameStitching, 0)
				buffer.writeu8(State, StateIsThreadFrameEnd, 0)
				WriteU64(State, StateTimestampGpu, 0, 0)
			end

			Self.IsFastPath = true
		end

		if Self.EntryNum >= Self.LogEntriesNum then
			if Self.Config.EmitThreadFrameEnd and not Self.ThreadFrameEndFired then
				Self.ThreadFrameEndFired = true
				MarkThreadFrameEnd(Self)

				return true
			end

			Self.IsFastPath = false
			Self.ThreadNum += 1
			UnlockLogData(Self, false)

			continue
		end

		return true
	end
end

const function Timestamp(Self: LogIterator, TickLow: number, TickHigh: number): (number, number)
	if Self.CurrentSkipNormalization then
		return TickLow, TickHigh
	end

	const Epoch = Self.CurrentEpoch

	if Epoch.IsSafe then
		return TickLow, bit32.bor(TickHigh, Epoch.High16)
	end

	local DiffLow = TickLow - Epoch.StartLow
	local Borrow = 0

	if DiffLow < 0 then
		DiffLow += U32Range
		Borrow = 1
	end

	local DiffHigh = bit32.band(TickHigh - Epoch.StartHigh - Borrow, 0xFFFF)

	if DiffHigh >= 0x8000 then
		DiffHigh += 0xFFFF0000
	end

	const SumLow = Epoch.StartLow + DiffLow

	return SumLow % U32Range, (Epoch.StartHigh + DiffHigh + SumLow // U32Range) % U32Range
end

const function SkipEntry(Self: LogIterator)
	Self.StepEntriesCount = 1
	Self.EntryNum += 1
end

const function StepEntries(Self: LogIterator, C: Capture.Capture): boolean
	const State = Self.State

	while true do
		if not (Self.IsFastPath and Self.EntryNum < Self.LogEntriesNum) and not CheckState(Self, C) then
			return false
		end

		if Self.SkipStep then
			Self.SkipStep = false

			return true
		end

		if Self.EntryNum >= Self.PortionOffset + Self.PortionSize and not AdvanceLogData(Self, C, 1, nil) then
			Finish(Self, true)

			return false
		end

		const Config = Self.Config
		const EntryPosition = Self.PortionPosition + (Self.EntryNum - Self.PortionOffset) * EntrySize
		const Low = buffer.readu32(Self.Portion :: buffer, EntryPosition)
		const High = buffer.readu32(Self.Portion :: buffer, EntryPosition + 4)
		const EntryType = bit32.rshift(High, 29)
		const IsEnter = EntryType == LogEnter
		const IsExit = EntryType == LogLeave
		const IsLabel = EntryType == LogLabel or EntryType == LogLabelLiteral
		const IsScope = IsEnter or IsExit
		const IsEvent = EntryType == LogEvent
		local TimerId = 0

		if IsScope then
			TimerId = bit32.band(bit32.rshift(High, 16), 0x1FFF)

			const TimerIdSet = Self.TimerIdSet
			const SkipTimerIdSet = Self.SkipTimerIdSet

			if (TimerIdSet and not TimerIdSet[TimerId]) or (SkipTimerIdSet and SkipTimerIdSet[TimerId]) then
				SkipEntry(Self)

				continue
			end
		end

		if IsEvent and Config.SkipEvents then
			SkipEntry(Self)

			continue
		end

		const LocatorSum = Self.LogStartLow + Self.EntryNum
		const LocatorLow = LocatorSum % U32Range
		const LocatorHigh = (Self.LogStartHigh + LocatorSum // U32Range) % U32Range
		local TimestampLow = 0
		local TimestampHigh = 0

		if IsScope then
			TimestampLow, TimestampHigh = Timestamp(Self, Low, bit32.band(High, 0xFFFF))
		end

		const Stack = Self.CurrentStack :: ThreadStack
		const StackState = Stack.State
		local PrevLow = 0
		local PrevHigh = 0

		if IsScope then
			PrevLow = Stack.PrevLow
			PrevHigh = Stack.PrevHigh
			Stack.PrevLow = TimestampLow
			Stack.PrevHigh = TimestampHigh
			buffer.writeu8(StackState, StackWasOverflowed, buffer.readu8(StackState, StackIsOverflowed))
		end

		if IsEnter then
			const Depth = buffer.readu32(StackState, StackDepth) + 1
			const IsOverflowed = Depth >= StackDepthMax

			buffer.writeu32(StackState, StackDepth, Depth)
			buffer.writei32(StackState, StackDepthAbsolute, buffer.readi32(StackState, StackDepthAbsolute) + 1)
			buffer.writeu8(StackState, StackIsUnderflowed, 0)
			buffer.writeu8(StackState, StackIsOverflowed, Bool(IsOverflowed))

			if not IsOverflowed then
				const Elements = Stack.Elements
				const Element = (Depth - 1) * ElementSize

				buffer.fill(Elements, Element, 0, ElementSize)
				buffer.writeu8(Stack.ScopeLabelCounts, Depth - 1, 0)
				WriteU64(Elements, Element + ElementEntryLocator, LocatorLow, LocatorHigh)
				buffer.writeu32(Elements, Element + ElementFrameId, Self.FrameId)
				buffer.writeu32(Elements, Element + ElementTimerId, TimerId)
				WriteU64(Elements, Element + ElementTimestamp, TimestampLow, TimestampHigh)
				WriteU64(Elements, Element + ElementTimestampFrameLocal, TimestampLow, TimestampHigh)
			end
		elseif IsExit then
			local Depth = buffer.readu32(StackState, StackDepth)

			if Depth > 0 then
				Depth -= 1
				buffer.writeu32(StackState, StackDepth, Depth)
			else
				buffer.writeu8(StackState, StackIsUnderflowed, 1)
			end

			const DepthAbsolute = buffer.readi32(StackState, StackDepthAbsolute) - 1

			buffer.writei32(StackState, StackDepthAbsolute, DepthAbsolute)

			if DepthAbsolute < buffer.readi32(StackState, StackDepthAbsoluteMin) then
				buffer.writei32(StackState, StackDepthAbsoluteMin, DepthAbsolute)
			end

			buffer.writeu8(StackState, StackIsOverflowed, Bool(Depth >= StackDepthMax))
		end

		if IsLabel and Config.TrackScopeLabels then
			const Depth = buffer.readu32(StackState, StackDepth)

			if Depth > 0 and Depth < StackDepthMax then
				const Count = buffer.readu8(Stack.ScopeLabelCounts, Depth - 1)

				if Count < ScopeLabelMax then
					WriteU64(Stack.ScopeLabels, ((Depth - 1) * ScopeLabelMax + Count) * EntrySize, Low, High)
					buffer.writeu8(Stack.ScopeLabelCounts, Depth - 1, Count + 1)
				end
			end
		end

		local EntriesCount = 1

		if IsEvent then
			const HasComment = bit32.btest(High, 0x10000000)
			const EventSize = bit32.band(bit32.rshift(High, 26), 3)
			local EventType = 0

			Self.EventSize = EventSize
			Self.EventHasComment = HasComment
			Self.EventType = bit32.band(bit32.rshift(High, 18), 0xFF)

			const IsUnknown = HasComment and EventSize == EventSizeInvalid

			if not IsUnknown then
				const ExtraEntries = EventSize * 2 + Bool(HasComment)

				EventType = Self.EventType
				EntriesCount = ExtraEntries + 1

				if ExtraEntries > 0 and Self.EntryNum + ExtraEntries >= Self.PortionOffset + Self.PortionSize and not AdvanceLogData(Self, C, EntriesCount, Self.EntryNum) then
					Finish(Self, true)

					return false
				end
			end

			if not Self.WasEventEntry then
				buffer.writeu8(State, StateIsEnter, 0)
				buffer.writeu8(State, StateIsExit, 0)
				buffer.writeu8(State, StateIsLabel, 0)
				buffer.writeu32(State, StateTimerId, 0)
				WriteU64(State, StateTimestamp, 0, 0)
			end

			buffer.writeu8(State, StateIsEvent, 1)
			buffer.writeu8(State, StateIsUnknown, Bool(IsUnknown))
			buffer.writeu32(State, StateEventType, EventType)
		else
			if Self.WasEventEntry then
				buffer.writeu8(State, StateIsUnknown, 0)
				buffer.writeu8(State, StateIsEvent, 0)
				buffer.writeu32(State, StateEventType, 0)
			end

			UpdateThreadStackState(Self, StackState)
			WriteU64(State, StatePrevTimestamp, PrevLow, PrevHigh)
			buffer.writeu8(State, StateIsEnter, Bool(IsEnter))
			buffer.writeu8(State, StateIsExit, Bool(IsExit))
			buffer.writeu8(State, StateIsLabel, Bool(IsLabel))
			buffer.writeu32(State, StateTimerId, TimerId)
			WriteU64(State, StateTimestamp, TimestampLow, TimestampHigh)
		end

		if Self.ReportsCounter <= 1 then
			UpdateFrameAndThreadChanged(Self)
		end

		WriteU64(State, StateEntryLocator, LocatorLow, LocatorHigh)
		buffer.writeu32(State, StateEntryTypeRaw, EntryType)
		Self.WasEventEntry = IsEvent
		Self.ReportsCounter += 1
		Self.StepEntriesCount = EntriesCount
		Self.EntryNum += EntriesCount

		return true
	end
end

const function CurrentEntryStart(Self: LogIterator): number?
	const Consumed = Self.StepEntriesCount + Self.PortionOffset

	if not Self.Portion or Self.EntryNum < Consumed then
		return nil
	end

	const Index = Self.EntryNum - Consumed

	if Index >= Self.PortionSize or Self.StepEntriesCount > Self.PortionSize - Index then
		return nil
	end

	return Self.PortionPosition + Index * EntrySize
end

const function CurrentEntryAt(Self: LogIterator, EntryIndex: number): number?
	if EntryIndex < 0 or EntryIndex >= Self.StepEntriesCount then
		return nil
	end

	const First = CurrentEntryStart(Self)

	return if First then First + EntryIndex * EntrySize else nil
end

const function CurrentScopeLevel(Self: LogIterator): (ThreadStack?, number)
	const Stack = Self.CurrentStack

	if not Stack then
		return nil, 0
	end

	const State = Self.State
	const Depth = CappedDepth(Stack)

	if buffer.readu8(State, StateIsExit) ~= 0 then
		if buffer.readu8(State, StateStackIsUnderflowed) ~= 0 or buffer.readu8(State, StateStackWasOverflowed) ~= 0 or Depth >= StackDepthMax then
			return nil, 0
		end

		return Stack, Depth
	end

	if Depth == 0 or buffer.readu8(State, StateStackIsOverflowed) ~= 0 then
		return nil, 0
	end

	return Stack, Depth - 1
end

const function ScopeLevel(Self: LogIterator, ThreadId: number, StackLevel: number): (ThreadStack?, number)
	const Stack = Self.ThreadStacks[ThreadId]

	if not Stack or StackLevel < 0 or StackLevel >= CappedDepth(Stack) then
		return nil, 0
	end

	return Stack, StackLevel
end

const function ScopeLabelCount(Stack: ThreadStack?, Level: number): number
	return if Stack then buffer.readu8(Stack.ScopeLabelCounts, Level) else 0
end

const function ScopeLabelOffset(Stack: ThreadStack?, Level: number, LabelIndex: number): number
	if not Stack or LabelIndex < 0 or LabelIndex >= buffer.readu8(Stack.ScopeLabelCounts, Level) then
		return 0
	end

	const Position = (Level * ScopeLabelMax + LabelIndex) * EntrySize

	return LabelOffset(buffer.readu32(Stack.ScopeLabels, Position), buffer.readu32(Stack.ScopeLabels, Position + 4))
end

const function FetchLabel(Self: LogIterator, Offset: number): string?
	return if Offset ~= 0 then LabelText(Self.Session, Offset) else nil
end

const function New(Session: LabelText.Owner, C: Capture.Capture): LogIterator
	Capture.CheckSync(C)

	const Self = (table.clone(Class) :: unknown) :: LogIterator
	const EpochCpu = NewEpoch()

	Self.Session = Session
	Self.Capture = C
	Self.Disposed = false
	Self.CustomConfig = false
	Self.ConfigApplied = false
	Self.Config = DefaultConfig
	Self.StartFrameId = 0
	Self.EndFrameId = 0
	Self.GpuThreadId = 0
	Self.ThreadIdSet = nil
	Self.TimerIdSet = nil
	Self.SkipTimerIdSet = nil
	Self.OverrideFrameRange = false
	Self.OverrideStartFrameId = 0
	Self.OverrideEndFrameId = 0
	Self.ProcessedFinalFrameId = 0
	Self.ProcessedLastFrameAbsId = 0
	Self.LockDepth = 0
	Self.State = buffer.create(StateSize)
	Self.ThreadStacks = {}
	Self.EpochGpu = NewEpoch()
	Self.EpochCpu = EpochCpu
	Self.CurrentEpoch = EpochCpu
	ResetPrivateState(Self)
	C.Iterators[Self] = Detach

	return Self
end

const function SyncCheck(Self: LogIterator)
	if const C = Self.Capture then
		Capture.CheckSync(C)
	end
end

const function GetThreadStackElement(Self: LogIterator, ThreadId: number, StackLevel: number): Views.View?
	if Self.Disposed then
		return nil
	end

	SyncCheck(Self)

	const Stack = Self.ThreadStacks[ThreadId]

	if not Stack or StackLevel < 0 or StackLevel >= StackDepthMax then
		return nil
	end

	return Views.New(Views.LogIteratorThreadStackElement, Stack.Elements, StackLevel * ElementSize)
end

-- from libmp_api.luau:LogIterator.new
function Class.new(Session: { CreateLogIterator: (unknown) -> LogIterator }): LogIterator
	return Session:CreateLogIterator()
end

function Class.Dispose(Self: LogIterator)
	if Self.Disposed then
		return
	end

	if const C = Self.Capture then
		Capture.CheckSync(C)
		Rewind(Self, false)
		C.Iterators[Self] = nil
	end

	Self.Disposed = true
	Self.Capture = nil
end

function Class.Configure(Self: LogIterator, Config: { [string]: unknown })
	const Parsed = ParseConfig(Config)

	if Self.Disposed then
		return
	end

	Self.Config = Parsed

	if const C = Self.Capture then
		Capture.CheckSync(C)
		Self.CustomConfig = true
		Self.ConfigApplied = false
		SetFrameRangeOverride(Self, C, false, 0, 0)
		Rewind(Self, false)
	end
end

function Class.Step(Self: LogIterator): boolean
	if Self.Disposed then
		return false
	end

	if const C = Self.Capture then
		if C.SyncRequired then
			Capture.CheckSync(C)
		end

		return StepEntries(Self, C)
	end

	return false
end

function Class.Rewind(Self: LogIterator)
	if Self.Disposed then
		return
	end

	SyncCheck(Self)
	Rewind(Self, false)
end

function Class.RewindTo(Self: LogIterator, FrameIdMin: number, FrameIdMax: number)
	if Self.Disposed then
		return
	end

	if const C = Self.Capture then
		Capture.CheckSync(C)
		SetFrameRangeOverride(Self, C, true, FrameIdMin, FrameIdMax)
		Rewind(Self, true)
	end
end

function Class.GetState(Self: LogIterator): Views.View?
	if Self.Disposed then
		return nil
	end

	SyncCheck(Self)

	return Views.New(Views.LogIteratorState, Self.State, 0)
end

function Class.GetThreadStackState(Self: LogIterator, ThreadId: number): Views.View?
	if Self.Disposed then
		return nil
	end

	SyncCheck(Self)

	const Stack = Self.ThreadStacks[ThreadId]

	return if Stack then Views.New(Views.LogIteratorThreadStackState, Stack.State, 0) else nil
end

Class.GetThreadStackElement = GetThreadStackElement

function Class.GetCurrentThreadStackElement(Self: LogIterator, StackLevel: number): Views.View?
	return GetThreadStackElement(Self, Self.ThreadId, StackLevel)
end

function Class.GetCurrentEntryCount(Self: LogIterator): number
	if Self.Disposed then
		return 0
	end

	SyncCheck(Self)

	return if CurrentEntryStart(Self) then Self.StepEntriesCount else 0
end

function Class.GetCurrentEntryPart(Self: LogIterator, EntryIndex: number, PartIndex: number): number
	if Self.Disposed or (PartIndex ~= 0 and PartIndex ~= 1) then
		return 0
	end

	SyncCheck(Self)

	const Position = CurrentEntryAt(Self, EntryIndex)

	return if Position then buffer.readu32(Self.Portion :: buffer, Position + PartIndex * 4) else 0
end

function Class.FetchCurrentLabel(Self: LogIterator): string?
	if Self.Disposed then
		return nil
	end

	SyncCheck(Self)

	if buffer.readu8(Self.State, StateIsLabel) == 0 then
		return nil
	end

	const Position = CurrentEntryAt(Self, 0)

	if not Position then
		return nil
	end

	const Portion = Self.Portion :: buffer

	return FetchLabel(Self, LabelOffset(buffer.readu32(Portion, Position), buffer.readu32(Portion, Position + 4)))
end

function Class.GetScopeLabelCount(Self: LogIterator, ThreadId: number, StackLevel: number): number
	if Self.Disposed then
		return 0
	end

	SyncCheck(Self)

	return ScopeLabelCount(ScopeLevel(Self, ThreadId, StackLevel))
end

function Class.GetCurrentScopeLabelCount(Self: LogIterator): number
	if Self.Disposed then
		return 0
	end

	SyncCheck(Self)

	return ScopeLabelCount(CurrentScopeLevel(Self))
end

function Class.FetchScopeLabel(Self: LogIterator, ThreadId: number, StackLevel: number, LabelIndex: number): string?
	if Self.Disposed then
		return nil
	end

	SyncCheck(Self)

	const Stack, Level = ScopeLevel(Self, ThreadId, StackLevel)

	return FetchLabel(Self, ScopeLabelOffset(Stack, Level, LabelIndex))
end

function Class.FetchCurrentScopeLabel(Self: LogIterator, LabelIndex: number): string?
	if Self.Disposed then
		return nil
	end

	SyncCheck(Self)

	const Stack, Level = CurrentScopeLevel(Self)

	return FetchLabel(Self, ScopeLabelOffset(Stack, Level, LabelIndex))
end

return {
	Class = Class,
	New = New,
}
