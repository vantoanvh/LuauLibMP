--!strict
--!native
--!optimize 2

--[[
	LZ4 frame encoding, byte-identical to LZ4 1.10.0 as the official Wasm build runs it: default
	frame preferences (64 KB linked blocks, level 0, no checksums, no content size, no autoflush),
	LZ4_compress_fast_continue with acceleration 1, a byU32 table of 4096 entries and LZ4_hash4
	(the 32-bit build hashes 4 bytes; 64-bit builds hash 5 and produce other bytes).

	Ports: dependencies/lz4/lz4frame.c (LZ4F_compressBegin_internal, LZ4F_compressUpdateImpl,
	LZ4F_flush, LZ4F_compressEnd, LZ4F_makeBlock, LZ4F_localSaveDict), dependencies/lz4/lz4.c
	(LZ4_compress_fast_continue, LZ4_compress_generic_validated, LZ4_renormDictT, LZ4_saveDict,
	LZ4_count, LZ4_hash4), gprx_container/stream_processor.cpp (LZ4Processor encode: one context per
	frame, input fed in slices of at most 64 KB).
]]

const FrameHeader = buffer.fromstring("\x04\x22\x4D\x18\x40\x40\xC0")
const FrameHeaderSize = 7
const BlockHeaderSize = 4
const EndMarkSize = 4
const BlockSize = 65536
const BlockUncompressedFlag = 0x80000000
const FrameBufferSize = BlockSize + 131072
const WindowSize = 65536
const DistanceMax = 65535
const HashLog = 12
const HashTableSize = 2 ^ HashLog

const MinMatch = 4
const LastLiterals = 5
const MfLimit = 12
const MinLength = MfLimit + 1
const RunMask = 15
const MatchLengthMask = 15
const SkipTrigger = 6
const Acceleration = 1
const IndexRescaleLimit = 0x80000000

const HashPrime = 0x9E3779B1
const HashPrimeLow = 0x79B1

const HashTable = buffer.create(HashTableSize * 4)
const FrameBuffer = buffer.create(FrameBufferSize)

local CurrentOffset = 0
local Dictionary: buffer? = nil
local DictionaryOffset = 0
local DictionarySize = 0

local TmpIn = 0
local TmpInSize = 0

const function Hash(Data: buffer, Position: number): number
	const Low = buffer.readu16(Data, Position)
	const High = buffer.readu16(Data, Position + 2)

	return bit32.extract(Low * HashPrime + High * HashPrimeLow * 65536, 32 - HashLog, HashLog)
end

const function Count(In: buffer, InPosition: number, Match: buffer, MatchPosition: number, InLimit: number): number
	local Cursor = InPosition
	local MatchCursor = MatchPosition

	while Cursor < InLimit - 3 do
		const Difference = bit32.bxor(buffer.readu32(Match, MatchCursor), buffer.readu32(In, Cursor))

		if Difference ~= 0 then
			return Cursor - InPosition + bit32.countrz(Difference) // 8
		end

		Cursor += 4
		MatchCursor += 4
	end

	if Cursor < InLimit - 1 and buffer.readu16(Match, MatchCursor) == buffer.readu16(In, Cursor) then
		Cursor += 2
		MatchCursor += 2
	end

	if Cursor < InLimit and buffer.readu8(Match, MatchCursor) == buffer.readu8(In, Cursor) then
		Cursor += 1
	end

	return Cursor - InPosition
end

const function CompressGeneric(
	Source: buffer,
	SourceStart: number,
	InputSize: number,
	Dest: buffer,
	DestStart: number,
	MaxOutputSize: number,
	IsPrefix: boolean,
	DictSmall: boolean
): number
	const StartIndex = CurrentOffset
	const Base = SourceStart - StartIndex
	const DictSize = DictionarySize
	const DictStart = DictionaryOffset
	const DictEnd = DictStart + DictSize
	const DictBase = DictEnd - StartIndex
	const PrefixIndexLimit = StartIndex - DictSize
	const InputEnd = SourceStart + InputSize
	const MfLimitPlusOne = InputEnd - MfLimit + 1
	const MatchLimit = InputEnd - LastLiterals
	const OutputLimit = DestStart + MaxOutputSize
	const Dict = (Dictionary or Source) :: buffer

	local LowLimit = SourceStart - (if IsPrefix then DictSize else 0)
	local Anchor = SourceStart
	local Ip = SourceStart
	local Op = DestStart

	DictionarySize += InputSize
	CurrentOffset += InputSize

	if InputSize >= MinLength then
		buffer.writeu32(HashTable, Hash(Source, Ip) * 4, StartIndex)
		Ip += 1

		local ForwardHash = Hash(Source, Ip)
		local Done = false

		while not Done do
			local MatchInDict = false
			local MatchData = Source
			local Match = 0
			local Offset = 0
			local ForwardIp = Ip
			local Step = 1
			local SearchMatchNb = bit32.lshift(Acceleration, SkipTrigger)

			while true do
				const HashValue = ForwardHash
				const Current = ForwardIp - Base
				const MatchIndex = buffer.readu32(HashTable, HashValue * 4)

				Ip = ForwardIp
				ForwardIp += Step
				Step = bit32.rshift(SearchMatchNb, SkipTrigger)
				SearchMatchNb += 1

				if ForwardIp > MfLimitPlusOne then
					Done = true

					break
				end

				if not IsPrefix and MatchIndex < StartIndex then
					MatchInDict = true
					MatchData = Dict
					Match = DictBase + MatchIndex
					LowLimit = DictStart
				else
					MatchInDict = false
					MatchData = Source
					Match = Base + MatchIndex

					if not IsPrefix then
						LowLimit = SourceStart
					end
				end

				ForwardHash = Hash(Source, ForwardIp)
				buffer.writeu32(HashTable, HashValue * 4, Current)

				if
					(not DictSmall or MatchIndex >= PrefixIndexLimit)
					and MatchIndex + DistanceMax >= Current
					and buffer.readu32(MatchData, Match) == buffer.readu32(Source, Ip)
				then
					Offset = Current - MatchIndex

					break
				end
			end

			if Done then
				break
			end

			if Match > LowLimit and buffer.readu8(Source, Ip - 1) == buffer.readu8(MatchData, Match - 1) then
				repeat
					Ip -= 1
					Match -= 1
				until not (Ip > Anchor and Match > LowLimit and buffer.readu8(Source, Ip - 1) == buffer.readu8(MatchData, Match - 1))
			end

			const LiteralLength = Ip - Anchor
			local Token = Op

			Op += 1

			if Op + LiteralLength + 2 + 1 + LastLiterals + LiteralLength // 255 > OutputLimit then
				return 0
			end

			if LiteralLength >= RunMask then
				const Extra = LiteralLength - RunMask

				buffer.writeu8(Dest, Token, RunMask * 16)
				buffer.fill(Dest, Op, 255, Extra // 255)
				Op += Extra // 255
				buffer.writeu8(Dest, Op, Extra % 255)
				Op += 1
			else
				buffer.writeu8(Dest, Token, LiteralLength * 16)
			end

			buffer.copy(Dest, Op, Source, Anchor, LiteralLength)
			Op += LiteralLength

			while true do
				buffer.writeu16(Dest, Op, Offset)
				Op += 2

				local MatchCode = 0

				if MatchInDict then
					const Limit = math.min(Ip + (DictEnd - Match), MatchLimit)

					MatchCode = Count(Source, Ip + MinMatch, Dict, Match + MinMatch, Limit)
					Ip += MatchCode + MinMatch

					if Ip == Limit then
						const More = Count(Source, Limit, Source, SourceStart, MatchLimit)

						MatchCode += More
						Ip += More
					end
				else
					MatchCode = Count(Source, Ip + MinMatch, Source, Match + MinMatch, MatchLimit)
					Ip += MatchCode + MinMatch
				end

				if Op + 1 + LastLiterals + (MatchCode + 240) // 255 > OutputLimit then
					return 0
				end

				if MatchCode >= MatchLengthMask then
					const Extra = MatchCode - MatchLengthMask

					buffer.writeu8(Dest, Token, buffer.readu8(Dest, Token) + MatchLengthMask)
					buffer.fill(Dest, Op, 255, Extra // 255)
					Op += Extra // 255
					buffer.writeu8(Dest, Op, Extra % 255)
					Op += 1
				else
					buffer.writeu8(Dest, Token, buffer.readu8(Dest, Token) + MatchCode)
				end

				Anchor = Ip

				if Ip >= MfLimitPlusOne then
					Done = true

					break
				end

				buffer.writeu32(HashTable, Hash(Source, Ip - 2) * 4, Ip - 2 - Base)

				const HashValue = Hash(Source, Ip)
				const Current = Ip - Base
				const MatchIndex = buffer.readu32(HashTable, HashValue * 4)

				if not IsPrefix and MatchIndex < StartIndex then
					MatchInDict = true
					MatchData = Dict
					Match = DictBase + MatchIndex
					LowLimit = DictStart
				else
					MatchInDict = false
					MatchData = Source
					Match = Base + MatchIndex

					if not IsPrefix then
						LowLimit = SourceStart
					end
				end

				buffer.writeu32(HashTable, HashValue * 4, Current)

				if
					(not DictSmall or MatchIndex >= PrefixIndexLimit)
					and MatchIndex + DistanceMax >= Current
					and buffer.readu32(MatchData, Match) == buffer.readu32(Source, Ip)
				then
					Token = Op
					buffer.writeu8(Dest, Op, 0)
					Op += 1
					Offset = Current - MatchIndex
				else
					Ip += 1
					ForwardHash = Hash(Source, Ip)

					break
				end
			end
		end
	end

	const LastRun = InputEnd - Anchor

	if Op + LastRun + 1 + (LastRun + 255 - RunMask) // 255 > OutputLimit then
		return 0
	end

	if LastRun >= RunMask then
		const Extra = LastRun - RunMask

		buffer.writeu8(Dest, Op, RunMask * 16)
		Op += 1
		buffer.fill(Dest, Op, 255, Extra // 255)
		Op += Extra // 255
		buffer.writeu8(Dest, Op, Extra % 255)
		Op += 1
	else
		buffer.writeu8(Dest, Op, LastRun * 16)
		Op += 1
	end

	buffer.copy(Dest, Op, Source, Anchor, LastRun)

	return Op + LastRun - DestStart
end

const function RenormDictionary(NextSize: number)
	if CurrentOffset + NextSize <= IndexRescaleLimit then
		return
	end

	const Delta = CurrentOffset - WindowSize
	const DictEnd = DictionaryOffset + DictionarySize

	for Entry = 0, HashTableSize * 4 - 4, 4 do
		const Index = buffer.readu32(HashTable, Entry)

		buffer.writeu32(HashTable, Entry, if Index < Delta then 0 else Index - Delta)
	end

	CurrentOffset = WindowSize
	DictionarySize = math.min(DictionarySize, WindowSize)
	DictionaryOffset = DictEnd - DictionarySize
end

const function CompressContinue(Source: buffer, SourceStart: number, InputSize: number, Dest: buffer, DestStart: number, MaxOutputSize: number): number
	RenormDictionary(InputSize)

	local DictEndData: buffer? = if DictionarySize ~= 0 then Dictionary else nil
	local DictEnd = DictionaryOffset + DictionarySize

	if DictionarySize < 4 and not (DictEndData == Source and DictEnd == SourceStart) and InputSize > 0 then
		DictionarySize = 0
		Dictionary = Source
		DictionaryOffset = SourceStart
		DictEndData = Source
		DictEnd = SourceStart
	end

	const SourceEnd = SourceStart + InputSize

	if Dictionary == Source and DictEndData == Source and SourceEnd > DictionaryOffset and SourceEnd < DictEnd then
		DictionarySize = math.min(DictEnd - SourceEnd, WindowSize)

		if DictionarySize < 4 then
			DictionarySize = 0
		end

		DictionaryOffset = DictEnd - DictionarySize
	end

	const DictSmall = DictionarySize < WindowSize and DictionarySize < CurrentOffset

	if DictEndData == Source and DictEnd == SourceStart then
		return CompressGeneric(Source, SourceStart, InputSize, Dest, DestStart, MaxOutputSize, true, DictSmall)
	end

	const Result = CompressGeneric(Source, SourceStart, InputSize, Dest, DestStart, MaxOutputSize, false, DictSmall)

	Dictionary = Source
	DictionaryOffset = SourceStart
	DictionarySize = InputSize

	return Result
end

const function SaveDictionary(): number
	const Size = math.min(DictionarySize, WindowSize)

	if Size > 0 then
		buffer.copy(FrameBuffer, 0, Dictionary :: buffer, DictionaryOffset + DictionarySize - Size, Size)
	end

	Dictionary = FrameBuffer
	DictionaryOffset = 0
	DictionarySize = Size

	return Size
end

const function MakeBlock(Source: buffer, SourceStart: number, Size: number, Output: buffer, Position: number): number
	const Capacity = if Size > 1 then Size - 1 else 1
	const CompressedSize = CompressContinue(Source, SourceStart, Size, Output, Position + BlockHeaderSize, Capacity)

	if CompressedSize == 0 or CompressedSize >= Size then
		buffer.writeu32(Output, Position, Size + BlockUncompressedFlag)
		buffer.copy(Output, Position + BlockHeaderSize, Source, SourceStart, Size)

		return Position + BlockHeaderSize + Size
	end

	buffer.writeu32(Output, Position, CompressedSize)

	return Position + BlockHeaderSize + CompressedSize
end

const function Update(Source: buffer, SourceStart: number, Size: number, Output: buffer, Position: number): number
	const SourceEnd = SourceStart + Size
	local SourcePosition = SourceStart
	local Written = Position
	local LastFromSource = false

	if TmpInSize > 0 then
		const SizeToCopy = BlockSize - TmpInSize

		if SizeToCopy > Size then
			buffer.copy(FrameBuffer, TmpIn + TmpInSize, Source, SourceStart, Size)
			SourcePosition = SourceEnd
			TmpInSize += Size
		else
			buffer.copy(FrameBuffer, TmpIn + TmpInSize, Source, SourceStart, SizeToCopy)
			SourcePosition += SizeToCopy
			Written = MakeBlock(FrameBuffer, TmpIn, BlockSize, Output, Written)
			TmpIn += BlockSize
			TmpInSize = 0
		end
	end

	while SourceEnd - SourcePosition >= BlockSize do
		LastFromSource = true
		Written = MakeBlock(Source, SourcePosition, BlockSize, Output, Written)
		SourcePosition += BlockSize
	end

	if LastFromSource then
		TmpIn = SaveDictionary()
	end

	if TmpIn + BlockSize > FrameBufferSize then
		TmpIn = SaveDictionary()
	end

	if SourcePosition < SourceEnd then
		TmpInSize = SourceEnd - SourcePosition
		buffer.copy(FrameBuffer, TmpIn, Source, SourcePosition, TmpInSize)
	end

	return Written
end

const function Finish(Output: buffer, Position: number): number
	local Written = Position

	if TmpInSize > 0 then
		Written = MakeBlock(FrameBuffer, TmpIn, TmpInSize, Output, Written)
		TmpIn += TmpInSize
		TmpInSize = 0

		if TmpIn + BlockSize > FrameBufferSize then
			TmpIn = SaveDictionary()
		end
	end

	buffer.writeu32(Output, Written, 0)

	return Written + EndMarkSize
end

const function Bound(Size: number): number
	return FrameHeaderSize + Size + (Size // BlockSize + 1) * BlockHeaderSize + EndMarkSize
end

const function Encode(Input: buffer, Offset: number, Size: number, UpdateSize: number, Output: buffer, Position: number): number
	buffer.fill(HashTable, 0, 0)
	CurrentOffset = 0
	Dictionary = nil
	DictionaryOffset = 0
	DictionarySize = 0
	TmpIn = 0
	TmpInSize = 0

	buffer.copy(Output, Position, FrameHeader, 0, FrameHeaderSize)

	local Written = Position + FrameHeaderSize

	for Start = Offset, Offset + Size - 1, UpdateSize do
		Written = Update(Input, Start, math.min(UpdateSize, Offset + Size - Start), Output, Written)
	end

	return Finish(Output, Written)
end

return {
	Bound = Bound,
	Encode = Encode,
}
