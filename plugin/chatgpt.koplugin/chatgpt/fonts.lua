-- Faces in pixel sizes. The plugin brings Noto Sans TC (Taiwan glyph forms, real bold) for the chat and
-- Noto Serif TC for book mode; without them it falls back to KOReader's own fonts (Simplified forms, fake bold).
local Device = require("device")
local Font = require("ui/font")
local Freetype = require("ffi/freetype")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")

local Screen = Device.screen

local Fonts = {}

local DIR = (debug.getinfo(1, "S").source:match("^@(.*)/chatgpt/fonts%.lua$") or ".") .. "/fonts"
local FILES = {
    sans = "NotoSansTC-Regular.otf",
    sans_medium = "NotoSansTC-Medium.otf",
    sans_bold = "NotoSansTC-Bold.otf",
    serif = "NotoSerifTC-Regular.otf",
    serif_bold = "NotoSerifTC-Bold.otf",
}
local KO = { sans = "cfont", sans_medium = "tfont", sans_bold = "tfont", serif = "cfont", serif_bold = "tfont",
             mono = "infont" }
local cache = {}

local function scale_back(px)
    return px * 1000 / Screen:scaleBySize(1000)
end

-- kind: sans, sans_medium, sans_bold, serif, serif_bold, mono. Returns a KOReader face object, with .synth_bold
-- when bold has to be drawn by emboldening (the regular face of KOReader's fallback).
function Fonts.get(kind, px)
    px = math.floor(px + 0.5)
    local key = kind .. px
    if cache[key] then return cache[key] end
    local face
    local file = FILES[kind]
    if file then
        local path = DIR .. "/" .. file
        if lfs.attributes(path, "mode") == "file" then
            local ok, ftsize = pcall(Freetype.newFaceSize, path, px)
            if ok then
                face = { orig_font = path, realname = path, size = px, orig_size = scale_back(px), ftsize = ftsize,
                         hash = path .. px, is_real_bold = kind:find("bold") ~= nil or kind == "sans_medium" }
            else
                logger.warn("ChatGPT: font", path, ftsize)
            end
        end
    end
    if not face then
        face = Font:getFace(KO[kind] or "cfont", scale_back(px))
        if kind:find("bold") and not face.is_real_bold then
            face = setmetatable({ synth_bold = true }, { __index = face })
        end
    end
    cache[key] = face
    return face
end

function Fonts.has_bundled()
    return lfs.attributes(DIR .. "/" .. FILES.sans, "mode") == "file"
end

function Fonts.metrics(face)
    local h, asc = face.ftsize:getHeightAndAscender()
    return math.floor(h + 0.5), math.floor(asc + 0.5)
end

return Fonts
