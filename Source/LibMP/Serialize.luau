--!strict
--!native
--!optimize 2

--[[
	GPRX container serialization with one payload encoding for every block: data blocks, a rebuilt
	global index and an optional HTML finalizer, written into one buffer.

	Ports: gprx_container/container_serialization.cpp (SaveToStreamImpl with an output encoding and
	a global index, StreamBlockWithTrailer, StreamBlockHeader, StreamPadding,
	AppendGlobalIndexEntryForSerialization, CreateEncodingPipeline), container_context.cpp
	(InitMagicBlock, TryGetTrailedPayloadRegionSize, TryCacheReadOnlyBlockPayload), block.cpp
	(HeaderToHex), utils_ex.cpp (SerializeToHex), stream_processor.cpp (LZ4Processor and
	Base64Processor encoding).
]]

const Base64 = require("./Base64")
const Container = require("./Container")
const Lz4Encode = require("./Lz4Encode")

const RawHeaderSize = 32
const HexHeaderSize = 64
const RawTrailerSize = 24
const HexTrailerSize = 48
const TrailerSearchStep = 512
const DataAlignment = 8
const IndexEntrySize = 40
const DeferredPayloadSize = 0xFFFFFFFF
const U32Range = 2 ^ 32
const PayloadUpdateSize = 65536
const IndexUpdateSize = 32768

const Meta0Offset = 0
const Meta1Offset = 8
const TypeOffset = 16
const TypeMetaOffset = 18
const EncodingOffset = 19
const IdOffset = 20
const UncompressedSizeOffset = 24
const PayloadSizeOffset = 28

const TypeMagic = 1
const TypeMagicMax = 1025
const TypeTerminator = 1031
const TypeGlobalIndex = 1033

const EncodingRaw = 0
const EncodingLz4 = 2
const EncodingLz4Base64 = 3

const MagicFormat = 0x46423041
const MagicHexEncoding = 0x2D2D213C
const DataFormatMeta1Low = 0x01030308
const DataFormatMeta1High = 0x01C5A83F
const DataFormatMinor = 1

const HexDigits = buffer.fromstring("0123456789ABCDEF")
const TrailerGuid = buffer.fromstring("\x71\x8C\x50\x7D\x3A\xBD\x43\x6A\xA3\x1C\xB7\xA5\x2B\xB5\xE4\x24")
const TrailerGuidHex = "718C507D3ABD436AA31CB7A52BB5E424"
const HtmlCommentClose = "-->"
const HexPaddingByte = string.byte(".")

type Output = {
	Data: buffer,
	Size: number,
}

const Header = buffer.create(RawHeaderSize)
const Trailer = buffer.create(8)

local FrameScratch = buffer.create(0)

const function Reserve(Out: Output, Count: number): number
	const Position = Out.Size
	const Needed = Position + Count

	if Needed > buffer.len(Out.Data) then
		const Grown = buffer.create(math.max(Needed, buffer.len(Out.Data) * 2))

		buffer.copy(Grown, 0, Out.Data, 0, Position)
		Out.Data = Grown
	end

	Out.Size = Needed

	return Position
end

const function Append(Out: Output, Source: buffer, Offset: number, Count: number)
	const Position = Reserve(Out, Count)

	buffer.copy(Out.Data, Position, Source, Offset, Count)
end

const function AppendString(Out: Output, Text: string)
	const Position = Reserve(Out, #Text)

	buffer.writestring(Out.Data, Position, Text)
end

const function WriteHex(Target: buffer, Position: number, Source: buffer, Offset: number, Count: number)
	for Index = 0, Count - 1 do
		const Byte = buffer.readu8(Source, Offset + Index)

		buffer.writeu8(Target, Position + Index * 2, buffer.readu8(HexDigits, bit32.rshift(Byte, 4)))
		buffer.writeu8(Target, Position + Index * 2 + 1, buffer.readu8(HexDigits, bit32.band(Byte, 0x0F)))
	end
end

const function WriteHeader(Out: Output, RawHeaders: boolean)
	if RawHeaders then
		Append(Out, Header, 0, RawHeaderSize)

		return
	end

	const Position = Reserve(Out, HexHeaderSize)
	const Type = buffer.readu16(Header, TypeOffset)

	WriteHex(Out.Data, Position, Header, 0, RawHeaderSize)

	if Type >= TypeMagic and Type <= TypeMagicMax then
		buffer.copy(Out.Data, Position, Header, Meta0Offset, 8)
		buffer.writestring(Out.Data, Position + 8, "00000000")
	end
end

const function WritePadding(Out: Output, Count: number, RawHeaders: boolean)
	const Position = Reserve(Out, Count)

	buffer.fill(Out.Data, Position, if RawHeaders then 0 else HexPaddingByte, Count)
end

const function WritePayload(Out: Output, Encoding: number, Data: buffer, Offset: number, Size: number, UpdateSize: number)
	if Encoding == EncodingRaw then
		Append(Out, Data, Offset, Size)
	elseif Encoding == EncodingLz4 then
		const Position = Reserve(Out, Lz4Encode.Bound(Size))

		Out.Size = Lz4Encode.Encode(Data, Offset, Size, UpdateSize, Out.Data, Position)
	else
		const Bound = Lz4Encode.Bound(Size)

		if buffer.len(FrameScratch) < Bound then
			FrameScratch = buffer.create(Bound)
		end

		const FrameSize = Lz4Encode.Encode(Data, Offset, Size, UpdateSize, FrameScratch, 0)
		const Position = Reserve(Out, Base64.EncodedSize(FrameSize))

		Base64.Encode(FrameScratch, 0, FrameSize, Out.Data, Position)
	end
end

const function WriteTrailedBlock(Out: Output, RawHeaders: boolean, Data: buffer, Offset: number, Size: number, UpdateSize: number): number
	buffer.writeu32(Header, PayloadSizeOffset, DeferredPayloadSize)
	WriteHeader(Out, RawHeaders)

	const PayloadStart = Out.Size

	WritePayload(Out, buffer.readu8(Header, EncodingOffset), Data, Offset, Size, UpdateSize)

	const ActualSize = Out.Size - PayloadStart
	const TrailerSize = if RawHeaders then RawTrailerSize else HexTrailerSize
	const Minimum = ActualSize + TrailerSize
	const RegionSize = Minimum + (-Minimum) % TrailerSearchStep

	WritePadding(Out, RegionSize - Minimum, RawHeaders)
	buffer.writeu32(Trailer, 0, ActualSize)
	buffer.writeu32(Trailer, 4, RegionSize)

	if RawHeaders then
		Append(Out, Trailer, 0, 8)
		Append(Out, TrailerGuid, 0, 16)
	else
		const Position = Reserve(Out, 16)

		WriteHex(Out.Data, Position, Trailer, 0, 8)
		AppendString(Out, TrailerGuidHex)
	end

	return ActualSize
end

const function AppendIndexEntry(Index: Output, PayloadOffset: number)
	const Position = Reserve(Index, IndexEntrySize)

	buffer.copy(Index.Data, Position, Header, 0, RawHeaderSize)
	buffer.writeu32(Index.Data, Position + RawHeaderSize, PayloadOffset % U32Range)
	buffer.writeu32(Index.Data, Position + RawHeaderSize + 4, PayloadOffset // U32Range)
end

const function LoadHeader(Block: Container.Block)
	buffer.writeu32(Header, Meta0Offset, Block.Meta0Low)
	buffer.writeu32(Header, Meta0Offset + 4, Block.Meta0High)
	buffer.writeu32(Header, Meta1Offset, Block.Meta1Low)
	buffer.writeu32(Header, Meta1Offset + 4, Block.Meta1High)
	buffer.writeu16(Header, TypeOffset, Block.Type)
	buffer.writeu8(Header, TypeMetaOffset, Block.TypeMeta)
	buffer.writeu8(Header, EncodingOffset, Block.Encoding)
	buffer.writeu32(Header, IdOffset, Block.Id)
	buffer.writeu32(Header, UncompressedSizeOffset, Block.UncompressedSize)
	buffer.writeu32(Header, PayloadSizeOffset, Block.PayloadSize)
end

const function Serialize(Self: Container.Container, Encoding: number, RawHeaders: boolean, Finalizer: string?): buffer?
	local LiveIndex: Container.Block? = nil
	local LiveTerminator: Container.Block? = nil
	local MaxBlockId = 0

	for _, Block in Self.Blocks do
		MaxBlockId = math.max(MaxBlockId, Block.Id)

		if Block.Type == TypeGlobalIndex then
			if LiveIndex then
				return nil
			end

			LiveIndex = Block
		elseif Finalizer and Block.Type == TypeTerminator then
			if LiveTerminator then
				return nil
			end

			LiveTerminator = Block
		end
	end

	if not LiveIndex and (#Self.Blocks == 0 or MaxBlockId == U32Range - 1) then
		return nil
	end

	const HeaderSize = if RawHeaders then RawHeaderSize else HexHeaderSize
	const Out = { Data = buffer.create(Self.Source.Size + TrailerSearchStep), Size = 0 }
	const Index = { Data = buffer.create(#Self.Blocks * IndexEntrySize), Size = 0 }

	for _, Block in Self.Blocks do
		if Block.Type == TypeGlobalIndex or Block.Type == TypeTerminator then
			continue
		end

		const Size = Block.UncompressedSize
		const BlockEncoding = if Size > 0 then Encoding else EncodingRaw
		const WasCached = Block.Payload ~= nil
		local Data: buffer? = nil
		local Base = 0

		if Size > 0 then
			Data, Base = Container.Payload(Self, Block)

			if not Data then
				return nil
			end
		end

		LoadHeader(Block)

		if Block.Type >= TypeMagic and Block.Type <= TypeMagicMax then
			const IsAscii = Encoding == EncodingLz4Base64

			buffer.writeu16(Header, TypeOffset, TypeMagic)
			buffer.writeu32(Header, Meta0Offset, if IsAscii then MagicHexEncoding else 0)
			buffer.writeu32(Header, Meta0Offset + 4, MagicFormat)
			buffer.writeu32(Header, Meta1Offset, DataFormatMeta1Low)
			buffer.writeu32(Header, Meta1Offset + 4, DataFormatMeta1High)
			buffer.writeu8(Header, TypeMetaOffset, DataFormatMinor)
		end

		buffer.writeu8(Header, EncodingOffset, BlockEncoding)

		const PayloadOffset = Out.Size + HeaderSize

		if BlockEncoding ~= EncodingRaw then
			buffer.writeu32(Header, PayloadSizeOffset, WriteTrailedBlock(Out, RawHeaders, Data :: buffer, Base, Size, PayloadUpdateSize))
			AppendIndexEntry(Index, PayloadOffset)
		else
			buffer.writeu32(Header, PayloadSizeOffset, Size)
			AppendIndexEntry(Index, PayloadOffset)
			WriteHeader(Out, RawHeaders)

			if const Payload = Data then
				Append(Out, Payload, Base, Size)
			end

			WritePadding(Out, (-Size) % DataAlignment, RawHeaders)
		end

		if not WasCached then
			Container.DropPayload(Block)
		end
	end

	if const Live = LiveIndex then
		LoadHeader(Live)
	else
		buffer.fill(Header, 0, 0)
		buffer.writeu32(Header, IdOffset, MaxBlockId + 1)
	end

	buffer.writeu16(Header, TypeOffset, TypeGlobalIndex)
	buffer.writeu8(Header, EncodingOffset, Encoding)
	buffer.writeu32(Header, UncompressedSizeOffset, Index.Size)
	WriteTrailedBlock(Out, RawHeaders, Index.Data, 0, Index.Size, IndexUpdateSize)

	if Finalizer then
		AppendString(Out, HtmlCommentClose)
		AppendString(Out, Finalizer)
	end

	const Result = buffer.create(Out.Size)

	buffer.copy(Result, 0, Out.Data, 0, Out.Size)

	return Result
end

return Serialize
