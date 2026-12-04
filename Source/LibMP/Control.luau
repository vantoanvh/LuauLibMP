--!strict
--!optimize 2

--[[
	The public Control class: profiler commands sent to the backend through the control channel,
	slot snapshots read from MicroProfilerService, and backend readiness.

	Ports: mp_api/c_api_control.cpp (MpControl* commands, SessionSetFullSyncRequired),
	mp_api/langs/luau/libmp_api.luau (Control class, isInteger, unpackCaptureParams,
	_syncIfGlobal).
]]

const Capture = require("./Capture")
const ControlChannel = require("./ControlChannel")

const IsCliMode = typeof(game) == "nil"
const MicroProfilerService = if IsCliMode then nil else game:GetService("MicroProfilerService")

-- from mp_types.fbs:DataSlot
const LiveSlot = 0
const TemporarySlot = 5
-- from mp_types.fbs:ContainerFormat
const ContainerFormatRaw = 0
const ContainerFormatCompressedHtml = 3
-- from mp_types.fbs:CaptureToSlotRequest (target slot, max frame count, container format)
const CaptureToSlotRequestSize = 12

const Commands = ControlChannel.Commands

export type Control = {
	Target: Capture.Capture | () -> (),
	Global: Control?,
}

type CaptureParams = {
	MaxFrameCount: unknown,
	ContainerFormat: unknown,
}

type Class = { [string]: unknown }

const Class: Class = {}

const function IsInteger(Value: unknown): boolean
	return type(Value) == "number" and Value % 1 == 0
end

const function UnpackCaptureParams(CaptureParams: CaptureParams?): (number?, number)
	if CaptureParams == nil then
		return 0, ContainerFormatRaw
	end

	if type(CaptureParams) ~= "table" then
		return nil, ContainerFormatRaw
	end

	const MaxFrameCount = CaptureParams.MaxFrameCount or 0
	const ContainerFormat = CaptureParams.ContainerFormat or ContainerFormatRaw

	if type(MaxFrameCount) ~= "number" or type(ContainerFormat) ~= "number" then
		return nil, ContainerFormatRaw
	end

	if MaxFrameCount % 1 ~= 0 or MaxFrameCount < 0 or ContainerFormat % 1 ~= 0 or ContainerFormat < ContainerFormatRaw or ContainerFormat > ContainerFormatCompressedHtml then
		return nil, ContainerFormatRaw
	end

	return MaxFrameCount, ContainerFormat
end

const function SyncIfGlobal(Self: Control)
	const Target = Self.Target

	if type(Target) == "function" then
		Target()
	end
end

const function SetSessionFullSyncRequired(Self: Control)
	const Target = Self.Target

	if type(Target) ~= "function" then
		Target.ClearCacheOnSyncRequired = true
		Capture.SetSyncRequired(Target)
	end
end

const function ResyncChannel(Self: Control): ControlChannel.Channel?
	SyncIfGlobal(Self)

	const Channel = ControlChannel.Get()

	if Channel then
		SetSessionFullSyncRequired(Self)
	end

	return Channel
end

const function New(Target: Capture.Capture | () -> ()): Control
	const Self = (table.clone(Class) :: unknown) :: Control

	Self.Target = Target

	return Self
end

const function SaveSlotToBuffer(Self: Control, SlotId: unknown): buffer?
	if not IsInteger(SlotId) then
		return nil
	end

	const Service = MicroProfilerService :: MicroProfilerService
	const Size = Service:GetDataSize(SlotId :: number)
	const Snapshot = buffer.create(Size)

	if Size > 0 and Service:GetDataInRange(SlotId :: number, 0, Size, Snapshot, 0) ~= Size then
		return nil
	end

	return Snapshot
end

const function CaptureToSlotSync(Self: Control, TargetSlotId: unknown, CaptureParams: CaptureParams?): boolean
	if not IsInteger(TargetSlotId) then
		return false
	end

	const MaxFrameCount, ContainerFormat = UnpackCaptureParams(CaptureParams)

	if MaxFrameCount == nil then
		return false
	end

	if const Channel = ControlChannel.Get() then
		const Request = buffer.create(CaptureToSlotRequestSize)

		buffer.writeu32(Request, 0, TargetSlotId :: number)
		buffer.writeu32(Request, 4, MaxFrameCount)
		buffer.writeu32(Request, 8, ContainerFormat)

		return ControlChannel.SendBool(Channel, Commands.CaptureToSlot, Request)
	end

	return false
end

const function ResetSlot(Self: Control, SlotId: unknown): boolean
	if not IsInteger(SlotId) then
		return false
	end

	if const Channel = ControlChannel.Get() then
		return ControlChannel.SendBool(Channel, Commands.ResetSlot, ControlChannel.MsgU32(SlotId :: number))
	end

	return false
end

const function UseControlChannel(Self: Control, Use: unknown): boolean
	return ControlChannel.Use(if Use then true else false)
end

function Class.CaptureToBufferSync(Self: Control, CaptureParams: CaptureParams?): buffer?
	const MaxFrameCount, ContainerFormat = UnpackCaptureParams(CaptureParams)

	if MaxFrameCount == nil then
		return nil
	end

	if MaxFrameCount == 0 and ContainerFormat == ContainerFormatRaw then
		return SaveSlotToBuffer(Self, LiveSlot)
	end

	if not CaptureToSlotSync(Self, TemporarySlot, CaptureParams) then
		return nil
	end

	const Result = SaveSlotToBuffer(Self, TemporarySlot)

	ResetSlot(Self, TemporarySlot)

	return Result
end

Class.SaveSlotToBuffer = SaveSlotToBuffer
Class.CaptureToSlotSync = CaptureToSlotSync
Class.ResetSlot = ResetSlot
Class.UseControlChannel = UseControlChannel

function Class.EnableProfiler(Self: Control, Enable: unknown): boolean
	if const Channel = ResyncChannel(Self) then
		return ControlChannel.SendBool(Channel, Commands.EnableProfiler, ControlChannel.MsgBool(Enable))
	end

	return false
end

function Class.EnableCapture(Self: Control, Enable: unknown): boolean
	if const Channel = ControlChannel.Get() then
		return ControlChannel.SendBool(Channel, Commands.EnableCapture, ControlChannel.MsgBool(Enable))
	end

	return false
end

function Class.ShowUI(Self: Control, Show: unknown): boolean
	if const Channel = ControlChannel.Get() then
		return ControlChannel.SendBool(Channel, Commands.ShowUI, ControlChannel.MsgBool(Show))
	end

	return false
end

function Class.SetFrameLimit(Self: Control, Limit: number): boolean
	if const Channel = ResyncChannel(Self) then
		return ControlChannel.SendBool(Channel, Commands.SetFrameLimit, ControlChannel.MsgI32(Limit))
	end

	return false
end

function Class.SetMemTargetMB(Self: Control, TargetMB: number): boolean
	if const Channel = ResyncChannel(Self) then
		return ControlChannel.SendBool(Channel, Commands.SetMemTargetMB, ControlChannel.MsgI32(TargetMB))
	end

	return false
end

function Class.IsBackendVersionCompatible(Self: Control): boolean
	return ControlChannel.IsBackendVersionCompatible()
end

function Class.IsBackendAccessible(Self: Control): boolean
	return ControlChannel.IsBackendAccessible()
end

function Class.IsBackendReady(Self: Control): boolean
	return ControlChannel.IsBackendReady()
end

return {
	New = New,
	UseControlChannel = UseControlChannel,
	IsBackendReady = ControlChannel.IsBackendReady,
}
