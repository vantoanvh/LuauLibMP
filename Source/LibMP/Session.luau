--!strict
--!optimize 2

--[[
	The public Session class: opening captures, synchronization, tracks and segments, cached
	descriptions (Get* views and Fetch* tables), arrays and samples.

	Ports: the official wrapper's Session class (mp_api/langs/luau/libmp_api.luau: open
	functions, getCached and fetchCached, cache buckets, data locks, label cache state),
	mp_api/c_api.cpp (MpOpenFrom*, MpCloseSession).
]]

const Arrays = require("./Arrays")
const Capture = require("./Capture")
const Container = require("./Container")
const Control = require("./Control")
const CounterIterator = require("./CounterIterator")
const Find = require("./Find")
const LabelText = require("./LabelText")
const LogIterator = require("./LogIterator")
const Memory = require("./Memory")
const Views = require("./Views")

const IsCliMode = typeof(game) == "nil"
const Fs = if IsCliMode then require("@std/fs") else nil
const Process = if IsCliMode then require("@lute/process") else nil

const MaxPackedBlockId = 2 ^ 20 - 1
const BlockMarkerBit = 2 ^ 52
const U32Range = 2 ^ 32
const SingleKey = "single"

export type ExternalIo = {
	slotId: number?,
	open: (ExternalIo) -> boolean,
	close: (ExternalIo) -> boolean,
	getSize: (ExternalIo) -> number,
	read: (ExternalIo, buffer, number, number, number, number) -> number,
}

type Backing = {
	Provider: Container.Provider,
	Open: () -> boolean,
	Close: () -> (),
	SlotId: number?,
}

type CacheEntry = {
	Class: Views.Class,
	Views: { [unknown]: Views.View },
	Tables: { [unknown]: { [string]: unknown } },
	Missing: { [unknown]: number },
}

type Query = (Capture.Capture, number) -> (buffer?, number)

export type Session = {
	Capture: Capture.Capture?,
	Backing: Backing?,
	SessionId: number,
	OwnedBytes: number,
	ObjectCacheEnabled: boolean,
	DataLockDepth: number,
	NeedCheckSync: boolean,
	LabelCacheEnabled: boolean,
	LabelCacheDirty: boolean,
	LabelCache: { [number]: { [number]: string } },
	LabelLookup: LabelText.Lookup?,
	Cache: { [number]: { [string]: CacheEntry } },
	Control: Control.Control,
}

type Class = { [string]: unknown }

type FileHandle = typeof((nil :: typeof(require("@std/fs"))).open("", "r"))

const Methods: Class = {}
const Sessions: { [number]: Session } = {}
local SessionIdCounter = 0

const function Live(Self: Session): Capture.Capture
	return Self.Capture :: Capture.Capture
end

const function NewCacheEntry(Class: Views.Class): CacheEntry
	return { Class = Class, Views = {}, Tables = {}, Missing = {} }
end

const function ClearCacheBucket(Self: Session, Bucket: number)
	if const Entries = Self.Cache[Bucket] then
		for _, Entry in Entries do
			table.clear(Entry.Views)
			table.clear(Entry.Tables)
			table.clear(Entry.Missing)
		end
	end
end

const function ClearMissing(Self: Session)
	for _, Entries in Self.Cache do
		for _, Entry in Entries do
			table.clear(Entry.Missing)
		end
	end
end

const function ClearCache(Self: Session)
	ClearCacheBucket(Self, Capture.BucketShortTerm)
	ClearCacheBucket(Self, Capture.BucketLongTerm)
end

const function InvalidateLabelCache(Self: Session, Flags: number)
	if bit32.btest(Flags, bit32.bor(Capture.NotificationLabelRegionsChanged, Capture.NotificationLabelCacheReset)) then
		Self.LabelCacheDirty = true

		if bit32.btest(Flags, Capture.NotificationLabelCacheReset) then
			table.clear(Self.LabelCache)
		end
	end
end

const function NextSessionId(): number
	SessionIdCounter += 1

	return SessionIdCounter
end

const function EnableObjectCache(Self: Session, Enabled: boolean)
	Self.ObjectCacheEnabled = Enabled
	Capture.EnableCaches(Live(Self), Enabled)

	if not Enabled then
		ClearCache(Self)
	end
end

const function New(Source: Container.Source, Backing: Backing?, Id: number, OwnedBytes: number): Session
	const Self = (table.clone(Methods) :: unknown) :: Session

	Self.Backing = Backing
	Self.SessionId = Id
	Self.OwnedBytes = OwnedBytes
	Self.ObjectCacheEnabled = false
	Self.DataLockDepth = 0
	Self.NeedCheckSync = false
	Self.LabelCacheEnabled = false
	Self.LabelCacheDirty = false
	Self.LabelCache = {}
	Self.Cache = {
		[Capture.BucketShortTerm] = {
			GlobalDesc = NewCacheEntry(Views.GlobalDesc),
			GeneralInfo = NewCacheEntry(Views.GeneralInfo),
		},
		[Capture.BucketLongTerm] = {
			GroupDesc = NewCacheEntry(Views.GroupDesc),
			TimerDesc = NewCacheEntry(Views.TimerDesc),
			CounterDesc = NewCacheEntry(Views.CounterDesc),
			ThreadDesc = NewCacheEntry(Views.ThreadDesc),
		},
	}
	Self.Capture = Capture.Open(Source, function(Buckets: { number })
		ClearMissing(Self)

		for _, Bucket in Buckets do
			ClearCacheBucket(Self, Bucket)
		end
	end, function(Flags: number)
		InvalidateLabelCache(Self, Flags)
	end)
	Self.Control = Control.New(Live(Self))

	Sessions[Id] = Self
	EnableObjectCache(Self, true)

	return Self
end

const function OpenBacking(Backing: Backing): Session?
	const Id = NextSessionId()

	if not Control.IsBackendReady() or not Backing.Open() then
		return nil
	end

	return New({ Size = Container.ProviderSize(Backing.Provider), Data = nil, Provider = Backing.Provider }, Backing, Id, 0)
end

const function OpenFromExternalProvider(Io: ExternalIo): Session?
	const function Read(Target: buffer, TargetOffset: number, BlockId: number, Offset: number, Size: number): number
		return Io:read(Target, TargetOffset, BlockId, Offset, Size)
	end

	const function Size(): number
		return Io:getSize()
	end

	const function Open(): boolean
		return Io:open()
	end

	const function Close()
		Io:close()
	end

	return OpenBacking({
		Provider = { Read = Read, Size = Size },
		Open = Open,
		Close = Close,
		SlotId = Io.slotId,
	})
end

const function OpenFromSlot(SlotId: number): Session?
	if type(SlotId) ~= "number" or SlotId % 1 ~= 0 then
		return nil
	end

	const Service = game:GetService("MicroProfilerService")

	const function Read(Target: buffer, TargetOffset: number, BlockId: number, Offset: number, Size: number): number
		local BlockIdAndOffset = Offset

		if BlockId ~= 0 then
			if BlockId > MaxPackedBlockId then
				return 0
			end

			BlockIdAndOffset = BlockMarkerBit + BlockId * U32Range + Offset
		end

		return Service:GetDataInRange(SlotId, BlockIdAndOffset, Size, Target, TargetOffset)
	end

	const function Size(): number
		return Service:GetDataSize(SlotId)
	end

	const function Open(): boolean
		return true
	end

	const function Close() end

	return OpenBacking({
		Provider = { Read = Read, Size = Size },
		Open = Open,
		Close = Close,
		SlotId = SlotId,
	})
end

const function OpenFromFile(Path: string): Session?
	const FileSystem = Fs :: typeof(require("@std/fs"))
	local Handle: FileHandle? = nil
	local FileSize = 0

	const function Read(Target: buffer, TargetOffset: number, BlockId: number, Offset: number, Size: number): number
		if not Handle or BlockId ~= 0 or Offset > FileSize or Size > FileSize - Offset then
			return 0
		end

		return FileSystem.readIntoBuffer(Handle, Target, Offset, Size, TargetOffset)
	end

	const function Size(): number
		return FileSize
	end

	const function Open(): boolean
		const File = FileSystem.open(Path, "r")

		if not File then
			return false
		end

		const Ok, Metadata = pcall(FileSystem.metadata, Path)

		if not Ok or not Metadata then
			FileSystem.close(File)

			return false
		end

		Handle = File
		FileSize = Metadata.size

		return true
	end

	const function Close()
		if Handle then
			FileSystem.close(Handle)
			Handle = nil
		end

		FileSize = 0
	end

	return OpenBacking({
		Provider = { Read = Read, Size = Size },
		Open = Open,
		Close = Close,
		SlotId = nil,
	})
end

const function SyncIfRequired(Self: Session)
	if Self.NeedCheckSync then
		Capture.CheckSync(Live(Self))
		Self.NeedCheckSync = false
	end
end

const function SetSyncRequired(Self: Session)
	Capture.SetSyncRequired(Live(Self))
	Self.NeedCheckSync = true
end

const function SetClearCacheOnSyncRequired(Self: Session)
	Live(Self).ClearCacheOnSyncRequired = true
end

const function GetCached(Self: Session, Entry: CacheEntry, Id: number?, Query: Query): Views.View?
	SyncIfRequired(Self)

	const Key: unknown = if Id == nil then SingleKey else Id

	if Self.ObjectCacheEnabled then
		if const Cached = Entry.Views[Key] then
			if Self.DataLockDepth > 0 then
				Capture.CheckSync(Live(Self))
			end

			return Cached
		end

		const Captured = Live(Self)

		if const ObjSize = Entry.Missing[Key] then
			if Self.DataLockDepth == 0 and not Captured.SyncRequired then
				Captured.ObjSize = ObjSize

				return nil
			end
		end
	end

	const Data, Position = Query(Live(Self), Id or 0)
	const View = if Data then Views.New(Entry.Class, Data, Position) else nil

	if Self.ObjectCacheEnabled then
		if View then
			Entry.Views[Key] = View
		else
			Entry.Missing[Key] = Live(Self).ObjSize
		end
	end

	return View
end

const function FetchCached(Self: Session, Entry: CacheEntry, Id: number?, Query: Query): { [string]: unknown }?
	SyncIfRequired(Self)

	if not Self.ObjectCacheEnabled then
		const Data, Position = Query(Live(Self), Id or 0)

		return if Data then Views.UnpackData(Entry.Class, Data, Position) else nil
	end

	const Key: unknown = if Id == nil then SingleKey else Id

	if const Cached = Entry.Tables[Key] then
		if Self.DataLockDepth > 0 then
			Capture.CheckSync(Live(Self))
		end

		return Cached
	end

	const Unpacked = Views.Unpack(GetCached(Self, Entry, Id, Query))

	if Unpacked then
		Entry.Tables[Key] = Unpacked
	end

	return Unpacked
end

const function FetchAllAndDispose<T>(Array: Arrays.Handle, FetchAll: (Arrays.Handle) -> { T }): { T }
	const Result = FetchAll(Array)

	Array.Records = nil

	return Result
end

const function GetTimerIdsByGroupId(Self: Session, GroupId: number): Arrays.Handle
	return Arrays.Scalars(Self, Find.TimerIdsByGroupId(Live(Self), GroupId))
end

const function GetTimerIdsByGroupNames(Self: Session, NameMask: unknown, CaseSensitive: unknown): Arrays.Handle
	return Arrays.Scalars(Self, Find.TimerIdsByGroupNames(Live(Self), NameMask, CaseSensitive))
end

const function GetTracks(Self: Session): Arrays.Handle
	return Arrays.Structs(Self, Capture.GetTracks(Live(Self)), Capture.TrackDescAt)
end

const function GetSegments(Self: Session, TrackIndex: number): Arrays.Handle
	return Arrays.Structs(Self, Capture.GetSegments(Live(Self), TrackIndex), Capture.SegmentDescAt)
end

const function GetTimerIds(Self: Session): Arrays.Handle
	return Arrays.Scalars(Self, Capture.TimerIds(Live(Self)))
end

const function GetCounterIds(Self: Session): Arrays.Handle
	return Arrays.Scalars(Self, Capture.CounterIds(Live(Self)))
end

const function GetCounterSamples(Self: Session, CounterId: number): Arrays.Handle
	return Arrays.CounterSamples(Self, Capture.CounterSamples(Live(Self), CounterId))
end

const function GetThreadIds(Self: Session): Arrays.Handle
	return Arrays.Scalars(Self, Capture.ThreadIds(Live(Self)))
end

const function GetPlaceIdSamples(Self: Session): Arrays.Handle
	return Arrays.Structs(Self, Capture.PlaceIdSamples(Live(Self)), Capture.U64SampleAt)
end

const function GetUtcTimestampSamples(Self: Session): Arrays.Handle
	return Arrays.Structs(Self, Capture.UtcTimestampSamples(Live(Self)), Capture.U64SampleAt)
end

const function FullSyncAll()
	for _, Self in Sessions do
		if Self.Backing and (Self.Backing :: Backing).SlotId ~= nil then
			SetClearCacheOnSyncRequired(Self)
			SetSyncRequired(Self)
		end
	end
end

const function SlotDataChanged(SlotId: number)
	for _, Self in Sessions do
		if Self.Backing and (Self.Backing :: Backing).SlotId == SlotId then
			SetSyncRequired(Self)
		end
	end
end

function Methods.OpenFromMem(Data: buffer | string): Session
	const Copy = if type(Data) == "string" then buffer.fromstring(Data) else buffer.create(buffer.len(Data))

	if type(Data) ~= "string" then
		buffer.copy(Copy, 0, Data)
	end

	const Size = buffer.len(Copy)

	Memory.Acquire(Size)

	return New({ Size = Size, Data = Copy, Provider = nil }, nil, NextSessionId(), Size)
end

Methods.OpenFromExternalProvider = OpenFromExternalProvider

function Methods.OpenFromBuffer(Data: buffer): Session?
	local Held: buffer? = Data

	const function Read(Target: buffer, TargetOffset: number, BlockId: number, Offset: number, Size: number): number
		buffer.copy(Target, TargetOffset, Held :: buffer, Offset, Size)

		return Size
	end

	const function Size(): number
		return if Held then buffer.len(Held) else 0
	end

	const function Open(): boolean
		return true
	end

	const function Close()
		Held = nil
	end

	return OpenBacking({
		Provider = { Read = Read, Size = Size },
		Open = Open,
		Close = Close,
		SlotId = nil,
	})
end

Methods.OpenFromSlot = OpenFromSlot
Methods.OpenFromFile = OpenFromFile

function Methods.OpenFromLiveData(): Session?
	if IsCliMode then
		return OpenFromFile((Process :: typeof(require("@lute/process"))).args[2])
	end

	return OpenFromSlot(0)
end

function Methods.Dispose(Self: Session)
	const Captured = Self.Capture

	if not Captured then
		return
	end

	Capture.Close(Captured)

	if const Backing = Self.Backing then
		Backing.Close()
	end

	Sessions[Self.SessionId] = nil
	Self.Capture = nil
	Self.Control.Target = FullSyncAll
	table.clear(Self.LabelCache)
	Memory.Release(Self.OwnedBytes)
	Self.OwnedBytes = 0
end

function Methods.SyncWithDataSource(Self: Session): boolean
	const Success = Capture.Sync(Live(Self))

	Self.NeedCheckSync = false

	return Success
end

Methods.SetSyncRequired = SetSyncRequired
Methods.SetClearCacheOnSyncRequired = SetClearCacheOnSyncRequired
Methods.SyncIfRequired = SyncIfRequired

function Methods.IsValid(Self: Session): boolean
	return Capture.IsValid(Live(Self))
end

function Methods.GetDataFormatVersion(Self: Session): number
	return Capture.DataFormatVersion(Live(Self))
end

function Methods.GetTrackCount(Self: Session): number
	return Capture.TrackCount(Live(Self))
end

Methods.GetTracks = GetTracks

function Methods.FetchTracks(Self: Session): { { [string]: unknown }? }
	return FetchAllAndDispose(GetTracks(Self), Arrays.StructFetchAll)
end

function Methods.GetSegmentCount(Self: Session, TrackIndex: number): number
	return Capture.SegmentCount(Live(Self), TrackIndex)
end

Methods.GetSegments = GetSegments

function Methods.FetchSegments(Self: Session, TrackIndex: number): { { [string]: unknown }? }
	return FetchAllAndDispose(GetSegments(Self, TrackIndex), Arrays.StructFetchAll)
end

function Methods.SelectTrack(Self: Session, TrackIndex: number): boolean
	return Capture.SelectTrack(Live(Self), TrackIndex)
end

function Methods.SelectSegment(Self: Session, SegmentIndex: number): boolean
	return Capture.SelectSegment(Live(Self), SegmentIndex)
end

function Methods.WithDataLock(Self: Session, Callback: () -> unknown): (boolean, unknown)
	if not Capture.PushDataLock(Live(Self)) then
		return false, nil
	end

	Self.DataLockDepth += 1

	const Success, Result = pcall(Callback)

	Self.DataLockDepth -= 1
	Capture.PopDataLock(Live(Self))

	if not Success then
		error(Result, 0)
	end

	return true, Result
end

function Methods.EnableLabelCache(Self: Session, Enabled: boolean)
	Self.LabelCacheEnabled = Enabled

	if not Enabled then
		table.clear(Self.LabelCache)
	end
end

function Methods.ClearLabelCache(Self: Session)
	table.clear(Self.LabelCache)
	Self.LabelCacheDirty = false
end

Methods.EnableObjectCache = EnableObjectCache

function Methods.ClearObjectCache(Self: Session)
	Capture.ClearCaches(Live(Self))

	if Self.ObjectCacheEnabled then
		ClearCache(Self)
	end
end

function Methods.GetObjSize(Self: Session): number
	return Live(Self).ObjSize
end

function Methods.GetGlobalDesc(Self: Session): Views.View?
	return GetCached(Self, Self.Cache[Capture.BucketShortTerm].GlobalDesc, nil, Capture.GlobalDesc)
end

function Methods.FetchGlobalDesc(Self: Session): { [string]: unknown }?
	return FetchCached(Self, Self.Cache[Capture.BucketShortTerm].GlobalDesc, nil, Capture.GlobalDesc)
end

function Methods.GetGeneralInfo(Self: Session): Views.View?
	return GetCached(Self, Self.Cache[Capture.BucketShortTerm].GeneralInfo, nil, Capture.GeneralInfo)
end

function Methods.FetchGeneralInfo(Self: Session): { [string]: unknown }?
	return FetchCached(Self, Self.Cache[Capture.BucketShortTerm].GeneralInfo, nil, Capture.GeneralInfo)
end

function Methods.GetGroupIdMax(Self: Session): number
	return Capture.GroupIdMax(Live(Self))
end

function Methods.GetGroupDesc(Self: Session, GroupId: number): Views.View?
	return GetCached(Self, Self.Cache[Capture.BucketLongTerm].GroupDesc, GroupId, Capture.GroupDesc)
end

function Methods.FetchGroupDesc(Self: Session, GroupId: number): { [string]: unknown }?
	return FetchCached(Self, Self.Cache[Capture.BucketLongTerm].GroupDesc, GroupId, Capture.GroupDesc)
end

Methods.GetTimerIds = GetTimerIds

function Methods.FetchTimerIds(Self: Session): { number }
	return FetchAllAndDispose(GetTimerIds(Self), Arrays.ScalarFetchAll)
end

function Methods.GetTimerDesc(Self: Session, TimerId: number): Views.View?
	return GetCached(Self, Self.Cache[Capture.BucketLongTerm].TimerDesc, TimerId, Capture.TimerDesc)
end

function Methods.FetchTimerDesc(Self: Session, TimerId: number): { [string]: unknown }?
	return FetchCached(Self, Self.Cache[Capture.BucketLongTerm].TimerDesc, TimerId, Capture.TimerDesc)
end

Methods.GetCounterIds = GetCounterIds

function Methods.FetchCounterIds(Self: Session): { number }
	return FetchAllAndDispose(GetCounterIds(Self), Arrays.ScalarFetchAll)
end

function Methods.GetCounterDesc(Self: Session, CounterId: number): Views.View?
	return GetCached(Self, Self.Cache[Capture.BucketLongTerm].CounterDesc, CounterId, Capture.CounterDesc)
end

function Methods.FetchCounterDesc(Self: Session, CounterId: number): { [string]: unknown }?
	return FetchCached(Self, Self.Cache[Capture.BucketLongTerm].CounterDesc, CounterId, Capture.CounterDesc)
end

Methods.GetCounterSamples = GetCounterSamples

function Methods.FetchCounterSamples(Self: Session, CounterId: number): { { [string]: unknown }? }
	return FetchAllAndDispose(GetCounterSamples(Self, CounterId), Arrays.SampleFetchAll)
end

function Methods.GetLastCounterSample(Self: Session, CounterId: number): Views.View?
	return Capture.LastCounterSample(Live(Self), CounterId)
end

function Methods.FetchLastCounterSample(Self: Session, CounterId: number): { [string]: unknown }?
	return Views.Unpack(Capture.LastCounterSample(Live(Self), CounterId))
end

function Methods.GetThreadDesc(Self: Session, ThreadId: number): Views.View?
	return GetCached(Self, Self.Cache[Capture.BucketLongTerm].ThreadDesc, ThreadId, Capture.ThreadDesc)
end

function Methods.FetchThreadDesc(Self: Session, ThreadId: number): { [string]: unknown }?
	return FetchCached(Self, Self.Cache[Capture.BucketLongTerm].ThreadDesc, ThreadId, Capture.ThreadDesc)
end

function Methods.GetThreadIdGpu(Self: Session): number
	return Capture.ThreadIdGpu(Live(Self))
end

Methods.GetThreadIds = GetThreadIds

function Methods.FetchThreadIds(Self: Session): { number }
	return FetchAllAndDispose(GetThreadIds(Self), Arrays.ScalarFetchAll)
end

function Methods.GetFrameIdMin(Self: Session): number
	return Capture.FrameIdMin(Live(Self))
end

function Methods.GetFrameIdMax(Self: Session): number
	return Capture.FrameIdMax(Live(Self))
end

function Methods.GetFrameDesc(Self: Session, FrameId: number): Views.View?
	return Capture.FrameDesc(Live(Self), FrameId)
end

function Methods.FetchFrameDesc(Self: Session, FrameId: number): { [string]: unknown }?
	return Views.Unpack(Capture.FrameDesc(Live(Self), FrameId))
end

Methods.GetPlaceIdSamples = GetPlaceIdSamples

function Methods.FetchPlaceIdSamples(Self: Session): { { [string]: unknown }? }
	return FetchAllAndDispose(GetPlaceIdSamples(Self), Arrays.StructFetchAll)
end

Methods.GetUtcTimestampSamples = GetUtcTimestampSamples

function Methods.FetchUtcTimestampSamples(Self: Session): { { [string]: unknown }? }
	return FetchAllAndDispose(GetUtcTimestampSamples(Self), Arrays.StructFetchAll)
end

function Methods.CreateLogIterator(Self: Session): LogIterator.LogIterator
	return LogIterator.New(Self, Live(Self))
end

function Methods.CreateCounterIterator(Self: Session): CounterIterator.CounterIterator
	return CounterIterator.New(Live(Self))
end

function Methods.FindGroupId(Self: Session, NameMask: unknown, CaseSensitive: unknown): number
	return Find.Groups(Live(Self), NameMask, CaseSensitive, 1)[1] or 0
end

function Methods.FindGroupIds(Self: Session, NameMask: unknown, CaseSensitive: unknown): { number }
	return Find.Groups(Live(Self), NameMask, CaseSensitive, 0)
end

function Methods.FindTimerId(Self: Session, NameMask: unknown, CaseSensitive: unknown): number
	return Find.Timers(Live(Self), NameMask, CaseSensitive, 1)[1] or 0
end

function Methods.FindTimerIds(Self: Session, NameMask: unknown, CaseSensitive: unknown): { number }
	return Find.Timers(Live(Self), NameMask, CaseSensitive, 0)
end

Methods.GetTimerIdsByGroupId = GetTimerIdsByGroupId

function Methods.FetchTimerIdsByGroupId(Self: Session, GroupId: number): { number }
	return FetchAllAndDispose(GetTimerIdsByGroupId(Self, GroupId), Arrays.ScalarFetchAll)
end

Methods.GetTimerIdsByGroupNames = GetTimerIdsByGroupNames

function Methods.FetchTimerIdsByGroupNames(Self: Session, NameMask: unknown, CaseSensitive: unknown): { number }
	return FetchAllAndDispose(GetTimerIdsByGroupNames(Self, NameMask, CaseSensitive), Arrays.ScalarFetchAll)
end

function Methods.FindCounterId(Self: Session, NameMask: unknown, CaseSensitive: unknown): number
	return Find.Counters(Live(Self), NameMask, CaseSensitive, 1)[1] or 0
end

function Methods.FindCounterIds(Self: Session, NameMask: unknown, CaseSensitive: unknown): { number }
	return Find.Counters(Live(Self), NameMask, CaseSensitive, 0)
end

function Methods.FindThreadId(Self: Session, NameMask: unknown, CaseSensitive: unknown): number
	return Find.Threads(Live(Self), NameMask, CaseSensitive, 1)[1] or 0
end

function Methods.FindThreadIds(Self: Session, NameMask: unknown, CaseSensitive: unknown): { number }
	return Find.Threads(Live(Self), NameMask, CaseSensitive, 0)
end

return {
	Class = Methods,
	Live = Live,
	SyncIfRequired = SyncIfRequired,
	FullSyncAll = FullSyncAll,
	SlotDataChanged = SlotDataChanged,
}
