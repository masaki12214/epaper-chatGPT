-- The sidebar, as in the ChatGPT app: search, new chat, book mode, class recordings, then the conversations by
-- date (pinned first), and the user at the bottom with the way to the settings. Scrolls by pages.
local D = require("chatgpt/ui/draw")
local L = require("chatgpt/layout")

local Drawer = {}

local function day_start(t)
    local d = os.date("*t", t)
    d.hour, d.min, d.sec = 0, 0, 0
    return os.time(d)
end

local function groups(convs, query)
    local today = day_start(os.time())
    local order = { "已釘選", "今天", "昨天", "前 7 天", "前 30 天", "更早" }
    local by = {}
    for _, c in ipairs(convs) do
        local g
        if c.pinned then
            g = "已釘選"
        else
            local t = c.updated or 0
            if t >= today then g = "今天"
            elseif t >= today - 86400 then g = "昨天"
            elseif t >= today - 7 * 86400 then g = "前 7 天"
            elseif t >= today - 30 * 86400 then g = "前 30 天"
            else g = "更早" end
        end
        by[g] = by[g] or {}
        table.insert(by[g], c)
    end
    local out = {}
    for _, g in ipairs(order) do
        if by[g] then out[#out + 1] = { name = g, items = by[g] } end
    end
    return out
end

local KIND_ICON = { voice = "headphones", class = "notes" }

function Drawer.paint(app, bb)
    local dr = app.drawer
    local W = math.floor(app.W * 0.84)
    local H = app.H
    -- the chat behind, grayed
    bb:lightenRect(W, 0, app.W - W, H, 0.5)
    bb:paintRect(W, 0, 2, H, L.LINE)
    bb:paintRect(0, 0, W, H, L.WHITE)
    local M = app:px(44)
    local row_h = app:px(108)
    -- search box
    local sy = app:px(36)
    local sh = app:px(92)
    bb:paintRoundedRect(M, sy, W - 2 * M - app:px(110), sh, L.SOFT, app:px(26))
    D.icon_centered(bb, "search", M + app:px(50), sy + sh / 2, app:px(42), L.MUTED)
    D.text(bb, dr.query and dr.query ~= "" and dr.query or "搜尋", M + app:px(92), sy + sh / 2, app.f_ui,
        dr.query and L.TEXT or L.FAINT, "left", W - 2 * M - app:px(250))
    app:hit(M, sy, W - 2 * M - app:px(110), sh, function() Drawer.search(app) end)
    D.icon_centered(bb, "new_chat", W - M - app:px(44), sy + sh / 2, app:px(54), L.TEXT)
    app:hit(W - M - app:px(100), sy, app:px(110), sh, function() app:new_chat() end)
    local top = sy + sh + app:px(24)
    local bottom = H - app:px(150)
    -- fixed rows
    local fixed = {
        { icon = "sparkle", text = "ChatGPT", fn = function() app:new_chat() end },
        { icon = "book", text = "書本模式", detail = "雙指輕點也可以切換", fn = function() app.drawer = nil app:enter_book() end },
        { icon = "record", text = app.recording and "課堂錄音中…" or "課堂錄音", fn = function()
            app.drawer = nil
            if app.recording then app:stop_recording() else app:start_recording() end
        end },
    }
    -- the list: built once per open (the search changes it)
    local list = {}
    if dr.results then
        list[#list + 1] = { header = "搜尋結果（" .. #dr.results .. "）" }
        for _, r in ipairs(dr.results) do list[#list + 1] = { conv = r, detail = r.hit } end
        if #dr.results == 0 then list[#list + 1] = { note = "沒有找到「" .. dr.query .. "」" } end
    else
        for _, f in ipairs(fixed) do list[#list + 1] = { fixed = f } end
        if #app.convs == 0 then
            list[#list + 1] = { note = app.status_text or "還沒有交談" }
        end
        for _, g in ipairs(groups(app.convs)) do
            list[#list + 1] = { header = g.name }
            for _, c in ipairs(g.items) do list[#list + 1] = { conv = c } end
        end
    end
    -- pages
    local y = top
    local pages, page = { 1 }, 1
    for i, it in ipairs(list) do
        local h = it.header and app:px(86) or (it.detail and row_h + app:px(30) or row_h)
        it.h = h
        if y + h > bottom then
            pages[#pages + 1] = i
            y = top
        end
        y = y + h
    end
    dr.npages = #pages
    page = math.max(1, math.min(dr.page or 1, #pages))
    dr.page = page
    local first, last = pages[page], (pages[page + 1] or (#list + 1)) - 1
    y = top
    for i = first, last do
        local it = list[i]
        if it.header then
            D.text(bb, it.header, M, y + it.h * 0.62, app.f_small_medium, L.MUTED, "left")
        elseif it.note then
            D.text(bb, it.note, M, y + it.h / 2, app.f_small, L.FAINT, "left", W - 2 * M)
        elseif it.fixed then
            local f = it.fixed
            D.icon_centered(bb, f.icon, M + app:px(28), y + it.h / 2, app:px(48), L.TEXT)
            D.text(bb, f.text, M + app:px(86), y + it.h / 2, app.f_ui_medium, L.TEXT, "left", W - 2 * M - app:px(90))
            app:hit(0, y, W, it.h, f.fn)
        else
            local c = it.conv
            local current = app.conv and app.conv.id == c.id
            if current then
                bb:paintRoundedRect(M - app:px(20), y + app:px(6), W - 2 * M + app:px(40), it.h - app:px(12), L.SOFT, app:px(24))
            end
            local tx = M
            local icon = KIND_ICON[c.kind]
            if icon then
                D.icon_centered(bb, icon, tx + app:px(20), y + row_h / 2, app:px(38), L.MUTED)
                tx = tx + app:px(58)
            end
            local title = c.title or "新交談"
            local right = W - M
            if c.status == "processing" then
                local p = type(c.progress) == "string" and c.progress or "整理中"
                local pw = L.width(app.f_small, p)
                D.text(bb, p, right, y + row_h / 2, app.f_small, L.MUTED, "right")
                right = right - pw - app:px(20)
            elseif c.pinned then
                D.icon_centered(bb, "pin", right - app:px(18), y + row_h / 2, app:px(32), L.FAINT)
                right = right - app:px(50)
            end
            D.text(bb, title, tx, y + row_h / 2, current and app.f_ui_medium or app.f_ui, L.TEXT, "left", right - tx)
            if it.detail then
                D.text(bb, it.detail, tx, y + row_h - app:px(4), app.f_small, L.MUTED, "left", W - M - tx)
            end
            app:hit(0, y, W, it.h, function()
                app.drawer = nil
                app:stop_follow()
                if c.id ~= (app.conv and app.conv.id) then
                    app.conv = { id = c.id, title = c.title, messages = {} }
                    app.cv:set_messages(app.conv.messages, app.conv)
                end
                app:open_conv(c.id)
                app:redraw("full")
            end, function() app:conv_menu(c) end)
        end
        y = y + it.h
    end
    -- page dots
    if #pages > 1 then
        local label = page .. " / " .. #pages .. "  （上下滑動換頁）"
        D.text(bb, label, W / 2, bottom + app:px(4), app.f_small, L.FAINT, "center")
    end
    -- the user, settings
    local uy = H - app:px(130)
    bb:paintRect(0, uy - app:px(4), W, 1, L.LINE)
    local name = (app.settings.nickname and app.settings.nickname ~= "") and app.settings.nickname or "我"
    local r = app:px(36)
    D.circle(bb, M + r, uy + app:px(64), r, L.BLACK)
    D.text(bb, name:match("[%z\1-\127\194-\244][\128-\191]*") or "我", M + r, uy + app:px(64), app.f_small_medium,
        L.WHITE, "center")
    D.text(bb, name, M + 2 * r + app:px(28), uy + app:px(64), app.f_ui_medium, L.TEXT, "left", W - 2 * M - app:px(220))
    D.icon_centered(bb, "settings", W - M - app:px(30), uy + app:px(64), app:px(50), L.TEXT)
    app:hit(0, uy, W, app:px(130), function()
        app.drawer = nil
        require("chatgpt/ui/pages").open(app, "settings")
    end)
end

function Drawer.swipe(app, dir)
    local dr = app.drawer
    if not dr then return true end
    if dir == "north" and (dr.page or 1) < (dr.npages or 1) then
        dr.page = (dr.page or 1) + 1
        app:redraw("ui")
    elseif dir == "south" and (dr.page or 1) > 1 then
        dr.page = dr.page - 1
        app:redraw("ui")
    end
    return true
end

function Drawer.search(app)
    local Api = require("chatgpt/api")
    app:edit_text{ title = "搜尋交談", text = app.drawer and app.drawer.query or "", placeholder = "輸入關鍵字",
        on_done = function(q)
            app.drawer = { query = q, page = 1 }
            if q == "" then return app:redraw("ui") end
            local util = require("util")
            Api.get("/api/search?q=" .. util.urlEncode(q), function(ok, data)
                if not app.drawer then return end
                app.drawer.results = ok and data.results or {}
                app:redraw("ui")
            end)
        end }
end

return Drawer
