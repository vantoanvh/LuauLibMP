--!strict
--!optimize 2

--[[
	Accounts the bytes of capture and payload buffers the library holds, for
	LibMP.GetMemUsed and LibMP.GetMemReserved (Decisions 8).
]]

const Memory = {
	Used = 0,
	Reserved = 0,
}

function Memory.Acquire(Bytes: number)
	Memory.Used += Bytes

	if Memory.Used > Memory.Reserved then
		Memory.Reserved = Memory.Used
	end
end

function Memory.Release(Bytes: number)
	Memory.Used -= Bytes
end

return Memory
