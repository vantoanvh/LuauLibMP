--!strict
--!native
--!optimize 2

--[[
	Standard Base64 (RFC 4648 alphabet, '=' padding) encoding and decoding of block payloads.

	Ports: gprx_container/stream_processor.cpp (Base64Processor decode and encode), stream_processor.h (tables);
	pair tables and unrolled loops adapted from rbx-cryptography src/Utilities/Base64.luau (MIT).
]]

const AlphabetBytes = buffer.fromstring("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
const Invalid = 0xFF
const InvalidBit = 0x80000000
const Padding = string.byte("=")

const DecodeTable = buffer.create(256)
const PairTable = buffer.create(4096 * 2)

local PairHigh: buffer? = nil
local PairLow: buffer? = nil

buffer.fill(DecodeTable, 0, Invalid)

for Index = 0, 63 do
	buffer.writeu8(DecodeTable, buffer.readu8(AlphabetBytes, Index), Index)
end

for Value = 0, 4095 do
	buffer.writeu8(PairTable, Value * 2, buffer.readu8(AlphabetBytes, Value // 64))
	buffer.writeu8(PairTable, Value * 2 + 1, buffer.readu8(AlphabetBytes, Value % 64))
end

const function BuildPairTables(): (buffer, buffer)
	const High = buffer.create(65536 * 4)
	const Low = buffer.create(65536 * 4)

	buffer.fill(High, 0, 0x80)
	buffer.fill(Low, 0, 0x80)

	for First = 0, 63 do
		const FirstCharacter = buffer.readu8(AlphabetBytes, First)

		for Second = 0, 63 do
			const Key = (FirstCharacter + buffer.readu8(AlphabetBytes, Second) * 256) * 4

			buffer.writeu32(High, Key, First * 4 + Second // 16 + Second % 16 * 4096)
			buffer.writeu32(Low, Key, First // 4 * 256 + (First % 4 * 64 + Second) * 65536)
		end
	end

	PairHigh = High
	PairLow = Low

	return High, Low
end

const function PairTables(): (buffer, buffer)
	const High = PairHigh
	const Low = PairLow

	if High and Low then
		return High, Low
	end

	return BuildPairTables()
end

const function DecodeGroup(Input: buffer, Cursor: number, Output: buffer, Write: number, High: buffer, Low: buffer, Flags: number): number
	const Group = bit32.bor(buffer.readu32(High, buffer.readu16(Input, Cursor) * 4), buffer.readu32(Low, buffer.readu16(Input, Cursor + 2) * 4))

	buffer.writeu32(Output, Write, Group)

	return bit32.bor(Flags, Group)
end

const function EncodeGroup(Input: buffer, Cursor: number, Output: buffer, Write: number)
	const Value = bit32.byteswap(buffer.readu32(Input, Cursor))

	buffer.writeu32(
		Output,
		Write,
		buffer.readu16(PairTable, bit32.band(bit32.rshift(Value, 19), 0x1FFE)) + buffer.readu16(PairTable, bit32.band(bit32.rshift(Value, 7), 0x1FFE)) * 65536
	)
end

const function DecodedSize(Input: buffer, Offset: number, Size: number): number?
	if Size % 4 == 1 then
		return nil
	end

	local Bytes = Size // 4 * 3 + (if Size % 4 == 0 then 0 else Size % 4 - 1)

	if Size >= 4 and Size % 4 == 0 then
		if buffer.readu8(Input, Offset + Size - 1) == Padding then
			Bytes -= 1

			if buffer.readu8(Input, Offset + Size - 2) == Padding then
				Bytes -= 1
			end
		end
	end

	return Bytes
end

const function Decode(Input: buffer, Offset: number, Size: number, Output: buffer): number?
	const Bytes = DecodedSize(Input, Offset, Size)

	if not Bytes or Bytes > buffer.len(Output) then
		return nil
	end

	const High, Low = PairTables()

	const WideEnd = Offset + math.max((Bytes - 1) // 3, 0) * 4
	const UnrolledEnd = WideEnd - 28
	const FullGroupsEnd = Offset + (Bytes // 3) * 4
	local Cursor = Offset
	local Write = 0
	local Flags = 0

	while Cursor < UnrolledEnd do
		Flags = DecodeGroup(Input, Cursor, Output, Write, High, Low, Flags)
		Flags = DecodeGroup(Input, Cursor + 4, Output, Write + 3, High, Low, Flags)
		Flags = DecodeGroup(Input, Cursor + 8, Output, Write + 6, High, Low, Flags)
		Flags = DecodeGroup(Input, Cursor + 12, Output, Write + 9, High, Low, Flags)
		Flags = DecodeGroup(Input, Cursor + 16, Output, Write + 12, High, Low, Flags)
		Flags = DecodeGroup(Input, Cursor + 20, Output, Write + 15, High, Low, Flags)
		Flags = DecodeGroup(Input, Cursor + 24, Output, Write + 18, High, Low, Flags)
		Flags = DecodeGroup(Input, Cursor + 28, Output, Write + 21, High, Low, Flags)
		Cursor += 32
		Write += 24
	end

	while Cursor < WideEnd do
		Flags = DecodeGroup(Input, Cursor, Output, Write, High, Low, Flags)
		Cursor += 4
		Write += 3
	end

	if bit32.btest(Flags, InvalidBit) then
		return nil
	end

	while Cursor < FullGroupsEnd do
		const A = buffer.readu8(DecodeTable, buffer.readu8(Input, Cursor))
		const B = buffer.readu8(DecodeTable, buffer.readu8(Input, Cursor + 1))
		const C = buffer.readu8(DecodeTable, buffer.readu8(Input, Cursor + 2))
		const D = buffer.readu8(DecodeTable, buffer.readu8(Input, Cursor + 3))

		if A == Invalid or B == Invalid or C == Invalid or D == Invalid then
			return nil
		end

		buffer.writeu8(Output, Write, A * 4 + bit32.rshift(B, 4))
		buffer.writeu8(Output, Write + 1, bit32.band(B, 15) * 16 + bit32.rshift(C, 2))
		buffer.writeu8(Output, Write + 2, bit32.band(C, 3) * 64 + D)
		Cursor += 4
		Write += 3
	end

	const Tail = Bytes - Write

	if Tail > 0 then
		const A = buffer.readu8(DecodeTable, buffer.readu8(Input, Cursor))
		const B = buffer.readu8(DecodeTable, buffer.readu8(Input, Cursor + 1))

		if A == Invalid or B == Invalid then
			return nil
		end

		buffer.writeu8(Output, Write, bit32.bor(A * 4, bit32.rshift(B, 4)))

		if Tail == 2 then
			const C = buffer.readu8(DecodeTable, buffer.readu8(Input, Cursor + 2))

			if C == Invalid then
				return nil
			end

			buffer.writeu8(Output, Write + 1, B * 16 + bit32.rshift(C, 2))
		end
	end

	return Bytes
end

const function EncodedSize(Size: number): number
	return (Size + 2) // 3 * 4
end

const function Encode(Input: buffer, Offset: number, Size: number, Output: buffer, OutputOffset: number): number
	const FullGroupsEnd = Offset + Size // 3 * 3
	const WideEnd = math.min(FullGroupsEnd, buffer.len(Input) - 3)
	const UnrolledEnd = WideEnd - 21
	local Cursor = Offset
	local Write = OutputOffset

	while Cursor < UnrolledEnd do
		EncodeGroup(Input, Cursor, Output, Write)
		EncodeGroup(Input, Cursor + 3, Output, Write + 4)
		EncodeGroup(Input, Cursor + 6, Output, Write + 8)
		EncodeGroup(Input, Cursor + 9, Output, Write + 12)
		EncodeGroup(Input, Cursor + 12, Output, Write + 16)
		EncodeGroup(Input, Cursor + 15, Output, Write + 20)
		EncodeGroup(Input, Cursor + 18, Output, Write + 24)
		EncodeGroup(Input, Cursor + 21, Output, Write + 28)
		Cursor += 24
		Write += 32
	end

	while Cursor < WideEnd do
		EncodeGroup(Input, Cursor, Output, Write)
		Cursor += 3
		Write += 4
	end

	while Cursor < FullGroupsEnd do
		const Value = buffer.readu8(Input, Cursor) * 65536 + buffer.readu8(Input, Cursor + 1) * 256 + buffer.readu8(Input, Cursor + 2)

		buffer.writeu32(Output, Write, buffer.readu16(PairTable, Value // 4096 * 2) + buffer.readu16(PairTable, Value % 4096 * 2) * 65536)
		Cursor += 3
		Write += 4
	end

	const Tail = Offset + Size - Cursor

	if Tail > 0 then
		const Second = if Tail == 2 then buffer.readu8(Input, Cursor + 1) else 0
		const Value = buffer.readu8(Input, Cursor) * 65536 + Second * 256

		buffer.writeu16(Output, Write, buffer.readu16(PairTable, Value // 4096 * 2))
		buffer.writeu8(Output, Write + 2, if Tail == 2 then buffer.readu8(PairTable, Value % 4096 * 2) else Padding)
		buffer.writeu8(Output, Write + 3, Padding)
		Write += 4
	end

	return Write - OutputOffset
end

return {
	DecodedSize = DecodedSize,
	Decode = Decode,
	EncodedSize = EncodedSize,
	Encode = Encode,
}
