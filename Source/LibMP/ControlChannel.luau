--!strict
--!optimize 2

--[[
	The control channel to the profiler backend: the process-wide channel, the version handshake
	and framed command messages sent through MicroProfilerService.

	Ports: mp_api/control_channel.h/.cpp (client side: ControlChannel, FormatMessage,
	ParseMessage, ExecuteCommand, SendCommand, FetchRemoteVersions, LocalVersion, HandshakeResp),
	mp_api/c_api_control.cpp (g_controlChannel, SendCommandWithBoolResponse, MpUseControlChannel,
	MpIsBackendVersionCompatible, MpIsBackendAccessible, MpIsBackendReady),
	mp_api/flatbuffer_types/control_commands_generated.inc (command ids),
	mp_api/langs/luau/libmp_api.luau (LibMpExtControlMsg and LibMpExtConsoleLog imports).
]]

const IsCliMode = typeof(game) == "nil"
const MicroProfilerService = if IsCliMode then nil else game:GetService("MicroProfilerService")

-- from control_channel.h:ControlChannel::MESSAGE_BUFFER_SIZE_MAX
const MessageBufferSize = 4 * 1024
-- from block.h:BlockHeaderRawSize; header fields: metadata0 (0), metadata1 (8), type id (16),
const HeaderSize = 32
-- from block.h:MagicFormat ('A', '0', 'B', 'F'), the high half of MagicFormatRawFull
const MagicFormat = 0x46423041
-- from block.h:BlockType::MagicTmp
const MagicTmpBlockType = 1025
-- from control_channel.h:ControlDetail::MessageBlockId
const MessageBlockId = 1
const RequestTypeMeta = 0
const ResponseTypeMeta = 1
-- from control_channel.h:ControlChannel::m_session_id
const ChannelSessionId = 1
-- from control_channel.h:HandshakeResp (Version, then the error code)
const HandshakeSize = 20
const MsgBoolSize = 1

-- from control_channel.h:LocalVersion
const LocalDataFormat = 0x00010001
const LocalControlChannel = 0x00010001
const LocalLibrary = 0x00010001

-- from control_channel.h:ControlLogLevel
const LogWarning = 1
const LogError = 2

-- from control_commands_generated.inc:LIBMP_CONTROL_COMMANDS
const Commands = {
	EnableProfiler = 10,
	EnableCapture = 20,
	ShowUI = 30,
	SetFrameLimit = 40,
	CaptureToSlot = 50,
	ResetSlot = 60,
	SetMemTargetMB = 70,
	ExperimentalV1StartFileStream = 10001,
	ExperimentalV1StopStream = 10002,
	ExperimentalV1SetStreamMarker = 10003,
	ExperimentalV1GetStreamStatus = 10004,
	ExperimentalV1StartMemoryStream = 10006,
	ExperimentalV1SetContentMode = 10007,
}

export type Channel = {
	NextTicket: number,
	Request: buffer,
	Response: buffer,
}

local Current: Channel? = nil
local ErrorCode = 0
local VersionsCompatible = false
local RemoteDataFormat = 0
local RemoteControlChannel = 0
local RemoteLibrary = 0
local RemoteLibraryWarning = 0

const function Transfer(Request: buffer, RequestSize: number, Response: buffer): number
	return (MicroProfilerService :: MicroProfilerService):ProcessCommand(Request, 0, RequestSize, Response, 0, MessageBufferSize)
end

const function LogVersionMessage(Level: number, Message: string)
	const Text = `{Message} Local version: {LocalLibrary // 0x10000}.{LocalLibrary % 0x10000}, available version: {RemoteLibrary // 0x10000}.{RemoteLibrary % 0x10000}`

	if Level >= LogError then
		warn(Text)
	else
		print(Text)
	end
end

const function FetchRemoteVersions(Self: Channel): boolean
	if RemoteDataFormat ~= 0 then
		return true
	end

	const Response = Self.Response

	if Transfer(Response, 0, Response) ~= HandshakeSize then
		ErrorCode = 1

		return false
	end

	RemoteDataFormat = buffer.readu32(Response, 0)
	RemoteControlChannel = buffer.readu32(Response, 4)
	RemoteLibrary = buffer.readu32(Response, 8)
	RemoteLibraryWarning = buffer.readu32(Response, 12)
	ErrorCode = buffer.readu32(Response, 16)

	if ErrorCode ~= 0 then
		LogVersionMessage(LogWarning, "WARNING: The engine reported that LibMP functionality is unavailable.")

		return false
	end

	if LocalDataFormat // 0x10000 ~= RemoteDataFormat // 0x10000 or LocalControlChannel // 0x10000 ~= RemoteControlChannel // 0x10000 or LocalLibrary // 0x10000 ~= RemoteLibrary // 0x10000 then
		LogVersionMessage(LogError, "ERROR: The version of LibMP used in this experience is incompatible with the host. Please replace the module.")

		return false
	end

	VersionsCompatible = true

	if LocalLibrary < RemoteLibraryWarning then
		LogVersionMessage(LogWarning, "WARNING: A new version of LibMP is available, and an upgrade is recommended.")
	end

	return true
end

const function Execute(Self: Channel, Command: number, Payload: buffer): number?
	const PayloadSize = buffer.len(Payload)
	const MessageSize = HeaderSize + PayloadSize
	const Ticket = Self.NextTicket

	Self.NextTicket += 1

	if MessageSize > buffer.len(Self.Request) then
		Self.Request = buffer.create(MessageSize)
	end

	const Request = Self.Request

	buffer.writeu32(Request, 0, 0)
	buffer.writeu32(Request, 4, MagicFormat)
	buffer.writeu32(Request, 8, bit32.bor(bit32.lshift(ChannelSessionId, 16), Command))
	buffer.writeu32(Request, 12, Ticket)
	buffer.writeu16(Request, 16, MagicTmpBlockType)
	buffer.writeu8(Request, 18, RequestTypeMeta)
	buffer.writeu8(Request, 19, 0)
	buffer.writeu32(Request, 20, MessageBlockId)
	buffer.writeu32(Request, 24, PayloadSize)
	buffer.writeu32(Request, 28, PayloadSize)
	buffer.copy(Request, HeaderSize, Payload)

	const Response = Self.Response
	const Received = Transfer(Request, MessageSize, Response)

	if Received < HeaderSize or Received > MessageBufferSize then
		return nil
	end

	const ResponseSize = Received - HeaderSize

	if buffer.readu32(Response, 0) ~= 0 or buffer.readu32(Response, 4) ~= MagicFormat or buffer.readu16(Response, 16) ~= MagicTmpBlockType or buffer.readu8(Response, 18) ~= ResponseTypeMeta or buffer.readu8(Response, 19) ~= 0 or buffer.readu32(Response, 20) ~= MessageBlockId or buffer.readu32(Response, 24) ~= ResponseSize or buffer.readu32(Response, 28) ~= ResponseSize then
		return nil
	end

	if buffer.readu32(Response, 8) ~= bit32.bor(bit32.lshift(ChannelSessionId, 16), Command) or buffer.readu32(Response, 12) ~= Ticket then
		return nil
	end

	return ResponseSize
end

const function Get(): Channel?
	return Current
end

const function Use(Enabled: boolean): boolean
	if Enabled and not Current then
		const Channel = {
			NextTicket = 1,
			Request = buffer.create(0),
			Response = buffer.create(MessageBufferSize),
		}

		Current = Channel
		FetchRemoteVersions(Channel)
	elseif not Enabled and Current then
		Current = nil
	end

	return true
end

const function IsBackendVersionCompatible(): boolean
	return if Current then VersionsCompatible else true
end

const function IsBackendAccessible(): boolean
	return if Current then ErrorCode == 0 else true
end

const function IsBackendReady(): boolean
	return IsBackendVersionCompatible() and IsBackendAccessible()
end

const function Send(Self: Channel, Command: number, Payload: buffer, ResponseSize: number): buffer?
	if Execute(Self, Command, Payload) ~= ResponseSize then
		return nil
	end

	return Self.Response
end

const function SendBool(Self: Channel, Command: number, Payload: buffer): boolean
	const Response = Send(Self, Command, Payload, MsgBoolSize)

	return Response ~= nil and buffer.readu8(Response, HeaderSize) ~= 0
end

const function MsgBool(Value: unknown): buffer
	const Payload = buffer.create(MsgBoolSize)

	buffer.writeu8(Payload, 0, if Value then 1 else 0)

	return Payload
end

const function MsgU32(Value: number): buffer
	const Payload = buffer.create(4)

	buffer.writeu32(Payload, 0, Value)

	return Payload
end

const function MsgI32(Value: number): buffer
	const Payload = buffer.create(4)

	buffer.writei32(Payload, 0, Value)

	return Payload
end

return {
	Commands = Commands,
	PayloadOffset = HeaderSize,
	Get = Get,
	Use = Use,
	IsBackendVersionCompatible = IsBackendVersionCompatible,
	IsBackendAccessible = IsBackendAccessible,
	IsBackendReady = IsBackendReady,
	Send = Send,
	SendBool = SendBool,
	MsgBool = MsgBool,
	MsgU32 = MsgU32,
	MsgI32 = MsgI32,
}
