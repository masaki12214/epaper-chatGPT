-- An editable text: a list of characters with a caret, wrapped to a width (Chinese breaks anywhere, Latin words
-- move whole to the next line), drawn with the 注音 being composed underlined at the caret, and a tap that moves the
-- caret to the character under the finger. Used by the composer and by every text box of the settings.
local Fonts = require("chatgpt/fonts")
local L = require("chatgpt/layout")
local RenderText = require("ui/rendertext")

local Field = {}
Field.__index = Field

local function split(s)
    local t = {}
    for ch in (s or ""):gmatch("[%z\1-\127\194-\244][\128-\191]*") do t[#t + 1] = ch end
    return t
end

-- opts: face, line_h, text, placeholder, max_chars
function Field.new(opts)
    local self = setmetatable({}, Field)
    self.face = opts.face
    self.line_h = opts.line_h
    self.chars = split(opts.text)
    self.pos = #self.chars -- caret after this many characters
    self.placeholder = opts.placeholder or ""
    self.max_chars = opts.max_chars or 8000
    self.preedit = ""
    self.widths = {}
    return self
end

function Field:text()
    return table.concat(self.chars)
end

function Field:set_text(s)
    self.chars = split(s)
    self.pos = #self.chars
end

function Field:is_empty()
    return #self.chars == 0 and self.preedit == ""
end

function Field:insert(s)
    for _, ch in ipairs(split(s)) do
        if #self.chars >= self.max_chars then break end
        table.insert(self.chars, self.pos + 1, ch)
        self.pos = self.pos + 1
    end
end

function Field:backspace()
    if self.pos > 0 then
        table.remove(self.chars, self.pos)
        self.pos = self.pos - 1
        return true
    end
    return false
end

function Field:delete_forward()
    if self.pos < #self.chars then table.remove(self.chars, self.pos + 1) end
end

function Field:move(d)
    self.pos = math.max(0, math.min(#self.chars, self.pos + d))
end

function Field:home() self.pos = 0 end
function Field:finish() self.pos = #self.chars end

local function wide(ch)
    return L.cp(ch) >= 0x2E80
end

function Field:adv(ch)
    local w = self.widths[ch]
    if not w then
        w = L.adv(self.face, ch, false)
        self.widths[ch] = w
    end
    return w
end

-- Lays the characters (with the preedit at the caret) into lines of `width`. Returns lines of
-- { first, last (indexes into the display list), w } and the display list { ch, w, pre, idx (caret after) }.
function Field:layout(width)
    local items = {}
    for i = 1, self.pos do items[#items + 1] = { ch = self.chars[i], idx = i } end
    for _, ch in ipairs(split(self.preedit)) do items[#items + 1] = { ch = ch, pre = true, idx = self.pos } end
    self.caret_item = #items -- caret after this item
    for i = self.pos + 1, #self.chars do items[#items + 1] = { ch = self.chars[i], idx = i } end
    for _, it in ipairs(items) do
        it.w = it.ch == "\n" and 0 or self:adv(it.ch)
    end
    local lines = {}
    local start, w = 1, 0
    local i = 1
    local last_space = nil
    while i <= #items do
        local it = items[i]
        if it.ch == "\n" then
            lines[#lines + 1] = { first = start, last = i, w = w, nl = true }
            start, w, last_space = i + 1, 0, nil
        elseif w + it.w > width and i > start then
            -- break: at the last space when the overflowing char is Latin, else here
            local cut = i - 1
            if not wide(it.ch) and it.ch ~= " " and last_space and last_space >= start then
                cut = last_space
            end
            local lw = 0
            for k = start, cut do lw = lw + items[k].w end
            lines[#lines + 1] = { first = start, last = cut, w = lw }
            start = cut + 1
            w = 0
            for k = start, i do w = w + items[k].w end
            last_space = nil
            if it.ch == " " then last_space = i end
        else
            w = w + it.w
            if it.ch == " " then last_space = i end
        end
        i = i + 1
    end
    lines[#lines + 1] = { first = start, last = #items, w = w }
    self.items, self.lines, self.width = items, lines, width
    -- the line that holds the caret
    self.caret_line = #lines
    for li, line in ipairs(lines) do
        if self.caret_item >= line.first - 1 and self.caret_item <= line.last then
            if not (line.nl and self.caret_item == line.last) then
                self.caret_line = li
                break
            end
        end
    end
    return #lines
end

-- Draws lines first_line.. that fit in h, at (x, y). Returns nothing; remembers where things are for taps.
function Field:draw(bb, x, y, width, h, first_line, color, placeholder_color)
    self:layout(width)
    self.draw_x, self.draw_y, self.first_line = x, y, first_line or 1
    local face, lh = self.face, self.line_h
    local fh, asc = Fonts.metrics(face)
    local caret_drawn = false
    if #self.chars == 0 and self.preedit == "" then
        if self.placeholder ~= "" then
            RenderText:renderUtf8Text(bb, x, y + math.floor((lh - fh) / 2) + asc, face, self.placeholder, false, false,
                placeholder_color or L.FAINT)
        end
        if self.show_caret then
            bb:paintRect(x, y + math.floor(lh * 0.18), 3, math.floor(lh * 0.64), L.BLACK)
        end
        return
    end
    local max_lines = math.max(1, math.floor(h / lh))
    for li = self.first_line, math.min(#self.lines, self.first_line + max_lines - 1) do
        local line = self.lines[li]
        local ly = y + (li - self.first_line) * lh
        local base = ly + math.floor((lh - fh) / 2) + asc
        local gx = x
        local run, run_x, run_pre = {}, gx, nil
        local function flush()
            if #run > 0 then
                local s = table.concat(run)
                RenderText:renderUtf8Text(bb, math.floor(run_x), base, face, s, false, false, color or L.TEXT)
                if run_pre then
                    bb:paintRect(math.floor(run_x), base + math.floor(fh * 0.16), math.ceil(gx - run_x), 3, L.BLACK)
                end
            end
            run, run_x = {}, gx
        end
        if self.caret_item == line.first - 1 and li == self.caret_line and self.show_caret and not caret_drawn then
            bb:paintRect(math.floor(gx), ly + math.floor(lh * 0.16), 3, math.floor(lh * 0.68), L.BLACK)
            caret_drawn = true
        end
        for k = line.first, line.last do
            local it = self.items[k]
            if it.ch ~= "\n" then
                if (it.pre or false) ~= (run_pre or false) then
                    flush()
                    run_pre = it.pre
                end
                run[#run + 1] = it.ch
                it.x, it.line = gx, li
                gx = gx + it.w
            else
                it.x, it.line = gx, li
            end
            if k == self.caret_item and self.show_caret and not caret_drawn and li == self.caret_line then
                flush()
                run_pre = nil
                bb:paintRect(math.floor(gx), ly + math.floor(lh * 0.16), 3, math.floor(lh * 0.68), L.BLACK)
                caret_drawn = true
            end
        end
        flush()
    end
end

-- Moves the caret to the character nearest to (px, py) (screen coordinates of the last draw).
function Field:tap(px, py)
    if not self.lines or not self.draw_x then return end
    if self.preedit ~= "" then return end
    local li = self.first_line + math.floor((py - self.draw_y) / self.line_h)
    li = math.max(1, math.min(#self.lines, li))
    local line = self.lines[li]
    local best = line.first - 1
    local gx = self.draw_x
    for k = line.first, line.last do
        local it = self.items[k]
        if it.ch == "\n" then break end
        if px < gx + it.w / 2 then break end
        best = k
        gx = gx + it.w
    end
    -- item index → caret position in chars (no preedit here)
    if best < line.first then
        self.pos = line.first - 1
    else
        self.pos = self.items[best].idx
    end
    self.pos = math.max(0, math.min(#self.chars, self.pos))
end

return Field
