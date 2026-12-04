--!strict
--!optimize 2

--[[
	LibMP: MicroProfiler capture library, the public module table.

	Ports: mp_api/langs/luau/libmp_api.luau (exports, Enums, Versions, DataChanged hookup),
	mp_api/c_api.cpp (MpGetDataFormatVersion, MpGetLibraryVersion, MpGetMemUsed,
	MpGetMemReserved).
]]

const ExperimentalV1 = require("@self/ExperimentalV1")
const Control = require("@self/Control")
const Memory = require("@self/Memory")
const Session = require("@self/Session")

const IsCliMode = typeof(game) == "nil"

-- from control_channel.h:LocalVersion (Version::BuildFrom(1, 1))
const LocalVersion = 0x00010001
const DataChangedCaptureData = 1

const function GetMemUsed(): number
	return Memory.Used
end

const function GetMemReserved(): number
	return Memory.Reserved
end

const function Init() end

if not IsCliMode then
	game:GetService("MicroProfilerService").DataChanged:Connect(function(SlotId: number, Flags: number)
		if bit32.btest(Flags, DataChangedCaptureData) then
			Session.SlotDataChanged(SlotId)
		end
	end)
end

const GlobalControl = Control.New(Session.FullSyncAll)

GlobalControl.Global = GlobalControl
Control.UseControlChannel(GlobalControl, not IsCliMode)

-- from libmp_api.luau:LibMP
return {
	Session = Session.Class,
	LogIterator = require("@self/LogIterator").Class,
	CounterIterator = require("@self/CounterIterator").Class,
	Control = GlobalControl,
	Experimental = { V1 = ExperimentalV1 },
	Tools = require("@self/Tools"),
	init = Init,
	IsCliMode = IsCliMode,
	GetMemUsed = GetMemUsed,
	GetMemReserved = GetMemReserved,
	Enums = {
		AppType = { Unknown = 0, Client = 1, Studio = 2, Server = 3 },
		ContainerFormat = { Raw = 0, Compressed = 1, CompressedAscii = 2, CompressedHtml = 3 },
		ContentMode = { Full = 0, CountersOnly = 1 },
		DataSlot = { Live = 0, FirstUserManaged = 1, LastUserManaged = 4, Temporary = 5 },
	},
	Versions = {
		DataFormat = LocalVersion,
		Library = LocalVersion,
	},
}
