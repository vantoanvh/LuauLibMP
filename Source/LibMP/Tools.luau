--!strict
--!optimize 2

--[[
	LibMP.Tools: converts a session's container to a ContainerFormat, into a buffer or (command-line
	Luau only) a file, and holds the base URL of the .x.html viewer scripts.

	Ports: mp_api/tools.cpp (ConvertSessionToStream, ConvertContainerToStream, BuildHtmlFinalizer,
	SetHtmlAssetsBaseUrl), mp_api/langs/luau/libmp_api.luau (Tools, runTool).
]]

const Capture = require("./Capture")
const Serialize = require("./Serialize")
const Session = require("./Session")

const IsCliMode = typeof(game) == "nil"
const Fs = if IsCliMode then require("@std/fs") else nil

-- from tools.cpp:LIBMP_HTML_ASSETS_BASE_URL (the official build keeps the default)
const EmbeddedHtmlAssetsBaseUrl = "."
const HtmlAssetNames = { "libmp.js", "tools.js", "viewer.js" }

const FormatRaw = 0
const FormatCompressed = 1
const FormatCompressedAscii = 2
const FormatCount = 4

const EncodingRaw = 0
const EncodingLz4 = 2
const EncodingLz4Base64 = 3

local HtmlAssetsBaseUrlOverride = ""

const function BuildHtmlFinalizer(Major: number, Minor: number): string
	local Prefix = if HtmlAssetsBaseUrlOverride == "" then EmbeddedHtmlAssetsBaseUrl else HtmlAssetsBaseUrlOverride

	if Prefix ~= "" then
		if string.sub(Prefix, -1) ~= "/" then
			Prefix = `{Prefix}/`
		end

		Prefix = `{Prefix}{Major}.{Minor}/`
	end

	const Lines = { "\n<!DOCTYPE html>\n<html>\n" }

	for _, Asset in HtmlAssetNames do
		table.insert(Lines, `<script src="{Prefix}{Asset}"></script>\n`)
	end

	table.insert(Lines, "</html>\n")

	return table.concat(Lines)
end

const function Convert(Target: Session.Session, Format: number): buffer?
	assert(Target, "expected a live Session")

	const Captured = Session.Live(Target)
	const Container = Captured.Container

	if Format < 0 or Format >= FormatCount then
		return nil
	end

	Capture.CheckSync(Captured)

	if not Container.IsValid then
		return nil
	end

	const Selected = Format // 1

	if Selected == FormatRaw then
		return Serialize(Container, EncodingRaw, true, nil)
	elseif Selected == FormatCompressed then
		return Serialize(Container, EncodingLz4, true, nil)
	elseif Selected == FormatCompressedAscii then
		return Serialize(Container, EncodingLz4Base64, false, nil)
	end

	return Serialize(Container, EncodingLz4Base64, false, BuildHtmlFinalizer(Container.DataFormatMajor, Container.DataFormatMinor))
end

const function ConvertToBuffer(_: unknown, Target: Session.Session, Format: number): buffer?
	return Convert(Target, Format)
end

const function ConvertToFile(_: unknown, Target: Session.Session, Format: number, OutputName: string): boolean
	if not IsCliMode then
		return false
	end

	const FsLib = Fs :: typeof(require("@std/fs"))
	const File = FsLib.open(OutputName, "w")
	const Success, Result = pcall(function(): boolean
		const Output = Convert(Target, Format)

		if Output then
			FsLib.write(File, buffer.tostring(Output))
		end

		return Output ~= nil
	end)

	FsLib.close(File)

	if not Success then
		error(Result)
	end

	return Result
end

const function SetHtmlAssetsBaseUrl(_: unknown, BaseUrl: unknown): boolean
	const Url = tostring(BaseUrl or "")

	if string.find(Url, "\0", 1, true) then
		return false
	end

	HtmlAssetsBaseUrlOverride = Url

	return true
end

return {
	ConvertToBuffer = ConvertToBuffer,
	ConvertToFile = ConvertToFile,
	SetHtmlAssetsBaseUrl = SetHtmlAssetsBaseUrl,
}
