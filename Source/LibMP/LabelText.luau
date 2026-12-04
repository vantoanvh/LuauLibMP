--!strict
--!native
--!optimize 2

--[[
	Label text by label buffer offset: the C API's label region lookup and the official
	wrapper's per-session label string cache in front of it.

	Ports: mp_api/c_api_addons.cpp (RefreshLabelLookup, FindLabelRegion, MpReadLabelString,
	MpGetLabelFromOffsetParts, MpInternalGetLabelBufferRegionFromArray), the official wrapper's
	_RefreshLabelCache and _GetLabelCached.
]]

const Capture = require("./Capture")
const Container = require("./Container")

const ChunkSize = 8 * 1024
const LabelScanMax = 1024
const RegionSize = 24
const DataAlignment = 8
const U32Range = 2 ^ 32
const U32Max = 2 ^ 32 - 1

type Region = {
	Start: number,
	End: number,
	BlockId: number,
	ElementIndex: number,
}

export type Lookup = {
	Initialized: boolean,
	Regions: { Region },
	MaxEnds: { number },
}

export type Owner = {
	Capture: Capture.Capture?,
	NeedCheckSync: boolean,
	LabelCacheEnabled: boolean,
	LabelCacheDirty: boolean,
	LabelCache: { [number]: { [number]: string } },
	LabelLookup: Lookup?,
}

const function RegionAt(C: Capture.Capture, Regions: Capture.Array, Index: number): (number?, number, number, number)
	if Regions.ValueSize ~= 2 then
		return nil, 0, 0, 0
	end

	const Entries = Regions.Entries
	const Data, Position = Container.Object(C.Container, Entries[Index * 2 + 1], Entries[Index * 2 + 2], RegionSize, false)

	if not Data then
		return nil, 0, 0, 0
	end

	const Start = buffer.readu32(Data, Position) + buffer.readu32(Data, Position + 4) * U32Range
	const End = buffer.readu32(Data, Position + 8) + buffer.readu32(Data, Position + 12) * U32Range

	return Start, End, buffer.readu32(Data, Position + 20), buffer.readu32(Data, Position + 16)
end

const function SortByStart(Left: Region, Right: Region): boolean
	return Left.Start < Right.Start
end

const function RefreshLookup(Lookup: Lookup, C: Capture.Capture)
	if Lookup.Initialized and not C.LabelLookupDirty then
		return
	end

	const Array = Capture.LabelBufferRegions(C)
	const Regions: { Region } = {}

	for Index = 0, Array.Count - 1 do
		const Start, End, BlockId, ElementIndex = RegionAt(C, Array, Index)

		if Start and Start < End and (BlockId ~= 0 or ElementIndex ~= 0) then
			table.insert(Regions, { Start = Start, End = End, BlockId = BlockId, ElementIndex = ElementIndex })
		end
	end

	table.sort(Regions, SortByStart)

	const MaxEnds = table.create(#Regions) :: { number }
	local MaxEnd = 0

	for Index, Region in Regions do
		MaxEnd = math.max(MaxEnd, Region.End)
		MaxEnds[Index] = MaxEnd
	end

	Lookup.Regions = Regions
	Lookup.MaxEnds = MaxEnds
	Lookup.Initialized = true
	C.LabelLookupDirty = false
end

const function FindRegion(Lookup: Lookup, Offset: number): Region?
	const Regions = Lookup.Regions
	local Low = 1
	local High = #Regions + 1

	while Low < High do
		const Middle = (Low + High) // 2

		if Regions[Middle].Start <= Offset then
			Low = Middle + 1
		else
			High = Middle
		end
	end

	for Index = Low - 1, 1, -1 do
		if Lookup.MaxEnds[Index] <= Offset then
			return nil
		end

		const Region = Regions[Index]

		if Offset < Region.End then
			return Region
		end
	end

	return nil
end

const function ReadText(C: Capture.Capture, Region: Region, Offset: number): string?
	const Block = C.Container.BlockById[Region.BlockId]

	if not Block then
		return nil
	end

	const BaseOffset = Region.ElementIndex * DataAlignment % U32Range
	const OffsetInRegion = Offset - Region.Start

	if OffsetInRegion > U32Max or BaseOffset > U32Max - OffsetInRegion then
		return nil
	end

	const Size = math.min(Region.End - Offset, LabelScanMax)
	const Data, Position = Container.Locate(C.Container, Block, BaseOffset + OffsetInRegion, Size)

	if not Data then
		return nil
	end

	for Length = 0, Size - 1 do
		if buffer.readu8(Data, Position + Length) == 0 then
			return buffer.readstring(Data, Position, Length)
		end
	end

	return nil
end

const function Read(Self: Owner, C: Capture.Capture, Offset: number): string?
	Capture.CheckSync(C)

	const Lookup = Self.LabelLookup or { Initialized = false, Regions = {}, MaxEnds = {} }

	Self.LabelLookup = Lookup
	RefreshLookup(Lookup, C)

	if Offset == 0 then
		return nil
	end

	const Region = FindRegion(Lookup, Offset)

	return if Region then ReadText(C, Region, Offset) else nil
end

const function RefreshCache(Self: Owner, C: Capture.Capture)
	if not Self.LabelCacheEnabled or not Self.LabelCacheDirty then
		return
	end

	const Array = Capture.LabelBufferRegions(C)
	const Starts: { number } = {}
	const Ends: { number } = {}

	for Index = 0, Array.Count - 1 do
		const Start, End = RegionAt(C, Array, Index)

		if Start then
			table.insert(Starts, Start)
			table.insert(Ends, End)
		end
	end

	for ChunkId in Self.LabelCache do
		const ChunkStart = ChunkId * ChunkSize
		const ChunkEnd = ChunkStart + ChunkSize
		local Covered = false

		for Index, Start in Starts do
			if Start <= ChunkStart and Ends[Index] >= ChunkEnd then
				Covered = true

				break
			end
		end

		if not Covered then
			Self.LabelCache[ChunkId] = nil
		end
	end

	Self.LabelCacheDirty = false
end

const function Fetch(Self: Owner, Offset: number): string?
	const C = Self.Capture :: Capture.Capture

	if Self.NeedCheckSync then
		Capture.CheckSync(C)
		Self.NeedCheckSync = false
	end

	RefreshCache(Self, C)

	const ChunkId = Offset // ChunkSize

	if Self.LabelCacheEnabled then
		if const Chunk = Self.LabelCache[ChunkId] then
			if const Cached = Chunk[Offset] then
				return Cached
			end
		end
	end

	const Text = Read(Self, C, Offset)

	if Text and Self.LabelCacheEnabled then
		const Chunk = Self.LabelCache[ChunkId] or {}

		Self.LabelCache[ChunkId] = Chunk
		Chunk[Offset] = Text
	end

	return Text
end

return Fetch
