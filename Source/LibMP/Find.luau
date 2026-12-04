--!strict
--!native
--!optimize 2

--[[
	Name lookup: groups, timers and threads by simple masks, counters by hierarchical path masks,
	and timers by group id or group name mask.

	Ports: mp_api/c_api_ex.cpp (PatternMatcher, MpFindCountersImpl, MpFindCounters, MpFind*,
	MpGetTimerIdsByGroupId, MpGetTimerIdsByGroupNames), the official wrapper's _CallWithMask.
]]

const Capture = require("./Capture")
const Views = require("./Views")

const MaskLengthMax = 4096
const MaskSeparator = "|"

const ByteStar = string.byte("*")
const ByteQuestion = string.byte("?")
const ByteHash = string.byte("#")
const ByteSlash = string.byte("/")
const ByteBackslash = string.byte("\\")
const ByteDollar = string.byte("$")
const BytePipe = string.byte("|")

const SegmentRegular = 0
const SegmentSingleWildcard = 1
const SegmentRecursiveWildcard = 2

type Segment = {
	Text: string,
	Type: number,
}

type NameReader = (Capture.Capture, number) -> string?

const GroupView = { Buffer = buffer.create(0), Position = 0, Class = Views.GroupDesc }
const TimerView = { Buffer = buffer.create(0), Position = 0, Class = Views.TimerDesc }
const CounterView = { Buffer = buffer.create(0), Position = 0, Class = Views.CounterDesc }
const ThreadView = { Buffer = buffer.create(0), Position = 0, Class = Views.ThreadDesc }

const function CString(Text: string?): string?
	if not Text then
		return nil
	end

	const Terminator = string.find(Text, "\0", 1, true)

	return if Terminator then string.sub(Text, 1, Terminator - 1) else Text
end

const function CMask(Mask: unknown, CaseSensitive: unknown): string?
	local Text = CString(tostring(Mask or "")) :: string

	if #Text >= MaskLengthMax then
		return nil
	end

	if not CaseSensitive then
		Text = string.lower(Text)
	end

	return Text
end

const function GroupName(C: Capture.Capture, GroupId: number): string?
	const Data, Position = Capture.GroupDesc(C, GroupId)

	if not Data then
		return nil
	end

	GroupView.Buffer = Data
	GroupView.Position = Position

	return CString(Views.GroupDesc.GroupName(GroupView) :: string?)
end

const function TimerName(C: Capture.Capture, TimerId: number): string?
	const Data, Position = Capture.TimerDesc(C, TimerId)

	if not Data then
		return nil
	end

	TimerView.Buffer = Data
	TimerView.Position = Position

	return CString(Views.TimerDesc.TimerName(TimerView) :: string?)
end

const function ThreadName(C: Capture.Capture, ThreadId: number): string?
	const Data, Position = Capture.ThreadDesc(C, ThreadId)

	if not Data then
		return nil
	end

	ThreadView.Buffer = Data
	ThreadView.Position = Position

	return CString(Views.ThreadDesc.ThreadName(ThreadView) :: string?)
end

const function TimerGroupId(C: Capture.Capture, TimerId: number): number?
	const Data, Position = Capture.TimerDesc(C, TimerId)

	if not Data then
		return nil
	end

	TimerView.Buffer = Data
	TimerView.Position = Position

	return Views.TimerDesc.GroupId(TimerView) :: number
end

const function TimerGroupName(C: Capture.Capture, TimerId: number): string?
	const GroupId = TimerGroupId(C, TimerId)

	if not GroupId then
		return nil
	end

	return GroupName(C, GroupId)
end

const function IsMatch(Name: string, Mask: string, MaskStart: number, MaskEnd: number): boolean
	const NameLength = #Name
	local NameIndex = 1
	local MaskIndex = MaskStart
	local StarMask = 0
	local StarName = 0

	while NameIndex <= NameLength do
		const NameByte = string.byte(Name, NameIndex)
		const MaskByte = if MaskIndex < MaskEnd then string.byte(Mask, MaskIndex) else nil

		if MaskByte and (NameByte == MaskByte or MaskByte == ByteQuestion or MaskByte == ByteHash) then
			NameIndex += 1
			MaskIndex += 1
		elseif MaskByte == ByteStar then
			StarMask = MaskIndex
			MaskIndex += 1
			StarName = NameIndex
		elseif StarMask ~= 0 then
			MaskIndex = StarMask + 1
			StarName += 1
			NameIndex = StarName
		else
			return false
		end
	end

	while MaskIndex < MaskEnd and string.byte(Mask, MaskIndex) == ByteStar do
		MaskIndex += 1
	end

	return MaskIndex == MaskEnd
end

const function LowerIf(Name: string, CaseSensitive: boolean): string
	return if CaseSensitive then Name else string.lower(Name)
end

const function FindMatches(C: Capture.Capture, IdList: Capture.Array?, Count: number, ReadName: NameReader, Mask: string, CaseSensitive: boolean, Limit: number): { number }
	const Results: { number } = {}
	const MaskLength = #Mask
	local Start = 1

	while Start <= MaskLength do
		if Limit > 0 and #Results >= Limit then
			break
		end

		const End = string.find(Mask, MaskSeparator, Start, true) or MaskLength + 1

		for Index = 0, Count - 1 do
			const Id = if IdList then Capture.IdAt(IdList, Index) else Index + 1
			const Name = ReadName(C, Id)

			if Name and IsMatch(LowerIf(Name, CaseSensitive), Mask, Start, End) then
				table.insert(Results, Id)

				if Limit > 0 and #Results >= Limit then
					return Results
				end
			end
		end

		Start = End + 1
	end

	return Results
end

const function IsSlash(Byte: number): boolean
	return Byte == ByteSlash or Byte == ByteBackslash
end

const function NewSegment(Text: string): Segment
	local Type = SegmentRegular

	if Text == "**" then
		Type = SegmentRecursiveWildcard
	elseif Text == "*" then
		Type = SegmentSingleWildcard
	end

	return { Text = Text, Type = Type }
end

const function ParsePathMask(Mask: string): ({ Segment }, boolean, boolean)
	const Segments: { Segment } = {}
	const Length = #Mask

	if Length == 0 then
		return Segments, false, false
	end

	const RequireRoot = IsSlash(string.byte(Mask, 1))
	local Start = if RequireRoot then 2 else 1

	for Index = Start, Length do
		if IsSlash(string.byte(Mask, Index)) then
			if Index > Start then
				table.insert(Segments, NewSegment(string.sub(Mask, Start, Index - 1)))
			end

			Start = Index + 1
		end
	end

	local Last = string.sub(Mask, Start, Length)
	const RequireLeaf = #Last > 0 and string.byte(Mask, Length) == ByteDollar

	if RequireLeaf then
		Last = if #Last == 1 then "*" else string.sub(Last, 1, -2)
	end

	if #Last > 0 then
		table.insert(Segments, NewSegment(Last))
	end

	return Segments, RequireRoot, RequireLeaf
end

const function SegmentMatches(Segment: Segment, Name: string, CaseSensitive: boolean): boolean
	if Segment.Type ~= SegmentRegular then
		return true
	end

	return IsMatch(LowerIf(Name, CaseSensitive), Segment.Text, 1, #Segment.Text + 1)
end

const function LoadCounter(C: Capture.Capture, CounterId: number): boolean
	const Data, Position = Capture.CounterDesc(C, CounterId)

	if not Data then
		return false
	end

	CounterView.Buffer = Data
	CounterView.Position = Position

	return true
end

const function CounterName(): string?
	return CString(Views.CounterDesc.CounterName(CounterView) :: string?)
end

const function CounterParent(): number
	return Views.CounterDesc.Parent(CounterView) :: number
end

const function FindCountersByPath(C: Capture.Capture, Mask: string, CaseSensitive: boolean, Limit: number, Results: { number }): number
	const Segments, RequireRoot, RequireLeaf = ParsePathMask(Mask)
	const SegmentCount = #Segments

	if SegmentCount == 0 then
		return 0
	end

	const SkipHierarchyCheck = not RequireRoot and SegmentCount == 1
	const MaskStartsRecursive = Segments[1].Type == SegmentRecursiveWildcard
	const Leaf = Segments[SegmentCount]
	local MinDepth = 0

	for _, Segment in Segments do
		if Segment.Type ~= SegmentRecursiveWildcard then
			MinDepth += 1
		end
	end

	const Ids = Capture.CounterIds(C)
	const Count = Ids.Count
	local Added = 0

	for Index = 0, Count - 1 do
		const Id = Capture.IdAt(Ids, Index)

		if not LoadCounter(C, Id) then
			continue
		end

		if RequireLeaf and (Views.CounterDesc.FirstChild(CounterView) :: number) > 0 then
			continue
		end

		if (Views.CounterDesc.Level(CounterView) :: number) + 1 < MinDepth then
			continue
		end

		const Name = CounterName()

		if not Name then
			continue
		end

		if Leaf.Type ~= SegmentRecursiveWildcard and not SegmentMatches(Leaf, Name, CaseSensitive) then
			continue
		end

		local ParentId = CounterParent()
		local SegmentIndex = SegmentCount - (if Leaf.Type == SegmentRecursiveWildcard then 1 else 2)

		while SegmentIndex >= 0 do
			const Segment = Segments[SegmentIndex + 1]

			if Segment.Type == SegmentRecursiveWildcard then
				if SegmentIndex == 0 then
					SegmentIndex -= 1

					continue
				end

				const Target = Segments[SegmentIndex]
				local FoundTarget = false
				local Visited = 0

				while ParentId > 0 and Visited < Count do
					Visited += 1

					if not LoadCounter(C, ParentId) then
						break
					end

					const ParentName = CounterName()

					if not ParentName then
						break
					end

					ParentId = CounterParent()

					if SegmentMatches(Target, ParentName, CaseSensitive) then
						FoundTarget = true

						break
					end
				end

				if not FoundTarget then
					break
				end

				SegmentIndex -= 2
			else
				if ParentId == 0 or not LoadCounter(C, ParentId) then
					break
				end

				const ParentName = CounterName()

				if not ParentName or not SegmentMatches(Segment, ParentName, CaseSensitive) then
					break
				end

				ParentId = CounterParent()
				SegmentIndex -= 1
			end
		end

		if SegmentIndex >= 0 then
			continue
		end

		if not SkipHierarchyCheck and not MaskStartsRecursive and ParentId > 0 then
			continue
		end

		table.insert(Results, Id)
		Added += 1

		if Limit > 0 and Added >= Limit then
			break
		end
	end

	return Added
end

const function Groups(C: Capture.Capture, Mask: unknown, CaseSensitive: unknown, Limit: number): { number }
	Capture.CheckSync(C)

	const Text = CMask(Mask, CaseSensitive)

	if not Text then
		return {}
	end

	return FindMatches(C, nil, Capture.GroupIdMax(C), GroupName, Text, not not CaseSensitive, Limit)
end

const function Timers(C: Capture.Capture, Mask: unknown, CaseSensitive: unknown, Limit: number): { number }
	Capture.CheckSync(C)

	const Text = CMask(Mask, CaseSensitive)

	if not Text then
		return {}
	end

	const Ids = Capture.TimerIds(C)

	return FindMatches(C, Ids, Ids.Count, TimerName, Text, not not CaseSensitive, Limit)
end

const function Threads(C: Capture.Capture, Mask: unknown, CaseSensitive: unknown, Limit: number): { number }
	Capture.CheckSync(C)

	const Text = CMask(Mask, CaseSensitive)

	if not Text then
		return {}
	end

	const Ids = Capture.ThreadIds(C)

	return FindMatches(C, Ids, Ids.Count, ThreadName, Text, not not CaseSensitive, Limit)
end

const function Counters(C: Capture.Capture, Mask: unknown, CaseSensitive: unknown, Limit: number): { number }
	Capture.CheckSync(C)

	const Results: { number } = {}
	const Text = CMask(Mask, CaseSensitive)

	if not Text or Text == "" then
		return Results
	end

	const IsCaseSensitive = not not CaseSensitive
	const HasLimit = Limit > 0
	local Remaining = Limit
	local Start = 1

	for Index = 1, #Text do
		if HasLimit and #Results >= Remaining then
			break
		end

		if string.byte(Text, Index) == BytePipe then
			const Added = FindCountersByPath(C, string.sub(Text, Start, Index - 1), IsCaseSensitive, Remaining, Results)

			if HasLimit then
				Remaining -= Added
			end

			Start = Index + 1
		end
	end

	if not HasLimit or #Results < Remaining then
		FindCountersByPath(C, string.sub(Text, Start), IsCaseSensitive, Remaining, Results)
	end

	return Results
end

const function ToArray(Ids: { number }): Capture.Array
	return {
		Entries = Ids,
		ValueSize = 1,
		Count = #Ids,
		IsValid = false,
	}
end

const function TimerIdsByGroupId(C: Capture.Capture, GroupId: number): Capture.Array
	Capture.CheckSync(C)

	const Matching: { number } = {}
	const Ids = Capture.TimerIds(C)

	for Index = 0, Ids.Count - 1 do
		const Id = Capture.IdAt(Ids, Index)

		if TimerGroupId(C, Id) == GroupId then
			table.insert(Matching, Id)
		end
	end

	return ToArray(Matching)
end

const function TimerIdsByGroupNames(C: Capture.Capture, Mask: unknown, CaseSensitive: unknown): Capture.Array
	Capture.CheckSync(C)

	const Text = CMask(Mask, CaseSensitive)

	if not Text then
		return ToArray({})
	end

	const Ids = Capture.TimerIds(C)

	return ToArray(FindMatches(C, Ids, Ids.Count, TimerGroupName, Text, not not CaseSensitive, 0))
end

return {
	Groups = Groups,
	Timers = Timers,
	Counters = Counters,
	Threads = Threads,
	TimerIdsByGroupId = TimerIdsByGroupId,
	TimerIdsByGroupNames = TimerIdsByGroupNames,
}
