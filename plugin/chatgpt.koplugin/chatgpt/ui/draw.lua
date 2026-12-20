-- Drawing helpers shared by the screens: icons (SVG → coverage mask, painted in any gray), text in a box,
-- pills and circles.
local Blitbuffer = require("ffi/blitbuffer")
local RenderImage = require("ui/renderimage")
local RenderText = require("ui/rendertext")

local Fonts = require("chatgpt/fonts")
local L = require("chatgpt/layout")

local D = {}

local ICONS = (debug.getinfo(1, "S").source:match("^@(.*)/chatgpt/ui/draw%.lua$") or ".") .. "/icons"
local masks = {}

local function mask(name, size)
    local key = name .. size
    if masks[key] ~= nil then return masks[key] or nil end
    local bb = RenderImage:renderSVGImageFile(ICONS .. "/" .. name .. ".svg", size, size)
    if not bb then
        masks[key] = false
        return nil
    end
    local m = Blitbuffer.new(size, size, Blitbuffer.TYPE_BB8)
    for y = 0, size - 1 do
        for x = 0, size - 1 do
            local c = bb:getPixel(x, y)
            local a = c.alpha or 255
            local lum = c.r and math.floor((c.r * 3 + c.g * 6 + c.b) / 10) or 0
            -- black strokes: coverage = alpha * darkness
            local v = math.floor(a * (255 - lum) / 255)
            m:setPixel(x, y, Blitbuffer.Color8(v))
        end
    end
    bb:free()
    masks[key] = m
    return m
end

-- Draws an icon of icons/<name>.svg, size × size, its top-left at (x, y).
function D.icon(bb, name, x, y, size, color)
    local m = mask(name, math.floor(size))
    if not m then return end
    bb:colorblitFrom(m, math.floor(x), math.floor(y), 0, 0, m:getWidth(), m:getHeight(), color or L.TEXT)
end

function D.icon_centered(bb, name, cx, cy, size, color)
    D.icon(bb, name, cx - size / 2, cy - size / 2, size, color)
end

-- Text with its vertical center at cy. align: "left" (x = left), "center" (x = center), "right" (x = right).
-- max_w truncates with an ellipsis. Returns the width drawn.
function D.text(bb, text, x, cy, face, color, align, max_w, bold)
    if not text or text == "" then return 0 end
    if max_w then
        local w = L.width(face, text, bold)
        if w > max_w then
            text = RenderText:truncateTextByWidth(text, face, max_w, false, bold)
        end
    end
    local w = L.width(face, text, bold)
    local h, asc = Fonts.metrics(face)
    local left = x
    if align == "center" then left = x - w / 2 elseif align == "right" then left = x - w end
    RenderText:renderUtf8Text(bb, math.floor(left), math.floor(cy - h / 2 + asc), face, text, false, bold, color or L.TEXT)
    return w
end

function D.pill(bb, x, y, w, h, color)
    bb:paintRoundedRect(math.floor(x), math.floor(y), math.floor(w), math.floor(h), color, math.floor(h / 2))
end

function D.pill_border(bb, x, y, w, h, color, bw)
    bb:paintBorder(math.floor(x), math.floor(y), math.floor(w), math.floor(h), bw or 2, color, math.floor(h / 2), true)
end

function D.circle(bb, cx, cy, r, color)
    bb:paintCircle(math.floor(cx), math.floor(cy), math.floor(r), color)
end

function D.ring(bb, cx, cy, r, color, w)
    bb:paintCircle(math.floor(cx), math.floor(cy), math.floor(r), color, w or 3)
end

function D.free()
    for _, m in pairs(masks) do
        if m then m:free() end
    end
    masks = {}
end

return D
