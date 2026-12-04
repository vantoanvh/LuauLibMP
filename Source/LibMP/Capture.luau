--!strict
--!native
--!optimize 2

--[[
	A capture session: the container, its tracks and segments, the KV stores of the active
	segment, the queries that read descriptions and arrays from them, and the C API caches
	whose state is observable (array and scalar caches, object cache bucket invalidation,
	GetObjSize).

	Ports: mp_api/c_api.cpp (MpSession lifecycle, MpScanTracks, MpFindKVStore, MpGetActiveProxy,
	queries, caches, array element accessors), c_api_private.h (MpSession, MpArray, CheckSync),
	block_ex.h, kv_store_ex.h, uid_ex.h, gprx_container/lockable.h (data lock levels).
]]

const Container = require("./Container")
const KvStore = require("./KvStore")
const Views = require("./Views")

const BlockTypeKvStore = 1070
const BlockTypeBasicMeta = 2050
const BlockTypeTrackStart = 2070
const BlockTypeTrackFinish = 2071
const BlockTypeSegmentStart = 2080
const BlockTypeSegmentFinish = 2081

const SubtypeGeneric = 0
const SubtypeShortTerm = 1
const SubtypeLongTerm = 2
const SubtypeFrames = 3
const SubtypeFramesEx = 4
const SubtypeCounters = 5
const SubtypeCount = 7

const QueryGlobalDesc = 1
const QueryGeneralInfo = 2
const QueryCounterIds = 10
const QueryCounterDesc = 11
const QueryGroupIdMax = 12
const QueryGroupDesc = 13
const QueryTimerIds = 14
const QueryTimerDesc = 15
const QueryThreadIds = 16
const QueryThreadDesc = 17
const QueryThreadIdGpu = 18
const QueryFrameIdMin = 30
const QueryFrameIdMax = 31
const QueryFrameDesc = 32
const QueryLabelBufferRegions = 42
const QueryCounterSamples = 50
const QueryPlaceIdSamples = 51
const QueryUtcTimestampSamples = 52
const BigOperationMarker = 127

const BucketShortTerm = 1
const BucketLongTerm = 2

const FrameSkipLimit = 16384
const LockLevelMax = 8
const RecordSize = 4
const U32Range = 2 ^ 32
const GlobalDescSize = 8
const TrackDescSize = 24
const SegmentDescSize = 32
const SampleSize = 16
const AppTypeMax = 3

const NotificationLabelRegionsChanged = 1
const NotificationLabelCacheReset = 2

export type Array = {
	Entries: { number },
	ValueSize: number,
	Count: number,
	IsValid: boolean,
}

type FrameProxy = {
	Stores: { KvStore.Store },
	FrameIdMax: number,
}

type BlockIdSet = { [number]: boolean }

export type Capture = {
	Container: Container.Container,
	IsClosed: boolean,
	SyncRequired: boolean,
	ClearCacheOnSyncRequired: boolean,
	BasicMetaFrameIdMax: number,

	Tracks: Array?,
	TrackSegments: { Array },
	SelectedTrack: number,
	SelectedSegment: number,

	GenericStores: { KvStore.Store },
	SubtypeProxies: { [number]: { FrameProxy } },

	CacheEnabled: boolean,
	ArrayCache: { [number]: { [number]: { [number]: Array } } },
	ArrayBucketBlockIds: { [number]: BlockIdSet },
	ObjectBucketBlockIds: { [number]: BlockIdSet },
	ScalarCache: { [number]: number },
	ObjSize: number,
	ObjectLocatorIndex: number,
	ObjectLocatorBlockId: number,
	LockLevel: number,

	LabelLookupDirty: boolean,
	LabelCache: { [number]: { [string]: string } },

	Iterators: { [unknown]: (unknown) -> () },

	OnClearBuckets: (Buckets: { number }) -> (),
	OnNotify: (Flags: number) -> (),
}

const DoubleScratch = buffer.create(8)

const function QueryKey(Operation: number, Argument: number?): number
	if Argument then
		return bit32.bor(bit32.lshift(Operation, 24), bit32.band(Argument, 0xFFFFFF))
	end

	return bit32.bor(bit32.lshift(BigOperationMarker, 24), Operation)
end

const function WordsToDouble(Low: number, High: number): number
	buffer.writeu32(DoubleScratch, 0, bit32.lshift(Low, 4))
	buffer.writeu32(DoubleScratch, 4, bit32.bor(bit32.lshift(High, 2), bit32.rshift(Low, 28)))

	return buffer.readf64(DoubleScratch, 0)
end

const function NewArray(): Array
	return {
		Entries = {},
		ValueSize = 0,
		Count = 0,
		IsValid = false,
	}
end

const function RecordAt(Records: Array, Index: number): (number, number, number, number)
	const Base = Index * RecordSize

	return Records.Entries[Base + 1], Records.Entries[Base + 2], Records.Entries[Base + 3], Records.Entries[Base + 4]
end

const function RecordBounds(Records: Array, Index: number): (number, number)
	const Base = Index * RecordSize

	return Records.Entries[Base + 2], Records.Entries[Base + 4]
end

const function PutRecord(Records: Array, Id: number, Number: number)
	const Entries = Records.Entries

	table.insert(Entries, Id)
	table.insert(Entries, Number)
	table.insert(Entries, Id)
	table.insert(Entries, Number)
end

const function ModifyLastFinish(Records: Array, Id: number, Number: number)
	const Entries = Records.Entries
	const Count = #Entries

	if Count < RecordSize then
		return
	end

	Entries[Count - 1] = Id
	Entries[Count] = Number
end

const function ClearTrackSegments(Self: Capture)
	Self.Tracks = nil
	Self.TrackSegments = {}
	Self.SelectedTrack = 0
	Self.SelectedSegment = 0
end

const function ScanTracks(Self: Capture)
	const PreviousTrack = Self.SelectedTrack
	const PreviousSegment = Self.SelectedSegment
	const Blocks = Self.Container.Blocks

	ClearTrackSegments(Self)

	local HasTracks = false

	for _, Block in Blocks do
		if Block.Type == BlockTypeTrackStart or Block.Type == BlockTypeSegmentStart then
			HasTracks = true

			break
		end
	end

	if not HasTracks then
		return
	end

	const Tracks = NewArray()
	const TrackSegments: { Array } = {}

	Tracks.ValueSize = RecordSize
	Tracks.IsValid = true

	for Number, Block in Blocks do
		const Type = Block.Type
		const BlockNumber = Number - 1

		if Type == BlockTypeTrackStart then
			PutRecord(Tracks, Block.Id, BlockNumber)
			table.insert(TrackSegments, NewArray())
		elseif Type == BlockTypeSegmentStart then
			if Tracks.Entries[1] == nil then
				PutRecord(Tracks, 0, 0)
				table.insert(TrackSegments, NewArray())
			end

			PutRecord(TrackSegments[#TrackSegments], Block.Id, BlockNumber)
		elseif Type == BlockTypeTrackFinish and Tracks.Entries[1] ~= nil then
			ModifyLastFinish(Tracks, Block.Id, BlockNumber)
		elseif Type == BlockTypeSegmentFinish and Tracks.Entries[1] ~= nil then
			ModifyLastFinish(TrackSegments[#TrackSegments], Block.Id, BlockNumber)
		end
	end

	Tracks.Count = #Tracks.Entries // RecordSize

	for _, Segments in TrackSegments do
		Segments.ValueSize = RecordSize
		Segments.IsValid = true
		Segments.Count = #Segments.Entries // RecordSize
	end

	Self.Tracks = Tracks
	Self.TrackSegments = TrackSegments
	Self.SelectedTrack = math.min(PreviousTrack, Tracks.Count - 1)

	const SegmentCount = TrackSegments[Self.SelectedTrack + 1].Count

	Self.SelectedSegment = if SegmentCount > 0 then math.min(PreviousSegment, SegmentCount - 1) else 0
end

const function ActiveSegmentBounds(Self: Capture): (number, number)
	const BlockCount = #Self.Container.Blocks

	if BlockCount == 0 then
		return 0, 0
	end

	const Tracks = Self.Tracks

	if not Tracks or #Self.TrackSegments == 0 then
		return 0, BlockCount - 1
	end

	const TrackIndex = math.min(Self.SelectedTrack, #Self.TrackSegments - 1)
	const Segments = Self.TrackSegments[TrackIndex + 1]

	if Segments.Count > 0 then
		return RecordBounds(Segments, math.min(Self.SelectedSegment, Segments.Count - 1))
	end

	return RecordBounds(Tracks, TrackIndex)
end

const function RecordBlock(Self: Capture, Id: number, Number: number, Type: number): Container.Block?
	if Id == 0 then
		return nil
	end

	const Block = Self.Container.Blocks[Number + 1]

	if not Block or Block.Id ~= Id or Block.Type ~= Type then
		return nil
	end

	return Block
end

const function NewStores(Blocks: { Container.Block }): { KvStore.Store }
	const Stores = table.create(#Blocks) :: { KvStore.Store }

	for Index, Block in Blocks do
		Stores[Index] = KvStore.NewStore(Block)
	end

	return Stores
end

const function SameIds(Left: BlockIdSet, Right: BlockIdSet): boolean
	for Id in Left do
		if not Right[Id] then
			return false
		end
	end

	for Id in Right do
		if not Left[Id] then
			return false
		end
	end

	return true
end

const function ClearArrayCache(Self: Capture, Bucket: number?)
	if Bucket then
		Self.ArrayCache[Bucket] = {}
	else
		Self.ArrayCache = { [BucketShortTerm] = {}, [BucketLongTerm] = {} }
	end
end

const function FindKvStores(Self: Capture, ForceClearCaches: boolean)
	const Blocks = Self.Container.Blocks

	if #Blocks == 0 then
		return
	end

	const BySubtype = table.create(SubtypeCount) :: { { Container.Block } }
	const ShortTermIds: BlockIdSet = {}
	const LongTermIds: BlockIdSet = {}

	for Subtype = 1, SubtypeCount do
		BySubtype[Subtype] = {}
	end

	const Start, Finish = ActiveSegmentBounds(Self)

	for Number = Start, Finish do
		const Block = Blocks[Number + 1]

		if Block.Type == BlockTypeKvStore then
			const Subtype = if Block.TypeMeta >= SubtypeCount then SubtypeGeneric else Block.TypeMeta

			table.insert(BySubtype[Subtype + 1], Block)

			if Subtype == SubtypeLongTerm then
				LongTermIds[Block.Id] = true
			else
				ShortTermIds[Block.Id] = true
			end
		end
	end

	const GenericBlocks = BySubtype[SubtypeGeneric + 1]

	Self.GenericStores = NewStores(GenericBlocks)

	for Subtype = SubtypeGeneric + 1, SubtypeCount - 1 do
		const SubtypeBlocks = BySubtype[Subtype + 1]
		const Proxies: { FrameProxy } = {}

		if #SubtypeBlocks == 0 then
			if Subtype == SubtypeLongTerm then
				for _, Block in GenericBlocks do
					LongTermIds[Block.Id] = true
				end
			end
		elseif Subtype == SubtypeFrames or Subtype == SubtypeFramesEx then
			for _, Block in SubtypeBlocks do
				table.insert(Proxies, { Stores = { KvStore.NewStore(Block) }, FrameIdMax = Block.Meta1High })
			end
		else
			table.insert(Proxies, { Stores = NewStores(SubtypeBlocks), FrameIdMax = U32Range - 1 })
		end

		Self.SubtypeProxies[Subtype] = Proxies
	end

	if Self.CacheEnabled then
		if ForceClearCaches or not SameIds(Self.ArrayBucketBlockIds[BucketShortTerm], ShortTermIds) then
			ClearArrayCache(Self, BucketShortTerm)
		end

		if ForceClearCaches or not SameIds(Self.ArrayBucketBlockIds[BucketLongTerm], LongTermIds) then
			ClearArrayCache(Self, BucketLongTerm)
		end
	end

	Self.ArrayBucketBlockIds = { [BucketShortTerm] = ShortTermIds, [BucketLongTerm] = LongTermIds }
end

const function ActiveStores(Self: Capture, Subtype: number, FrameId: number): { KvStore.Store }
	const Proxies = Self.SubtypeProxies[Subtype]

	if not Proxies or #Proxies == 0 then
		return Self.GenericStores
	end

	for Index = 1, #Proxies - 1 do
		if FrameId <= Proxies[Index].FrameIdMax then
			return Proxies[Index].Stores
		end
	end

	return Proxies[#Proxies].Stores
end

const function CheckBasicMeta(Self: Capture): boolean
	const Block = Self.Container.Blocks[2]

	if not Block or Block.Type ~= BlockTypeBasicMeta then
		return false
	end

	const FrameIdMax = Block.Meta1High
	const Exceeded = FrameIdMax > Self.BasicMetaFrameIdMax and FrameIdMax - Self.BasicMetaFrameIdMax > FrameSkipLimit

	Self.BasicMetaFrameIdMax = FrameIdMax

	return Exceeded
end

const function InvalidateLabelLookup(Self: Capture, Flags: number)
	Self.LabelLookupDirty = true

	if Flags ~= 0 then
		Self.OnNotify(Flags)
	end
end

const function ClearObjectBuckets(Self: Capture)
	Self.ObjectBucketBlockIds = { [BucketShortTerm] = {}, [BucketLongTerm] = {} }
end

const function Sync(Self: Capture): boolean
	const ChangeWasNotified = Self.SyncRequired
	const Cleared: { number } = {}
	const Removed, GenerationChanged = Container.Sync(Self.Container)
	const FrameSkipped = CheckBasicMeta(Self)
	local Force = GenerationChanged

	if not Force and (FrameSkipped or Self.ClearCacheOnSyncRequired) then
		Force = true
		Container.ClearCaches(Self.Container)
	end

	if Self.CacheEnabled then
		Self.ScalarCache = {}

		for Bucket = BucketShortTerm, BucketLongTerm do
			const Ids = Self.ObjectBucketBlockIds[Bucket]
			local NeedsClear = Force

			for _, Id in Removed do
				if NeedsClear then
					break
				end

				NeedsClear = Ids[Id] == true
			end

			if NeedsClear then
				Self.ObjectBucketBlockIds[Bucket] = {}
				table.insert(Cleared, Bucket)
			end
		end
	end

	ScanTracks(Self)
	FindKvStores(Self, Force)

	local Flags = if ChangeWasNotified then 0 else NotificationLabelRegionsChanged

	if Force then
		Self.LabelCache = {}
		Flags = bit32.bor(Flags, NotificationLabelRegionsChanged, NotificationLabelCacheReset)
	end

	InvalidateLabelLookup(Self, Flags)
	Self.OnClearBuckets(Cleared)
	Self.SyncRequired = false
	Self.ClearCacheOnSyncRequired = false

	return true
end

const function CheckSync(Self: Capture)
	if Self.SyncRequired then
		Sync(Self)
	end
end

const function SetSyncRequired(Self: Capture)
	if Self.SyncRequired then
		return
	end

	Self.SyncRequired = true
	InvalidateLabelLookup(Self, NotificationLabelRegionsChanged)
end

const function Open(Source: Container.Source, OnClearBuckets: (Buckets: { number }) -> (), OnNotify: (Flags: number) -> ()): Capture
	const Self = {
		Container = Container.Open(Source),
		IsClosed = false,
		SyncRequired = false,
		ClearCacheOnSyncRequired = false,
		BasicMetaFrameIdMax = 0,
		Tracks = nil :: Array?,
		TrackSegments = {} :: { Array },
		SelectedTrack = 0,
		SelectedSegment = 0,
		GenericStores = {},
		SubtypeProxies = {},
		CacheEnabled = false,
		ArrayCache = { [BucketShortTerm] = {}, [BucketLongTerm] = {} },
		ArrayBucketBlockIds = { [BucketShortTerm] = {}, [BucketLongTerm] = {} },
		ObjectBucketBlockIds = { [BucketShortTerm] = {}, [BucketLongTerm] = {} },
		ScalarCache = {},
		ObjSize = 0,
		ObjectLocatorIndex = 0,
		ObjectLocatorBlockId = 0,
		LockLevel = 0,
		LabelLookupDirty = true,
		LabelCache = {},
		Iterators = {},
		OnClearBuckets = OnClearBuckets,
		OnNotify = OnNotify,
	}

	CheckBasicMeta(Self)
	ScanTracks(Self)
	FindKvStores(Self, false)

	return Self
end

const function Close(Self: Capture)
	for Iterator, Detach in Self.Iterators do
		Detach(Iterator)
	end

	table.clear(Self.Iterators)
	Container.Close(Self.Container)
	Self.IsClosed = true
end

const function EnableCaches(Self: Capture, Enabled: boolean)
	if not Enabled then
		ClearObjectBuckets(Self)
		ClearArrayCache(Self)
		Self.ScalarCache = {}
	end

	Self.CacheEnabled = Enabled
end

const function ClearCaches(Self: Capture)
	if Self.CacheEnabled then
		ClearObjectBuckets(Self)
		ClearArrayCache(Self)
		Self.ScalarCache = {}
	end
end

const function IsValid(Self: Capture): boolean
	CheckSync(Self)

	return Self.Container.IsValid
end

const function DataFormatVersion(Self: Capture): number
	CheckSync(Self)

	return Self.Container.DataFormatMajor * 65536 + Self.Container.DataFormatMinor
end

const function PushDataLock(Self: Capture): boolean
	CheckSync(Self)

	if Self.LockLevel >= LockLevelMax then
		return false
	end

	Self.LockLevel += 1

	return true
end

const function PopDataLock(Self: Capture): boolean
	CheckSync(Self)

	if Self.LockLevel == 0 then
		return false
	end

	Self.LockLevel -= 1

	return true
end

const function TrackCount(Self: Capture): number
	CheckSync(Self)

	return if Self.Tracks then (Self.Tracks :: Array).Count else 0
end

const function GetTracks(Self: Capture): Array?
	CheckSync(Self)

	return Self.Tracks
end

const function SegmentCount(Self: Capture, TrackIndex: number): number
	CheckSync(Self)

	const Segments = Self.TrackSegments[TrackIndex + 1]

	return if Segments and TrackIndex >= 0 then Segments.Count else 0
end

const function GetSegments(Self: Capture, TrackIndex: number): Array?
	CheckSync(Self)

	return if TrackIndex >= 0 then Self.TrackSegments[TrackIndex + 1] else nil
end

const function TrackDescAt(Self: Capture, Records: Array?, Index: number): Views.View?
	CheckSync(Self)
	Self.ObjSize = 0

	if not Records or Records ~= Self.Tracks or Index < 0 or Index >= Records.Count or Index >= #Self.TrackSegments then
		return nil
	end

	const StartId, StartNumber = RecordAt(Records, Index)
	local AppType = 0

	if StartId ~= 0 then
		const Start = RecordBlock(Self, StartId, StartNumber, BlockTypeTrackStart)

		if not Start then
			return nil
		end

		if bit32.band(Start.Meta0Low, 0xFF) <= AppTypeMax then
			AppType = bit32.band(Start.Meta0Low, 0xFF)
		end
	end

	local FirstStart: Container.Block? = nil
	local LastFinish: Container.Block? = nil
	const Segments = Self.TrackSegments[Index + 1]

	if Segments.Count > 0 then
		const FirstId, FirstNumber = RecordAt(Segments, 0)
		const LastBase = (Segments.Count - 1) * RecordSize
		const LastStartId = Segments.Entries[LastBase + 1]
		const LastFinishId = Segments.Entries[LastBase + 3]
		const LastFinishNumber = Segments.Entries[LastBase + 4]

		FirstStart = RecordBlock(Self, FirstId, FirstNumber, BlockTypeSegmentStart)

		if not FirstStart then
			return nil
		end

		if LastStartId ~= LastFinishId then
			LastFinish = RecordBlock(Self, LastFinishId, LastFinishNumber, BlockTypeSegmentFinish)

			if not LastFinish then
				return nil
			end
		end
	end

	const Data = buffer.create(TrackDescSize)

	if const Block = FirstStart then
		buffer.writeu32(Data, 0, Block.Meta1Low)
		buffer.writeu32(Data, 4, Block.Meta1High)
	end

	if const Block = LastFinish then
		buffer.writeu32(Data, 8, Block.Meta1Low)
		buffer.writeu32(Data, 12, Block.Meta1High)
	end

	buffer.writeu8(Data, 16, AppType)
	Self.ObjSize = TrackDescSize

	return Views.New(Views.TrackDesc, Data, 0)
end

const function SegmentDescAt(Self: Capture, Records: Array?, Index: number): Views.View?
	CheckSync(Self)
	Self.ObjSize = 0

	if not Records or Index < 0 or Index >= Records.Count then
		return nil
	end

	const StartId, StartNumber, FinishId, FinishNumber = RecordAt(Records, Index)
	const Start = RecordBlock(Self, StartId, StartNumber, BlockTypeSegmentStart)

	if not Start then
		return nil
	end

	const Data = buffer.create(SegmentDescSize)

	if StartId ~= FinishId then
		const Finish = RecordBlock(Self, FinishId, FinishNumber, BlockTypeSegmentFinish)

		if not Finish then
			return nil
		end

		buffer.writeu32(Data, 8, Finish.Meta1Low)
		buffer.writeu32(Data, 12, Finish.Meta1High)
		buffer.writeu32(Data, 20, Finish.Meta0Low)
		buffer.writeu32(Data, 28, Finish.Meta0High)
	end

	buffer.writeu32(Data, 0, Start.Meta1Low)
	buffer.writeu32(Data, 4, Start.Meta1High)
	buffer.writeu32(Data, 16, Start.Meta0Low)
	buffer.writeu32(Data, 24, Start.Meta0High)
	Self.ObjSize = SegmentDescSize

	return Views.New(Views.SegmentDesc, Data, 0)
end

const function ApplySelection(Self: Capture, TrackIndex: number, SegmentIndex: number): boolean
	if Self.SelectedTrack == TrackIndex and Self.SelectedSegment == SegmentIndex then
		return true
	end

	Self.SelectedTrack = TrackIndex
	Self.SelectedSegment = SegmentIndex
	ClearCaches(Self)
	FindKvStores(Self, true)
	InvalidateLabelLookup(Self, NotificationLabelRegionsChanged)
	Self.OnClearBuckets({ BucketShortTerm, BucketLongTerm })

	return true
end

const function SelectTrack(Self: Capture, TrackIndex: number): boolean
	CheckSync(Self)

	if TrackIndex < 0 or TrackIndex >= #Self.TrackSegments then
		return false
	end

	return ApplySelection(Self, TrackIndex, 0)
end

const function SelectSegment(Self: Capture, SegmentIndex: number): boolean
	CheckSync(Self)

	const Segments = Self.TrackSegments[Self.SelectedTrack + 1]

	if not Segments or SegmentIndex < 0 or SegmentIndex >= Segments.Count then
		return false
	end

	return ApplySelection(Self, Self.SelectedTrack, SegmentIndex)
end

const function QueryObject(Self: Capture, Bucket: number?, Subtype: number, FrameId: number, Key: number, Size: number): (buffer?, number)
	Self.ObjSize = Size

	const Value, Position, ValueSize = KvStore.ProxyGet(Self.Container, ActiveStores(Self, Subtype, FrameId), Key, 0)

	if not Value then
		return nil, 0
	end

	if ValueSize ~= 2 then
		Self.ObjectLocatorIndex = 0
		Self.ObjectLocatorBlockId = 0

		return nil, 0
	end

	const ElementIndex = bit32.band(buffer.readu32(Value, Position), KvStore.ValueMask)
	const BlockId = bit32.band(buffer.readu32(Value, Position + 4), KvStore.ValueMask)

	Self.ObjectLocatorIndex = ElementIndex
	Self.ObjectLocatorBlockId = BlockId

	const Data, DataPosition, ObjectSize = Container.Object(Self.Container, ElementIndex, BlockId, Size, Size == 0)

	Self.ObjSize = ObjectSize

	if Data and Bucket and Self.CacheEnabled then
		Self.ObjectBucketBlockIds[Bucket][BlockId] = true
	end

	if Size ~= 0 then
		return Data, DataPosition
	end

	if not Data or ObjectSize == 0 or ObjectSize > U32Range - 5 then
		Self.ObjSize = 0

		return nil, 0
	end

	return Data, DataPosition + buffer.readu32(Data, DataPosition)
end

const function QueryTable(Self: Capture, Class: Views.Class, Bucket: number?, Subtype: number, FrameId: number, Key: number): Views.View?
	const Data, Position = QueryObject(Self, Bucket, Subtype, FrameId, Key, 0)

	return if Data then Views.New(Class, Data, Position) else nil
end

const function QueryArray(Self: Capture, Subtype: number, Key: number): Array
	const Values, ValueSize, Count = KvStore.ProxyGetAll(Self.Container, ActiveStores(Self, Subtype, 0), Key)

	return {
		Entries = Values or {},
		ValueSize = ValueSize,
		Count = Count,
		IsValid = Values ~= nil,
	}
end

const function QueryArrayCached(Self: Capture, Bucket: number, Subtype: number, Operation: number, Argument: number?): Array
	CheckSync(Self)

	const Key = QueryKey(Operation, Argument)

	if not Self.CacheEnabled then
		return QueryArray(Self, Subtype, Key)
	end

	const ByOperation = Self.ArrayCache[Bucket]
	local Slots = ByOperation[Operation]

	if not Slots then
		Slots = {}
		ByOperation[Operation] = Slots
	end

	const Slot = if Argument then bit32.band(Argument, 0xFFFFFFFF) else 0

	if const Cached = Slots[Slot] then
		return Cached
	end

	const Result = QueryArray(Self, Subtype, Key)

	Slots[Slot] = Result

	return Result
end

const function QueryU32Cached(Self: Capture, Subtype: number, Operation: number): number
	CheckSync(Self)

	if Self.CacheEnabled then
		if const Cached = Self.ScalarCache[Operation] then
			return Cached
		end
	end

	const Value, Position, ValueSize = KvStore.ProxyGet(Self.Container, ActiveStores(Self, Subtype, 0), QueryKey(Operation), 0)
	const Result = if Value and ValueSize == 1 then bit32.band(buffer.readu32(Value, Position), KvStore.ValueMask) else 0

	if Self.CacheEnabled then
		Self.ScalarCache[Operation] = Result
	end

	return Result
end

const function GlobalDesc(Self: Capture): (buffer?, number)
	CheckSync(Self)

	return QueryObject(Self, BucketShortTerm, SubtypeShortTerm, 0, QueryKey(QueryGlobalDesc), GlobalDescSize)
end

const function GeneralInfo(Self: Capture): (buffer?, number)
	CheckSync(Self)

	return QueryObject(Self, BucketShortTerm, SubtypeShortTerm, 0, QueryKey(QueryGeneralInfo), 0)
end

const function GroupDesc(Self: Capture, GroupId: number): (buffer?, number)
	CheckSync(Self)

	return QueryObject(Self, BucketLongTerm, SubtypeLongTerm, 0, QueryKey(QueryGroupDesc, GroupId), 0)
end

const function TimerDesc(Self: Capture, TimerId: number): (buffer?, number)
	CheckSync(Self)

	return QueryObject(Self, BucketLongTerm, SubtypeLongTerm, 0, QueryKey(QueryTimerDesc, TimerId), 0)
end

const function CounterDesc(Self: Capture, CounterId: number): (buffer?, number)
	CheckSync(Self)

	return QueryObject(Self, BucketLongTerm, SubtypeLongTerm, 0, QueryKey(QueryCounterDesc, CounterId), 0)
end

const function ThreadDesc(Self: Capture, ThreadId: number): (buffer?, number)
	CheckSync(Self)

	return QueryObject(Self, BucketLongTerm, SubtypeLongTerm, 0, QueryKey(QueryThreadDesc, ThreadId), 0)
end

const function FrameDesc(Self: Capture, FrameId: number): Views.View?
	CheckSync(Self)

	return QueryTable(Self, Views.FrameDesc, nil, SubtypeFrames, FrameId, QueryKey(QueryFrameDesc, FrameId))
end

const function TimerIds(Self: Capture): Array
	return QueryArrayCached(Self, BucketLongTerm, SubtypeLongTerm, QueryTimerIds)
end

const function CounterIds(Self: Capture): Array
	return QueryArrayCached(Self, BucketLongTerm, SubtypeLongTerm, QueryCounterIds)
end

const function ThreadIds(Self: Capture): Array
	return QueryArrayCached(Self, BucketLongTerm, SubtypeLongTerm, QueryThreadIds)
end

const function CounterSamples(Self: Capture, CounterId: number): Array
	return QueryArrayCached(Self, BucketShortTerm, SubtypeCounters, QueryCounterSamples, CounterId)
end

const function LabelBufferRegions(Self: Capture): Array
	return QueryArrayCached(Self, BucketShortTerm, SubtypeShortTerm, QueryLabelBufferRegions)
end

const function PlaceIdSamples(Self: Capture): Array
	return QueryArrayCached(Self, BucketShortTerm, SubtypeShortTerm, QueryPlaceIdSamples)
end

const function UtcTimestampSamples(Self: Capture): Array
	return QueryArrayCached(Self, BucketShortTerm, SubtypeShortTerm, QueryUtcTimestampSamples)
end

const function CounterIdsCount(Self: Capture): number
	CheckSync(Self)

	const Found, Count = KvStore.ProxyContains(Self.Container, ActiveStores(Self, SubtypeLongTerm, 0), QueryKey(QueryCounterIds))

	return if Found then Count else 0
end

const function GroupIdMax(Self: Capture): number
	return QueryU32Cached(Self, SubtypeLongTerm, QueryGroupIdMax)
end

const function ThreadIdGpu(Self: Capture): number
	return QueryU32Cached(Self, SubtypeLongTerm, QueryThreadIdGpu)
end

const function FrameIdMin(Self: Capture): number
	return QueryU32Cached(Self, SubtypeShortTerm, QueryFrameIdMin)
end

const function FrameIdMax(Self: Capture): number
	return QueryU32Cached(Self, SubtypeShortTerm, QueryFrameIdMax)
end

const function IdAt(Records: Array?, Index: number): number
	if not Records or Index < 0 or Index >= Records.Count then
		return 0
	end

	return Records.Entries[Index + 1] or 0
end

const function SampleWords(Records: Array, Index: number): (number, number, number)
	if Records.ValueSize ~= 3 then
		return 0, 0, 0
	end

	const Base = Index * 3
	const Entries = Records.Entries

	return Entries[Base + 1], Entries[Base + 2], Entries[Base + 3]
end

const function CounterSampleValues(Records: Array, Index: number): (number, number)
	const FrameId, Low, High = SampleWords(Records, Index)

	return FrameId, WordsToDouble(Low, High)
end

const function U64SampleValues(Records: Array, Index: number): (number, number, number)
	const FrameId, Low, High = SampleWords(Records, Index)

	return FrameId, bit32.bor(Low, bit32.lshift(bit32.band(High, 3), 30)), bit32.rshift(High, 2)
end

const function U64SampleAt(Self: Capture, Records: Array?, Index: number): Views.View?
	if not Records or Index < 0 or Index >= Records.Count then
		return nil
	end

	const FrameId, Low, High = U64SampleValues(Records, Index)
	const Data = buffer.create(SampleSize)

	buffer.writeu32(Data, 0, FrameId)
	buffer.writeu32(Data, 8, Low)
	buffer.writeu32(Data, 12, High)
	Self.ObjSize = SampleSize

	return Views.New(Views.U64Sample, Data, 0)
end

const function CounterSampleAt(Self: Capture, Records: Array?, Index: number): Views.View?
	if not Records or Index < 0 or Index >= Records.Count then
		return nil
	end

	const FrameId, Value = CounterSampleValues(Records, Index)
	const Data = buffer.create(SampleSize)

	buffer.writeu32(Data, 0, FrameId)
	buffer.writef64(Data, 8, Value)
	Self.ObjSize = SampleSize

	return Views.New(Views.CounterSample, Data, 0)
end

const function CounterSampleTable(Self: Capture, Records: Array?, Index: number): { [string]: unknown }?
	if not Records or Index < 0 or Index >= Records.Count then
		return nil
	end

	const FrameId, Value = CounterSampleValues(Records, Index)

	Self.ObjSize = SampleSize

	return { FrameId = FrameId, Value = Value }
end

const function LastCounterSampleAt(Self: Capture, Records: Array?): Views.View?
	if not Records or Records.Count == 0 then
		return nil
	end

	return CounterSampleAt(Self, Records, Records.Count - 1)
end

const function CounterSampleIndexByFrameId(Records: Array, FrameId: number): number?
	const Count = Records.Count
	const Stride = Records.ValueSize
	const Entries = Records.Entries

	if not Records.IsValid or Count == 0 or Stride == 0 or #Entries < Count * Stride then
		return nil
	end

	const FirstId = Entries[1]
	const LastId = Entries[(Count - 1) * Stride + 1]

	if FrameId < FirstId or FrameId > LastId then
		return nil
	end

	if Count == 1 then
		return if FirstId == FrameId then 0 else nil
	end

	const Start = (FrameId - FirstId) * (Count - 1) // (LastId - FirstId)
	const Current = Entries[Start * Stride + 1]

	if Current == FrameId then
		return Start
	elseif Current < FrameId then
		for Index = Start + 1, Count - 1 do
			const Id = Entries[Index * Stride + 1]

			if Id == FrameId then
				return Index
			elseif Id > FrameId then
				break
			end
		end
	else
		for Index = Start - 1, 0, -1 do
			const Id = Entries[Index * Stride + 1]

			if Id == FrameId then
				return Index
			elseif Id < FrameId then
				break
			end
		end
	end

	return nil
end

const function CounterSampleByFrameId(Self: Capture, Records: Array?, FrameId: number): Views.View?
	if not Records then
		return nil
	end

	const Index = CounterSampleIndexByFrameId(Records, FrameId)

	return if Index then CounterSampleAt(Self, Records, Index) else nil
end

const function LastCounterSample(Self: Capture, CounterId: number): Views.View?
	CheckSync(Self)

	const Stores = ActiveStores(Self, SubtypeCounters, 0)
	const Value, Position, ValueSize = KvStore.ProxyGet(Self.Container, Stores, QueryKey(QueryCounterSamples, CounterId), KvStore.LastIndex)

	if not Value then
		return nil
	end

	const Data = buffer.create(SampleSize)

	if ValueSize == 3 then
		const Low = bit32.band(buffer.readu32(Value, Position + 4), KvStore.ValueMask)
		const High = bit32.band(buffer.readu32(Value, Position + 8), KvStore.ValueMask)

		buffer.writeu32(Data, 0, bit32.band(buffer.readu32(Value, Position), KvStore.ValueMask))
		buffer.writef64(Data, 8, WordsToDouble(Low, High))
	end

	Self.ObjSize = SampleSize

	return Views.New(Views.CounterSample, Data, 0)
end

return {
	BucketShortTerm = BucketShortTerm,
	BucketLongTerm = BucketLongTerm,
	NotificationLabelRegionsChanged = NotificationLabelRegionsChanged,
	NotificationLabelCacheReset = NotificationLabelCacheReset,

	Open = Open,
	Close = Close,
	Sync = Sync,
	CheckSync = CheckSync,
	SetSyncRequired = SetSyncRequired,
	EnableCaches = EnableCaches,
	ClearCaches = ClearCaches,
	IsValid = IsValid,
	DataFormatVersion = DataFormatVersion,
	PushDataLock = PushDataLock,
	PopDataLock = PopDataLock,

	TrackCount = TrackCount,
	GetTracks = GetTracks,
	SegmentCount = SegmentCount,
	GetSegments = GetSegments,
	TrackDescAt = TrackDescAt,
	SegmentDescAt = SegmentDescAt,
	SelectTrack = SelectTrack,
	SelectSegment = SelectSegment,

	QueryArrayCached = QueryArrayCached,
	GlobalDesc = GlobalDesc,
	GeneralInfo = GeneralInfo,
	GroupDesc = GroupDesc,
	TimerDesc = TimerDesc,
	CounterDesc = CounterDesc,
	ThreadDesc = ThreadDesc,
	FrameDesc = FrameDesc,

	TimerIds = TimerIds,
	CounterIds = CounterIds,
	ThreadIds = ThreadIds,
	CounterSamples = CounterSamples,
	LabelBufferRegions = LabelBufferRegions,
	PlaceIdSamples = PlaceIdSamples,
	UtcTimestampSamples = UtcTimestampSamples,
	CounterIdsCount = CounterIdsCount,

	GroupIdMax = GroupIdMax,
	ThreadIdGpu = ThreadIdGpu,
	FrameIdMin = FrameIdMin,
	FrameIdMax = FrameIdMax,

	IdAt = IdAt,
	CounterSampleValues = CounterSampleValues,
	U64SampleValues = U64SampleValues,
	U64SampleAt = U64SampleAt,
	CounterSampleAt = CounterSampleAt,
	CounterSampleTable = CounterSampleTable,
	LastCounterSampleAt = LastCounterSampleAt,
	CounterSampleIndexByFrameId = CounterSampleIndexByFrameId,
	CounterSampleByFrameId = CounterSampleByFrameId,
	LastCounterSample = LastCounterSample,
}
