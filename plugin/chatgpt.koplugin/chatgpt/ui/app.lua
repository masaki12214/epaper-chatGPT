-- ChatGPT's window: one full-screen widget that draws everything itself (chat, composer, keyboard, sidebar,
-- voice, settings, book mode) so the layout is ChatGPT's and every refresh is chosen for e-ink. Views:
--   chat    top bar · messages · composer · 注音/English keyboard (hidden while a hardware keyboard is there)
--   voice   ChatGPT Live with a headset          book    the conversation as pages of a book
--   page    settings and lists (ui/pages.lua)     editor  a text box with the keyboard
-- Overlays on any view: the sidebar, a popup menu, a question, a toast.
local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local UIManager = require("ui/uimanager")
local logger = require("logger")

local Api = require("chatgpt/api")
local Audio = require("chatgpt/audio")
local Awake = require("chatgpt/awake")
local CV = require("chatgpt/ui/chatview")
local D = require("chatgpt/ui/draw")
local Field = require("chatgpt/ui/field")
local Fonts = require("chatgpt/fonts")
local Hw = require("chatgpt/hwkbd")
local KB = require("chatgpt/ui/keyboard")
local L = require("chatgpt/layout")
local MD = require("chatgpt/md")
local Portrait = require("chatgpt/portrait")
local Refresh = require("chatgpt/refresh")
local Sleep = require("chatgpt/sleep")

local Screen = Device.screen

local App = InputContainer:extend{
    name = "chatgpt",
    covers_fullscreen = true,
    stop_events_propagation = true,
}


local MODEL_LABEL = { ["gpt-6.2-sol"] = "6.2 Sol", ["gpt-6-luna"] = "6 Luna" }
local MODEL_NAME = { ["gpt-6.2-sol"] = "GPT-6.2 Sol", ["gpt-6-luna"] = "GPT-6 Luna", ["gpt-live-1.1"] = "ChatGPT Live" }
local SIZES = { small = 36, medium = 40, large = 46 }

local SUGGESTIONS = {
    { "解釋一個觀念", "用國中生聽得懂的方式", "用國中生聽得懂的方式，解釋" },
    { "幫我出考題", "選擇題加詳解", "幫我出 5 題選擇題（附詳解），範圍是：" },
    { "整理重點", "把課文變成筆記", "幫我把下面的內容整理成條列重點：\n" },
    { "練習英文", "用英文跟我聊天", "Let's practice English. Please talk with me about " },
}

function App.setting(key, default)
    local v = G_reader_settings:readSetting("chatgpt_" .. key)
    if v == nil then return default end
    return v
end

function App.set_setting(key, value)
    G_reader_settings:saveSetting("chatgpt_" .. key, value)
end

-- ------------------------------------------------------------------ setup

function App:init()
    Portrait.open(self, self.setup)
end

function App:setup()
    self.W, self.H = Screen:getWidth(), Screen:getHeight()
    self.s = math.min(self.W / 1440, self.H / 1920)
    self.dimen = Geom:new{ x = 0, y = 0, w = self.W, h = self.H }
    self.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = self.dimen } },
        Hold = { GestureRange:new{ ges = "hold", range = self.dimen } },
        Swipe = { GestureRange:new{ ges = "swipe", range = self.dimen } },
        TwoFingerTap = { GestureRange:new{ ges = "two_finger_tap", range = self.dimen } },
    }
    Sleep.watch(self)
    self.view = "chat"
    self.pages = {}
    self.state = Api.cache_get("state") or {}
    self.settings = self.state.settings or {}
    self.convs = Api.cache_get("convs") or {}
    self.conv = { messages = {} }
    self.model = self.settings.model or "gpt-6.2-sol"
    self.think = false
    self.search = false
    self.status_text = nil
    self:build_theme()
    self.kb = KB.new{ w = self.W, scale = self.s, mode = App.setting("input", "zhuyin"),
        on_text = function(t) self:on_kb_text(t) end,
        on_key = function(k) self:on_kb_key(k) end }
    self.hw = Hw.refresh(true) > 0
    self.kbd_watch_fn = function() self:watch_keyboard() end
    UIManager:scheduleIn(3, self.kbd_watch_fn)
    self.focused = false
    -- open where we were: the last conversation (from the cache at once, then fresh)
    local last = App.setting("last_conv")
    if last then
        local cached = Api.cache_get("conv_" .. last)
        if cached then self:show_conv(cached, true) end
    end
    if App.setting("book_on", false) then self.view = "book" end
    UIManager:nextTick(function() self:connect() end)
end

function App:px(v)
    return math.floor(v * self.s + 0.5)
end

function App:build_theme()
    local size = self:px(SIZES[App.setting("text_size", "medium")] or 40)
    self.theme = L.theme(size, false)
    self.f_title = Fonts.get("sans_bold", self:px(46))
    self.f_model = Fonts.get("sans", self:px(42))
    self.f_ui = Fonts.get("sans", self:px(40))
    self.f_ui_medium = Fonts.get("sans_medium", self:px(40))
    self.f_small = Fonts.get("sans", self:px(32))
    self.f_small_medium = Fonts.get("sans_medium", self:px(32))
    self.f_big = Fonts.get("sans_medium", self:px(58))
    self.f_field = Fonts.get("sans", self:px(42))
    self.TOP_H = self:px(132)
    self.M = self:px(56)
    self.field = self.field or Field.new{ face = self.f_field, line_h = self:px(62), placeholder = "詢問任何問題" }
    self.field.face, self.field.line_h = self.f_field, self:px(62)
    self.field.widths = {}
    self.cv = CV.new{ w = self.W, margin = self.M, theme = self.theme, view_h = 100,
                      img_max_h = math.floor(self.H * 0.58) }
    self.cv.on_image_needed = function(img, w) self:load_image(img, w) end
    if self.conv then self.cv:set_messages(self.conv.messages, self.conv) end
end

-- ------------------------------------------------------------------ connection and data

function App:connect()
    self:set_status("連線中…")
    Api.connect(function(ok, msg)
        if not ok then
            self:set_status(msg or "連不到 Pi")
            return
        end
        self:set_status(nil)
        self:load_state()
        self:load_convs()
        if self.conv.id then self:open_conv(self.conv.id, true) end
    end, function(t) self:set_status(t) end)
end

function App:set_status(t)
    if self.status_text ~= t then
        self.status_text = t
        self:redraw("ui")
    end
end

function App:load_state(cb)
    Api.get("/api/state", function(ok, data)
        if ok then
            self.state = data
            self.settings = data.settings or {}
            if not self.model_chosen then self.model = self.settings.model or self.model end
            Api.cache_put("state", data)
            self:redraw("ui")
        end
        if cb then cb(ok) end
    end)
end

function App:load_convs(cb)
    Api.get("/api/convs", function(ok, data)
        if ok then
            self.convs = data.convs or {}
            Api.cache_put("convs", self.convs)
            if self.drawer then self:redraw("ui") end
        end
        if cb then cb(ok) end
    end)
end

function App:show_conv(conv, quiet)
    self.conv = conv
    conv.messages = conv.messages or {}
    for _, m in ipairs(conv.messages) do
        if m.model then m.model_name = MODEL_NAME[m.model] or m.model end
    end
    if conv.status == "processing" then
        -- a class recording being turned into notes: its progress where the reply will be (a failure comes as
        -- an error message of its own)
        conv.messages[#conv.messages + 1] = { id = "proc", role = "assistant", text = "", status = "streaming",
            live_label = (conv.progress or "整理中") .. "…" }
    end
    self.cv:set_messages(conv.messages, conv)
    self.cv:to_bottom()
    if not quiet then self:redraw("full") end
end

function App:open_conv(id, refresh_only)
    if not refresh_only then
        local cached = Api.cache_get("conv_" .. id)
        if cached then self:show_conv(cached) end
    end
    Api.get("/api/conv?id=" .. id, function(ok, conv)
        if not ok then
            if not refresh_only then self:notice(conv) end
            return
        end
        if self.conv.id and self.conv.id ~= id and refresh_only then return end
        local keep_scroll = refresh_only and self.conv.id == id and not self.cv:at_bottom()
        local old_scroll = self.cv.scroll
        self:show_conv(conv, true)
        if keep_scroll then
            self.cv.scroll = old_scroll
            self.cv:clamp()
        end
        App.set_setting("last_conv", id)
        Api.cache_put("conv_" .. id, conv)
        -- a reply still being written (left while it streamed)
        for _, m in ipairs(conv.messages) do
            if m.status == "streaming" and not (self.follow and self.follow_id == m.id) then
                -- from the start: the relay replays the reply so far, then goes on live
                self:follow_reply(m, 0)
            end
        end
        if conv.status == "processing" then self:poll_processing(id) end
        self:redraw(refresh_only and "ui" or "full")
    end)
end

function App:poll_processing(id)
    UIManager:unschedule(self.processing_poll)
    self.processing_poll = function()
        if self.conv.id ~= id or self.closed then return end
        Api.get("/api/conv?id=" .. id, function(ok, conv)
            if not ok or self.conv.id ~= id then return end
            self:show_conv(conv, true)
            self:redraw("ui")
            if conv.status == "processing" then Sleep.schedule(self, 5, self.processing_poll) end
        end)
    end
    Sleep.schedule(self, 5, self.processing_poll)
end

function App:new_chat()
    self:stop_follow()
    self.conv = { messages = {} }
    self.cv:set_messages(self.conv.messages, self.conv)
    self.edit_of = nil
    self.search = false
    App.set_setting("last_conv", nil)
    self.drawer = nil
    self:redraw("full")
end

-- ------------------------------------------------------------------ sending and streaming

function App:send(text, opts)
    opts = opts or {}
    text = text or ""
    if text:match("^%s*$") and not opts.regenerate then return end
    if self:streaming_msg() and not opts.regenerate then
        self:notice("回答中…先按停止")
        return
    end
    local msgs = self.conv.messages
    if opts.regenerate then
        while #msgs > 0 and msgs[#msgs].role == "assistant" do table.remove(msgs) end
    elseif self.edit_of then
        for i, m in ipairs(msgs) do
            if m.id == self.edit_of then
                for _ = #msgs, i, -1 do table.remove(msgs) end
                break
            end
        end
        msgs[#msgs + 1] = { id = "local-u", role = "user", text = text }
    else
        msgs[#msgs + 1] = { id = "local-u", role = "user", text = text }
    end
    local asst = { id = "local-a", role = "assistant", text = "", status = "streaming", live_status = "waiting",
                   model = self.model, model_name = MODEL_NAME[self.model] }
    msgs[#msgs + 1] = asst
    local edit_of = self.edit_of
    self.edit_of = nil
    self.cv:set_messages(msgs, self.conv)
    -- the question at the top, the reply grows under it
    for i = #msgs, 1, -1 do
        if msgs[i].role == "user" then self.cv:to_message(i, true) break end
    end
    self:redraw("ui")
    local body = { conv_id = self.conv.id, text = text, model = self.model, think = self.think,
                   search = self.search, regenerate = opts.regenerate or nil, edit_of = edit_of,
                   images = true }  -- this plugin draws pictures: the Pi may offer image_gen
    Api.post("/api/send", body, function(ok, data)
        if not ok then
            asst.status, asst.error = "error", data
            asst.retry = { text = text, opts = opts }
            self.cv:relayout()
            self:redraw("ui")
            return
        end
        if not self.conv.id then
            self.conv.id = data.conv_id
            self.conv.title = data.title
            App.set_setting("last_conv", data.conv_id)
        end
        asst.id = data.msg_id
        for i = #msgs, 1, -1 do
            if msgs[i].id == "local-u" then msgs[i].id = data.user_id or msgs[i].id break end
        end
        self:follow_reply(asst, 0)
    end, { timeout = 20 })
end

function App:streaming_msg()
    for i = #self.conv.messages, 1, -1 do
        local m = self.conv.messages[i]
        if m.role == "assistant" and m.status == "streaming" then return m end
    end
end

function App:stop_follow()
    if self.follow then
        self.follow:stop()
        self.follow = nil
    end
    UIManager:unschedule(self.stream_tick)
end

function App:follow_reply(asst, from)
    self:stop_follow()
    Awake.set(true, "reply")
    local conv = self.conv
    self.follow_id = asst.id
    if from == 0 then asst.text = "" end
    local dirty = false
    local function tick()
        if self.closed then return end
        if dirty and self.conv == conv then
            dirty = false
            self.cv:relayout()
            self:redraw_messages()
        end
        if asst.status == "streaming" then Sleep.schedule(self, 0.9, self.stream_tick) end
    end
    self.stream_tick = tick
    local first_text = true
    self.follow = Api.follow(asst.id, {
        from = from or 0,
        on_event = function(ev)
            local t = ev.t
            if t == "delta" then
                asst.text = (asst.text or "") .. (ev.s or "")
                asst.live_status = "writing"
                if first_text then
                    first_text = false
                    self.cv:relayout()
                    self:redraw_messages()
                    return
                end
            elseif t == "status" then
                if ev.s == "searched" then
                    asst.searched = asst.searched or {}
                    asst.searched[#asst.searched + 1] = ev.q
                    asst.live_status = "searching"
                else
                    asst.live_status = ev.s
                end
            elseif t == "memory" then
                asst.notes = asst.notes or {}
                asst.notes[#asst.notes + 1] = ev.s
            elseif t == "image" then
                asst.images = asst.images or {}
                local k = (tonumber(ev.i) or 0) + 1
                local img = asst.images[k] or {}
                asst.images[k] = img
                img.state = ev.s
                if ev.edit ~= nil then img.edit = ev.edit end
                if ev.shape then img.shape = ev.shape end
                if ev.id then img.id = ev.id end
                if ev.w then img.w, img.h = ev.w, ev.h end
                if ev.error then img.error = ev.error end
                asst.live_status = ev.s == "running" and "drawing" or "waiting"
                self.cv:relayout()
                self:redraw_messages()
                return
            elseif t == "title" then
                conv.title = ev.s
                self:load_convs()
            elseif t == "done" then
                local m = ev.msg or {}
                for k, v in pairs(m) do asst[k] = v end
                asst.live_status = nil
                asst.model_name = MODEL_NAME[asst.model] or asst.model
                if ev.title then conv.title = ev.title end
                self.cv:relayout()
                Awake.set(false, "reply")
                Api.cache_put("conv_" .. (conv.id or "new"), conv)
                self:redraw_messages(true)
                self:load_convs()
                return
            end
            dirty = true
        end,
        on_close = function()
            self.follow = nil
            Awake.set(false, "reply")
        end,
        on_fail = function(msg)
            self.follow = nil
            Awake.set(false, "reply")
            if asst.status == "streaming" then
                asst.status, asst.error = "error", msg
                self.cv:relayout()
                self:redraw_messages(true)
                -- the relay may have restarted: what it kept of the reply is in the conversation
                -- (twice at most for one reply, so a reply the relay still calls streaming cannot loop forever)
                self.fail_refresh = self.fail_refresh or {}
                local n = self.fail_refresh[asst.id] or 0
                if conv.id and self.conv == conv and n < 2 then
                    self.fail_refresh[asst.id] = n + 1
                    self:open_conv(conv.id, true)
                end
            end
        end,
    })
    Sleep.schedule(self, 0.9, tick)
end

function App:stop_reply()
    local m = self:streaming_msg()
    if not m then return end
    Api.post("/api/stop", { id = m.id }, function() end)
    m.status = "stopped"
    self:stop_follow()
    Awake.set(false, "reply")
    self.cv:relayout()
    self:redraw("ui")
end

-- ------------------------------------------------------------------ geometry of the chat view

function App:kb_shown()
    return self.view ~= "book" and self.focused and not self.hw and not self.dictation
end

function App:composer_rect()
    local pad = self:px(26)
    local inner_w = self.W - 2 * self.M - 2 * pad
    local lines = self.field:layout(inner_w)
    local max_lines = self:kb_shown() and 4 or 7
    local shown = math.max(1, math.min(max_lines, lines))
    local text_h = shown * self.field.line_h
    local row_h = self:px(104)
    local chips_h = (self.search or self.think) and self:px(78) or 0
    local box_h = pad + text_h + self:px(6) + chips_h + row_h
    local bottom = self.H - (self:kb_shown() and self.kb.h or 0) - self:px(20)
    local y = bottom - box_h
    return { x = self.M - self:px(16), y = y, w = self.W - 2 * self.M + self:px(32), h = box_h, pad = pad,
             text_h = text_h, shown = shown, lines = lines, row_h = row_h, chips_h = chips_h, inner_w = inner_w }
end

function App:view_rect()
    local c = self:composer_rect()
    local top = self.TOP_H + (self.recording and self:px(96) or 0)
    return top, c.y - self:px(18) - top, c
end

-- ------------------------------------------------------------------ painting

function App:hit(x, y, w, h, fn, hold)
    self.hits[#self.hits + 1] = { x = math.floor(x), y = math.floor(y), w = math.floor(w), h = math.floor(h),
                                  fn = fn, hold = hold }
end

function App:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y = x, y
    self.hits = {}
    bb:paintRect(0, 0, self.W, self.H, L.WHITE)
    local ok, err = pcall(function()
        if self.view == "book" then
            require("chatgpt/ui/book").paint(self, bb)
        elseif self.view == "voice" then
            require("chatgpt/ui/voice").paint(self, bb)
        elseif self.view == "page" then
            require("chatgpt/ui/pages").paint(self, bb)
        elseif self.view == "editor" then
            self:paint_editor(bb)
        else
            self:paint_chat(bb)
        end
        if self.drawer then require("chatgpt/ui/drawer").paint(self, bb) end
        if self.popup then self:paint_popup(bb) end
        if self.dialog then self:paint_dialog(bb) end
        if self.toast_text then self:paint_toast(bb) end
    end)
    if not ok then
        logger.warn("ChatGPT: paint failed", err)
        bb:paintRect(0, 0, self.W, self.H, L.WHITE)
        D.text(bb, "畫面出錯了（點一下回到聊天）", self.W / 2, self.H / 2, self.f_ui, L.TEXT, "center")
        self.hits = {}
        self:hit(0, 0, self.W, self.H, function()
            self.view, self.popup, self.dialog, self.drawer = "chat", nil, nil, nil
            self:redraw("full")
        end)
    end
    if self.pressed then
        bb:invertRect(self.pressed.x, self.pressed.y, self.pressed.w, self.pressed.h)
    end
end

function App:paint_topbar(bb)
    local H = self.TOP_H
    local isz = self:px(58)
    local cy = math.floor(H / 2)
    D.icon_centered(bb, "menu", self.M + self:px(10), cy, isz, L.TEXT)
    self:hit(0, 0, self.M + self:px(80), H, function() self:open_drawer() end)
    -- title: "ChatGPT 6.2 Sol ⌄"
    local label = MODEL_LABEL[self.model] or self.model
    if self.think then label = label .. " 思考" end
    local tw = L.width(self.f_title, "ChatGPT", true)
    local mw = L.width(self.f_model, " " .. label)
    local total = tw + mw + self:px(44)
    local x0 = self.M + self:px(84)
    D.text(bb, "ChatGPT", x0, cy, self.f_title, L.BLACK, "left", nil, self.f_title.synth_bold)
    D.text(bb, " " .. label, x0 + tw, cy, self.f_model, L.MUTED, "left")
    D.icon_centered(bb, "chevron_down", x0 + tw + mw + self:px(26), cy + self:px(2), self:px(34), L.MUTED)
    self:hit(x0 - self:px(10), 0, total + self:px(20), H, function() self:model_menu() end)
    -- right: book mode, new chat
    local rx = self.W - self.M - self:px(10)
    D.icon_centered(bb, "new_chat", rx, cy, isz, L.TEXT)
    self:hit(rx - self:px(60), 0, self:px(120), H, function() self:new_chat() end)
    local bx = rx - self:px(118)
    D.icon_centered(bb, "book", bx, cy, isz, L.TEXT)
    self:hit(bx - self:px(56), 0, self:px(112), H, function() self:enter_book() end)
    if self.status_text then
        D.text(bb, self.status_text, self.W / 2, H - self:px(8), self.f_small, L.MUTED, "center", self.W - 2 * self.M)
    end
    if self.hw_note then
        D.text(bb, self.hw_note, bx - self:px(70), cy, self.f_small, L.FAINT, "right")
    end
end

function App:paint_chat(bb)
    local top, vh, c = self:view_rect()
    self.cv.view_h = vh
    self.cv:clamp()
    if #self.conv.messages == 0 then
        self:paint_empty(bb, top, vh)
    else
        self.cv:draw(bb, 0, top)
    end
    -- bars over the edges of the messages
    bb:paintRect(0, 0, self.W, top, L.WHITE)
    self:paint_topbar(bb)
    if self.cv.scroll > 0 and #self.conv.messages > 0 then
        bb:paintRect(0, top - 1, self.W, 1, L.LINE)
    end
    if self.recording then self:paint_rec_banner(bb) end
    bb:paintRect(0, top + vh, self.W, self.H - top - vh, L.WHITE)
    -- scroll-down button
    if #self.conv.messages > 0 and self.cv:more_below() then
        local r = self:px(40)
        local cx, cy = self.W / 2, top + vh - r - self:px(16)
        D.circle(bb, cx, cy, r + 2, L.FAINT)
        D.circle(bb, cx, cy, r, L.WHITE)
        D.icon_centered(bb, "arrow_down", cx, cy, self:px(40), L.TEXT)
        self:hit(cx - r - 10, cy - r - 10, 2 * r + 20, 2 * r + 20, function()
            self.cv:to_bottom()
            self:redraw("ui")
        end)
    end
    self:paint_composer(bb, c)
    if self:kb_shown() then
        self.kb:draw(bb, 0, self.H - self.kb.h)
    elseif self.focused and self.kb:composing() and #self.kb:candidates() > 0 then
        -- a hardware keyboard: the candidates on a strip over the composer
        self.kb:draw_strip(bb, 0, c.y - self.kb.bar_h - self:px(12), self.W)
    end
    self.msg_area = { top = top, h = vh }
end

function App:paint_empty(bb, top, vh)
    local cy = top + math.floor(vh * 0.36)
    D.text(bb, "有什麼可以幫忙的？", self.W / 2, cy, self.f_big, L.TEXT, "center")
    if self.settings.nickname and self.settings.nickname ~= "" then
        D.text(bb, self.settings.nickname .. "，今天想聊什麼？", self.W / 2, cy + self:px(86), self.f_ui, L.MUTED, "center")
    end
    -- suggestion cards, two by two, near the composer
    if self:kb_shown() then return end
    local gap = self:px(20)
    local cw = math.floor((self.W - 2 * self.M - gap) / 2)
    local ch = self:px(150)
    local y0 = top + vh - 2 * ch - gap - self:px(10)
    for i, sgt in ipairs(SUGGESTIONS) do
        local col, row = (i - 1) % 2, math.floor((i - 1) / 2)
        local x = self.M + col * (cw + gap)
        local y = y0 + row * (ch + gap)
        bb:paintBorder(x, y, cw, ch, 2, L.LINE, self:px(28), true)
        D.text(bb, sgt[1], x + self:px(32), y + ch * 0.36, self.f_ui_medium, L.TEXT, "left", cw - self:px(50))
        D.text(bb, sgt[2], x + self:px(32), y + ch * 0.70, self.f_small, L.MUTED, "left", cw - self:px(50))
        self:hit(x, y, cw, ch, function()
            self.field:set_text(sgt[3])
            self:focus(true)
        end)
    end
end

function App:paint_composer(bb, c)
    local r = self:px(44)
    -- the box: white with a soft border, like the app's floating composer
    bb:paintRoundedRect(c.x, c.y, c.w, c.h, L.WHITE, r)
    bb:paintBorder(c.x, c.y, c.w, c.h, 2, Blitbuffer.Color8(0xC8), r, true)
    self.composer = c
    if self.dictation then return self:paint_dictation(bb, c) end
    -- text
    self.field.show_caret = self.focused
    self.field.preedit = self.kb:preedit()
    local first = 1
    if c.lines > c.shown then
        -- keep the caret's line in view
        self.field:layout(c.inner_w)
        first = math.max(1, math.min(self.field.caret_line - c.shown + 1, c.lines - c.shown + 1))
    end
    self.field:draw(bb, c.x + c.pad + self:px(14), c.y + c.pad, c.inner_w, c.text_h, first)
    self:hit(c.x, c.y, c.w, c.pad + c.text_h, function(_, x, y)
        if self.focused and x and y then self.field:tap(x, y) end
        self:focus(true)
    end)
    -- chips of the tools turned on
    local ry = c.y + c.pad + c.text_h + self:px(6)
    if c.chips_h > 0 then
        local cx = c.x + c.pad
        local chh = self:px(62)
        local function chip(icon, text, off)
            local w = L.width(self.f_small_medium, text) + self:px(120)
            bb:paintRoundedRect(cx, ry + self:px(6), w, chh, L.SOFT, math.floor(chh / 2))
            D.icon_centered(bb, icon, cx + self:px(36), ry + self:px(6) + chh / 2, self:px(34), L.TEXT)
            D.text(bb, text, cx + self:px(62), ry + self:px(6) + chh / 2, self.f_small_medium, L.TEXT, "left")
            D.icon_centered(bb, "x", cx + w - self:px(30), ry + self:px(6) + chh / 2, self:px(26), L.MUTED)
            self:hit(cx, ry, w, chh + self:px(12), off)
            cx = cx + w + self:px(16)
        end
        if self.search then chip("globe", "搜尋", function() self.search = false self:redraw("ui") end) end
        if self.think then chip("bulb", "思考", function() self.think = false self:redraw("ui") end) end
        ry = ry + c.chips_h
    end
    -- buttons: + · · · mic ●
    local cy = ry + math.floor(c.row_h / 2)
    local isz = self:px(54)
    local px0 = c.x + c.pad + self:px(14)
    bb:paintBorder(px0 - self:px(6), cy - self:px(36), self:px(84), self:px(72), 2, L.LINE, self:px(36), true)
    D.icon_centered(bb, "plus", px0 + self:px(36), cy, self:px(42), L.TEXT)
    self:hit(c.x, ry, self:px(140), c.row_h, function() self:plus_menu() end)
    local br = self:px(46)
    local bx = c.x + c.w - c.pad - br - self:px(6)
    local streaming = self:streaming_msg() ~= nil
    local has_text = not self.field:is_empty() or self.kb:composing()
    D.circle(bb, bx, cy, br, L.BLACK)
    if streaming then
        D.icon_centered(bb, "stop", bx, cy, self:px(40), L.WHITE)
        self:hit(bx - br - 12, cy - br - 12, 2 * br + 24, 2 * br + 24, function() self:stop_reply() end)
    elseif has_text then
        D.icon_centered(bb, "arrow_up", bx, cy, self:px(46), L.WHITE)
        self:hit(bx - br - 12, cy - br - 12, 2 * br + 24, 2 * br + 24, function() self:submit() end)
    else
        D.icon_centered(bb, "voice", bx, cy, self:px(48), L.WHITE)
        self:hit(bx - br - 12, cy - br - 12, 2 * br + 24, 2 * br + 24, function() self:start_live() end)
    end
    local mx = bx - br - self:px(70)
    D.icon_centered(bb, "mic", mx, cy, isz, L.TEXT)
    self:hit(mx - self:px(50), ry, self:px(100), c.row_h, function() self:start_dictation() end)
    if self.hw and self.kb.mode then
        -- which input a hardware keyboard types: 注 or A (Shift switches)
        local tag = self.kb.base_mode == "zhuyin" and "注音" or "英文"
        local tx = mx - self:px(70)
        D.text(bb, tag, tx, cy, self.f_small, L.MUTED, "right")
        self:hit(tx - self:px(90), ry, self:px(100), c.row_h, function()
            self.kb:toggle_lang()
            App.set_setting("input", self.kb.base_mode)
            self:redraw("ui")
        end)
    end
    if self.edit_of then
        D.text(bb, "編輯訊息中 · 點此取消", c.x + c.w / 2, c.y - self:px(22), self.f_small, L.MUTED, "center")
        self:hit(c.x + c.w / 4, c.y - self:px(46), c.w / 2, self:px(46), function()
            self.edit_of = nil
            self.field:set_text("")
            self:redraw("ui")
        end)
    end
end

function App:paint_dictation(bb, c)
    local d = self.dictation
    local cy = c.y + math.floor(c.h / 2)
    local br = self:px(46)
    -- ✕ on the left, ✓ on the right, the state between
    D.circle(bb, c.x + c.pad + br, cy, br, L.SOFT)
    D.icon_centered(bb, "x", c.x + c.pad + br, cy, self:px(42), L.TEXT)
    self:hit(c.x, c.y, c.pad + 2 * br + self:px(30), c.h, function() self:stop_dictation(false) end)
    local rx = c.x + c.w - c.pad - br
    D.circle(bb, rx, cy, br, L.BLACK)
    D.icon_centered(bb, "check", rx, cy, self:px(46), L.WHITE)
    self:hit(rx - br - self:px(30), c.y, 2 * br + self:px(60), c.h, function() self:stop_dictation(true) end)
    local text
    if d.phase == "starting" then
        text = "開啟耳機麥克風…"
    elseif d.phase == "transcribing" then
        text = "轉成文字中…"
    else
        local secs = os.time() - (d.started or os.time())
        text = string.format("聆聽中  %d:%02d", math.floor(secs / 60), secs % 60)
    end
    D.text(bb, text, c.x + c.w / 2, cy, self.f_ui_medium, L.TEXT, "center")
    -- a level-less waveform: bars that only say "on"
    if d.phase == "listening" then
        local n = 18
        local bw = self:px(8)
        local span = n * bw * 2
        local x0 = c.x + c.w / 2 - span / 2
        local by = cy + self:px(46)
        for i = 0, n - 1 do
            local h = self:px(10 + ((i * 7 + os.time()) % 5) * 5)
            bb:paintRect(math.floor(x0 + i * bw * 2), math.floor(by - h / 2), bw, h, L.MUTED)
        end
    end
end

function App:paint_rec_banner(bb)
    local y = self.TOP_H
    local h = self:px(96)
    bb:paintRect(0, y, self.W, h, L.SOFT)
    D.circle(bb, self.M + self:px(18), y + h / 2, self:px(14), L.BLACK)
    local secs = self.recording.seconds or 0
    -- minutes only: the banner is redrawn once a minute, an e-ink clock in seconds would flash all class long
    local mins = math.floor(secs / 60)
    local label
    if self.recording.phase == "starting" then
        label = "課堂錄音：開啟麥克風…"
    elseif self.recording.phase == "stopping" then
        label = "課堂錄音：送到 Pi 整理中…"
    elseif mins < 1 then
        label = "課堂錄音中 · 剛開始"
    elseif mins < 60 then
        label = string.format("課堂錄音中 · %d 分鐘", mins)
    else
        label = string.format("課堂錄音中 · %d 小時 %d 分", math.floor(mins / 60), mins % 60)
    end
    D.text(bb, label, self.M + self:px(50), y + h / 2, self.f_ui_medium, L.TEXT, "left")
    local bw = self:px(150)
    local bx = self.W - self.M - bw
    bb:paintRoundedRect(bx, y + self:px(16), bw, h - self:px(32), L.BLACK, math.floor((h - self:px(32)) / 2))
    D.text(bb, "結束", bx + bw / 2, y + h / 2, self.f_small_medium, L.WHITE, "center")
    self:hit(bx - self:px(20), y, bw + self:px(40), h, function() self:stop_recording() end)
end

-- ------------------------------------------------------------------ popups, dialogs, toasts

-- items: { text, detail, icon, checked, fn, danger }; anchor { x, y } (top-left) or centered
function App:show_popup(items, anchor, title)
    self.popup = { items = items, anchor = anchor, title = title }
    self:redraw("ui")
end

function App:paint_popup(bb)
    local p = self.popup
    local row_h = self:px(112)
    local w = p.anchor and p.anchor.w or self:px(820)
    for _, it in ipairs(p.items) do
        local tw = L.width(self.f_ui, it.text) + self:px(200)
        if it.detail then tw = math.max(tw, L.width(self.f_small, it.detail) + self:px(200)) end
        w = math.max(w, math.min(tw, self.W - 2 * self.M))
    end
    local title_h = p.title and self:px(96) or 0
    local h = #p.items * row_h + title_h + self:px(20)
    for _, it in ipairs(p.items) do
        if it.detail then h = h + self:px(38) end
    end
    local x = p.anchor and p.anchor.x or math.floor((self.W - w) / 2)
    local y = p.anchor and p.anchor.y or math.floor((self.H - h) / 2)
    x = math.max(self:px(20), math.min(x, self.W - w - self:px(20)))
    y = math.max(self:px(20), math.min(y, self.H - h - self:px(20)))
    -- shade: everything else lighter
    bb:lightenRect(0, 0, self.W, self.H, 0.35)
    bb:paintRoundedRect(x, y, w, h, L.WHITE, self:px(32))
    bb:paintBorder(x, y, w, h, 2, L.FAINT, self:px(32), true)
    self.popup_rect = { x = x, y = y, w = w, h = h }
    local yy = y + self:px(10)
    if p.title then
        D.text(bb, p.title, x + self:px(40), yy + title_h / 2, self.f_small_medium, L.MUTED, "left", w - self:px(80))
        yy = yy + title_h
    end
    for _, it in ipairs(p.items) do
        local rh = row_h + (it.detail and self:px(38) or 0)
        local tx = x + self:px(40)
        if it.icon then
            D.icon_centered(bb, it.icon, tx + self:px(24), yy + (it.detail and rh / 2 - self:px(24) or rh / 2), self:px(46),
                it.danger and L.BLACK or L.TEXT)
            tx = tx + self:px(78)
        end
        local ty = it.detail and (yy + rh / 2 - self:px(24)) or (yy + rh / 2)
        D.text(bb, it.text, tx, ty, it.bold and self.f_ui_medium or self.f_ui,
            it.disabled and L.FAINT or L.TEXT, "left", w - (tx - x) - self:px(100))
        if it.detail then
            D.text(bb, it.detail, tx, yy + rh / 2 + self:px(30), self.f_small, L.MUTED, "left", w - (tx - x) - self:px(100))
        end
        if it.checked then
            D.icon_centered(bb, "check", x + w - self:px(60), yy + rh / 2, self:px(44), L.BLACK)
        end
        if not it.disabled then
            self:hit(x, yy, w, rh, function()
                self.popup = nil
                if it.fn then it.fn() else self:redraw("ui") end
            end)
        end
        yy = yy + rh
    end
end

-- buttons: { { text, fn, primary } }
function App:ask(title, text, buttons)
    self.dialog = { title = title, text = text, buttons = buttons }
    self:redraw("ui")
end

function App:paint_dialog(bb)
    local d = self.dialog
    local w = self.W - 4 * self.M
    local x = 2 * self.M
    local th = Fonts.metrics(self.f_ui_medium)
    local ops, links = {}, {}
    local text_h = 0
    if d.text then
        local small_theme = L.theme(self:px(36), false)
        text_h = L.paragraph(ops, links, { { text = d.text } }, small_theme, 0, 0, w - self:px(96), { color = L.MUTED })
    end
    local bh = self:px(100)
    local h = self:px(60) + th + self:px(24) + text_h + self:px(40) + bh + self:px(40)
    local y = math.floor((self.H - h) / 2)
    bb:lightenRect(0, 0, self.W, self.H, 0.35)
    bb:paintRoundedRect(x, y, w, h, L.WHITE, self:px(36))
    bb:paintBorder(x, y, w, h, 2, L.FAINT, self:px(36), true)
    D.text(bb, d.title, x + self:px(48), y + self:px(60) + th / 2, self.f_ui_medium, L.TEXT, "left", w - self:px(96))
    L.draw(bb, ops, x + self:px(48), y + self:px(60) + th + self:px(24), 0, self.H)
    local by = y + h - bh - self:px(36)
    local n = #d.buttons
    local gap = self:px(20)
    local bw = math.floor((w - self:px(96) - gap * (n - 1)) / n)
    for i, b in ipairs(d.buttons) do
        local bx = x + self:px(48) + (i - 1) * (bw + gap)
        if b.primary then
            bb:paintRoundedRect(bx, by, bw, bh, L.BLACK, math.floor(bh / 2))
            D.text(bb, b.text, bx + bw / 2, by + bh / 2, self.f_ui_medium, L.WHITE, "center", bw - 20)
        else
            bb:paintBorder(bx, by, bw, bh, 2, L.FAINT, math.floor(bh / 2), true)
            D.text(bb, b.text, bx + bw / 2, by + bh / 2, self.f_ui_medium, L.TEXT, "center", bw - 20)
        end
        self:hit(bx, by, bw, bh, function()
            self.dialog = nil
            if b.fn then b.fn() else self:redraw("ui") end
        end)
    end
    self.dialog_rect = { x = x, y = y, w = w, h = h }
end

function App:notice(text, secs)
    self.toast_text = text
    self:redraw("ui")
    UIManager:unschedule(self.toast_off)
    self.toast_off = function()
        self.toast_text = nil
        self:redraw("ui")
    end
    Sleep.schedule(self, secs or 2.5, self.toast_off)
end

function App:paint_toast(bb)
    local tw = math.min(L.width(self.f_ui, self.toast_text), self.W - 4 * self.M)
    local w, h = tw + self:px(80), self:px(96)
    local x = math.floor((self.W - w) / 2)
    local y = self.TOP_H + self:px(30)
    bb:paintRoundedRect(x, y, w, h, L.BLACK, math.floor(h / 2))
    D.text(bb, self.toast_text, self.W / 2, y + h / 2, self.f_ui, L.WHITE, "center", tw)
end

-- ------------------------------------------------------------------ menus

function App:model_menu()
    local items = {
        { text = "GPT-6.2 Sol", detail = "適合日常大多數問題", checked = self.model == "gpt-6.2-sol" and not self.think,
          fn = function() self:choose_model("gpt-6.2-sol", false) end },
        { text = "GPT-6.2 Sol 思考", detail = "想得更久，數學和難題更準", checked = self.model == "gpt-6.2-sol" and self.think,
          fn = function() self:choose_model("gpt-6.2-sol", true) end },
        { text = "GPT-6 Luna", detail = "最快、最省錢", checked = self.model == "gpt-6-luna" and not self.think,
          fn = function() self:choose_model("gpt-6-luna", false) end },
    }
    self:show_popup(items, { x = self.M, y = self.TOP_H - self:px(10), w = self:px(780) }, "模型")
end

function App:choose_model(model, think)
    self.model, self.think, self.model_chosen = model, think, true
    if model ~= self.settings.model then
        self.settings.model = model
        Api.post("/api/settings", { model = model }, function() end)
    end
    self:redraw("ui")
end

function App:plus_menu()
    local c = self.composer
    local items = {
        { icon = "globe", text = "搜尋網頁", checked = self.search, fn = function()
            self.search = not self.search
            self:redraw("ui")
        end },
        { icon = "bulb", text = "思考更久", checked = self.think, fn = function()
            self.think = not self.think
            if self.think and self.model ~= "gpt-6.2-sol" then self.model = "gpt-6.2-sol" end
            self:redraw("ui")
        end },
        { icon = "record", text = "課堂錄音", detail = "用耳機麥克風錄，下課自動整理重點", fn = function() self:start_recording() end },
        { icon = "copy", text = "貼上", disabled = (Device.input.getClipboardText() or "") == "", fn = function()
            self.field:insert(Device.input.getClipboardText() or "")
            self:focus(true)
        end },
        { icon = "keyboard", text = self.hw and "使用螢幕鍵盤" or "連接藍牙鍵盤", fn = function()
            if self.hw then
                self.hw = false
                self.hw_forced_off = true
                self:focus(true)
            else
                self:connect_keyboard()
            end
        end },
    }
    self:show_popup(items, { x = c.x, y = c.y - #items * self:px(112) - self:px(80), w = self:px(760) })
end

function App:message_menu(m)
    local items = {
        { icon = "copy", text = "複製", fn = function() self:copy(m) end },
        { icon = "speaker", text = "朗讀（藍牙耳機）", fn = function() self:speak(m) end },
        { icon = "book", text = "用書本模式讀", fn = function() self:enter_book() end },
    }
    if m.sources and #m.sources > 0 then
        items[#items + 1] = { icon = "link", text = "來源（" .. #m.sources .. "）", fn = function() self:sources_menu(m) end }
    end
    if m.cost and m.cost > 0 then
        items[#items + 1] = { text = string.format("這則花費 US$%.4f", m.cost), disabled = true }
    end
    self:show_popup(items)
end

function App:user_menu(m)
    self:show_popup({
        { icon = "pencil", text = "編輯訊息", fn = function()
            self.edit_of = m.id
            self.field:set_text(m.text or "")
            self:focus(true)
        end },
        { icon = "copy", text = "複製", fn = function() self:copy(m) end },
    })
end

function App:sources_menu(m)
    local items = {}
    for _, s in ipairs(m.sources or {}) do
        items[#items + 1] = { text = s.title and s.title ~= "" and s.title or L.site(s.url), detail = MD.host_of(s.url),
                              fn = function() self:show_url(s.url, s.title) end }
        if #items >= 8 then break end
    end
    self:show_popup(items, nil, "來源 · 點一個用手機掃 QR 開啟")
end

-- A picture of a reply: fetched (or read from the Kobo's copy) and decoded once, then the view lays it out.
function App:load_image(img, w)
    local key = img.id .. "_" .. w
    if CV.imgs[key] then return end
    CV.imgs[key] = { loading = true }
    -- not while the view is being laid out: the answer may come at once from the Kobo's copy
    UIManager:nextTick(function()
        Api.image(img.id, w, function(data, err)
            local entry = { failed = true }
            if data then
                local RenderImage = require("ui/renderimage")
                local ok, bb = pcall(RenderImage.renderImageData, RenderImage, data, #data, false)
                if ok and bb then
                    entry = { bb = bb }
                else
                    logger.warn("ChatGPT: picture decode failed", img.id, bb)
                end
            else
                logger.warn("ChatGPT: picture fetch failed", img.id, err)
            end
            CV.imgs[key] = entry
            if self.closed then return end
            self.cv:relayout()
            self:redraw_messages()
        end)
    end)
end

-- Full screen, with KOReader's viewer (zoom, pan): a copy as wide as the screen, decoded for the viewer, which
-- frees it when closed. The one in the chat stays as it is.
function App:view_image(img)
    if not img.id or self.viewing then return end
    self.viewing = true
    self:focus(false)
    Api.image(img.id, self.W, function(data, err)
        self.viewing = false
        if self.closed then return end
        local bb
        if data then
            local RenderImage = require("ui/renderimage")
            local ok, got = pcall(RenderImage.renderImageData, RenderImage, data, #data, false)
            if ok then bb = got end
        end
        if not bb then return self:notice("圖片打不開：" .. tostring(err or "格式不對"), 3) end
        local ImageViewer = require("ui/widget/imageviewer")
        UIManager:show(ImageViewer:new{
            image = bb, image_disposable = true, fullscreen = true, with_title_bar = false, buttons_visible = true,
        })
    end)
end

function App:show_url(url, title)
    local QRMessage = require("ui/widget/qrmessage")
    UIManager:show(QRMessage:new{ text = url, width = self:px(900), height = self:px(900) })
    App.since_flash = App.FLASH_EVERY - 1 -- the next new screen clears what the QR left
end

function App:copy(m)
    Device.input.setClipboardText(MD.plain(m.text or ""))
    self:notice("已複製")
end

-- the message being read aloud shows a stop button in place of its speaker
function App:set_speaking(m)
    local old = self.speaking_msg
    if old == m then return end
    if old then old.speaking = nil end
    self.speaking_msg = m
    self.speaking = m and m.id or nil
    if m then m.speaking = true end
    self.cv:relayout()
    self:redraw_messages()
end

function App:speak(m)
    if self.speaking == m.id then
        Audio.stop()
        self:set_speaking(nil)
        self:notice("已停止朗讀")
        return
    end
    self:set_speaking(m)
    self:notice("準備朗讀…", 4)
    Api.connect(function(ok)
        if not ok then
            self:set_speaking(nil)
            return self:notice("連不到 Pi")
        end
        if self.speaking_msg ~= m then return end
        Audio.start("tts", m.id, nil, { on_state = function(kind, detail)
            if kind == "running" then
                self:notice("朗讀中", 2)
            elseif kind == "error" then
                if self.speaking_msg == m then self:set_speaking(nil) end
                self:notice(detail or "朗讀失敗", 4)
            elseif kind == "ended" then
                if self.speaking_msg == m then self:set_speaking(nil) end
            end
        end, on_stop = function()
            if self.speaking_msg == m then self:set_speaking(nil) end
        end })
    end)
end

-- ------------------------------------------------------------------ sidebar

function App:open_drawer()
    self:focus(false)
    self.drawer = { scroll = 0 }
    self:load_convs()
    self:redraw("ui")
end

function App:close_drawer()
    self.drawer = nil
    self:redraw("ui")
end

function App:conv_menu(c)
    self:show_popup({
        { icon = "pencil", text = "重新命名", fn = function()
            self:edit_text{ title = "重新命名", text = c.title, on_done = function(t)
                Api.post("/api/conv/rename", { id = c.id, title = t }, function() self:load_convs() end)
                if self.conv.id == c.id then self.conv.title = t end
            end }
        end },
        { icon = "pin", text = c.pinned and "取消釘選" or "釘選", fn = function()
            Api.post("/api/conv/pin", { id = c.id, pinned = not c.pinned }, function() self:load_convs() end)
        end },
        { icon = "trash", text = "刪除", danger = true, fn = function()
            self:ask("刪除交談？", "「" .. (c.title or "") .. "」會從 Pi 上刪除，無法復原。", {
                { text = "取消" },
                { text = "刪除", primary = true, fn = function()
                    Api.post("/api/conv/delete", { id = c.id }, function()
                        Api.cache_drop("conv_" .. c.id)
                        self:load_convs()
                    end)
                    if self.conv.id == c.id then self:new_chat() else self:redraw("ui") end
                end },
            })
        end },
    }, nil, c.title)
end

-- ------------------------------------------------------------------ text editor view (settings, rename, search)

-- opts: title, text, placeholder, multiline, on_done(text), hint
function App:edit_text(opts)
    self.editor = opts
    self.editor.prev_view = self.view ~= "editor" and self.view or "chat"
    self.editor.field = Field.new{ face = self.f_field, line_h = self:px(62), text = opts.text or "",
                                   placeholder = opts.placeholder or "" }
    self.editor.field.show_caret = true
    self.view = "editor"
    self.focused = true
    self.drawer = nil
    self:redraw("full")
end

function App:active_field()
    if self.view == "editor" and self.editor then return self.editor.field end
    return self.field
end

function App:close_editor(save)
    local e = self.editor
    if not e then return end
    self.kb:commit_all()
    self.view = e.prev_view or "chat"
    self.editor = nil
    self.focused = false
    if save and e.on_done then e.on_done(e.field:text()) end
    self:redraw("full")
end

function App:paint_editor(bb)
    local e = self.editor
    local H = self.TOP_H
    D.text(bb, "取消", self.M, H / 2, self.f_ui, L.TEXT, "left")
    self:hit(0, 0, self:px(220), H, function() self:close_editor(false) end)
    D.text(bb, e.title or "", self.W / 2, H / 2, self.f_ui_medium, L.TEXT, "center", self.W - self:px(560))
    local dw = L.width(self.f_ui_medium, "完成") + self:px(64)
    bb:paintRoundedRect(self.W - self.M - dw, H / 2 - self:px(38), dw, self:px(76), L.BLACK, self:px(38))
    D.text(bb, "完成", self.W - self.M - dw / 2, H / 2, self.f_ui_medium, L.WHITE, "center")
    self:hit(self.W - self.M - dw - self:px(30), 0, dw + self:px(60), H, function() self:close_editor(true) end)
    bb:paintRect(0, H - 1, self.W, 1, L.LINE)
    local top = H + self:px(40)
    local bottom = self.H - (self:kb_shown() and self.kb.h or 0) - self:px(30)
    if e.hint then
        local ops, links = {}, {}
        local hh = L.paragraph(ops, links, { { text = e.hint } }, L.theme(self:px(32), false), 0, 0,
            self.W - 2 * self.M, { color = L.MUTED })
        L.draw(bb, ops, self.M, top, 0, self.H)
        top = top + hh + self:px(24)
    end
    local box_h = bottom - top
    bb:paintBorder(self.M - self:px(16), top - self:px(16), self.W - 2 * self.M + self:px(32), box_h + self:px(16), 2,
        L.LINE, self:px(28), true)
    e.field.preedit = self.kb:preedit()
    e.field.show_caret = true
    local inner = self.W - 2 * self.M - self:px(20)
    local lines = e.field:layout(inner)
    local max_lines = math.floor((box_h - self:px(20)) / e.field.line_h)
    local first = math.max(1, math.min(e.field.caret_line - max_lines + 1, lines - max_lines + 1))
    e.field:draw(bb, self.M, top, inner, box_h - self:px(20), first)
    self:hit(self.M - self:px(16), top - self:px(16), self.W - 2 * self.M + self:px(32), box_h, function(_, x, y)
        if x and y then e.field:tap(x, y) end
        self.focused = true
        self:redraw("ui")
    end)
    if self:kb_shown() then
        self.kb:draw(bb, 0, self.H - self.kb.h)
    elseif self.kb:composing() and #self.kb:candidates() > 0 then
        self.kb:draw_strip(bb, 0, self.H - self.kb.bar_h, self.W)
    end
end

-- ------------------------------------------------------------------ input: keyboard (on-screen and hardware)

function App:focus(on)
    self.focused = on
    if not on then self.kb:commit_all() end
    self:redraw("ui")
end

function App:on_kb_text(t)
    self:active_field():insert(t)
end

function App:on_kb_key(k)
    local f = self:active_field()
    if k == "backspace" then
        f:backspace()
    elseif k == "enter" then
        if self.view == "editor" then
            if self.editor.multiline then f:insert("\n") else return self:close_editor(true) end
        else
            f:insert("\n")
        end
    elseif k == "hide" then
        self.focused = false
        self:redraw("ui")
        return
    end
    self:redraw_input()
end

function App:submit()
    self.kb:commit_all()
    local text = self.field:text()
    if text:match("^%s*$") then return end
    self.field:set_text("")
    self.focused = self.hw and self.focused
    self:send(text)
end

-- Repaints the composer and the keyboard only (typing), or the editor.
function App:redraw_input()
    if self.view == "editor" then return self:redraw("ui") end
    local c = self:composer_rect()
    local old = self.last_composer_y
    self.last_composer_y = c.y
    if old and old ~= c.y then
        -- the composer grew or shrank: the message area moves too
        return self:redraw("ui")
    end
    -- the composer, and the candidate strip a hardware keyboard shows over it
    local y = c.y - self.kb.bar_h - self:px(24)
    self:redraw("ui", Geom:new{ x = 0, y = y, w = self.W, h = self.H - y })
end

function App:onKeyPress(key)
    -- the first keys go to KOReader's log (and with it to /api/diag): shows whether a keyboard's keys arrive
    self.keys_logged = (self.keys_logged or 0) + 1
    if self.keys_logged <= 6 then logger.info("ChatGPT: key", tostring(key.key), "view", self.view) end
    if self.view == "voice" then
        if key.Back or key.key == "Press" or key.key == " " then self:end_live() end
        return true
    end
    -- the Sage's page buttons scroll / turn pages
    local name = key.key
    if name == "RPgFwd" or name == "LPgFwd" or name == "RPgBack" or name == "LPgBack" then
        local dir = (name == "RPgFwd" or name == "LPgFwd") and 1 or -1
        return self:page(dir)
    end
    -- any typing key means a hardware keyboard is here
    if not self.hw and not self.hw_forced_off and name ~= "Power" then
        self.hw = true
        self.hw_note = nil
        self:redraw("ui")
    end
    if name == "ShiftL" or name == "ShiftR" then
        -- Shift alone (pressed and released) switches 中/英, as on Taiwanese keyboards
        self.shift_held, self.shift_alone = true, true
        return true
    end
    self.shift_alone = false
    if name == "LCtrl" or name == "LAlt" or name == "RAlt" then
        if name == "LCtrl" then self.ctrl_held = true end
        return true
    end
    if name == "CapsLock" then
        self.caps = not self.caps
        return true
    end
    if self.popup or self.dialog then
        if key.Back then
            self.popup, self.dialog = nil, nil
            self:redraw("ui")
        end
        return true
    end
    if self.view == "book" then return require("chatgpt/ui/book").key(self, key) end
    if self.view == "page" and not self.focused then
        if key.Back then require("chatgpt/ui/pages").back(self) end
        return true
    end
    if not self.focused and self.view == "chat" then
        self.focused = true
    end
    local kb = self.kb
    local f = self:active_field()
    if key.Back then
        if self.view == "editor" then return self:close_editor(false) or true end
        if self.drawer then self:close_drawer() return true end
        if kb:composing() and kb:hw_unselect() then self:redraw_input() return true end
        if kb:composing() then kb.ime:reset() kb:changed() self:redraw_input() return true end
        self:focus(false)
        return true
    end
    local mods = {}
    for k, v in pairs(key.modifiers or {}) do mods[k] = v end
    if self.shift_held then mods.Shift = true end
    if self.ctrl_held then mods.Ctrl = true end
    if mods.Ctrl and (name == "V" or name == "v") then
        f:insert(Device.input.getClipboardText() or "")
        self:redraw_input()
        return true
    end
    if mods.Ctrl and name == " " then
        kb:toggle_lang()
        App.set_setting("input", kb.base_mode)
        self:redraw_input()
        return true
    end
    if name == "Backspace" then
        kb:backspace()
    elseif name == "Del" then
        f:delete_forward()
        self:redraw_input()
    elseif name == "Press" then
        if mods.Shift then
            kb:commit_all()
            f:insert("\n")
            self:redraw_input()
        elseif kb:composing() then
            kb:commit_all()
            self:redraw_input()
        elseif self.view == "editor" then
            if self.editor.multiline and not mods.Ctrl then f:insert("\n") self:redraw_input() else self:close_editor(true) end
        else
            self:submit()
        end
    elseif name == "Left" or name == "Right" then
        if kb:composing() then
            kb:hw_page(name == "Left" and -1 or 1)
        else
            f:move(name == "Left" and -1 or 1)
        end
        self:redraw_input()
    elseif name == "Up" or name == "Down" then
        if kb:composing() then
            kb:hw_page(name == "Up" and -1 or 1)
            self:redraw_input()
        else
            self:page(name == "Down" and 1 or -1)
        end
    elseif name == "Home" then
        f:home()
        self:redraw_input()
    elseif name == "End" then
        f:finish()
        self:redraw_input()
    elseif name == "Tab" then
        kb:toggle_lang()
        App.set_setting("input", kb.base_mode)
        self:redraw_input()
    else
        if mods.Ctrl then return true end
        local ch, shift = Hw.char(key, self.caps, self.shift_held)
        if not ch then return true end
        -- while choosing (an arrow opened the numbered list), digits 1–9 pick; otherwise they are 注音 keys
        if kb:composing() and kb.selecting and ch:match("^[1-9]$") then
            kb:hw_select(tonumber(ch))
        elseif kb:composing() and kb.selecting and ch == " " then
            kb:hw_select(1)
        else
            if kb.selecting then kb.selecting = false kb.cand_offset = 0 end
            kb:hw_char(ch, shift)
        end
    end
    self:redraw_input()
    return true
end

function App:onKeyRelease(key)
    if key.key == "LCtrl" then self.ctrl_held = false end
    if key.key == "ShiftL" or key.key == "ShiftR" then
        self.shift_held = false
        if self.shift_alone and (self.view == "chat" or self.view == "editor" or self.view == "book") then
            self.shift_alone = false
            self.kb:toggle_lang()
            App.set_setting("input", self.kb.base_mode)
            self:notice(self.kb.base_mode == "zhuyin" and "注音" or "英文", 1)
        end
    end
    return true
end

function App:onKeyRepeat(key)
    if key.key == "Backspace" then
        self.kb:backspace()
        self:redraw_input()
    end
    return true
end

function App:connect_keyboard()
    self:notice("連接藍牙鍵盤中…（約 20 秒）", 20)
    Audio.bt("keyboards", function(ok, out)
        local msg = out and out:match("msg: ([^\n]+)")
        local tries = 0
        local function look()
            tries = tries + 1
            if Hw.refresh(tries == 1) > 0 then
                self.hw, self.hw_forced_off = true, false
                self:notice("鍵盤已連上：" .. table.concat(Hw.names(), "、") .. "。點輸入框就能打字", 5)
                -- what was opened goes to the Pi too: if typing still does nothing, it shows why
                Audio.diag("keyboard-ok", out)
                return
            end
            if tries < 10 then return UIManager:scheduleIn(1.5, look) end
            if (Hw.seen or 0) > 0 and Hw.last_error then
                msg = "鍵盤連上了，但 KOReader 打不開它（" .. Hw.last_error .. "）"
            end
            self:notice(msg or "沒有找到鍵盤：先按鍵盤任一鍵喚醒它，再試一次", 6)
            Audio.diag("keyboard", out)
        end
        look()
    end, 90)
end

-- Bluetooth keyboards come and go without KOReader's hotplug events (those are for USB), so every 3 s a look at
-- /proc/bus/input/devices: a keyboard turned on is opened and the screen keyboard hides; turned off, the screen
-- keyboard comes back. (12/15: turning the hereu off left the screen keyboard hidden.)
function App:watch_keyboard()
    if self.closed then return end
    local n = Hw.refresh()
    if n > 0 and not self.hw and not self.hw_forced_off then
        self.hw = true
        self:notice("鍵盤已連上：" .. table.concat(Hw.names(), "、"), 3)
        self:redraw("ui")
    elseif n == 0 and self.hw then
        self.hw = false
        self.hw_forced_off = false
        self:notice("鍵盤已中斷，換回螢幕鍵盤", 3)
        self:redraw("ui")
    end
    UIManager:scheduleIn(3, self.kbd_watch_fn)
end

function App:onEvdevInputInsert()
    UIManager:scheduleIn(1, function()
        if Hw.refresh() > 0 and not self.hw then
            self.hw = true
            self.hw_forced_off = false
            self:notice("偵測到鍵盤，已隱藏螢幕鍵盤")
        end
    end)
end

function App:onEvdevInputRemove(path)
    UIManager:scheduleIn(1, function()
        if path then Hw.forget(path) end
        if Hw.refresh() == 0 and self.hw then
            self.hw = false
            self:notice("鍵盤已中斷")
        end
    end)
end

-- ------------------------------------------------------------------ gestures

function App:press(hit, x, y)
    self.pressed = hit
    local region = Geom:new{ x = hit.x, y = hit.y, w = hit.w, h = hit.h }
    UIManager:setDirty(self, function() return Refresh.settle("fast"), region end)
    UIManager:forceRePaint()
    self.pressed = nil
    hit.fn(hit, x, y)
end

function App:onTap(_, ges)
    local x, y = ges.pos.x, ges.pos.y
    -- the keyboard takes its taps first (no flash, it redraws itself)
    if (self.view == "chat" or self.view == "editor") and self:kb_shown() and not self.popup and not self.dialog
            and not self.drawer and y >= self.H - self.kb.h then
        if self.kb:tap(x, y) then
            self:redraw_input()
            return true
        end
    end
    for i = #self.hits, 1, -1 do
        local hit = self.hits[i]
        if x >= hit.x and x < hit.x + hit.w and y >= hit.y and y < hit.y + hit.h then
            self:press(hit, x, y)
            return true
        end
    end
    if self.popup then
        self.popup = nil
        self:redraw("ui")
        return true
    end
    if self.dialog then return true end
    if self.drawer then
        self:close_drawer()
        return true
    end
    if self.view == "book" then return require("chatgpt/ui/book").tap(self, x, y) end
    if self.view == "chat" and self.msg_area and y >= self.msg_area.top and y < self.msg_area.top + self.msg_area.h then
        local h = self.cv:hit(x, y)
        if h then
            if h.url then
                self:show_url(h.url, h.title)
            elseif h.act then
                self:message_action(h)
            elseif self.focused and not self.hw then
                self:focus(false)
            end
        elseif self.focused and not self.hw then
            self:focus(false)
        end
        return true
    end
    return true
end

function App:message_action(h)
    local m = h.msg
    local rect = self.cv:rect_of(h)
    if rect then
        self.pressed = rect
        UIManager:setDirty(self, function() return Refresh.settle("fast"), Geom:new(rect) end)
        UIManager:forceRePaint()
        self.pressed = nil
    end
    if h.act == "copy" then
        self:copy(m)
    elseif h.act == "speak" then
        self:speak(m)
    elseif h.act == "regenerate" then
        self:send("", { regenerate = true })
    elseif h.act == "more" then
        self:message_menu(m)
    elseif h.act == "sources" then
        self:sources_menu(m)
    elseif h.act == "retry" then
        if m.retry then
            -- the send never reached the Pi: drop the failed pair and send again
            local msgs = self.conv.messages
            while #msgs > 0 and (msgs[#msgs].id == "local-a" or msgs[#msgs].id == "local-u") do table.remove(msgs) end
            self:send(m.retry.text, m.retry.opts)
        else
            self:send("", { regenerate = true })
        end
    elseif h.act == "image" then
        self:view_image(h.img)
    elseif h.act == "image_retry" then
        local w = self.cv:img_size(h.img)
        CV.imgs[h.img.id .. "_" .. w] = nil
        self.cv:relayout()
        self:redraw_messages()
    elseif h.act == "transcript" then
        m.expanded = not m.expanded
        self.cv:relayout()
        self:redraw("ui")
    elseif h.act == "user" then
        self:user_menu(m)
    end
end

function App:onHold(_, ges)
    local x, y = ges.pos.x, ges.pos.y
    for i = #self.hits, 1, -1 do
        local hit = self.hits[i]
        if hit.hold and x >= hit.x and x < hit.x + hit.w and y >= hit.y and y < hit.y + hit.h then
            hit.hold()
            return true
        end
    end
    if self.view == "chat" and not self.drawer and not self.popup and self.msg_area and y >= self.msg_area.top
            and y < self.msg_area.top + self.msg_area.h then
        local h = self.cv:hit(x, y)
        if h and h.msg then
            if h.msg.role == "user" then self:user_menu(h.msg) else self:message_menu(h.msg) end
            return true
        end
    end
    -- anywhere else: a flash against ghosting, when the user asks for it
    self:redraw("flash")
    return true
end

function App:onSwipe(_, ges)
    local dir = ges.direction
    if self.popup or self.dialog then return true end
    if self.view == "book" then return require("chatgpt/ui/book").swipe(self, dir) end
    if self.drawer then
        if dir == "west" then return self:close_drawer() or true end
        return require("chatgpt/ui/drawer").swipe(self, dir)
    end
    if self.view == "page" then return require("chatgpt/ui/pages").swipe(self, dir) end
    if dir == "north" then
        self:page(1)
    elseif dir == "south" then
        self:page(-1)
    elseif dir == "east" and self.view == "chat" then
        self:open_drawer()
    end
    return true
end

-- Two fingers anywhere: book mode on/off (the quick way to hide the chat).
function App:onTwoFingerTap()
    if self.view == "book" then
        require("chatgpt/ui/book").leave(self)
    elseif self.view == "chat" then
        self:enter_book()
    end
    return true
end

function App:page(dir)
    if self.view == "book" then return require("chatgpt/ui/book").turn(self, dir) end
    if self.drawer then return require("chatgpt/ui/drawer").swipe(self, dir > 0 and "north" or "south") end
    if self.view == "page" then return require("chatgpt/ui/pages").swipe(self, dir > 0 and "north" or "south") end
    if self.view == "chat" and self.cv:page(dir) then
        self:redraw_messages(false, true)
    end
    return true
end

-- ------------------------------------------------------------------ refresh

-- E-ink refresh, the way KOReader's own keyboard and menus do it: nothing flashes on its own while typing, while a
-- reply streams, or when the screen changes (another conversation, a settings page, a menu): those are updates
-- without a flash. The ghosting they leave is cleared by one flash after FLASH_EVERY new screens, and the book's
-- page turns flash every BOOK_FLASH_EVERY pages, like KOReader's reader. "flash" flashes now (first paint, a long
-- press on empty space). (12/15: every switch, and every two or three typed characters, flashed the screen black.)
App.FLASH_EVERY = 40
App.BOOK_FLASH_EVERY = 12
App.since_flash = 0
App.pages_since_flash = 0

function App:redraw(mode, region)
    if self.closed then return end
    Sleep.dirty(self, function()
        local m = mode
        if mode == "flash" then
            App.since_flash, App.pages_since_flash = 0, 0
            m = "full"
        elseif mode == "page" then
            App.pages_since_flash = App.pages_since_flash + 1
            if App.pages_since_flash >= App.BOOK_FLASH_EVERY then
                App.since_flash, App.pages_since_flash = 0, 0
                m = "full"
            else
                m = "ui"
            end
        elseif region or (mode ~= "ui" and mode ~= "full") then
            if m == "full" then m = "ui" end
        else
            if mode == "full" then App.since_flash = App.since_flash + 1 end
            if mode == "full" and App.since_flash >= App.FLASH_EVERY then
                App.since_flash, App.pages_since_flash = 0, 0
                m = "full"
            else
                m = "ui"
            end
        end
        return Refresh.settle(m), region
    end)
end

-- Only the message area (a streaming reply, a page turn). final: the reply is done (a cleaner refresh).
function App:redraw_messages(final, turned)
    if self.view ~= "chat" or self.drawer or self.popup or self.dialog then
        if self.view == "book" then return self:redraw("ui") end
        return
    end
    local top, vh = self:view_rect()
    local region = Geom:new{ x = 0, y = top, w = self.W, h = vh + self:px(8) }
    if final then
        -- the stop button turns back into the voice button as well
        return self:redraw("ui")
    end
    self:redraw(turned and "ui" or "ui", region)
end

-- ------------------------------------------------------------------ voice (Live, dictation, class recording)

function App:start_live()
    if self:streaming_msg() then return self:notice("回答中…先按停止") end
    self:focus(false)
    local V = require("chatgpt/ui/voice")
    V.start(self)
end

function App:end_live()
    require("chatgpt/ui/voice").stop(self)
end

function App:start_dictation()
    if self.dictation then return end
    self.kb:commit_all()
    self.dictation = { phase = "starting" }
    self:redraw("ui")
    Awake.set(true, "voice")
    Api.post("/api/live/start", { mode = "dictate", rate = 16000 }, function(ok, data)
        if not ok then
            self.dictation = nil
            Awake.set(false, "voice")
            return self:notice(data or "無法開始", 4)
        end
        local d = self.dictation
        if not d then return end
        d.sid = data.sid
        d.audio = Audio.start("run", data.sid, "dictate", { port = data.port, on_state = function(kind, detail)
            if kind == "running" then
                d.phase, d.started = "listening", os.time()
                self:redraw_input()
                self:dictation_tick()
            elseif kind == "error" then
                if self.dictation == d then
                    self.dictation = nil
                    Awake.set(false, "voice")
                    Api.post("/api/live/stop", { sid = d.sid }, function() end)
                    self:notice(detail or "耳機麥克風沒有接上", 5)
                    self:redraw("ui")
                end
            end
        end })
        d.follow = Api.follow(data.sid, { on_event = function(ev)
            if ev.t == "state" and ev.s == "transcribing" then
                d.phase = "transcribing"
                self:redraw_input()
            elseif ev.t == "text" then
                if self.dictation == d and not d.cancelled then
                    if ev.s and ev.s ~= "" then
                        self.field:insert(ev.s)
                    else
                        self:notice("沒有聽到聲音")
                    end
                end
                self.dictation = nil
                Awake.set(false, "voice")
                Audio.stop()
                self.focused = true
                self:redraw("ui")
            elseif ev.t == "error" then
                self.dictation = nil
                Awake.set(false, "voice")
                Audio.stop()
                self:notice(ev.s or "聽寫失敗", 4)
                self:redraw("ui")
            end
        end })
    end)
end

function App:dictation_tick()
    UIManager:unschedule(self.dict_tick)
    self.dict_tick = function()
        local d = self.dictation
        if not d or d.phase ~= "listening" then return end
        self:redraw_input()
        Sleep.schedule(self, 1, self.dict_tick)
    end
    Sleep.schedule(self, 1, self.dict_tick)
end

function App:stop_dictation(keep)
    local d = self.dictation
    if not d then return end
    if not keep then
        d.cancelled = true
        self.dictation = nil
        Awake.set(false, "voice")
        Audio.stop()
        if d.follow then d.follow:stop() end
        if d.sid then Api.post("/api/live/stop", { sid = d.sid }, function() end) end
        self:redraw("ui")
        return
    end
    if not d.sid then return end
    d.phase = "transcribing"
    -- closing the session on the Pi ends the recording there; the text comes back on the stream
    Api.post("/api/live/stop", { sid = d.sid }, function() end)
    -- and the earbuds' call ends now, not when the text is back: while it is on, Bluetooth takes the WiFi's air
    -- time (one chip) and the stop and the text crawl (12/15: "轉文字好久"). 0.4 s keeps the last syllable.
    UIManager:scheduleIn(0.4, function()
        if d.audio and not d.cancelled then Audio.stop() end
    end)
    self:redraw_input()
end

function App:start_recording()
    if self.recording then return end
    self.recording = { phase = "starting", seconds = 0 }
    self:redraw("ui")
    Awake.set(true, "rec")
    Api.post("/api/live/start", { mode = "rec", rate = 16000 }, function(ok, data)
        if not ok then
            self.recording = nil
            Awake.set(false, "rec")
            return self:notice(data or "無法開始錄音", 4)
        end
        local r = self.recording
        r.sid = data.sid
        r.audio = Audio.start("run", data.sid, "rec", { port = data.port, on_state = function(kind, detail)
            if kind == "running" then
                r.phase, r.started = "recording", os.time()
                self:redraw("ui")
                self:rec_tick()
            elseif kind == "error" and self.recording == r then
                self.recording = nil
                Awake.set(false, "rec")
                Api.post("/api/live/stop", { sid = r.sid }, function() end)
                self:notice(detail or "耳機麥克風沒有接上", 5)
                self:redraw("ui")
            end
        end })
        r.follow = Api.follow(data.sid, { on_event = function(ev)
            if ev.t == "rec" then
                r.seconds = ev.seconds or r.seconds
            elseif ev.t == "rec_done" then
                self.recording = nil
                Awake.set(false, "rec")
                Audio.stop()
                self:notice("錄音完成，整理重點中…（側欄可以看進度）", 5)
                self:load_convs()
                if ev.conv then self:open_conv(ev.conv) end
            elseif ev.t == "error" then
                self.recording = nil
                Awake.set(false, "rec")
                Audio.stop()
                self:notice(ev.s or "錄音失敗", 5)
                self:redraw("ui")
            end
        end })
    end)
end

function App:rec_tick()
    UIManager:unschedule(self.rec_tick_fn)
    self.rec_tick_fn = function()
        local r = self.recording
        if not r or r.phase ~= "recording" then return end
        r.seconds = os.time() - r.started
        if self.view == "chat" and not self.drawer and not self.popup then
            self:redraw("ui", Geom:new{ x = 0, y = self.TOP_H, w = self.W, h = self:px(96) })
        end
        Sleep.schedule(self, 60, self.rec_tick_fn)
    end
    Sleep.schedule(self, 60, self.rec_tick_fn)
end

function App:stop_recording()
    local r = self.recording
    if not r then return end
    self:ask("結束課堂錄音？", "錄音會送到 Pi 轉成逐字稿，再整理成重點筆記。", {
        { text = "繼續錄" },
        { text = "結束並整理", primary = true, fn = function()
            r.phase = "stopping"
            if r.sid then Api.post("/api/live/stop", { sid = r.sid }, function() end) end
            self:redraw("ui")
        end },
    })
end

-- ------------------------------------------------------------------ book mode

function App:enter_book()
    self:focus(false)
    self.drawer, self.popup, self.dialog = nil, nil, nil
    require("chatgpt/ui/book").enter(self)
end

-- ------------------------------------------------------------------ lifecycle

function App:onShow()
    self:redraw("flash")
    return true
end

App.onSetRotationMode = Portrait.ignore_rotation

function App:onSuspend()
    -- a live conversation cannot go on while the Kobo sleeps
    if self.view == "voice" then self:end_live() end
    if self.dictation then self:stop_dictation(false) end
end

function App:onResume()
    local m = self:streaming_msg()
    if m and not self.follow and m.id and not m.id:match("^local") then
        self:follow_reply(m, 0)
    end
end

function App:onClose(arg)
    if not (arg and arg.keep_screensaver) then
        UIManager:close(self)
    end
end

function App:quit()
    UIManager:close(self)
end

function App:onCloseWidget()
    self.closed = true
    UIManager:unschedule(self.kbd_watch_fn)
    self:stop_follow()
    Audio.stop()
    if self.recording and self.recording.sid then
        Api.post("/api/live/stop", { sid = self.recording.sid }, function() end)
    end
    if self.live and self.live.sid then
        Api.post("/api/live/stop", { sid = self.live.sid }, function() end)
    end
    Awake.set(false, "reply")
    Awake.set(false, "voice")
    Awake.set(false, "rec")
    if self.kb then self.kb:free() end
    Hw.release()
    Portrait.close(self)
    UIManager:setDirty(nil, "full")
end

return App
