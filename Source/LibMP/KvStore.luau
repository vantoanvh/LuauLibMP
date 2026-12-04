--!strict
--!native
--!optimize 2

--[[
	Read-only lookups in the KV store hash tables of KVStore blocks, and in proxies that chain
	several stores (KVStoreReaderProxy).

	Ports: gprx_container/kv_store.h, kv_store.cpp (KVStore::FindKey, GetAllValues,
	GetValueAtIndexImpl, Contains, KVStoreReaderProxy), uid.h (Uid hash).
]]

const Container = require("./Container")

const ValueMarkerBit = 0x80000000
const ValueMarkerMask = 0xC0000000
const VLinePointerMarker = 0xC0000000
const ValueMask = 0x3FFFFFFF
const ValueMaxSize = 8
const HashOffsetBasis = 2166136261
const U32Range = 2 ^ 32
const ConfigSize = 8

const LastIndex = -1

export type Store = {
	Block: Container.Block,
	Configured: boolean,
	L1Bits: number,
	L1Mask: number,
	L2Mask: number,
	L1Bytes: number,
	L2Bytes: number,
	SkipL2: boolean,
	KvEntries: number,
	VEntries: number,
}

const function Configure(C: Container.Container, Self: Store): boolean
	if Self.Configured then
		return true
	end

	const Block = Self.Block
	const Payload, Position = Container.Locate(C, Block, Block.Meta1Low, ConfigSize)

	if not Payload then
		return false
	end

	const L1Bits = buffer.readu8(Payload, Position)
	const L2Bits = buffer.readu8(Payload, Position + 1)
	const KvEntries = buffer.readu16(Payload, Position + 2)
	const VEntries = buffer.readu16(Payload, Position + 4)

	if L1Bits >= 32 or L2Bits >= 32 or L1Bits + L2Bits > 32 or KvEntries < 3 or VEntries < 4 then
		return false
	end

	const L1Bytes = 2 ^ L1Bits * 4

	if L1Bytes >= U32Range or 2 ^ L2Bits * 4 >= U32Range or L1Bytes > Block.UncompressedSize then
		return false
	end

	Self.Configured = true
	Self.L1Bits = L1Bits
	Self.L1Mask = 2 ^ L1Bits - 1
	Self.L2Mask = 2 ^ L2Bits - 1
	Self.L1Bytes = L1Bytes
	Self.L2Bytes = 2 ^ L2Bits * 4
	Self.SkipL2 = L2Bits == 0
	Self.KvEntries = KvEntries
	Self.VEntries = VEntries

	return true
end

const function Words(C: Container.Container, Self: Store, Offset: number, Size: number): (buffer?, number)
	if Offset % 4 ~= 0 then
		return nil, 0
	end

	return Container.Locate(C, Self.Block, Offset, Size)
end

const function Hash(Key: number): number
	const Mixed = bit32.bxor(HashOffsetBasis, Key)

	return (bit32.lshift(Mixed, 24) + Mixed * 403) % U32Range
end

const function NewStore(Block: Container.Block): Store
	return {
		Block = Block,
		Configured = false,
		L1Bits = 0,
		L1Mask = 0,
		L2Mask = 0,
		L1Bytes = 0,
		L2Bytes = 0,
		SkipL2 = false,
		KvEntries = 0,
		VEntries = 0,
	}
end

const function FindKey(C: Container.Container, Self: Store, Key: number, KeyHash: number): (buffer?, number, number)
	if not Self.Configured and not Configure(C, Self) then
		return nil, 0, 0
	end

	const Block = Self.Block
	const Data = Block.Payload or Container.Payload(C, Block)

	if not Data then
		return nil, 0, 0
	end

	const Base = Block.PayloadBase - Block.VirtualStart
	local LineOffset = buffer.readu32(Data, Base + bit32.band(KeyHash, Self.L1Mask) * 4)

	if not Self.SkipL2 then
		if LineOffset == 0 then
			return nil, 0, 0
		end

		LineOffset = buffer.readu32(Data, Base + LineOffset + bit32.band(bit32.rshift(KeyHash, Self.L1Bits), Self.L2Mask) * 4)
	end

	const Usable = Self.KvEntries - 1
	const MaxLines = Block.UncompressedSize // (Self.KvEntries * 4)
	local Visited = 0

	while LineOffset ~= 0 and Visited < MaxLines do
		Visited += 1

		const LinePosition = Base + LineOffset
		const LineEnd = LinePosition + Usable * 4
		local Position = LinePosition

		while Position < LineEnd do
			const First = buffer.readu32(Data, Position)

			if First == 0 then
				break
			end

			Position += 4

			if First == Key then
				if Position >= LineEnd then
					return nil, 0, 0
				end

				if bit32.btest(buffer.readu32(Data, Position), ValueMarkerBit) then
					const ValueStart = Position

					repeat
						Position += 4
					until Position >= LineEnd or not bit32.btest(buffer.readu32(Data, Position), ValueMarkerBit)

					const ValueLength = (Position - ValueStart) // 4

					if ValueLength > ValueMaxSize then
						return nil, 0, 0
					end

					return Data, ValueStart, ValueLength
				end
			elseif bit32.btest(First, ValueMarkerBit) then
				Position -= 4
			end

			while Position < LineEnd and not bit32.btest(buffer.readu32(Data, Position), ValueMarkerBit) do
				Position += 4
			end

			while Position < LineEnd and bit32.btest(buffer.readu32(Data, Position), ValueMarkerBit) do
				Position += 4
			end
		end

		LineOffset = buffer.readu32(Data, LineEnd)
	end

	return nil, 0, 0
end

const function VLinesInfo(Self: Store, Line: buffer, LinePosition: number, ValueSize: number, ValuesCount: number): (number, number)
	const PerLine = (Self.VEntries - 1) // ValueSize
	const Lines = (ValuesCount + PerLine - 1) // PerLine + (if buffer.readu32(Line, LinePosition) == 0 then 1 else 0)

	return PerLine, Lines
end

const function VLineValuesCount(Self: Store, Line: buffer, LinePosition: number, ValueSize: number): number?
	const Count = buffer.readu32(Line, LinePosition + (Self.VEntries - 3) * 4)

	if Count < 2 or Count > Self.Block.UncompressedSize // (ValueSize * 4) then
		return nil
	end

	return Count
end

const function GetValueAtIndex(C: Container.Container, Self: Store, Key: number, KeyHash: number, RequestedIndex: number): (boolean, number, buffer?, number, number)
	const Value, ValuePosition, ValueSize = FindKey(C, Self, Key, KeyHash)

	if not Value then
		return false, 0, nil, 0, 0
	end

	const First = buffer.readu32(Value, ValuePosition)

	if bit32.band(First, ValueMarkerMask) ~= VLinePointerMarker then
		if RequestedIndex ~= 0 and RequestedIndex ~= LastIndex then
			return false, 1, nil, 0, 0
		end

		return true, 1, Value, ValuePosition, ValueSize
	end

	if ValueSize > Self.VEntries - 3 then
		return false, 0, nil, 0, 0
	end

	const LineBytes = Self.VEntries * 4
	const MaxLines = Self.Block.UncompressedSize // LineBytes
	local Index = RequestedIndex
	local Offset = bit32.band(First, ValueMask)
	local Line: buffer? = nil
	local LinePosition = 0
	local ValuesCount = 0
	local TargetWord = 0
	local SkipLines = 0
	local SkipAll = true
	local IsNewest = true
	local Visited = 0

	while Offset ~= 0 do
		Visited += 1

		if Visited > MaxLines then
			return false, ValuesCount, nil, 0, 0
		end

		const Current, CurrentPosition = Words(C, Self, Offset, LineBytes)

		if not Current then
			return false, ValuesCount, nil, 0, 0
		end

		Line = Current
		LinePosition = CurrentPosition

		local Next = buffer.readu32(Current, CurrentPosition + (Self.VEntries - 1) * 4)

		if IsNewest then
			IsNewest = false

			const Count = VLineValuesCount(Self, Current, CurrentPosition, ValueSize)

			if not Count then
				return false, 0, nil, 0, 0
			end

			ValuesCount = Count

			if Index == LastIndex then
				Index = Count - 1
			elseif Index >= Count then
				return false, Count, nil, 0, 0
			end

			if Index == 0 then
				Next = buffer.readu32(Current, CurrentPosition + (Self.VEntries - 2) * 4)
			else
				const PerLine, Lines = VLinesInfo(Self, Current, CurrentPosition, ValueSize, Count)

				TargetWord = Index % PerLine * ValueSize
				SkipLines = Lines - Index // PerLine - 1
				SkipAll = false
			end
		end

		if Next == 0 or (not SkipAll and SkipLines == 0) then
			break
		end

		Offset = Next

		if SkipLines > 0 then
			SkipLines -= 1
		end
	end

	if not Line then
		return false, ValuesCount, nil, 0, 0
	end

	return true, ValuesCount, Line, LinePosition + TargetWord * 4, ValueSize
end

const function Contains(C: Container.Container, Self: Store, Key: number, KeyHash: number): (boolean, number)
	const Value, ValuePosition, ValueSize = FindKey(C, Self, Key, KeyHash)

	if not Value then
		return false, 0
	end

	const First = buffer.readu32(Value, ValuePosition)

	if bit32.band(First, ValueMarkerMask) ~= VLinePointerMarker then
		return true, 1
	end

	const Line, LinePosition = Words(C, Self, bit32.band(First, ValueMask), Self.VEntries * 4)

	if not Line or ValueSize > Self.VEntries - 3 then
		return false, 0
	end

	const Count = VLineValuesCount(Self, Line, LinePosition, ValueSize)

	if not Count then
		return false, 0
	end

	return true, Count
end

const function AppendAllValues(C: Container.Container, Self: Store, Key: number, KeyHash: number, Out: { number }, Base: number): (number?, number)
	const Value, ValuePosition, ValueSize = FindKey(C, Self, Key, KeyHash)

	if not Value then
		return nil, 0
	end

	const First = buffer.readu32(Value, ValuePosition)

	if bit32.band(First, ValueMarkerMask) ~= VLinePointerMarker then
		for Word = 0, ValueSize - 1 do
			Out[Base + Word + 1] = bit32.band(buffer.readu32(Value, ValuePosition + Word * 4), ValueMask)
		end

		return ValueSize, 1
	end

	if ValueSize > Self.VEntries - 3 then
		return nil, 0
	end

	const LineBytes = Self.VEntries * 4
	const MaxLines = Self.Block.UncompressedSize // LineBytes
	local Offset = bit32.band(First, ValueMask)
	local Remaining = 0
	local Total = 0
	local OrdinaryEnd = 0
	local NewestEnd = 0
	local VisitedFilled = false
	local IsNewest = true
	local Visited = 0

	while Offset ~= 0 and Visited < MaxLines do
		Visited += 1

		const Line, LinePosition = Words(C, Self, Offset, LineBytes)

		if not Line then
			break
		end

		local SkipLine = false

		if IsNewest then
			IsNewest = false

			const Count = VLineValuesCount(Self, Line, LinePosition, ValueSize)

			if not Count then
				return nil, 0
			end

			Remaining = Count
			Total = Count

			SkipLine = buffer.readu32(Line, LinePosition) == 0

			const PerLine = VLinesInfo(Self, Line, LinePosition, ValueSize, Count)

			OrdinaryEnd = PerLine * ValueSize
			NewestEnd = ((Count - 1) % PerLine + 1) * ValueSize
		end

		if not SkipLine then
			local End = if VisitedFilled then OrdinaryEnd else NewestEnd

			VisitedFilled = true

			while End >= ValueSize and Remaining >= 1 do
				End -= ValueSize

				const Destination = Base + (Remaining - 1) * ValueSize

				for Word = 0, ValueSize - 1 do
					Out[Destination + Word + 1] = bit32.band(buffer.readu32(Line, LinePosition + (End + Word) * 4), ValueMask)
				end

				Remaining -= 1
			end
		end

		Offset = buffer.readu32(Line, LinePosition + (Self.VEntries - 1) * 4)
	end

	if Offset ~= 0 or Remaining ~= 0 then
		return nil, 0
	end

	return ValueSize, Total
end

const function ProxyGet(C: Container.Container, Stores: { Store }, Key: number, Index: number): (buffer?, number, number)
	const KeyHash = Hash(Key)

	if Index == 0 then
		for _, Store in Stores do
			const Value, Position, Size = FindKey(C, Store, Key, KeyHash)

			if Value then
				if bit32.band(buffer.readu32(Value, Position), ValueMarkerMask) ~= VLinePointerMarker then
					return Value, Position, Size
				end

				const Found, LocalCount, LineValue, LinePosition, LineSize = GetValueAtIndex(C, Store, Key, KeyHash, 0)

				if Found then
					return LineValue, LinePosition, LineSize
				elseif LocalCount > 0 then
					return nil, 0, 0
				end
			end
		end

		return nil, 0, 0
	end

	const Count = #Stores
	const IsReverse = Index == LastIndex
	local Counted = 0

	for Step = 1, Count do
		const Store = Stores[if IsReverse then Count - Step + 1 else Step]

		if not IsReverse and Index < Counted then
			return nil, 0, 0
		end

		const Found, LocalCount, Value, Position, Size = GetValueAtIndex(C, Store, Key, KeyHash, if IsReverse then LastIndex else Index - Counted)

		if Found then
			return Value, Position, Size
		end

		Counted += LocalCount
	end

	return nil, 0, 0
end

const function ProxyGetAll(C: Container.Container, Stores: { Store }, Key: number): ({ number }?, number, number)
	const KeyHash = Hash(Key)
	const Values: { number } = {}
	local ValueSize = 0
	local Total = 0

	for _, Store in Stores do
		const LocalSize, LocalCount = AppendAllValues(C, Store, Key, KeyHash, Values, Total * ValueSize)

		if LocalSize then
			if ValueSize ~= 0 and ValueSize ~= LocalSize then
				return nil, 0, 0
			end

			ValueSize = LocalSize
			Total += LocalCount
		end
	end

	if Total == 0 then
		return nil, 0, 0
	end

	return Values, ValueSize, Total
end

const function ProxyContains(C: Container.Container, Stores: { Store }, Key: number): (boolean, number)
	const KeyHash = Hash(Key)
	local Found = false
	local Total = 0

	for _, Store in Stores do
		const LocalFound, LocalCount = Contains(C, Store, Key, KeyHash)

		if LocalFound then
			Found = true
			Total += LocalCount
		end
	end

	return Found, Total
end

return {
	LastIndex = LastIndex,
	ValueMask = ValueMask,
	NewStore = NewStore,
	ProxyGet = ProxyGet,
	ProxyGetAll = ProxyGetAll,
	ProxyContains = ProxyContains,
}
