-- Settings and lists, laid out like the ChatGPT app's settings: a title with a back arrow, rows in white groups
-- on a light gray ground, pages turned by swiping when they do not fit. A page is a function returning rows:
--   { section = "title" }                                   a group's heading
--   { text, detail, value, icon, fn, hold, danger }         a row (fn: tap; a chevron when it opens a page)
--   { toggle = true, text, detail, on, fn }                 a switch
--   { note = "text" }                                       a paragraph on the ground
--   { qr = "url", size }                                    a QR code to scan with the phone
--   { button = "text", fn, primary }                        a wide pill button
local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local UIManager = require("ui/uimanager")

local Api = require("chatgpt/api")
local Audio = require("chatgpt/audio")
local D = require("chatgpt/ui/draw")
local Fonts = require("chatgpt/fonts")
local Hw = require("chatgpt/hwkbd")
local L = require("chatgpt/layout")

local Pages = {}
local GROUND = Blitbuffer.Color8(0xF3)

local PERSONALITY_DETAIL = {
    default = "ChatGPT 原本的樣子", professional = "精確、專業", friendly = "溫暖、好聊", candid = "直接、會給意見",
    quirky = "有趣、有想像力", efficient = "簡潔、不廢話", cynical = "毒舌但有用", nerdy = "熱愛知識、愛解釋",
}
local VOICE_DETAIL = {
    marin = "清亮自然（預設）", pearl = "溫和", quartz = "沉穩", ripple = "輕快", halo = "柔和", vesper = "低沉",
    willow = "輕柔", stone = "厚實", gleam = "明亮", meridian = "平穩", beacon = "有精神", delta = "俐落",
    cinder = "沙啞",
}

local function cap(s)
    return (s or ""):sub(1, 1):upper() .. (s or ""):sub(2)
end

local function phone_url(tab)
    return string.format("http://%s:%d/?t=%s#%s", Api.host or "192.168.1.20", Api.port, Api.token(), tab or "mem")
end

-- ------------------------------------------------------------------ navigation

function Pages.open(app, name, arg)
    app.pages[#app.pages + 1] = { name = name, arg = arg, sheet = 1 }
    app.view = "page"
    app:redraw("full")
end

function Pages.back(app)
    table.remove(app.pages)
    if #app.pages == 0 then
        app.view = "chat"
    end
    app:redraw("full")
end

-- Back to the named page further down the stack (or one step if it is not there).
function Pages.back_to(app, name)
    for i = #app.pages, 1, -1 do
        if app.pages[i].name == name then
            for _ = #app.pages, i + 1, -1 do table.remove(app.pages) end
            app.view = "page"
            return app:redraw("full")
        end
    end
    Pages.back(app)
end

function Pages.reload(app)
    app:redraw("ui")
end

-- a settings value saved on the Pi
local function save(app, key, value, after)
    app.settings[key] = value
    local body = {}
    body[key] = value
    Api.post("/api/settings", body, function(ok, data)
        if ok and type(data) == "table" then
            for k, v in pairs(data) do app.settings[k] = v end
        elseif not ok then
            app:notice(data or "沒有存到 Pi")
        end
        if after then after() end
        Pages.reload(app)
    end)
    Pages.reload(app)
end

local function edit(app, key, title, hint, multiline)
    app:edit_text{ title = title, text = app.settings[key] or "", hint = hint, multiline = multiline,
        on_done = function(t) save(app, key, t) end }
end

local function choose(app, title, options, current, fn)
    local items = {}
    for _, o in ipairs(options) do
        items[#items + 1] = { text = o.text, detail = o.detail, checked = o.value == current, fn = function()
            fn(o.value)
        end }
    end
    app:show_popup(items, nil, title)
end

-- ------------------------------------------------------------------ the pages

local P = {}

function P.settings(app)
    local s = app.settings
    local mem_n = app.state.memory_count or 0
    return {
        title = "設定",
        rows = {
            { section = "帳號" },
            { icon = "user", text = "暱稱", value = (s.nickname ~= "" and s.nickname) or "未設定",
              fn = function() edit(app, "nickname", "ChatGPT 該怎麼稱呼你？") end },
            { section = "ChatGPT" },
            { icon = "sparkle", text = "個人化", detail = "回答風格、自訂指示、關於你", fn = function() Pages.open(app, "personal") end },
            { icon = "notes", text = "記憶", value = mem_n .. " 則", fn = function() Pages.open(app, "memory") end },
            { icon = "bulb", text = "預設模型", value = (s.model == "gpt-6-luna") and "6 Luna" or "6.2 Sol",
              fn = function()
                  choose(app, "預設模型", {
                      { value = "gpt-6.2-sol", text = "GPT-6.2 Sol", detail = "日常大多數問題（每百萬字元輸出約 US$10）" },
                      { value = "gpt-6-luna", text = "GPT-6 Luna", detail = "最快最省（約 Sol 的二十分之一）" },
                  }, s.model, function(v)
                      app.model = v
                      save(app, "model", v)
                  end)
              end },
            { section = "語音與輸入" },
            { icon = "headphones", text = "語音", detail = "ChatGPT Live、聲音、耳機", fn = function() Pages.open(app, "voice") end },
            { icon = "keyboard", text = "鍵盤", value = (app.hw and "已連接實體鍵盤" or "螢幕鍵盤"),
              fn = function() Pages.open(app, "keyboard") end },
            { section = "閱讀" },
            { icon = "book", text = "書本模式", detail = "把對話排成書頁，雙指輕點切換", fn = function() Pages.open(app, "book") end },
            { icon = "eye", text = "文字大小", value = ({ small = "小", medium = "中", large = "大" })[app.setting("text_size", "medium")],
              fn = function()
                  choose(app, "文字大小", {
                      { value = "small", text = "小" }, { value = "medium", text = "中" }, { value = "large", text = "大" },
                  }, app.setting("text_size", "medium"), function(v)
                      app.set_setting("text_size", v)
                      app:build_theme()
                      app:redraw("full")
                  end)
              end },
            { section = "其他" },
            { icon = "record", text = "課堂錄音", detail = "用藍牙麥克風（DJI Mic 3 或耳機）錄，Pi 整理成筆記", fn = function() Pages.open(app, "classes") end },
            { icon = "globe", text = "用量與花費", value = string.format("今天 US$%.2f", app.state.usage_today or 0),
              fn = function() Pages.open(app, "usage") end },
            { icon = "link", text = "連線", value = Api.host or "未連線", fn = function() Pages.open(app, "connection") end },
            { icon = "settings", text = "關於", fn = function() Pages.open(app, "about") end },
            { button = "離開 ChatGPT", fn = function() app:quit() end },
        },
    }
end

function P.personal(app)
    local s = app.settings
    local pers = app.state.personalities or { { id = "default", name = "預設" } }
    local cur = s.personality or "default"
    local cur_name = "預設"
    for _, p in ipairs(pers) do if p.id == cur then cur_name = p.name end end
    local verb = s.verbosity or 4
    return {
        title = "個人化",
        rows = {
            { section = "回答風格" },
            { text = "個性", value = cur_name, fn = function()
                local opts = {}
                for _, p in ipairs(pers) do
                    opts[#opts + 1] = { value = p.id, text = p.name, detail = PERSONALITY_DETAIL[p.id] }
                end
                choose(app, "ChatGPT 的個性", opts, cur, function(v) save(app, "personality", v) end)
            end },
            { text = "回答長度", value = verb <= 2 and "簡短" or (verb >= 7 and "詳細" or "適中"), fn = function()
                choose(app, "回答長度", {
                    { value = 2, text = "簡短", detail = "重點就好" },
                    { value = 4, text = "適中", detail = "ChatGPT 預設" },
                    { value = 7, text = "詳細", detail = "多解釋、多舉例" },
                }, verb <= 2 and 2 or (verb >= 7 and 7 or 4), function(v) save(app, "verbosity", v) end)
            end },
            { section = "自訂指示" },
            { toggle = true, text = "啟用自訂指示", detail = "新的對話會用到下面的內容", on = s.custom_enabled ~= false,
              fn = function() save(app, "custom_enabled", not (s.custom_enabled ~= false)) end },
            { text = "職業", value = (s.occupation ~= "" and s.occupation) or "未填",
              fn = function() edit(app, "occupation", "你的職業", "例如：國三學生") end },
            { text = "ChatGPT 該有什麼特質？", detail = (s.traits ~= "" and s.traits) or "例如：用台灣用語、先講結論",
              fn = function() edit(app, "traits", "ChatGPT 該有什麼特質？", "說話方式、語氣、格式偏好都可以寫。", true) end },
            { text = "關於你的更多資訊", detail = (s.about ~= "" and s.about) or "興趣、目標、正在準備的考試…",
              fn = function() edit(app, "about", "關於你的更多資訊", "ChatGPT 回答時會參考這些。", true) end },
        },
    }
end

function P.memory(app)
    local rows = {
        { toggle = true, text = "參考已儲存的記憶", detail = "ChatGPT 會在回答時用到記憶，也會在聊天中自己記下重要的事",
          on = app.settings.memory_enabled ~= false,
          fn = function() save(app, "memory_enabled", not (app.settings.memory_enabled ~= false)) end },
        { icon = "plus", text = "新增記憶", fn = function()
            app:edit_text{ title = "新增記憶", placeholder = "例如：我是國三學生，下學期要考會考", on_done = function(t)
                if t:match("^%s*$") then return end
                Api.post("/api/memory/add", { text = t }, function(ok, data)
                    app:notice(ok and "已記住" or (data or "失敗"))
                    Pages.load_memory(app)
                end)
            end }
        end },
        { icon = "sparkle", text = "從 Gemini 匯入", detail = "把 Gemini 記得的你搬過來", fn = function() Pages.open(app, "gemini") end },
    }
    local items = app.memory_items
    if not items then
        Pages.load_memory(app)
        rows[#rows + 1] = { note = "讀取中…" }
    else
        rows[#rows + 1] = { section = "已儲存的記憶（" .. #items .. "）" }
        if #items == 0 then rows[#rows + 1] = { note = "還沒有記憶。聊天時說「記住…」，或從 Gemini 匯入。" } end
        for _, m in ipairs(items) do
            rows[#rows + 1] = { text = m.text, wrap = true, detail = (m.source and m.source ~= "chat" and m.source ~= "manual")
                and ("來自 " .. cap(m.source)) or nil,
                fn = function()
                    app:show_popup({
                        { icon = "pencil", text = "編輯", fn = function()
                            app:edit_text{ title = "編輯記憶", text = m.text, multiline = true, on_done = function(t)
                                Api.post("/api/memory/edit", { id = m.id, text = t }, function() Pages.load_memory(app) end)
                            end }
                        end },
                        { icon = "trash", text = "刪除", fn = function()
                            Api.post("/api/memory/delete", { id = m.id }, function() Pages.load_memory(app) end)
                        end },
                    }, nil, m.text)
                end }
        end
        if #items > 0 then
            rows[#rows + 1] = { button = "全部清除", danger = true, fn = function()
                app:ask("清除所有記憶？", "ChatGPT 會忘記全部 " .. #items .. " 則記憶，無法復原。", {
                    { text = "取消" },
                    { text = "全部清除", primary = true, fn = function()
                        Api.post("/api/memory/clear", {}, function() Pages.load_memory(app) end)
                    end },
                })
            end }
        end
    end
    return { title = "記憶", rows = rows }
end

function Pages.load_memory(app)
    Api.get("/api/memory", function(ok, data)
        if ok then
            app.memory_items = data.items or {}
            app.settings.memory_enabled = data.enabled
            app.state.memory_count = #app.memory_items
        end
        Pages.reload(app)
    end)
end

local GEMINI_PROMPT = "請完整列出你目前記得關於我的所有資訊，包括「已儲存的資訊」裡的每一則，以及你從過去對話中知道的我的偏好、身分、興趣、目標、習慣。每一則一行，用繁體中文，不要省略。"

function P.gemini(app)
    return {
        title = "從 Gemini 匯入",
        rows = {
            { note = "1. 在 Gemini（電腦或任何裝置）問這句：\n「" .. GEMINI_PROMPT .. "」" },
            { icon = "pencil", text = "2. 在這裡貼上或打出 Gemini 的回答", fn = function()
                app:edit_text{ title = "Gemini 的回答", multiline = true, placeholder = "貼上或輸入…",
                    hint = "可以用 Ctrl+V 貼上 Kobo 剪貼簿的內容。", on_done = function(t)
                        if t:match("^%s*$") then return end
                        app:notice("整理中…", 20)
                        Api.post("/api/memory/import/preview", { text = t, source = "Gemini" }, function(ok, data)
                            if not ok then return app:notice(data or "整理失敗", 4) end
                            app.import_items = {}
                            for _, line in ipairs(data.items or {}) do
                                app.import_items[#app.import_items + 1] = { text = line, on = true }
                            end
                            app:notice("整理好了，勾選後匯入", 2)
                            Pages.open(app, "import")
                        end, { timeout = 60 })
                    end }
            end },
        },
    }
end

function P.import(app)
    local rows = { { note = "勾選要匯入的記憶（點一下切換）。" } }
    for _, it in ipairs(app.import_items or {}) do
        rows[#rows + 1] = { toggle = true, text = it.text, wrap = true, on = it.on, fn = function()
            it.on = not it.on
            Pages.reload(app)
        end }
    end
    rows[#rows + 1] = { button = "匯入", primary = true, fn = function()
        local list = {}
        for _, it in ipairs(app.import_items or {}) do if it.on then list[#list + 1] = it.text end end
        Api.post("/api/memory/import/commit", { items = list, source = "Gemini" }, function(ok, data)
            if not ok then return app:notice(data or "匯入失敗", 4) end
            app:notice("已匯入 " .. (data.added or 0) .. " 則記憶", 4)
            app.memory_items = nil
            app.import_items = nil
            -- to the memory list, where the new ones are
            Pages.back_to(app, "memory")
        end)
    end }
    return { title = "匯入記憶", rows = rows }
end

function P.voice(app)
    local s = app.settings
    local hs = app.headset_status or "按一下查看"
    return {
        title = "語音",
        rows = {
            { section = "ChatGPT Live" },
            { text = "聲音", value = cap(s.voice or "marin"), fn = function()
                local opts = {}
                for _, v in ipairs(app.state.voices or { "marin" }) do
                    opts[#opts + 1] = { value = v, text = cap(v), detail = VOICE_DETAIL[v] }
                end
                choose(app, "Live 的聲音", opts, s.voice or "marin", function(v)
                    save(app, "voice", v)
                    save(app, "tts_voice", v)
                end)
            end },
            { text = "Live 背後的模型", value = (s.live_backend == "gpt-6.2-sol") and "6.2 Sol" or "6 Luna",
              detail = "需要查資料或想事情時用的模型", fn = function()
                choose(app, "Live 背後的模型", {
                    { value = "gpt-6-luna", text = "GPT-6 Luna", detail = "快、省（建議）" },
                    { value = "gpt-6.2-sol", text = "GPT-6.2 Sol", detail = "較聰明，較慢較貴" },
                }, s.live_backend or "gpt-6-luna", function(v) save(app, "live_backend", v) end)
            end },
            { toggle = true, text = "顯示字幕", on = app.setting("captions", true), fn = function()
                app.set_setting("captions", not app.setting("captions", true))
                Pages.reload(app)
            end },
            { section = "藍牙耳機" },
            { icon = "headphones", text = "耳機", value = hs, fn = function() Pages.open(app, "headset") end },
            { note = "Live、聽寫和課堂錄音都用耳機的麥克風（需要有麥克風的藍牙耳機）。Live 每分鐘約 US$0.05。" },
        },
    }
end

function P.headset(app)
    local rows = {}
    local list = app.headsets
    if not app.headsets_loading and not list then
        app.headsets_loading = true
        Audio.bt("headsets", function(ok, out)
            app.headsets_loading = false
            if not ok then
                app:notice(out and out:match("msg: ([^\n]+)") or "藍牙打不開", 6)
                Audio.diag("headsets", out)
            end
            app.headsets = Audio.parse_list(out)
            app.headset_status = nil
            for _, h in ipairs(app.headsets) do
                if h.connected then app.headset_status = h.name end
            end
            app.headset_status = app.headset_status or "沒有連著"
            Pages.reload(app)
        end)
    end
    if app.headsets_loading then rows[#rows + 1] = { note = "開啟藍牙、讀取配對過的耳機…（第一次約 20 秒）" } end
    if list then
        rows[#rows + 1] = { section = "配對過的耳機" }
        if #list == 0 then rows[#rows + 1] = { note = "還沒有。按下面「搜尋新耳機」，耳機（或 DJI Mic 3 發射器的直連手機藍牙模式）先進入配對模式。" } end
        local chosen = Audio.headset_mac()
        for _, h in ipairs(list) do
            rows[#rows + 1] = { icon = "headphones", text = h.name, value = h.connected and "已連線" or "未連線",
                detail = chosen == h.mac and "語音用這副" or nil, fn = function()
                    G_reader_settings:saveSetting("chatgpt_headset", h.mac)
                    app:notice("連線中…", 20)
                    Audio.bt("connect " .. h.mac, function(ok, out)
                        app:notice(ok and ("已連上 " .. h.name) or (out:match("msg: ([^\n]+)") or "連不上"), 4)
                        if not ok then Audio.diag("connect", h.name .. "\n" .. (out or "")) end
                        app.headsets = nil
                        Pages.reload(app)
                    end)
                end }
        end
    end
    rows[#rows + 1] = { button = app.scanning and "搜尋中…（約 30 秒）" or "搜尋新耳機、麥克風、鍵盤", fn = function()
        if app.scanning then return end
        app.scanning = true
        app.found = nil
        Pages.reload(app)
        Audio.bt("scan 12", function(ok, out)
            app.scanning = false
            app.found = Audio.parse_list(out)
            if not ok then
                app:notice(out and out:match("msg: ([^\n]+)") or "藍牙打不開", 6)
                Audio.diag("scan", out)
            elseif #app.found == 0 then
                app:notice("附近沒有找到：耳機要在配對模式（通常長按電源鍵到燈閃），也不能正連著手機", 6)
                Audio.diag("scan-empty", out)
            end
            Pages.reload(app)
        end, 180)
    end }
    for _, f in ipairs(app.found or {}) do
        local keyboard = f.icon == "input-keyboard"
        rows[#rows + 1] = { icon = keyboard and "keyboard" or "bluetooth", text = f.name,
            detail = keyboard and "鍵盤：點一下配對（要在鍵盤上打 1 再按 Enter）" or "點一下配對", fn = function()
            if keyboard then
                app:notice("配對中：現在在鍵盤上打 1 再按 Enter，沒反應就每隔幾秒再打一次（約 1 分鐘）", 70)
                Audio.bt("pairkbd " .. f.mac, function(ok, out)
                    app:notice(ok and ("已配對 " .. f.name .. "，可以直接打字") or (out:match("msg: ([^\n]+)") or "配對失敗"), 6)
                    if ok then app:connect_keyboard() else Audio.diag("pairkbd", f.name .. "\n" .. (out or "")) end
                    app.found = nil
                    Pages.reload(app)
                end, 150)
                return
            end
            app:notice("配對中…（約 30 秒）", 40)
            Audio.bt("pair " .. f.mac, function(ok, out)
                if ok then G_reader_settings:saveSetting("chatgpt_headset", f.mac) end
                app:notice(ok and ("已配對 " .. f.name) or (out:match("msg: ([^\n]+)") or "配對失敗"), 5)
                if not ok then Audio.diag("pair", f.name .. "\n" .. (out or "")) end
                app.found, app.headsets = nil, nil
                Pages.reload(app)
            end, 150)
        end }
    end
    if app.found and #app.found == 0 and not app.scanning then
        rows[#rows + 1] = { note = "沒有找到。耳機要在配對模式（通常長按電源鍵到燈閃），也不能正連著手機。" }
    end
    rows[#rows + 1] = { icon = "arrow_up", text = "有問題？把藍牙診斷傳給 Pi", detail = "Claude 在 Pi 上看得到，不用拍照", fn = function()
        Audio.diag("manual-bt", "user pressed the button")
        app:notice("已傳送。跟 Claude 說一聲就好", 4)
    end }
    rows[#rows + 1] = { note = "InkTunes 播音樂時也是用同一套藍牙；語音前請先停止播放。" }
    return { title = "耳機與麥克風", rows = rows }
end

function P.keyboard(app)
    local names = Hw.names()
    return {
        title = "鍵盤",
        rows = {
            { section = "輸入法" },
            { text = "預設輸入法", value = app.kb.base_mode == "zhuyin" and "注音" or "英文", fn = function()
                choose(app, "預設輸入法", {
                    { value = "zhuyin", text = "注音", detail = "大千排列（標準）" },
                    { value = "en", text = "英文" },
                }, app.kb.base_mode, function(v)
                    app.kb:set_mode(v)
                    app.set_setting("input", v)
                    Pages.reload(app)
                end)
            end },
            { note = "螢幕鍵盤：「中/英」切換；選字列右邊的 ⌄ 展開全部候選字。打完一詞會出現聯想詞。" },
            { section = "實體鍵盤（藍牙 / USB）" },
            { text = "狀態", value = (#names > 0 and table.concat(names, "、")) or (app.hw and "已連接" or "沒有偵測到") },
            { icon = "keyboard", text = "連接配對過的藍牙鍵盤", detail = "例如 hereu（約 20 秒）", fn = function()
                Pages.back(app)
                app:connect_keyboard()
            end },
            { icon = "bluetooth", text = "配對新鍵盤", detail = "到「耳機與麥克風」搜尋，點鍵盤", fn = function()
                Pages.open(app, "headset")
            end },
            { icon = "arrow_up", text = "打不了字？把診斷資料傳給 Pi", detail = "Claude 在 Pi 上看得到，不用拍照", fn = function()
                Audio.diag("manual-keyboard", "user pressed the button; keyboard count " .. Hw.count())
                app:notice("已傳送。跟 Claude 說一聲就好", 4)
            end },
            { note = "接上實體鍵盤時，螢幕鍵盤會自動隱藏。\n單按 Shift 或 Tab：切換注音／英文。\n注音時 Shift+, 。 Shift+. ？ [ ] 是「」。\n按 ↓ 叫出候選字，數字鍵 1–9 選字。\nEnter 送出，Shift+Enter 換行，Esc 收起。" },
        },
    }
end

function P.book(app)
    return {
        title = "書本模式",
        rows = {
            { note = "書本模式把對話排成課本的樣子：明體、首行縮排、頁首書名、頁尾頁碼，遠看就是在看書。" },
            { text = "頁首書名", value = app.setting("book_title", "國文　第五冊"), fn = function()
                app:edit_text{ title = "頁首書名", text = app.setting("book_title", "國文　第五冊"), on_done = function(t)
                    app.set_setting("book_title", t)
                    Pages.reload(app)
                end }
            end },
            { toggle = true, text = "隱藏我的問題", detail = "只顯示回答，段落之間用＊＊＊隔開", on = app.setting("book_hide_q", false),
              fn = function()
                  app.set_setting("book_hide_q", not app.setting("book_hide_q", false))
                  Pages.reload(app)
              end },
            { text = "字級", value = tostring(app.setting("book_size", 40)), fn = function()
                choose(app, "書本字級", { { value = 34, text = "小" }, { value = 40, text = "中" }, { value = 46, text = "大" } },
                    app.setting("book_size", 40), function(v)
                        app.set_setting("book_size", v)
                        Pages.reload(app)
                    end)
            end },
            { section = "操作" },
            { note = "進入／離開：雙指輕點螢幕；或在聊天頂端點書本圖示。\n翻頁：左邊三分之一往前，其他地方往後；也可以用翻頁鍵、左右滑。\n發問：點頁尾的頁碼列，會開「筆記」輸入框；接著實體鍵盤時直接打字，字會出現在頁尾，Enter 送出。\n離開：點左上角，或雙指輕點。" },
            { button = "現在進入書本模式", primary = true, fn = function()
                app.pages = {}
                app:enter_book()
            end },
        },
    }
end

function P.classes(app)
    local rows = {
        { note = "上課時：在 ChatGPT 的「＋」選「課堂錄音」，用藍牙麥克風錄；按「結束」後，Pi 轉成逐字稿並整理重點、考點、作業，出現在對話列表，可以接著追問。" },
        { section = "麥克風" },
        { note = "DJI Mic 3：發射器切到藍牙直連模式，在「設定 → 語音 → 耳機與麥克風」搜尋、配對一次，之後錄音就用它。\n耳機（例如水月雨布丁）的麥克風也可以。\n錄音會一邊錄一邊傳到 Pi，Kobo 要連著網路。" },
        { icon = "headphones", text = "耳機與麥克風", detail = "配對 DJI Mic 3 或耳機", fn = function() Pages.open(app, "headset") end },
        { section = "整理好的課堂筆記" },
    }
    local n = 0
    for _, c in ipairs(app.convs or {}) do
        if c.kind == "class" then
            n = n + 1
            rows[#rows + 1] = { icon = "notes", text = c.title, value = c.status == "processing" and (c.progress or "整理中") or nil,
                fn = function()
                    app.pages = {}
                    app.view = "chat"
                    app:open_conv(c.id)
                end }
        end
    end
    if n == 0 then rows[#rows + 1] = { note = "還沒有。" } end
    return { title = "課堂錄音", rows = rows }
end

function P.usage(app)
    local u = app.usage
    if not u and not app.usage_loading then
        app.usage_loading = true
        Api.get("/api/usage", function(ok, data)
            app.usage_loading = false
            app.usage = ok and data or {}
            Pages.reload(app)
        end)
    end
    local rows = {}
    if not u then
        rows[#rows + 1] = { note = "讀取中…" }
    else
        rows[#rows + 1] = { section = "花費（美元，OpenAI 計價）" }
        rows[#rows + 1] = { text = "今天", value = string.format("US$%.3f", u.today or 0) }
        rows[#rows + 1] = { text = "這個月", value = string.format("US$%.2f", u.month or 0) }
        rows[#rows + 1] = { text = "每日上限", value = string.format("US$%.2f", u.budget or 2), fn = function()
            choose(app, "每日上限（到了就暫停 Live）", {
                { value = 1, text = "US$1" }, { value = 2, text = "US$2" }, { value = 5, text = "US$5" },
                { value = 10, text = "US$10" },
            }, u.budget, function(v)
                save(app, "daily_budget", v, function() app.usage = nil end)
            end)
        end }
        if u.days then
            rows[#rows + 1] = { section = "最近 14 天" }
            -- [{day, total, by = {chat, live, dictation, ...}}], oldest first
            local days = {}
            for _, d in ipairs(u.days) do
                if type(d) == "table" and d.day then days[#days + 1] = d end
            end
            table.sort(days, function(a, b) return a.day > b.day end)
            local KIND = { chat = "聊天", live = "Live", dictation = "聽寫", tts = "朗讀", class = "課堂", search = "搜尋",
                           helper = "整理", image = "圖片" }
            for i = 1, math.min(14, #days) do
                local parts = {}
                for k, v in pairs(days[i].by or {}) do
                    if tonumber(v) and v >= 0.001 then parts[#parts + 1] = { k = KIND[k] or k, v = v } end
                end
                table.sort(parts, function(a, b) return a.v > b.v end)
                local detail = {}
                for j = 1, math.min(3, #parts) do detail[j] = string.format("%s $%.3f", parts[j].k, parts[j].v) end
                rows[#rows + 1] = { text = days[i].day:sub(6), detail = #detail > 0 and table.concat(detail, "　") or nil,
                                    value = string.format("US$%.3f", tonumber(days[i].total) or 0) }
            end
        end
        rows[#rows + 1] = { note = "參考價：Sol 每百萬 token 輸入 $2／輸出 $10；Luna $0.10／$0.50；搜尋每次 $0.01；Live 每分鐘約 $0.05。" }
    end
    return { title = "用量與花費", rows = rows }
end

function P.connection(app)
    return {
        title = "連線",
        rows = {
            { text = "Pi", value = Api.host and (Api.host .. ":" .. Api.port) or "未連線" },
            { text = "路線", value = Api.host and (Api.host:match("^100%.") and "Tailscale（在外面）" or "家裡區網") or "-" },
            { text = "Pi 版本", value = app.state.version or "-" },
            { button = "重新連線", fn = function()
                Api.forget_host()
                Api.host = nil
                app:connect()
                Pages.reload(app)
            end },
            { note = "在家走區網；在外面會自動開 InkVT 的 Tailscale（需要網路）。" },
        },
    }
end

function P.about(app)
    local meta = require("chatgpt/version")
    return {
        title = "關於",
        rows = {
            { text = "ChatGPT for Kobo", value = meta.version },
            { text = "對話模型", value = "GPT-6.2 Sol / GPT-6 Luna" },
            { text = "語音", value = "gpt-live-1.1" },
            { text = "聽寫、課堂逐字稿", value = "gpt-transcribe" },
            { note = "介面仿照 ChatGPT App；系統提示詞取自網路上公開的 ChatGPT 官方提示詞（asgeirtj/system_prompts_leaks），改成繁體中文與電子紙顯示。注音詞庫：McBopomofo（MIT）。字型：Noto Sans TC / Noto Serif TC（OFL）。" },
            { note = "這不是 OpenAI 的官方 App：對話經過你自己的 Pi，用你的 OpenAI 金鑰。" },
        },
    }
end

-- ------------------------------------------------------------------ drawing

local function row_height(app, r, width)
    if r.section then return app:px(92) end
    if r.note then
        local ops, links = {}, {}
        return L.paragraph(ops, links, { { text = r.note } }, L.theme(app:px(32), false), 0, 0, width, {}) + app:px(36), ops
    end
    if r.qr then return app:px(r.size or 520) + app:px(40) end
    if r.button then return app:px(140) end
    local h = app:px(r.detail and 132 or 108)
    if r.wrap then
        local ops, links = {}, {}
        local th = L.paragraph(ops, links, { { text = r.text } }, L.theme(app:px(38), false), 0, 0,
            width - app:px(r.toggle and 200 or 80), {})
        h = math.max(h, th + app:px(40) + (r.detail and app:px(40) or 0))
        return h, ops
    end
    return h
end

function Pages.paint(app, bb)
    local cur = app.pages[#app.pages]
    if not cur then
        app.view = "chat"
        return app:paint_chat(bb)
    end
    local spec = P[cur.name](app, cur.arg)
    local W, H = app.W, app.H
    bb:paintRect(0, 0, W, H, GROUND)
    -- header
    local TH = app.TOP_H
    bb:paintRect(0, 0, W, TH, GROUND)
    D.icon_centered(bb, "chevron_left", app.M + app:px(14), TH / 2, app:px(60), L.TEXT)
    app:hit(0, 0, app:px(220), TH, function() Pages.back(app) end)
    D.text(bb, spec.title, W / 2, TH / 2, app.f_ui_medium, L.TEXT, "center", W - app:px(480))
    -- rows, in sheets
    local M = app.M
    local cardw = W - 2 * M
    local inner = cardw - app:px(64)
    local top, bottom = TH + app:px(10), H - app:px(90)
    local sheets, y = { 1 }, top
    local heights = {}
    for i, r in ipairs(spec.rows) do
        local h, ops = row_height(app, r, inner)
        heights[i] = { h = h, ops = ops }
        if y + h > bottom and i > sheets[#sheets] then
            sheets[#sheets + 1] = i
            y = top
        end
        y = y + h
    end
    cur.nsheets = #sheets
    cur.sheet = math.max(1, math.min(cur.sheet or 1, #sheets))
    local first, last = sheets[cur.sheet], (sheets[cur.sheet + 1] or (#spec.rows + 1)) - 1
    -- cards: consecutive plain rows share a white rounded card
    y = top
    local i = first
    while i <= last do
        local r = spec.rows[i]
        local hh = heights[i].h
        if r.section then
            D.text(bb, r.section, M + app:px(24), y + hh * 0.62, app.f_small_medium, L.MUTED, "left")
            y = y + hh
            i = i + 1
        elseif r.note then
            L.draw(bb, heights[i].ops, M + app:px(24), y + app:px(14), 0, H)
            y = y + hh
            i = i + 1
        elseif r.qr then
            local size = app:px(r.size or 520)
            local x = math.floor((W - size) / 2)
            bb:paintRoundedRect(x - app:px(20), y, size + app:px(40), size + app:px(30), L.WHITE, app:px(24))
            local ok, QRWidget = pcall(require, "ui/widget/qrwidget")
            if ok then
                local qw = QRWidget:new{ text = r.qr, width = size - app:px(10), height = size - app:px(10) }
                pcall(qw.paintTo, qw, bb, x + app:px(5), y + app:px(15))
                pcall(qw.free, qw)
            end
            y = y + hh
            i = i + 1
        elseif r.button then
            local bh = app:px(104)
            local by = y + app:px(18)
            if r.primary then
                bb:paintRoundedRect(M, by, cardw, bh, L.BLACK, math.floor(bh / 2))
                D.text(bb, r.button, W / 2, by + bh / 2, app.f_ui_medium, L.WHITE, "center")
            else
                bb:paintRoundedRect(M, by, cardw, bh, L.WHITE, math.floor(bh / 2))
                D.text(bb, r.button, W / 2, by + bh / 2, app.f_ui_medium, r.danger and L.BLACK or L.TEXT, "center")
            end
            app:hit(M, by, cardw, bh, r.fn)
            y = y + hh
            i = i + 1
        else
            -- a card of rows
            local j = i
            local ch = 0
            while j <= last do
                local rr = spec.rows[j]
                if rr.section or rr.note or rr.qr or rr.button then break end
                ch = ch + heights[j].h
                j = j + 1
            end
            bb:paintRoundedRect(M, y, cardw, ch, L.WHITE, app:px(30))
            local ry = y
            for k = i, j - 1 do
                local rr = spec.rows[k]
                local rh = heights[k].h
                local tx = M + app:px(32)
                if rr.icon then
                    D.icon_centered(bb, rr.icon, tx + app:px(24), ry + rh / 2, app:px(46), L.TEXT)
                    tx = tx + app:px(76)
                end
                local right = M + cardw - app:px(32)
                if rr.toggle then
                    local sw, sh = app:px(112), app:px(64)
                    local sx = right - sw
                    local sy = ry + (rh - sh) / 2
                    bb:paintRoundedRect(math.floor(sx), math.floor(sy), sw, sh, rr.on and L.BLACK or Blitbuffer.Color8(0xD0),
                        math.floor(sh / 2))
                    D.circle(bb, rr.on and (sx + sw - sh / 2) or (sx + sh / 2), sy + sh / 2, sh / 2 - app:px(6), L.WHITE)
                    right = sx - app:px(24)
                elseif rr.fn then
                    D.icon_centered(bb, "chevron_right", right - app:px(16), ry + rh / 2, app:px(38), L.FAINT)
                    right = right - app:px(52)
                end
                if rr.value then
                    local vw = math.min(L.width(app.f_ui, rr.value), (right - tx) * 0.5)
                    D.text(bb, rr.value, right, ry + rh / 2, app.f_ui, L.MUTED, "right", (right - tx) * 0.5)
                    right = right - vw - app:px(24)
                end
                if rr.wrap and heights[k].ops then
                    L.draw(bb, heights[k].ops, tx, ry + app:px(20), 0, H)
                    if rr.detail then
                        D.text(bb, rr.detail, tx, ry + rh - app:px(34), app.f_small, L.MUTED, "left", right - tx)
                    end
                elseif rr.detail then
                    D.text(bb, rr.text, tx, ry + rh / 2 - app:px(22), app.f_ui, rr.danger and L.BLACK or L.TEXT, "left", right - tx)
                    D.text(bb, rr.detail, tx, ry + rh / 2 + app:px(30), app.f_small, L.MUTED, "left", right - tx)
                else
                    D.text(bb, rr.text, tx, ry + rh / 2, app.f_ui, rr.danger and L.BLACK or L.TEXT, "left", right - tx)
                end
                if k < j - 1 then
                    bb:paintRect(tx, ry + rh - 1, M + cardw - tx, 1, L.LINE)
                end
                if rr.fn then app:hit(M, ry, cardw, rh, rr.fn, rr.hold) end
                ry = ry + rh
            end
            y = y + ch + app:px(8)
            i = j
        end
    end
    if #sheets > 1 then
        D.text(bb, cur.sheet .. " / " .. #sheets .. "　上下滑動換頁", W / 2, H - app:px(50), app.f_small, L.FAINT, "center")
    end
end

function Pages.swipe(app, dir)
    local cur = app.pages[#app.pages]
    if not cur then return true end
    if dir == "north" and cur.sheet < (cur.nsheets or 1) then
        cur.sheet = cur.sheet + 1
        app:redraw("ui")
    elseif dir == "south" and cur.sheet > 1 then
        cur.sheet = cur.sheet - 1
        app:redraw("ui")
    elseif dir == "east" then
        Pages.back(app)
    end
    return true
end

return Pages
