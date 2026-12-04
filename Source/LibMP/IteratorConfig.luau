--!strict
--!optimize 2

--[[
	Reading iterator config tables (LogIteratorConfig, CounterIteratorConfig) the way the
	official wrapper packs them into FlatBuffers.

	Ports: the official wrapper's PackObject and flatbuffers_compat.luau slot packing
	(PrependUint32Slot range check, PrependBoolSlot, uint32 vectors).
]]

const U32Max = 0xFFFFFFFF

const function Flag(Value: unknown): boolean
	return Value ~= nil and Value ~= false and type(Value) ~= "table"
end

const function U32(Value: unknown): number
	if Value == nil or type(Value) == "table" then
		return 0
	end

	if type(Value) ~= "number" or not (Value >= 0 and Value <= U32Max) then
		error("Number is not in the valid range")
	end

	return Value // 1
end

const function Ids(Key: string, Value: unknown): { number }?
	if type(Value) ~= "table" then
		return nil
	end

	const List = Value :: { unknown }
	const Count = #List
	const Result = table.create(Count) :: { number }

	for Index = Count, 1, -1 do
		const Element = List[Index]

		if type(Element) ~= "number" then
			error(`PackObject: Unsupported vector element type for key: {Key}`)
		end

		Result[Index] = U32(Element)
	end

	return Result
end

return {
	Flag = Flag,
	U32 = U32,
	Ids = Ids,
}
