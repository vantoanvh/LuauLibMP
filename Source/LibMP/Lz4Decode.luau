--!strict
--!native
--!optimize 2

--[[
	LZ4 frame decoding into a caller-sized buffer.

	Ports: dependencies/lz4/lz4frame.c (LZ4F_decompress), lz4.c (LZ4_decompress_generic),
	gprx_container/stream_processor.cpp (LZ4Processor decode loop: frames back to back).
]]

const FrameMagic = 0x184D2204
const SkippableMagicMask = 0xFFFFFFF0
const SkippableMagic = 0x184D2A50
const BlockUncompressedFlag = 0x80000000
const BlockSizeMask = 0x7FFFFFFF
const MinMatch = 4
const WildCopy = 16
const ChunkedMatchMax = 32

const function CopyMatch(Output: buffer, Destination: number, Offset: number, Length: number)
	if Offset >= Length then
		buffer.copy(Output, Destination, Output, Destination - Offset, Length)

		return
	end

	if Offset == 1 then
		buffer.fill(Output, Destination, buffer.readu8(Output, Destination - 1), Length)

		return
	end

	const Source = Destination - Offset
	local Pattern = Offset
	local Remaining = Length
	local Cursor = Destination

	while Remaining > 0 do
		const Count = if Pattern < Remaining then Pattern else Remaining

		buffer.copy(Output, Cursor, Output, Source, Count)
		Cursor += Count
		Remaining -= Count
		Pattern += Count
	end
end

const function DecodeBlock(Input: buffer, Position: number, BlockEnd: number, Output: buffer, OutputPosition: number, OutputEnd: number): number?
	const InputLimit = buffer.len(Input) - WildCopy
	const OutputLimit = OutputEnd - WildCopy
	local Cursor = Position
	local Write = OutputPosition

	while Cursor < BlockEnd do
		const Token = buffer.readu8(Input, Cursor)

		Cursor += 1

		local LiteralLength = bit32.rshift(Token, 4)

		if LiteralLength == 15 then
			local Extra = 255

			while Extra == 255 do
				Extra = buffer.readu8(Input, Cursor)
				Cursor += 1
				LiteralLength += Extra
			end
		end

		if LiteralLength > 0 then
			if Cursor + LiteralLength > BlockEnd or Write + LiteralLength > OutputEnd then
				return nil
			end

			if LiteralLength <= WildCopy and Cursor <= InputLimit and Write <= OutputLimit then
				buffer.writeu32(Output, Write, buffer.readu32(Input, Cursor))
				buffer.writeu32(Output, Write + 4, buffer.readu32(Input, Cursor + 4))
				buffer.writeu32(Output, Write + 8, buffer.readu32(Input, Cursor + 8))
				buffer.writeu32(Output, Write + 12, buffer.readu32(Input, Cursor + 12))
			else
				buffer.copy(Output, Write, Input, Cursor, LiteralLength)
			end

			Cursor += LiteralLength
			Write += LiteralLength
		end

		if Cursor >= BlockEnd then
			break
		end

		const Offset = buffer.readu16(Input, Cursor)

		Cursor += 2

		local MatchLength = bit32.band(Token, 15)

		if MatchLength == 15 then
			local Extra = 255

			while Extra == 255 do
				Extra = buffer.readu8(Input, Cursor)
				Cursor += 1
				MatchLength += Extra
			end
		end

		MatchLength += MinMatch

		if Offset == 0 or Offset > Write or Write + MatchLength > OutputEnd then
			return nil
		end

		const MatchEnd = Write + MatchLength

		if Offset >= 4 and MatchLength <= ChunkedMatchMax and MatchEnd <= OutputLimit then
			local From = Write - Offset
			local To = Write

			repeat
				buffer.writeu32(Output, To, buffer.readu32(Output, From))
				From += 4
				To += 4
			until To >= MatchEnd
		else
			CopyMatch(Output, Write, Offset, MatchLength)
		end

		Write = MatchEnd
	end

	return Write
end

const function Decode(Input: buffer, Offset: number, Size: number, Output: buffer): number?
	const InputEnd = Offset + Size
	const OutputEnd = buffer.len(Output)
	local Cursor = Offset
	local Write = 0
	local Complete = false

	while Cursor < InputEnd do
		if Cursor + 4 > InputEnd then
			return nil
		end

		const Magic = buffer.readu32(Input, Cursor)

		if bit32.band(Magic, SkippableMagicMask) == SkippableMagic then
			Cursor += 8 + buffer.readu32(Input, Cursor + 4)
			Complete = true

			continue
		end

		if Magic ~= FrameMagic or Cursor + 7 > InputEnd then
			return nil
		end

		const Flags = buffer.readu8(Input, Cursor + 4)

		if bit32.extract(Flags, 6, 2) ~= 1 then
			return nil
		end

		const HasBlockChecksum = bit32.btest(Flags, 0x10)
		const HasContentSize = bit32.btest(Flags, 0x08)
		const HasContentChecksum = bit32.btest(Flags, 0x04)
		const HasDictionaryId = bit32.btest(Flags, 0x01)

		Cursor += 6

		if HasContentSize then
			Cursor += 8
		end

		if HasDictionaryId then
			Cursor += 4
		end

		Cursor += 1
		Complete = false

		while true do
			if Cursor + 4 > InputEnd then
				return nil
			end

			const BlockHeader = buffer.readu32(Input, Cursor)

			Cursor += 4

			if BlockHeader == 0 then
				break
			end

			const BlockSize = bit32.band(BlockHeader, BlockSizeMask)
			const BlockEnd = Cursor + BlockSize

			if BlockEnd > InputEnd then
				return nil
			end

			if bit32.btest(BlockHeader, BlockUncompressedFlag) then
				if Write + BlockSize > OutputEnd then
					return nil
				end

				buffer.copy(Output, Write, Input, Cursor, BlockSize)
				Write += BlockSize
			else
				const NewWrite = DecodeBlock(Input, Cursor, BlockEnd, Output, Write, OutputEnd)

				if not NewWrite then
					return nil
				end

				Write = NewWrite
			end

			Cursor = BlockEnd

			if HasBlockChecksum then
				Cursor += 4
			end
		end

		if HasContentChecksum then
			Cursor += 4
		end

		if Cursor > InputEnd then
			return nil
		end

		Complete = true
	end

	return if Complete then Write else nil
end

return Decode
