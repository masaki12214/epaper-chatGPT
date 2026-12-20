-- The on-screen keyboard: 注音 (the phone layout: 11 columns, tones on the top row), English, two symbol pages,
-- a candidate bar with an expanded page, and 聯想 after each commit. It draws itself into the parent's buffer
-- and answers taps; text goes to the parent through on_text / on_key. The same IME serves a hardware keyboard.
local Blitbuffer = require("ffi/blitbuffer")

local D = require("chatgpt/ui/draw")
local Fonts = require("chatgpt/fonts")
local Ime = require("chatgpt/zhuyin")
local L = require("chatgpt/layout")

local KB = {}
KB.__index = KB

local function chars(s)
    local t = {}
    for ch in s:gmatch("[%z\1-\127\194-\244][\128-\191]*") do t[#t + 1] = ch end
    return t
end

local LAYOUTS = {
    zhuyin = {
        chars("ㄅㄉˇˋㄓˊ˙ㄚㄞㄢㄦ"),
        chars("ㄆㄊㄍㄐㄔㄗㄧㄛㄟㄣ"),
        chars("ㄇㄋㄎㄑㄕㄘㄨㄜㄠㄤ"),
        chars("ㄈㄌㄏㄒㄖㄙㄩㄝㄡㄥ"),
    },
    en = { chars("qwertyuiop"), chars("asdfghjkl"), chars("zxcvbnm") },
    sym = { chars("1234567890"), chars("，。？！、：；「」…"), chars("（）—～＠＃＄％") },
    sym2 = { chars("[]{}#%^*+="), chars("_\\|~<>$&@/"), chars(".,?!'\"`:;") },
}

function KB.new(opts)
    local self = setmetatable({}, KB)
    self.w = opts.w
    self.on_text = opts.on_text       -- (text) committed text
    self.on_key = opts.on_key         -- ("backspace" | "enter" | "hide" | "changed")
    self.ime = Ime.new()
    self.mode = (opts.mode == "en" or not self.ime:available()) and "en" or "zhuyin"
    self.base_mode = self.mode
    self.shift = false
    self.caps = false
    self.cand_page = nil
    self.cand_offset = 0
    local s = opts.scale or 1
    self.key_h = math.floor(132 * s)
    self.bar_h = math.floor(108 * s)
    self.pad = math.floor(10 * s)
    self.h = self.bar_h + self.key_h * 5 + self.pad * 2
    self.f_key = Fonts.get("sans", math.floor(50 * s))
    self.f_bopo = Fonts.get("sans", math.floor(54 * s))
    self.f_small = Fonts.get("sans_medium", math.floor(34 * s))
    self.f_cand = Fonts.get("sans", math.floor(48 * s))
    return self
end

function KB:composing()
    return not self.ime:empty()
end

function KB:preedit()
    if self.mode ~= "zhuyin" and self.ime:empty() then return "" end
    return (self.ime:preedit())
end

function KB:candidates()
    return self.ime:candidates()
end

-- ------------------------------------------------------------------ actions (shared with a hardware keyboard)

function KB:changed()
    self.cand_offset = 0
    self.selecting = false
    if self.on_key then self.on_key("changed") end
end

function KB:commit_all()
    if not self.ime:empty() then
        local t = self.ime:commit()
        if t ~= "" then self.on_text(t) end
        self.ime:save()
        self:changed()
    end
end

function KB:type_symbol(sym)
    if self.ime:symbol(sym) then
        self:changed()
        return true
    end
    return false
end

function KB:choose(cand)
    local text = self.ime:choose(cand)
    if text and text ~= "" then self.on_text(text) end
    self.ime:save()
    self.cand_page = nil
    self:changed()
end

function KB:space()
    if self.mode == "zhuyin" then
        local what, text = self.ime:space()
        if what == "taken" then return self:changed() end
        if what == "commit" then
            if text ~= "" then self.on_text(text) end
            self.ime:save()
            return self:changed()
        end
    end
    self.on_text(" ")
    self:changed()
end

function KB:backspace()
    if self.ime:backspace() then return self:changed() end
    self.on_key("backspace")
    self:changed()
end

function KB:enter()
    if not self.ime:empty() then return self:commit_all() end
    self.on_key("enter")
end

function KB:set_mode(mode)
    if self.mode == "zhuyin" and mode ~= "zhuyin" then self:commit_all() end
    self.mode = mode
    if mode == "zhuyin" or mode == "en" then self.base_mode = mode end
    self.shift = false
    self.cand_page = nil
    self.ime.assoc_list = nil
    self:changed()
end

function KB:toggle_lang()
    self:set_mode(self.base_mode == "zhuyin" and "en" or (self.ime:available() and "zhuyin" or "en"))
end

-- ------------------------------------------------------------------ layout

-- Builds key rectangles for the current mode, relative to the keyboard's top-left.
function KB:keys()
    local w, kh, top = self.w, self.key_h, self.bar_h + self.pad
    local keys = {}
    local mode = self.mode
    local rows = LAYOUTS[mode]
    local function add(x, y, kw, label, action, opts)
        opts = opts or {}
        keys[#keys + 1] = { x = math.floor(x), y = math.floor(y), w = math.floor(kw), h = kh, label = label,
                            action = action, icon = opts.icon, dark = opts.dark, small = opts.small, wide = opts.wide }
    end
    if mode == "zhuyin" then
        local cols = 11
        local kw = w / cols
        for r, row in ipairs(rows) do
            local y = top + (r - 1) * kh
            local n = #row
            local x0 = (r == 1) and 0 or 0
            for i, ch in ipairs(row) do
                add(x0 + (i - 1) * kw, y, kw, ch, { sym = ch })
            end
            if r == 4 then
                add(x0 + n * kw, y, kw, "", { op = "backspace" }, { icon = "backspace", dark = true })
            elseif r == 2 or r == 3 then
                -- the 11th column of these rows: ˙-free space for comfort (comma and period)
                add(x0 + n * kw, y, kw, r == 2 and "，" or "。", { text = r == 2 and "，" or "。" }, { dark = true })
            end
        end
    elseif mode == "en" then
        local kw = w / 10
        for r, row in ipairs(rows) do
            local y = top + (r - 1) * kh
            local x0 = (w - #row * kw) / 2
            if r == 3 then
                add(0, y, kw * 1.5, "", { op = "shift" }, { icon = "shift", dark = not self.shift, wide = true })
                x0 = kw * 1.5
            end
            for i, ch in ipairs(row) do
                local label = (self.shift or self.caps) and ch:upper() or ch
                add(x0 + (i - 1) * kw, y, kw, label, { text = label })
            end
            if r == 3 then
                add(w - kw * 1.5, y, kw * 1.5, "", { op = "backspace" }, { icon = "backspace", dark = true })
            end
        end
        -- row 4: punctuation that English needs often
        local y = top + 3 * kh
        local extra = chars("@#'\"-?!,.")
        local ew = w / #extra
        for i, ch in ipairs(extra) do add((i - 1) * ew, y, ew, ch, { text = ch }) end
    else
        local kw = w / 10
        for r, row in ipairs(rows) do
            local y = top + (r - 1) * kh
            local x0 = (w - #row * kw) / 2
            if r == 3 then
                x0 = kw * 1.5
                add(0, y, kw * 1.5, mode == "sym" and "#+=" or "123", { op = mode == "sym" and "sym2" or "sym" },
                    { dark = true, small = true })
                kw = (w - 3 * (w / 10)) / #row
            end
            for i, ch in ipairs(row) do add(x0 + (i - 1) * kw, y, kw, ch, { text = ch }) end
            if r == 3 then
                add(w - (w / 10) * 1.5, y, (w / 10) * 1.5, "", { op = "backspace" }, { icon = "backspace", dark = true })
            end
        end
        local y = top + 3 * kh
        local extra = mode == "sym" and chars("『』《》〈〉·．→←") or chars("×÷±≤≥≠≈°√π")
        local ew = w / #extra
        for i, ch in ipairs(extra) do add((i - 1) * ew, y, ew, ch, { text = ch }) end
    end
    -- bottom row
    local y = top + 4 * kh
    local u = w / 10
    local is_sym = mode == "sym" or mode == "sym2"
    add(0, y, u * 1.4, is_sym and (self.base_mode == "zhuyin" and "注音" or "ABC") or "123",
        { op = is_sym and self.base_mode or "sym" }, { dark = true, small = true })
    add(u * 1.4, y, u * 1.3, self.base_mode == "zhuyin" and "中" or "英", { op = "lang" }, { dark = true, small = true })
    add(u * 2.7, y, u * 4.6, self:space_label(), { op = "space" }, { small = true })
    add(u * 7.3, y, u * 1.2, "", { op = "hide" }, { icon = "chevron_down", dark = true })
    add(u * 8.5, y, u * 1.5, "", { op = "enter" }, { icon = "enter", dark = true })
    return keys
end

function KB:space_label()
    if self.mode == "zhuyin" then
        if next(self.ime.cur) then return "一聲" end
        if #self.ime.syl > 0 then return "選字" end
    end
    return "空白"
end

-- ------------------------------------------------------------------ drawing

local KEY_BG = Blitbuffer.Color8(0xFF)
local DARK_BG = Blitbuffer.Color8(0xD4)
local PANEL = Blitbuffer.Color8(0xE6)

function KB:draw_bar(bb, x, y)
    local w, h = self.w, self.bar_h
    bb:paintRect(x, y, w, h, Blitbuffer.COLOR_WHITE)
    bb:paintRect(x, y + h - 2, w, 2, L.LINE)
    self.cand_hits = {}
    local cands = self:candidates()
    if #cands == 0 then
        local hint
        if self.mode == "zhuyin" then hint = "注音" elseif self.mode == "en" then hint = "English" else hint = "符號" end
        D.text(bb, hint, x + w / 2, y + h / 2, self.f_small, L.FAINT, "center")
        return
    end
    local cx = x + 24
    local gap = 44
    local more_w = 110
    local i = 1 + self.cand_offset
    while i <= #cands do
        local c = cands[i]
        local tw = L.width(self.f_cand, c.text)
        if cx + tw > x + w - more_w then break end
        D.text(bb, c.text, cx, y + h / 2, self.f_cand, (i == 1 + self.cand_offset) and L.BLACK or L.TEXT, "left")
        self.cand_hits[#self.cand_hits + 1] = { x = cx - gap / 2, w = tw + gap, cand = c }
        cx = cx + tw + gap
        if i < #cands then bb:paintRect(math.floor(cx - gap / 2), y + 30, 2, h - 60, L.LINE) end
        i = i + 1
    end
    self.cand_more = i <= #cands
    if self.cand_more or self.cand_offset > 0 then
        bb:paintRect(x + w - more_w, y + 16, 2, h - 32, L.LINE)
        D.icon_centered(bb, "chevron_down", x + w - more_w / 2, y + h / 2, 52, L.TEXT)
    end
end

function KB:draw_page(bb, x, y)
    -- all candidates in a grid over the keys
    local w, h = self.w, self.h - self.bar_h
    bb:paintRect(x, y, w, h, Blitbuffer.COLOR_WHITE)
    local cands = self:candidates()
    self.page_hits = {}
    local cell_h = 116
    local cx, cy = x + 20, y + 10
    local start = self.cand_page or 1
    local last = start
    for i = start, #cands do
        local c = cands[i]
        local tw = math.max(L.width(self.f_cand, c.text) + 56, 130)
        if cx + tw > x + w - 20 then
            cx = x + 20
            cy = cy + cell_h
        end
        if cy + cell_h > y + h - cell_h then break end
        bb:paintBorder(math.floor(cx), math.floor(cy + 8), math.floor(tw - 12), cell_h - 16, 2, L.LINE, 14)
        D.text(bb, c.text, cx + (tw - 12) / 2, cy + cell_h / 2, self.f_cand, L.TEXT, "center")
        self.page_hits[#self.page_hits + 1] = { x = cx, y = cy, w = tw, h = cell_h, cand = c }
        cx = cx + tw
        last = i
    end
    -- footer: back to keys, previous/next page
    local fy = y + h - cell_h
    bb:paintRect(x, fy, w, 2, L.LINE)
    self.page_nav = { y = fy, h = cell_h, prev = start > 1, next = last < #cands, last = last, start = start }
    D.icon_centered(bb, "chevron_up", x + w * 0.15, fy + cell_h / 2, 56, start > 1 and L.TEXT or L.LINE)
    D.text(bb, "返回鍵盤", x + w / 2, fy + cell_h / 2, self.f_small, L.TEXT, "center")
    D.icon_centered(bb, "chevron_down", x + w * 0.85, fy + cell_h / 2, 56, last < #cands and L.TEXT or L.LINE)
end

function KB:draw(bb, x, y)
    self.x, self.y = x, y
    bb:paintRect(x, y, self.w, self.h, PANEL)
    self:draw_bar(bb, x, y)
    if self.cand_page then
        return self:draw_page(bb, x, y + self.bar_h)
    end
    self.key_rects = self:keys()
    local inset = 6
    for _, k in ipairs(self.key_rects) do
        local kx, ky = x + k.x + inset, y + k.y + inset
        local kw, kh = k.w - 2 * inset, k.h - 2 * inset
        bb:paintRoundedRect(kx, ky, kw, kh, k.dark and DARK_BG or KEY_BG, 14)
        bb:paintRect(kx + 8, ky + kh, kw - 16, 3, Blitbuffer.Color8(0xA8))
        if k.icon then
            D.icon_centered(bb, k.icon, kx + kw / 2, ky + kh / 2, 54, L.TEXT)
        else
            local face = k.small and self.f_small or (Ime.CLASS[k.label] and self.f_bopo or self.f_key)
            D.text(bb, k.label, kx + kw / 2, ky + kh / 2, face, L.TEXT, "center", kw - 8)
        end
    end
end

-- ------------------------------------------------------------------ taps

-- Returns true when the tap was the keyboard's.
function KB:tap(px, py)
    if not self.x or px < self.x or px > self.x + self.w or py < self.y or py > self.y + self.h then
        return false
    end
    local lx, ly = px - self.x, py - self.y
    if ly < self.bar_h then
        if (self.cand_more or self.cand_offset > 0) and lx > self.w - 110 then
            self.cand_page = (self.cand_page and nil) or 1
            if self.on_key then self.on_key("changed") end
            return true
        end
        for _, hit in ipairs(self.cand_hits or {}) do
            if lx >= hit.x - self.x and lx <= hit.x - self.x + hit.w then
                self:choose(hit.cand)
                return true
            end
        end
        return true
    end
    if self.cand_page then
        local nav = self.page_nav
        if nav and py >= nav.y then
            if lx < self.w * 0.3 then
                if nav.prev then self.cand_page = math.max(1, nav.start - 30) end
            elseif lx > self.w * 0.7 then
                if nav.next then self.cand_page = nav.last + 1 end
            else
                self.cand_page = nil
            end
            if self.on_key then self.on_key("changed") end
            return true
        end
        for _, hit in ipairs(self.page_hits or {}) do
            if px >= hit.x and px <= hit.x + hit.w and py >= hit.y and py <= hit.y + hit.h then
                self:choose(hit.cand)
                return true
            end
        end
        return true
    end
    for _, k in ipairs(self.key_rects or {}) do
        if lx >= k.x and lx < k.x + k.w and ly >= k.y and ly < k.y + k.h then
            self:press(k.action)
            return true
        end
    end
    return true
end

function KB:press(a)
    if a.sym then
        self:type_symbol(a.sym)
    elseif a.text then
        if self.mode == "zhuyin" or (self.base_mode == "zhuyin" and not self.ime:empty()) then self:commit_all() end
        self.on_text(a.text)
        if self.shift and not self.caps then self.shift = false end
        self:changed()
    elseif a.op == "backspace" then
        self:backspace()
    elseif a.op == "space" then
        self:space()
    elseif a.op == "enter" then
        self:enter()
    elseif a.op == "shift" then
        self.shift = not self.shift
        self:changed()
    elseif a.op == "lang" then
        self:toggle_lang()
    elseif a.op == "sym" or a.op == "sym2" or a.op == "zhuyin" or a.op == "en" then
        self:set_mode(a.op)
    elseif a.op == "hide" then
        self:commit_all()
        self.on_key("hide")
    end
end

-- ------------------------------------------------------------------ hardware keyboard

-- ch: the character the key makes (lower case for letters). Returns true when taken.
-- 注音 mode's punctuation on a hardware keyboard, as Taiwan's IMEs do it
local ZH_PUNCT = { ["<"] = "，", [">"] = "。", ["?"] = "？", ["!"] = "！", [":"] = "：", ["\""] = "；",
                   ["("] = "（", [")"] = "）", ["["] = "「", ["]"] = "」", ["{"] = "『", ["}"] = "』", ["~"] = "～" }

function KB:hw_char(ch, shift)
    if self.mode == "zhuyin" then
        if not shift then
            local sym = Ime.KEYMAP[ch]
            if sym then return self:type_symbol(sym) end
            if ch == " " then
                self:space()
                return true
            end
        end
        if ZH_PUNCT[ch] then ch = ZH_PUNCT[ch] end
    end
    if not self.ime:empty() then self:commit_all() end
    self.on_text(ch)
    self:changed()
    return true
end

-- Digits choose a candidate while a phrase is pending and the user opened the candidate list (Down arrow).
-- A hardware keyboard picks candidates as Windows 注音 does: an arrow key opens the choice (numbered 1–9, the
-- digits being 注音 keys otherwise), the digit picks, more arrows page by nine, Esc closes it.
function KB:hw_select(n)
    local cands = self:candidates()
    local c = cands[self.cand_offset + n]
    if c then
        self.selecting = false
        self:choose(c)
        return true
    end
    return false
end

function KB:hw_page(dir)
    local cands = self:candidates()
    if #cands == 0 then return false end
    if not self.selecting then
        self.selecting = true
        self.cand_offset = 0
    else
        local off = self.cand_offset + dir * 9
        if off >= 0 and off < #cands then self.cand_offset = off end
    end
    if self.on_key then self.on_key("changed") end
    return true
end

function KB:hw_unselect()
    if not self.selecting then return false end
    self.selecting = false
    self.cand_offset = 0
    if self.on_key then self.on_key("changed") end
    return true
end

-- The candidates for a hardware keyboard, on one line above the text: the first nine from the offset,
-- numbered while choosing.
function KB:draw_strip(bb, x, y, w)
    local h = self.bar_h
    bb:paintRect(x, y, w, h, Blitbuffer.COLOR_WHITE)
    bb:paintRect(x, y, w, 2, L.LINE)
    local cands = self:candidates()
    local cx = x + 24
    local gap = 40
    local shown = 0
    for i = 1 + self.cand_offset, math.min(#cands, self.cand_offset + 9) do
        local label = self.selecting and ((i - self.cand_offset) .. " " .. cands[i].text) or cands[i].text
        local tw = L.width(self.f_cand, label)
        if cx + tw > x + w - 150 then break end
        D.text(bb, label, cx, y + h / 2, self.f_cand, i == 1 + self.cand_offset and L.BLACK or L.TEXT, "left")
        cx = cx + tw + gap
        shown = shown + 1
    end
    local hint = self.selecting and string.format("%d/%d", math.floor(self.cand_offset / 9) + 1, math.ceil(#cands / 9))
        or "↓ 選字"
    D.text(bb, hint, x + w - 24, y + h / 2, self.f_small, L.FAINT, "right")
    return h
end

function KB:free()
    if self.ime then self.ime:save() end
end

return KB
