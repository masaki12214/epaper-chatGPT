-- Book mode: the conversation set as the pages of a book (Noto Serif TC, justified, indented paragraphs), with a
-- running head (a textbook's name, from the settings) and KOReader's kind of status bar, so from a desk away it is
-- someone reading. Questions can be hidden. Asking without leaving: a hardware keyboard types into the status bar
-- (Enter sends), or a tap on the status bar opens a 筆記 box. Taps: left third back, the rest forward; the top-left
-- corner or two fingers go back to the chat.
local Device = require("device")
local Geom = require("ui/geometry")

local D = require("chatgpt/ui/draw")
local Field = require("chatgpt/ui/field")
local Fonts = require("chatgpt/fonts")
local Hw = require("chatgpt/hwkbd")
local L = require("chatgpt/layout")
local MD = require("chatgpt/md")

local Book = {}

local function geometry(app)
    local g = {}
    g.mx = app:px(96)
    g.top = app:px(128)
    g.bottom = app.H - app:px(112)
    g.w = app.W - 2 * g.mx
    g.h = g.bottom - g.top
    return g
end

local function head_text(m)
    local t = MD.plain(m.text or ""):gsub("%s+", " ")
    return t
end

-- Lays the whole conversation out; returns { ops, breaks = { y0, y1, ... }, h }.
function Book.layout(app)
    local g = geometry(app)
    local size = app:px(app.setting("book_size", 40))
    local key = (app.conv.id or "new") .. "|" .. size .. "|" .. tostring(app.setting("book_hide_q", false))
    local parts = {}
    for _, m in ipairs(app.conv.messages) do
        parts[#parts + 1] = (m.id or "") .. #(m.text or "") .. (m.status or "")
    end
    key = key .. table.concat(parts, ",")
    if app.book_cache and app.book_cache.key == key then return app.book_cache end
    local theme = L.theme(size, true)
    local hide = app.setting("book_hide_q", false)
    local ops = {}
    local y = 0
    local lines = {}
    local function add(lay)
        for _, op in ipairs(lay.ops) do
            op.y = op.y + y
            if op.top then
                op.top, op.bot = op.top + y, op.bot + y
                lines[#lines + 1] = op.bot
            end
            ops[#ops + 1] = op
        end
        y = y + lay.h
        lines[#lines + 1] = y
    end
    local first = true
    for _, m in ipairs(app.conv.messages) do
        if m.role == "user" then
            if not first then y = y + math.floor(size * 1.4) end
            if hide then
                if not first then
                    add(L.blocks({ { type = "p", center = true, runs = { { text = "＊　　＊　　＊" } } } }, theme, g.w, {}))
                    y = y + math.floor(size * 0.6)
                end
            else
                -- the question as a bold lead-in, like a textbook's 問題
                local q = head_text(m)
                add(L.blocks({ { type = "p", runs = { { text = q, b = true } } } }, theme, g.w, {}))
                y = y + math.floor(size * 0.5)
            end
            first = false
        elseif m.role == "assistant" then
            local text = m.text or ""
            if text == "" and m.status == "streaming" then text = "……" end
            if m.status == "error" then text = text .. "\n\n（" .. (m.error or "未完成") .. "）" end
            add(L.blocks(MD.parse(text), theme, g.w, {}))
            first = false
        end
    end
    if #app.conv.messages == 0 then
        add(L.blocks({ { type = "p", center = true, runs = { { text = "（空白頁）" } } } }, theme, g.w, {}))
    end
    -- page breaks at line bottoms
    table.sort(lines)
    local breaks = { 0 }
    local start = 0
    local i = 1
    while start < y do
        local limit = start + g.h
        if limit >= y then break end
        local best = nil
        while i <= #lines and lines[i] <= limit do
            if lines[i] > start then best = lines[i] end
            i = i + 1
        end
        if not best or best <= start then best = limit end
        breaks[#breaks + 1] = best
        start = best
    end
    breaks[#breaks + 1] = math.max(y, start + 1)
    app.book_cache = { key = key, ops = ops, breaks = breaks, h = y, theme = theme }
    return app.book_cache
end

function Book.pages(app)
    local lay = Book.layout(app)
    return #lay.breaks - 1, lay
end

function Book.enter(app)
    app.view = "book"
    app.set_setting("book_on", true)
    app.book_cache = nil
    local n = Book.pages(app)
    app.book_page = n
    app.book_follow = true
    app:redraw("full")
end

function Book.leave(app)
    app.view = "chat"
    app.set_setting("book_on", false)
    app.book_typing = nil
    app.kb:commit_all()
    app:redraw("full")
end

function Book.turn(app, dir)
    local n = Book.pages(app)
    local p = math.max(1, math.min(n, (app.book_page or n) + dir))
    if p ~= app.book_page then
        app.book_page = p
        app.book_follow = p == n
        -- a page turn in a book flashes now and then, like KOReader's reader (App.BOOK_FLASH_EVERY pages)
        app:redraw("page")
    end
    return true
end

function Book.paint(app, bb)
    local g = geometry(app)
    local n, lay = Book.pages(app)
    if app.book_follow or not app.book_page then app.book_page = n end
    local p = math.max(1, math.min(n, app.book_page))
    app.book_page = p
    local y0, y1 = lay.breaks[p], lay.breaks[p + 1]
    -- text, clipped to the page
    -- one pixel wider than the text: BlitBuffer fills a rect as w == viewport width "contiguous scanlines", which in
    -- a viewport runs past its right edge into the margins (a grey line across the page under a code block's head)
    local vp = bb:viewport(g.mx, g.top, g.w + 1, g.h)
    L.draw(vp, lay.ops, 0, -y0, 0, y1 - y0)
    vp:paintRect(0, y1 - y0, g.w, g.h - (y1 - y0), L.WHITE)
    -- running head
    local title = app.setting("book_title", (app.settings and app.settings.book_title) or "國文　第五冊")
    local hf = Fonts.get("serif", app:px(30))
    D.text(bb, title, app.W / 2, app:px(64), hf, L.MUTED, "center", app.W - 4 * g.mx)
    -- status bar, KOReader style: time · page / pages · percent, a thin progress line
    local fake_offset = app.setting("book_offset", 36)
    local total = n + fake_offset + app.setting("book_extra", 188)
    local shown = p + fake_offset
    local fy = app.H - app:px(56)
    local sf = Fonts.get("sans", app:px(28))
    if app.book_typing then
        -- what a hardware keyboard is typing, as a dim line where the status is
        local f = app.book_typing
        f.preedit = app.kb:preedit()
        f.show_caret = true
        f.face = sf
        f.line_h = app:px(48)
        local lines = f:layout(app.W - 2 * g.mx)
        f:draw(bb, g.mx, fy - app:px(24), app.W - 2 * g.mx, app:px(48), math.max(1, lines), L.MUTED, L.FAINT)
        local cands = app.kb:candidates()
        if #cands > 0 then
            local parts = {}
            for i = 1 + app.kb.cand_offset, math.min(#cands, app.kb.cand_offset + 6) do
                parts[#parts + 1] = (i - app.kb.cand_offset) .. "." .. cands[i].text
            end
            D.text(bb, table.concat(parts, "  "), g.mx, fy - app:px(70), sf, L.FAINT, "left", app.W - 2 * g.mx)
        end
    else
        D.text(bb, os.date("%H:%M"), g.mx, fy, sf, L.MUTED, "left")
        local pct = math.floor(shown / total * 100)
        D.text(bb, string.format("%d / %d　%d%%", shown, total, pct), app.W - g.mx, fy, sf, L.MUTED, "right")
        local bx, bw = g.mx + app:px(150), app.W - 2 * g.mx - app:px(470)
        bb:paintRect(bx, fy - 1, bw, 2, L.LINE)
        bb:paintRect(bx, fy - 2, math.floor(bw * shown / total), 4, L.FAINT)
    end
    -- a reply being written: a small mark in the corner only
    if app:streaming_msg() then
        D.circle(bb, app.W - g.mx, app:px(64), app:px(6), L.FAINT)
    end
    app.book_geom = g
end

-- Opens the 筆記 box (the editor view, which looks like KOReader's note dialog) to ask a question.
function Book.ask(app)
    app:edit_text{ title = "筆記", placeholder = "寫下筆記…", multiline = false, on_done = function(t)
        if t and not t:match("^%s*$") then
            app.book_follow = true
            app:send(t)
        end
    end }
end

function Book.tap(app, x, y)
    local g = app.book_geom or geometry(app)
    if y < app:px(150) and x < app:px(240) then
        Book.leave(app)
    elseif y > g.bottom then
        Book.ask(app)
    elseif x < app.W / 3 then
        Book.turn(app, -1)
    else
        Book.turn(app, 1)
    end
    return true
end

function Book.swipe(app, dir)
    if dir == "west" or dir == "north" then
        Book.turn(app, 1)
    elseif dir == "east" or dir == "south" then
        Book.turn(app, -1)
    end
    return true
end

-- A hardware keyboard in book mode: typing goes to the status line; Enter sends; Esc clears.
function Book.key(app, key)
    local name = key.key
    local kb = app.kb
    if key.Back then
        if app.book_typing then
            app.book_typing = nil
            kb.ime:reset()
            app:redraw("ui")
        else
            Book.leave(app)
        end
        return true
    end
    if name == "Press" then
        if kb:composing() then
            kb:commit_all()
        elseif app.book_typing then
            local t = app.book_typing:text()
            app.book_typing = nil
            if not t:match("^%s*$") then
                app.book_follow = true
                app:send(t)
            end
        end
        app:redraw("ui")
        return true
    end
    if name == "Left" or name == "Right" or name == "Up" or name == "Down" then
        if kb:composing() then
            kb:hw_page((name == "Left" or name == "Up") and -1 or 1)
            app:redraw("ui")
        else
            Book.turn(app, (name == "Left" or name == "Up") and -1 or 1)
        end
        return true
    end
    if name == "Tab" then
        kb:toggle_lang()
        app.set_setting("input", kb.base_mode)
        return true
    end
    local ch0 = Hw.char(key, app.caps, app.shift_held)
    if not app.book_typing then
        if not ch0 then return true end
        app.book_typing = Field.new{ face = Fonts.get("sans", app:px(28)), line_h = app:px(48), placeholder = "" }
    end
    local f = app.book_typing
    -- the keyboard's text goes to the status line while in book mode
    local save_field = app.field
    app.field = f
    if name == "Backspace" then
        kb:backspace()
    else
        local ch, shift = Hw.char(key, app.caps, app.shift_held)
        if ch then
            if kb:composing() and kb.cand_offset > 0 and ch:match("^[1-9]$") then
                kb:hw_select(tonumber(ch))
            else
                kb:hw_char(ch, shift)
            end
        end
    end
    app.field = save_field
    local region = Geom:new{ x = 0, y = app.H - app:px(170), w = app.W, h = app:px(170) }
    app:redraw("ui", region)
    return true
end

return Book
