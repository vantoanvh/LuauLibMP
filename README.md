# LuauLibMP

**[Lastest release](https://github.com/vantoanvh/LuauLibMP/tree/main)**

A strict-typed, native Luau port of **[LibMP](https://github.com/Roblox/libmp)**, with no WebAssembly.<br>
It is a drop-in replacement for the official `LibMP.luau`.

- Output is byte identical to native LibMP on the upstream parity test.
- About 10-20x faster than the official build on uncached reads, and about 25x on LZ4+Base64 encoding and up to 70x on decoding.
- The known differences are listed under "Compatibility deviations" in [Source/Header.txt](Source/Header.txt).

For APIs, it's the same as the original: see the [API reference](https://github.com/Roblox/libmp/blob/main/docs/api-reference.md).
