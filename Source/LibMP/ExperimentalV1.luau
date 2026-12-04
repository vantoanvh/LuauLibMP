--!strict
--!optimize 2

--[[
	Experimental.V1: streaming captures, stream markers, stream status and the content mode,
	sent to the backend through the control channel.

	Ports: mp_api/c_api_control.cpp (MpControlExperimentalV1*), the official wrapper's
	ExperimentalV1 table (mp_api/langs/luau/libmp_api.luau),
	mp_api/flatbuffer_types/mp_types_generated.inc (CreateExperimentalFileStreamStartRequest)
	with flatbuffers/flatbuffer_builder.h (CreateString, EndTable, Finish).
]]

const ControlChannel = require("./ControlChannel")
const Session = require("./Session")
const Views = require("./Views")

-- from mp_types.fbs:ExperimentalStreamMarkerRequest (marker, enabled, padding)
const StreamMarkerRequestSize = 8
-- from mp_types.fbs:ExperimentalStreamStatus
const StreamStatusSize = 28
const FileStreamRequestOverhead = 36

const Commands = ControlChannel.Commands

const function EncodeFileStreamStartRequest(Postfix: string, TargetSlotId: number): buffer
	const Length = #Postfix
	const Capacity = Length + FileStreamRequestOverhead
	const Data = buffer.create(Capacity)
	local Size = 0
	local StringOffset = 0
	local PostfixField = 0
	local TargetField = 0

	if Length > 0 then
		Size = (Length + 4) // 4 * 4
		buffer.writestring(Data, Capacity - Size, Postfix)
		Size += 4
		buffer.writeu32(Data, Capacity - Size, Length)
		StringOffset = Size
	end

	const TableStart = Size

	if TargetSlotId ~= 0 then
		Size += 4
		buffer.writeu32(Data, Capacity - Size, TargetSlotId)
		TargetField = Size
	end

	if StringOffset ~= 0 then
		Size += 4
		buffer.writeu32(Data, Capacity - Size, Size - StringOffset)
		PostfixField = Size
	end

	Size += 4

	const TableOffset = Size
	const VTableSize = if TargetField ~= 0 then 8 elseif PostfixField ~= 0 then 6 else 4

	Size += VTableSize

	const VTable = Capacity - Size

	buffer.writeu16(Data, VTable, VTableSize)
	buffer.writeu16(Data, VTable + 2, TableOffset - TableStart)

	if PostfixField ~= 0 then
		buffer.writeu16(Data, VTable + 4, TableOffset - PostfixField)
	end

	if TargetField ~= 0 then
		buffer.writeu16(Data, VTable + 6, TableOffset - TargetField)
	end

	buffer.writei32(Data, Capacity - TableOffset, Size - TableOffset)
	Size += -Size % 4 + 4
	buffer.writeu32(Data, Capacity - Size, Size - TableOffset)

	const Request = buffer.create(Size)

	buffer.copy(Request, 0, Data, Capacity - Size, Size)

	return Request
end

const function StartFileStream(FilenamePostfix: string?, TargetSlotId: number?): boolean
	const Request = EncodeFileStreamStartRequest(FilenamePostfix or "", TargetSlotId or 0)

	if const Channel = ControlChannel.Get() then
		return ControlChannel.SendBool(Channel, Commands.ExperimentalV1StartFileStream, Request)
	end

	return false
end

const function StartMemoryStream(TargetSlotId: number): boolean
	if const Channel = ControlChannel.Get() then
		return ControlChannel.SendBool(Channel, Commands.ExperimentalV1StartMemoryStream, ControlChannel.MsgU32(TargetSlotId))
	end

	return false
end

const function StopStream(): boolean
	if const Channel = ControlChannel.Get() then
		return ControlChannel.SendBool(Channel, Commands.ExperimentalV1StopStream, ControlChannel.MsgBool(false))
	end

	return false
end

const function SetStreamMarker(Marker: unknown, Enabled: unknown): boolean
	if type(Marker) ~= "number" or Marker % 1 ~= 0 or type(Enabled) ~= "boolean" then
		return false
	end

	if const Channel = ControlChannel.Get() then
		const Request = buffer.create(StreamMarkerRequestSize)

		buffer.writeu32(Request, 0, Marker)
		buffer.writeu8(Request, 4, if Enabled then 1 else 0)

		return ControlChannel.SendBool(Channel, Commands.ExperimentalV1SetStreamMarker, Request)
	end

	return false
end

const function GetStreamStatus(): { [string]: unknown }
	if const Channel = ControlChannel.Get() then
		if const Response = ControlChannel.Send(Channel, Commands.ExperimentalV1GetStreamStatus, ControlChannel.MsgBool(false), StreamStatusSize) then
			return Views.Unpack(Views.New(Views.ExperimentalStreamStatus, Response, ControlChannel.PayloadOffset)) :: { [string]: unknown }
		end
	end

	return {
		Active = false,
		StreamFrameId = 0,
		AbsoluteFrameId = 0,
		MarkerMask = 0,
		RecordedSizeKb = 0,
		MaxSizeKb = 0,
		ElapsedMs = 0,
	}
end

const function SetContentMode(ContentMode: number): boolean
	const Channel = ControlChannel.Get()

	if not Channel then
		return false
	end

	const Result = ControlChannel.SendBool(Channel, Commands.ExperimentalV1SetContentMode, ControlChannel.MsgU32(ContentMode))

	if Result then
		Session.FullSyncAll()
	end

	return Result
end

return {
	StartFileStream = StartFileStream,
	StartMemoryStream = StartMemoryStream,
	StopStream = StopStream,
	SetStreamMarker = SetStreamMarker,
	GetStreamStatus = GetStreamStatus,
	SetContentMode = SetContentMode,
}
