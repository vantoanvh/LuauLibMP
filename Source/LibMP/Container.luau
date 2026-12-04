--!strict
--!native
--!optimize 2

--[[
	GPRX container reading: data sources, block scanning, resynchronization and decoded
	payload access by block offset or locator.

	Ports: gprx_container/container_context.cpp (scan, sync, GetPayloadDataPtr, GetDataByLocator),
	block.h/block.cpp (headers, magic, hex headers), data_context.h (single buffer and external IO
	contexts), utils_ex.cpp (hex).
]]

const Base64 = require("./Base64")
const Lz4Decode = require("./Lz4Decode")
const Memory = require("./Memory")

const RawHeaderSize = 32
const HexHeaderSize = 64
const RawTrailerSize = 24
const HexTrailerSize = 48
const MagicPartSize = 4
const TrailerSearchStep = 512
const DataAlignment = 8
const IndexEntrySize = 40
const IndexEntryMinSize = 36
const MaxDecodedPayloadSize = 2 ^ 31
const DeferredPayloadSize = 0xFFFFFFFF
const U32Range = 2 ^ 32

const MagicFormat = 0x46423041
const MagicHexEncoding = 0x2D2D213C

const TypeTerminator = 1031
const TypeGlobalIndex = 1033
const TypeData = 1050

const EncodingRaw = 0
const EncodingBase64 = 1
const EncodingLz4 = 2
const EncodingLz4Base64 = 3

const ContainerVersion = 1
const SupportedDataFormatMajor = 1
const DataFormatSignatureLow = 0x01030308
const DataFormatSignatureHigh = 0xC5A83F

const TrailerGuid = buffer.fromstring("\x71\x8C\x50\x7D\x3A\xBD\x43\x6A\xA3\x1C\xB7\xA5\x2B\xB5\xE4\x24")
const TrailerGuidHex = buffer.fromstring("718C507D3ABD436AA31CB7A52BB5E424")

export type Provider = {
	Read: (Target: buffer, TargetOffset: number, BlockId: number, Offset: number, Size: number) -> number,
	Size: () -> number,
}

export type Source = {
	Size: number,
	Data: buffer?,
	Provider: Provider?,
}

export type Block = {
	Id: number,
	Type: number,
	TypeMeta: number,
	Encoding: number,
	UncompressedSize: number,
	PayloadSize: number,
	Meta0Low: number,
	Meta0High: number,
	Meta1Low: number,
	Meta1High: number,
	PayloadOffset: number,
	VirtualStart: number,
	Payload: buffer?,
	PayloadBase: number,
	PayloadOwned: number,
}

export type Container = {
	Source: Source,
	Blocks: { Block },
	BlockById: { [number]: Block },
	IsValid: boolean,
	DataFormatMajor: number,
	DataFormatMinor: number,
	MagicBlockId: number,
	GlobalIndexBlockId: number,
	BlockIdMin: number,
	BlockIdMax: number,
	RawHeaders: boolean,
	FirstHeaderTruncated: boolean,
}

const ReadScratch = buffer.create(HexHeaderSize)
const HeaderScratch = buffer.create(RawHeaderSize)

const function ReadSource(Source: Source, Offset: number, Size: number): (buffer?, number)
	if Offset < 0 or Size > Source.Size or Offset > Source.Size - Size then
		return nil, 0
	end

	if const Data = Source.Data then
		return Data, Offset
	end

	const Provider = Source.Provider :: Provider
	const Target = if Size <= HexHeaderSize then ReadScratch else buffer.create(Size)

	if Provider.Read(Target, 0, 0, Offset, Size) ~= Size then
		return nil, 0
	end

	return Target, 0
end

const function ProviderSize(Provider: Provider): number
	const Size = Provider.Size()

	if type(Size) ~= "number" or Size < 0 or Size > 2 ^ 52 then
		return 0
	end

	return Size
end

const function HexNibble(Character: number): number
	if Character >= 48 and Character <= 57 then
		return Character - 48
	elseif Character >= 65 and Character <= 70 then
		return Character - 55
	elseif Character >= 97 and Character <= 102 then
		return Character - 87
	end

	return 0xFF
end

const function DecodeHex(Source: buffer, Position: number, Count: number, Target: buffer, TargetOffset: number): boolean
	for Index = 0, Count - 1 do
		const High = HexNibble(buffer.readu8(Source, Position + Index * 2))
		const Low = HexNibble(buffer.readu8(Source, Position + Index * 2 + 1))

		if High > 0x0F or Low > 0x0F then
			return false
		end

		buffer.writeu8(Target, TargetOffset + Index, High * 16 + Low)
	end

	return true
end

const function HexHeaderToScratch(Source: buffer, Position: number, IsMagic: boolean, IsTruncated: boolean): boolean
	const Metadata1Offset = 16 - (if IsTruncated then MagicPartSize else 0)

	if not DecodeHex(Source, Position + Metadata1Offset, RawHeaderSize - 8, HeaderScratch, 8) then
		return false
	end

	if not IsMagic and not IsTruncated then
		return DecodeHex(Source, Position, 8, HeaderScratch, 0)
	elseif IsMagic and not IsTruncated then
		buffer.copy(HeaderScratch, 0, Source, Position, 8)
	elseif IsMagic and IsTruncated then
		buffer.writeu32(HeaderScratch, 0, MagicHexEncoding)
		buffer.writeu32(HeaderScratch, 4, MagicFormat)
	else
		buffer.writeu32(HeaderScratch, 0, 0)
		buffer.writeu32(HeaderScratch, 4, 0)
	end

	return true
end

const function NewBlock(Source: buffer, Position: number): Block
	return {
		Id = buffer.readu32(Source, Position + 20),
		Type = buffer.readu16(Source, Position + 16),
		TypeMeta = buffer.readu8(Source, Position + 18),
		Encoding = buffer.readu8(Source, Position + 19),
		UncompressedSize = buffer.readu32(Source, Position + 24),
		PayloadSize = buffer.readu32(Source, Position + 28),
		Meta0Low = buffer.readu32(Source, Position),
		Meta0High = buffer.readu32(Source, Position + 4),
		Meta1Low = buffer.readu32(Source, Position + 8),
		Meta1High = buffer.readu32(Source, Position + 12),
		PayloadOffset = 0,
		VirtualStart = 0,
		Payload = nil,
		PayloadBase = 0,
		PayloadOwned = 0,
	}
end

const function IsKnownEncoding(Encoding: number): boolean
	return Encoding <= EncodingLz4Base64
end

const function DropPayload(Block: Block)
	if Block.PayloadOwned > 0 then
		Memory.Release(Block.PayloadOwned)
	end

	Block.Payload = nil
	Block.PayloadBase = 0
	Block.PayloadOwned = 0
end

const function ClearCaches(Self: Container)
	for _, Block in Self.Blocks do
		DropPayload(Block)
	end
end

const function Payload(Self: Container, Block: Block): (buffer?, number)
	if const Cached = Block.Payload then
		return Cached, Block.PayloadBase
	end

	const Source = Self.Source
	const Size = Block.UncompressedSize

	if Size > MaxDecodedPayloadSize then
		return nil, 0
	end

	if Block.Encoding == EncodingRaw then
		if const Data = Source.Data then
			if Block.PayloadOffset + Size > Source.Size then
				return nil, 0
			end

			Block.Payload = Data
			Block.PayloadBase = Block.PayloadOffset

			return Data, Block.PayloadOffset
		end

		const Data, Position = ReadSource(Source, Block.PayloadOffset, Size)

		if not Data then
			return nil, 0
		end

		const Owned = if Data == ReadScratch then buffer.create(Size) else Data

		if Owned ~= Data then
			buffer.copy(Owned, 0, Data, Position, Size)
		end

		Block.Payload = Owned
		Block.PayloadBase = 0
		Block.PayloadOwned = Size
		Memory.Acquire(Size)

		return Owned, 0
	end

	const Encoded, EncodedPosition = ReadSource(Source, Block.PayloadOffset, Block.PayloadSize)

	if not Encoded then
		return nil, 0
	end

	const Output = buffer.create(Size)
	local Written: number?

	if Block.Encoding == EncodingLz4 then
		Written = Lz4Decode(Encoded, EncodedPosition, Block.PayloadSize, Output)
	elseif Block.Encoding == EncodingBase64 then
		Written = Base64.Decode(Encoded, EncodedPosition, Block.PayloadSize, Output)
	elseif const Compressed = Base64.DecodedSize(Encoded, EncodedPosition, Block.PayloadSize) then
		const CompressedData = buffer.create(Compressed)

		if Base64.Decode(Encoded, EncodedPosition, Block.PayloadSize, CompressedData) then
			Written = Lz4Decode(CompressedData, 0, Compressed, Output)
		end
	end

	if Written ~= Size then
		return nil, 0
	end

	Block.Payload = Output
	Block.PayloadBase = 0
	Block.PayloadOwned = Size
	Memory.Acquire(Size)

	return Output, 0
end

const function Locate(Self: Container, Block: Block, Offset: number, Size: number): (buffer?, number)
	if Size == 0 or Offset < Block.VirtualStart then
		return nil, 0
	end

	const Relative = Offset - Block.VirtualStart

	if Size > Block.UncompressedSize or Relative > Block.UncompressedSize - Size then
		return nil, 0
	end

	const Data, Base = Payload(Self, Block)

	if not Data then
		return nil, 0
	end

	return Data, Base + Relative
end

const function Object(Self: Container, ElementIndex: number, BlockId: number, Size: number, SizePrefixed: boolean): (buffer?, number, number)
	if ElementIndex == 0 and BlockId == 0 then
		return nil, 0, Size
	end

	const Block = Self.BlockById[BlockId]

	if not Block then
		return nil, 0, Size
	end

	const Start = ElementIndex * DataAlignment % U32Range

	if Size ~= 0 then
		const Data, Position = Locate(Self, Block, Start, Size)

		return Data, Position, Size
	end

	if SizePrefixed then
		const Relative = Start - Block.VirtualStart
		const Limit = Block.UncompressedSize

		if Relative < 0 or Relative > Limit - 4 then
			return nil, 0, 0
		end

		const Data = Block.Payload or Payload(Self, Block)

		if not Data then
			return nil, 0, 0
		end

		const Position = Block.PayloadBase + Relative
		const ObjectSize = buffer.readu32(Data, Position)

		if Relative > Limit - 4 - ObjectSize then
			return nil, 0, ObjectSize
		end

		return Data, Position + 4, ObjectSize
	end

	if Start < Block.VirtualStart + DataAlignment then
		return nil, 0, 0
	end

	const Relative = Start - Block.VirtualStart
	const Limit = Block.UncompressedSize

	if Relative > Limit then
		return nil, 0, 0
	end

	const Data = Block.Payload or Payload(Self, Block)

	if not Data then
		return nil, 0, 0
	end

	const Position = Block.PayloadBase + Relative
	const ObjectSize = buffer.readu32(Data, Position - DataAlignment)

	if ObjectSize == 0 or ObjectSize > Limit or Relative > Limit - ObjectSize then
		return nil, 0, ObjectSize
	end

	return Data, Position, ObjectSize
end

const function NextBlockOffset(Self: Container, PayloadEnd: number): number
	const Shift = if Self.FirstHeaderTruncated then MagicPartSize else 0
	const FullLayout = PayloadEnd + Shift

	return FullLayout + (-FullLayout) % DataAlignment - Shift
end

const function ResetScan(Self: Container)
	Self.Blocks = {}
	Self.BlockById = {}
	Self.IsValid = false
	Self.DataFormatMajor = 0
	Self.DataFormatMinor = 0
	Self.MagicBlockId = 0
	Self.GlobalIndexBlockId = 0
	Self.BlockIdMin = 0
	Self.BlockIdMax = 0
end

const function RegisterBlock(Self: Container, Block: Block, PayloadOffset: number, IsFirst: boolean): boolean
	Block.PayloadOffset = PayloadOffset

	if Block.Type == TypeData then
		Block.VirtualStart = Block.Meta1Low
	end

	table.insert(Self.Blocks, Block)

	if Block.Id > Self.BlockIdMax then
		Self.BlockIdMax = Block.Id
	end

	if not IsFirst then
		if Block.Id < Self.BlockIdMin then
			Self.BlockIdMin = Block.Id
		end

		return true
	end

	Self.BlockIdMin = Block.Id
	Self.MagicBlockId = Block.Id
	Self.DataFormatMinor = Block.TypeMeta
	Self.DataFormatMajor = bit32.rshift(Block.Meta1High, 24)

	return Block.Type == ContainerVersion
		and Self.DataFormatMajor == SupportedDataFormatMajor
		and Block.Meta1Low == DataFormatSignatureLow
		and bit32.band(Block.Meta1High, 0xFFFFFF) == DataFormatSignatureHigh
end

const function TrailedRegionSize(PayloadSize: number, RawHeaders: boolean): number
	const Minimum = PayloadSize + (if RawHeaders then RawTrailerSize else HexTrailerSize)

	return Minimum + (-Minimum) % TrailerSearchStep
end

const function ReadTrailer(Self: Container, Offset: number): (number?, number)
	const RawHeaders = Self.RawHeaders
	const Size = if RawHeaders then RawTrailerSize else HexTrailerSize
	const Data, Position = ReadSource(Self.Source, Offset, Size)

	if not Data then
		return nil, 0
	end

	if RawHeaders then
		for Index = 0, 15 do
			if buffer.readu8(Data, Position + 8 + Index) ~= buffer.readu8(TrailerGuid, Index) then
				return nil, 0
			end
		end

		return buffer.readu32(Data, Position), buffer.readu32(Data, Position + 4)
	end

	for Index = 0, 31 do
		if buffer.readu8(Data, Position + 16 + Index) ~= buffer.readu8(TrailerGuidHex, Index) then
			return nil, 0
		end
	end

	if not DecodeHex(Data, Position, 8, HeaderScratch, 0) then
		return nil, 0
	end

	return buffer.readu32(HeaderScratch, 0), buffer.readu32(HeaderScratch, 4)
end

const function ScanGlobalIndex(Self: Container, TotalSize: number): boolean
	const RawHeaders = Self.RawHeaders
	const HeaderSize = if RawHeaders then RawHeaderSize else HexHeaderSize
	const TrailerSize = if RawHeaders then RawTrailerSize else HexTrailerSize

	if TotalSize < HeaderSize + TrailerSize then
		return false
	end

	const ActualSize, Distance = ReadTrailer(Self, TotalSize - TrailerSize)

	if not ActualSize or Distance > TotalSize or TotalSize - Distance < HeaderSize then
		return false
	end

	const PayloadStart = TotalSize - Distance
	const HeaderStart = PayloadStart - HeaderSize
	const HeaderData, HeaderPosition = ReadSource(Self.Source, HeaderStart, HeaderSize)

	if not HeaderData then
		return false
	end

	local IndexBlock: Block

	if RawHeaders then
		IndexBlock = NewBlock(HeaderData, HeaderPosition)
	else
		if not HexHeaderToScratch(HeaderData, HeaderPosition, false, false) then
			return false
		end

		IndexBlock = NewBlock(HeaderScratch, 0)
	end

	const IsDeferred = IndexBlock.PayloadSize == DeferredPayloadSize

	if IndexBlock.Type ~= TypeGlobalIndex
		or (not IsDeferred and IndexBlock.PayloadSize ~= Distance)
		or Distance < TrailerSize
		or ActualSize > Distance - TrailerSize
	then
		return false
	end

	if not IsKnownEncoding(IndexBlock.Encoding)
		or (IndexBlock.Encoding == EncodingRaw
			and IndexBlock.UncompressedSize ~= (if IsDeferred then ActualSize else Distance))
	then
		return false
	end

	if IndexBlock.UncompressedSize > MaxDecodedPayloadSize then
		return false
	end

	const IsEncoded = IndexBlock.Encoding ~= EncodingRaw
	const DataSize = if IsEncoded then IndexBlock.UncompressedSize else ActualSize

	if DataSize < IndexEntrySize or DataSize % IndexEntrySize ~= 0 then
		return false
	end

	const HeaderPayloadSize = IndexBlock.PayloadSize
	const HeaderUncompressedSize = IndexBlock.UncompressedSize

	IndexBlock.PayloadOffset = PayloadStart
	IndexBlock.PayloadSize = ActualSize
	IndexBlock.UncompressedSize = DataSize

	const Index, IndexBase = Payload(Self, IndexBlock)

	if not Index then
		return false
	end

	const PhysicalShift = if Self.FirstHeaderTruncated then MagicPartSize else 0
	local Offset = 0
	local IsFirst = true
	local ExpectedWithoutTrailer = HeaderSize - PhysicalShift
	local ExpectedWithTrailer = ExpectedWithoutTrailer

	while Offset <= DataSize - IndexEntryMinSize do
		const Entry = IndexBase + Offset
		const Block = NewBlock(Index, Entry)

		if not IsKnownEncoding(Block.Encoding)
			or (Block.Encoding == EncodingRaw and Block.PayloadSize ~= Block.UncompressedSize)
			or Block.UncompressedSize > MaxDecodedPayloadSize
		then
			return false
		end

		Offset += RawHeaderSize

		const OriginalOffset = buffer.readu32(Index, IndexBase + Offset) + buffer.readu32(Index, IndexBase + Offset + 4) * U32Range

		Offset += 8

		const PhysicalOffset = OriginalOffset - PhysicalShift
		const PhysicalHeaderSize = if IsFirst and Self.FirstHeaderTruncated then HeaderSize - MagicPartSize else HeaderSize

		if (PhysicalOffset ~= ExpectedWithoutTrailer and PhysicalOffset ~= ExpectedWithTrailer)
			or PhysicalOffset < PhysicalHeaderSize
			or PhysicalOffset > HeaderStart
			or Block.PayloadSize > HeaderStart - PhysicalOffset
		then
			return false
		end

		ExpectedWithoutTrailer = NextBlockOffset(Self, PhysicalOffset + Block.PayloadSize) + HeaderSize
		ExpectedWithTrailer = PhysicalOffset + TrailedRegionSize(Block.PayloadSize, RawHeaders) + HeaderSize

		if not RegisterBlock(Self, Block, PhysicalOffset, IsFirst) then
			return false
		end

		IsFirst = false
		Offset += (-Offset) % DataAlignment
	end

	if Offset ~= DataSize or IsFirst or (PayloadStart ~= ExpectedWithoutTrailer and PayloadStart ~= ExpectedWithTrailer) then
		return false
	end

	IndexBlock.PayloadSize = if IsDeferred then ActualSize else HeaderPayloadSize
	IndexBlock.UncompressedSize = HeaderUncompressedSize
	DropPayload(IndexBlock)

	if not RegisterBlock(Self, IndexBlock, PayloadStart, false) then
		return false
	end

	Self.GlobalIndexBlockId = IndexBlock.Id

	return true
end

const function ScanSequential(Self: Container, TotalSize: number): boolean
	const RawHeaders = Self.RawHeaders
	const HeaderSize = if RawHeaders then RawHeaderSize else HexHeaderSize
	const TrailerSize = if RawHeaders then RawTrailerSize else HexTrailerSize
	local Offset = 0

	while Offset < TotalSize do
		const IsFirst = Offset == 0
		const IsTruncated = Self.FirstHeaderTruncated and IsFirst
		const CurrentHeaderSize = if IsTruncated then HeaderSize - MagicPartSize else HeaderSize

		if CurrentHeaderSize > TotalSize - Offset then
			break
		end

		const HeaderData, HeaderPosition = ReadSource(Self.Source, Offset, CurrentHeaderSize)

		if not HeaderData then
			break
		end

		local Block: Block

		if RawHeaders then
			Block = NewBlock(HeaderData, HeaderPosition)
		else
			if not HexHeaderToScratch(HeaderData, HeaderPosition, IsFirst, IsTruncated) then
				break
			end

			Block = NewBlock(HeaderScratch, 0)
		end

		const IsDeferred = Block.PayloadSize == DeferredPayloadSize

		if not IsKnownEncoding(Block.Encoding)
			or (Block.Encoding == EncodingRaw and not IsDeferred and Block.PayloadSize ~= Block.UncompressedSize)
		then
			break
		end

		Offset += CurrentHeaderSize

		const PayloadStart = Offset
		local Distance = Block.PayloadSize

		if IsDeferred then
			if PayloadStart > TotalSize or TrailerSearchStep > TotalSize - PayloadStart then
				break
			end

			local Found = false
			local RegionEnd = PayloadStart + TrailerSearchStep

			while RegionEnd <= TotalSize do
				const ActualSize, TrailerDistance = ReadTrailer(Self, RegionEnd - TrailerSize)

				if ActualSize
					and TrailerDistance == RegionEnd - PayloadStart
					and TrailerDistance >= TrailerSize
					and ActualSize <= TrailerDistance - TrailerSize
					and (Block.Encoding ~= EncodingRaw or Block.UncompressedSize == ActualSize)
				then
					Block.PayloadSize = ActualSize
					Distance = TrailerDistance
					Found = true

					break
				end

				if TotalSize - RegionEnd < TrailerSearchStep then
					break
				end

				RegionEnd += TrailerSearchStep
			end

			if not Found then
				break
			end
		end

		if Block.UncompressedSize > MaxDecodedPayloadSize or Distance > TotalSize - Offset then
			break
		end

		if not RegisterBlock(Self, Block, PayloadStart, IsFirst) then
			return false
		end

		Offset = NextBlockOffset(Self, Offset + Distance)

		if Block.Type == TypeGlobalIndex or Block.Type == TypeTerminator then
			break
		end
	end

	return true
end

const function Sync(Self: Container): ({ number }, boolean)
	const OldBlocks = Self.Blocks
	const HadGlobalIndex = Self.GlobalIndexBlockId ~= 0
	const HadBlocks = #OldBlocks > 0
	const OldMagicBlockId = Self.MagicBlockId
	const Source = Self.Source

	if HadBlocks then
		if const Provider = Source.Provider then
			Source.Size = ProviderSize(Provider)
		end
	end

	ResetScan(Self)

	const TotalSize = Source.Size
	local Scanned = false

	if TotalSize >= 8 then
		const Data, Position = ReadSource(Source, 0, 8)

		if Data then
			const First = buffer.readu32(Data, Position)
			local MagicOk = false

			if First == MagicFormat then
				MagicOk = true
				Self.FirstHeaderTruncated = true
				Self.RawHeaders = false
			else
				MagicOk = buffer.readu32(Data, Position + 4) == MagicFormat
				Self.FirstHeaderTruncated = false
				Self.RawHeaders = First ~= MagicHexEncoding
			end

			if MagicOk then
				const AllowFastScan = HadGlobalIndex or not HadBlocks

				if AllowFastScan then
					Scanned = ScanGlobalIndex(Self, TotalSize)

					if not Scanned then
						ResetScan(Self)
					end
				end

				if not Scanned then
					Scanned = ScanSequential(Self, TotalSize)
				end
			end
		end
	end

	Self.IsValid = Scanned and #Self.Blocks > 0

	for _, Block in Self.Blocks do
		Self.BlockById[Block.Id] = Block
	end

	const GenerationChanged = OldMagicBlockId ~= Self.MagicBlockId
	const Removed: { number } = {}

	for _, Old in OldBlocks do
		const New = Self.BlockById[Old.Id]
		const PayloadMatches = New ~= nil
			and New.UncompressedSize == Old.UncompressedSize
			and New.VirtualStart == Old.VirtualStart

		if PayloadMatches and New and Old.Payload then
			New.Payload = Old.Payload
			New.PayloadBase = Old.PayloadBase
			New.PayloadOwned = Old.PayloadOwned
		else
			DropPayload(Old)
		end

		if not GenerationChanged and (New == nil or not PayloadMatches) then
			table.insert(Removed, Old.Id)
		end
	end

	return Removed, GenerationChanged
end

const function Open(Source: Source): Container
	const Self = {
		Source = Source,
		Blocks = {},
		BlockById = {},
		IsValid = false,
		DataFormatMajor = 0,
		DataFormatMinor = 0,
		MagicBlockId = 0,
		GlobalIndexBlockId = 0,
		BlockIdMin = 0,
		BlockIdMax = 0,
		RawHeaders = true,
		FirstHeaderTruncated = false,
	}

	Sync(Self)

	return Self
end

const function Close(Self: Container)
	ClearCaches(Self)
	Self.Blocks = {}
	Self.BlockById = {}
end

return {
	Open = Open,
	Sync = Sync,
	Close = Close,
	ClearCaches = ClearCaches,
	DropPayload = DropPayload,
	ProviderSize = ProviderSize,
	Payload = Payload,
	Locate = Locate,
	Object = Object,
}
