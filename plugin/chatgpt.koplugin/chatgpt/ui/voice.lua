-- ChatGPT Live with a Bluetooth headset: the orb in the middle (its look follows the state, since e-ink cannot
-- animate), what is happening under it, the latest words of both sides as captions, and mute / captions / end at
-- the bottom. The talk is saved as a conversation on the Pi; ending it opens that conversation.
local Blitbuffer = require("ffi/blitbuffer")
local UIManager = require("ui/uimanager")

local Api = require("chatgpt/api")
local Audio = require("chatgpt/audio")
local Awake = require("chatgpt/awake")
local D = require("chatgpt/ui/draw")
local L = require("chatgpt/layout")
local Sleep = require("chatgpt/sleep")

local V = {}

local STATE_TEXT = {
    starting = "開啟耳機…", connecting = "連線中…", listening = "請說話", hearing = "正在聽…",
    thinking = "思考中…", searching = "搜尋網頁中…", speaking = "", paused = "已暫停", muted = "麥克風已靜音",
}

function V.start(app)
    local live = { state = "starting", lines = {}, started = nil, conv_id = app.conv.id }
    app.live = live
    app.view = "voice"
    Awake.set(true, "voice")
    app:redraw("full")
    Api.post("/api/live/start", { mode = "live", conv_id = app.conv.id, rate = 16000 }, function(ok, data)
        if app.live ~= live then return end
        if not ok then
            live.state, live.error = "error", data
            return V.update(app, true)
        end
        live.sid, live.conv_id = data.sid, data.conv_id or live.conv_id
        live.audio = Audio.start("run", data.sid, "live", { port = data.port, on_state = function(kind, detail)
            if app.live ~= live then return end
            if kind == "running" then
                if live.state == "starting" then live.state = "connecting" end
                live.started = os.time()
                V.update(app)
            elseif kind == "error" then
                live.state, live.error = "error", detail or "耳機麥克風沒有接上"
                Api.post("/api/live/stop", { sid = live.sid }, function() end)
                V.update(app, true)
            elseif kind == "ended" and live.state ~= "ended" then
                -- the headset side stopped: end the session; the end event (or a timeout) goes back to the chat
                V.stop(app)
            end
        end })
        live.follow = Api.follow(data.sid, { on_event = function(ev) V.event(app, live, ev) end,
            on_fail = function(msg)
                if app.live == live and live.state ~= "ended" then
                    live.state, live.error = "error", msg
                    V.update(app, true)
                end
            end })
    end)
end

local function add_text(live, role, id, s, full)
    local last = live.lines[#live.lines]
    if not last or last.id ~= id then
        last = { role = role, id = id, text = "" }
        live.lines[#live.lines + 1] = last
        if #live.lines > 12 then table.remove(live.lines, 1) end
    end
    if full then last.text = full else last.text = last.text .. (s or "") end
end

function V.event(app, live, ev)
    if app.live ~= live then return end
    local t = ev.t
    if t == "state" then
        if live.state ~= ev.s then
            live.state = ev.s
            V.update(app)
        end
    elseif t == "user" or t == "assistant" then
        add_text(live, t, ev.id, ev.s, ev.full)
        live.dirty = true
        V.tick(app, live)
    elseif t == "searched" then
        live.searched = ev.q
        V.update(app)
    elseif t == "error" then
        live.error = ev.s
        V.update(app, true)
    elseif t == "end" then
        live.state = "ended"
        live.seconds = ev.seconds
        if ev.conv then live.conv_id = ev.conv end
        V.finish(app, live)
    end
end

-- captions are redrawn at most once a second
function V.tick(app, live)
    if live.tick_on then return end
    live.tick_on = true
    Sleep.schedule(app, 1, function()
        live.tick_on = false
        if app.live == live and live.dirty then
            live.dirty = false
            V.update(app)
        end
    end)
end

function V.update(app, full)
    if app.view ~= "voice" then return end
    app:redraw(full and "full" or "ui")
end

function V.stop(app)
    local live = app.live
    if not live then return end
    if live.sid and live.state ~= "ended" then
        live.state = "ending"
        Api.post("/api/live/stop", { sid = live.sid }, function() end)
        V.update(app)
        -- the end event brings us back; if it never comes, leave anyway
        UIManager:scheduleIn(6, function() if app.live == live then V.finish(app, live) end end)
    else
        V.finish(app, live)
    end
end

function V.finish(app, live)
    if app.live ~= live then return end
    app.live = nil
    Audio.stop()
    if live.follow then live.follow:stop() end
    Awake.set(false, "voice")
    app.view = "chat"
    if live.conv_id then
        app:open_conv(live.conv_id)
        app:load_convs()
    else
        app:redraw("full")
    end
    if live.seconds and live.seconds > 0 then
        app:notice(string.format("語音對話 %d:%02d", math.floor(live.seconds / 60), live.seconds % 60))
    end
end

function V.paint(app, bb)
    local live = app.live or { state = "ended", lines = {} }
    local W, H = app.W, app.H
    -- top: what this is
    D.text(bb, "ChatGPT Live", W / 2, app:px(90), app.f_ui_medium, L.TEXT, "center")
    local voice = (app.settings and app.settings.voice) or "marin"
    local sub = "聲音：" .. voice:sub(1, 1):upper() .. voice:sub(2)
    if live.started then
        local secs = os.time() - live.started
        sub = sub .. string.format("　%d:%02d", math.floor(secs / 60), secs % 60)
    end
    D.text(bb, sub, W / 2, app:px(150), app.f_small, L.MUTED, "center")
    -- the orb
    local cx, cy = W / 2, H * 0.36
    local R = app:px(250)
    local st = live.state
    -- muted is the user's switch, kept apart from the session's state: while it is on, listening shows as muted
    if st == "muted" then st = live.muted and "muted" or "listening" end
    if live.muted and (st == "listening" or st == "hearing") then st = "muted" end
    if st == "speaking" then
        D.circle(bb, cx, cy, R, L.BLACK)
        D.circle(bb, cx, cy, R * 0.62, Blitbuffer.Color8(0x50))
    elseif st == "hearing" then
        D.circle(bb, cx, cy, R, L.TEXT)
        D.circle(bb, cx, cy, R * 0.84, L.WHITE)
        D.circle(bb, cx, cy, R * 0.7, L.TEXT)
    elseif st == "thinking" or st == "searching" or st == "connecting" or st == "starting" then
        -- dotted ring
        for i = 0, 23 do
            local a = i / 24 * 2 * math.pi
            D.circle(bb, cx + math.cos(a) * R * 0.9, cy + math.sin(a) * R * 0.9, app:px(i % 2 == 0 and 16 or 10), L.TEXT)
        end
        if st == "searching" then D.icon_centered(bb, "globe", cx, cy, app:px(150), L.TEXT) end
    elseif st == "muted" or st == "paused" then
        D.ring(bb, cx, cy, R, L.FAINT, app:px(10))
        D.icon_centered(bb, "mic_off", cx, cy, app:px(140), L.MUTED)
    elseif st == "error" or st == "ended" or st == "ending" then
        D.ring(bb, cx, cy, R, L.LINE, app:px(8))
    else
        -- listening: a calm ring
        D.ring(bb, cx, cy, R, L.TEXT, app:px(14))
    end
    -- state line
    local label = STATE_TEXT[st] or ""
    if st == "searching" and live.searched then label = "搜尋「" .. live.searched .. "」" end
    if st == "ending" then label = "結束中…" end
    if st == "ended" then label = "已結束" end
    if st == "error" then label = live.error or "出了點問題" end
    if label ~= "" then
        D.text(bb, label, W / 2, cy + R + app:px(90), app.f_ui_medium, st == "error" and L.BLACK or L.TEXT, "center",
            W - 2 * app.M)
    end
    if st == "error" then
        local hint = "需要有麥克風的藍牙耳機，先在「設定 → 語音 → 耳機」連好。"
        D.text(bb, hint, W / 2, cy + R + app:px(160), app.f_small, L.MUTED, "center", W - 2 * app.M)
    end
    -- captions: the last lines, newest at the bottom
    if app.setting("captions", true) and #live.lines > 0 then
        local top = cy + R + app:px(200)
        local bottom = H - app:px(300)
        local theme = L.theme(app:px(36), false)
        local width = W - 2 * app.M
        local laid = {}
        local total = 0
        for i = #live.lines, 1, -1 do
            local ln = live.lines[i]
            local ops, links = {}, {}
            local h = L.paragraph(ops, links, { { text = ln.text, b = ln.role == "user" } }, theme, 0, 0, width,
                { color = ln.role == "user" and L.MUTED or L.TEXT })
            if total + h > bottom - top then break end
            table.insert(laid, 1, { ops = ops, h = h })
            total = total + h + app:px(16)
        end
        local y = bottom - total
        for _, it in ipairs(laid) do
            L.draw(bb, it.ops, app.M, y, top, bottom)
            y = y + it.h + app:px(16)
        end
    end
    -- buttons
    local by = H - app:px(170)
    local br = app:px(72)
    local muted = live.muted == true
    -- mute
    local mx = W * 0.25
    D.circle(bb, mx, by, br, muted and L.BLACK or L.SOFT)
    D.icon_centered(bb, muted and "mic_off" or "mic", mx, by, app:px(58), muted and L.WHITE or L.TEXT)
    app:hit(mx - br - 20, by - br - 20, 2 * br + 40, 2 * br + 40, function()
        if not live.sid then return end
        live.muted = not muted
        Api.post("/api/live/mute", { sid = live.sid, on = live.muted }, function(ok)
            if not ok and app.live == live then
                live.muted = muted
                V.update(app)
            end
        end)
        V.update(app)
    end)
    -- captions
    local ccx = W * 0.5
    local cap = app.setting("captions", true)
    D.circle(bb, ccx, by, br, cap and L.SOFT or L.WHITE)
    if not cap then D.ring(bb, ccx, by, br, L.LINE, 3) end
    D.icon_centered(bb, "captions", ccx, by, app:px(58), L.TEXT)
    app:hit(ccx - br - 20, by - br - 20, 2 * br + 40, 2 * br + 40, function()
        app.set_setting("captions", not cap)
        V.update(app)
    end)
    -- end
    local ex = W * 0.75
    D.circle(bb, ex, by, br, L.BLACK)
    D.icon_centered(bb, "x", ex, by, app:px(58), L.WHITE)
    app:hit(ex - br - 20, by - br - 20, 2 * br + 40, 2 * br + 40, function() V.stop(app) end)
    D.text(bb, "靜音", mx, by + br + app:px(44), app.f_small, L.MUTED, "center")
    D.text(bb, "字幕", ccx, by + br + app:px(44), app.f_small, L.MUTED, "center")
    D.text(bb, "結束", ex, by + br + app:px(44), app.f_small, L.MUTED, "center")
end

return V
