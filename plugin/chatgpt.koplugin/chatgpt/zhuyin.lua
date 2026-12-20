-- 注音輸入：整句選字引擎 zhuyin-native（移植自 github.com/ChiangHeHe/zhuyin-ime，Apache-2.0；詞庫與語言模型
-- 見 zhuyin/NOTICE.txt）。引擎是外掛裡的 zhuyin/bin/zhuyin-native-<架構>，跑成獨立程序，經 127.0.0.1:8697
-- 收按鍵（一行一個指令，回一行 JSON）。它會：
--   - 用語言模型挑整句（不是一個詞一個詞查頻率），
--   - 按到隔壁鍵、ㄣ/ㄥ 這類模糊音、聲調打錯時自動更正，
--   - 不打聲調也能接著打下一個字（自動當成「不知道聲調」），
--   - 記住選過的詞（學習檔 settings/chatgpt/zhuyin-adapter.json）。
-- 記憶體：語言模型是 mmap 的檔案頁（記憶體緊時核心可以直接丟掉），引擎私有記憶體約 15MB；閒置 15 分鐘自己結束。
-- 引擎起不來或中途出錯，就退回舊的查表輸入法（chatgpt/ime.lua），打字不會斷。
local DataStorage = require("datastorage")
local logger = require("logger")
local rapidjson = require("rapidjson")
local socket = require("socket")

local Legacy = require("chatgpt/ime")
local Shell = require("chatgpt/shell")

local Z = {}
Z.__index = Z
Z.CLASS = Legacy.CLASS
Z.KEYMAP = Legacy.KEYMAP

local ROOT = (debug.getinfo(1, "S").source:match("^@(.*)/chatgpt/zhuyin%.lua$") or ".") .. "/zhuyin"
local PORT = 8697
local ADAPTER = DataStorage:getSettingsDir() .. "/chatgpt/zhuyin-adapter.json"
local LOG = "/tmp/zhuyin-native.log"

local function arch()
    local p = io.popen("uname -m 2>/dev/null")
    local m = p and p:read("*l") or ""
    if p then p:close() end
    if m:match("^aarch64") or m:match("^arm64") then return "aarch64" end
    if m:match("^arm") then return "armv7" end
    return m
end

local BIN = ROOT .. "/bin/zhuyin-native-" .. arch()

local function exists(path)
    local f = io.open(path, "rb")
    if f then f:close() return true end
    return false
end

-- ------------------------------------------------------------------ engine connection (shared by every keyboard)

local Engine = { sock = nil, spawned_at = nil, broken_until = 0 }

function Engine.available()
    return exists(BIN) and exists(ROOT .. "/data/models/lm.bo.bin")
end

function Engine.spawn()
    Engine.spawned_at = socket.gettime()
    os.execute("mkdir -p " .. Shell.quote(ADAPTER:match("^(.*)/")))
    local cmd = string.format("chmod +x %s 2>/dev/null; ZHUYIN_DATA=%s ZHUYIN_IDLE_SECS=900 exec %s sage %d %s",
        Shell.quote(BIN), Shell.quote(ROOT .. "/data"), Shell.quote(BIN), PORT, Shell.quote(ADAPTER))
    os.execute("setsid sh -c " .. Shell.quote(cmd) .. " </dev/null >>" .. LOG .. " 2>&1 &")
end

-- wait: seconds to wait for a freshly started engine (it loads its dictionary in about a second)
function Engine.connect(wait)
    if Engine.sock then return true end
    if socket.gettime() < Engine.broken_until or not Engine.available() then return false end
    local deadline = socket.gettime() + (wait or 0)
    while true do
        local s = socket.tcp()
        s:settimeout(0.3)
        if s:connect("127.0.0.1", PORT) then
            s:settimeout(3)
            -- a new connection starts a new sentence (the engine outlives KOReader: whatever was being typed
            -- when KOReader quit or crashed must not come back)
            if s:send("x\n") and s:receive("*l") then
                Engine.sock = s
                return true
            end
        end
        s:close()
        if not Engine.spawned_at or socket.gettime() - Engine.spawned_at > 20 then Engine.spawn() end
        if socket.gettime() >= deadline then return false end
        socket.sleep(0.1)
    end
end

function Engine.drop()
    if Engine.sock then Engine.sock:close() end
    Engine.sock = nil
end

-- One request → decoded reply, or nil when the engine is gone (retried once after reconnecting).
function Engine.req(...)
    local line = table.concat({ ... }, "\t") .. "\n"
    for attempt = 1, 2 do
        if not Engine.connect(attempt == 1 and 4 or 6) then break end
        local ok = Engine.sock:send(line)
        local resp = ok and Engine.sock:receive("*l")
        if resp then
            local okj, t = pcall(rapidjson.decode, resp)
            if okj and type(t) == "table" then
                -- JSON null arrives as a userdata: only strings and tables are kept
                for _, k in ipairs({ "text", "comp", "pend", "rest", "error" }) do
                    if type(t[k]) ~= "string" then t[k] = nil end
                end
                for _, k in ipairs({ "seq", "segs", "cands" }) do
                    if type(t[k]) ~= "table" then t[k] = {} end
                end
                return t
            end
        end
        Engine.drop()
    end
    -- give up for a minute: the old input method takes over
    Engine.broken_until = socket.gettime() + 60
    logger.warn("chatgpt: zhuyin engine unavailable, using the dictionary input method")
    return nil
end

-- ------------------------------------------------------------------ the input method (same interface as chatgpt/ime)

function Z.new()
    local self = setmetatable({}, Z)
    self.legacy = Legacy.new()
    self.st = nil
    self.cur = {}     -- non-empty while a syllable is being typed (the keyboard's space label reads it)
    self.syl = {}     -- the finished syllables
    self.assoc_list = nil
    self.use_engine = Engine.available()
    if self.use_engine then Engine.connect(0) end   -- start it now, it is ready by the first key
    return self
end

function Z:available()
    return self.use_engine or self.legacy:available()
end

local function engine_on(self)
    return self.use_engine and socket.gettime() >= Engine.broken_until
end

function Z:apply(t)
    self.st = t
    self.syl = t.seq or {}
    self.cur = (t.pend and t.pend ~= "") and { pend = t.pend } or {}
end

-- Sends a command; on failure switches to the old input method (what was being typed is lost).
function Z:send(...)
    -- (a restarted engine, after 15 idle minutes, starts with an empty sentence: the reply says so)
    local t = Engine.req(...)
    if not t or t.error then
        if t and t.error then logger.warn("chatgpt: zhuyin engine:", t.error) end
        if not t then
            self.st, self.syl, self.cur = nil, {}, {}
        end
        return nil
    end
    self:apply(t)
    return t
end

function Z:on_legacy()
    return not engine_on(self) or (self.st == nil and not self.legacy:empty())
end

function Z:reset()
    self.assoc_list = nil
    self.legacy:reset()
    if self.st and engine_on(self) then self:send("x") end
    self.st, self.syl, self.cur = nil, {}, {}
end

function Z:empty()
    if self:on_legacy() then return self.legacy:empty() end
    return not self.st or (#(self.st.seq or {}) == 0 and (self.st.pend or "") == "")
end

function Z:preedit()
    if self:on_legacy() then return self.legacy:preedit() end
    local s = self.st and self.st.comp or ""
    return s, #s
end

function Z:candidates()
    if self.assoc_list and self:empty() then
        local out = {}
        for _, w in ipairs(self.assoc_list) do out[#out + 1] = { text = w, assoc = true } end
        return out
    end
    if self:on_legacy() then return self.legacy:candidates() end
    local st = self.st
    if not st or #(st.seq or {}) == 0 then return {} end
    local out, seen = {}, {}
    -- the rest of the sentence as converted (tap = send it all)
    if st.rest and st.rest ~= "" then
        local n_rest = 0
        for _ in st.rest:gmatch("[%z\1-\127\194-\244][\128-\191]*") do n_rest = n_rest + 1 end
        if n_rest > 1 then
            out[#out + 1] = { text = st.rest, whole = true }
            seen[st.rest] = true
        end
    end
    for i, c in ipairs(st.cands or {}) do
        if not seen[c[1]] then
            seen[c[1]] = true
            out[#out + 1] = { text = c[1], n = c[2], idx = i - 1 }
        end
    end
    return out
end

function Z:learn() end

function Z:save()
    self.legacy:save()
    -- the engine saves what it learned by itself (every minute after a commit, and when it quits)
end

function Z:set_assoc(text)
    self.legacy:set_assoc(text)
    self.assoc_list = self.legacy.assoc_list
    self.assoc_prefix = self.legacy.assoc_prefix
end

function Z:choose(cand)
    if cand.assoc then
        self.assoc_list = nil
        local prefix = self.assoc_prefix or ""
        return cand.text:sub(#prefix + 1)
    end
    if self:on_legacy() then
        local text = self.legacy:choose(cand)
        self.assoc_list = self.legacy.assoc_list
        self.assoc_prefix = self.legacy.assoc_prefix
        return text
    end
    local t = cand.whole and self:send("c") or self:send("f", tostring(cand.idx or 0))
    if not t then return "" end
    if t.text and t.text ~= "" then
        self:set_assoc(t.text)
        return t.text
    end
    return ""
end

function Z:commit()
    if self:on_legacy() then
        local text = self.legacy:commit()
        self.assoc_list = self.legacy.assoc_list
        self.assoc_prefix = self.legacy.assoc_prefix
        return text
    end
    if self:empty() then return "" end
    local t = self:send("c")
    local text = t and t.text or ""
    if text ~= "" then self:set_assoc(text) end
    return text
end

function Z:symbol(sym)
    if not Legacy.CLASS[sym] then return false end
    self.assoc_list = nil
    if self:on_legacy() then return self.legacy:symbol(sym) end
    if not self:send("s", sym) then
        -- the engine is gone: this key goes to the old input method
        return self.legacy:symbol(sym)
    end
    return true
end

function Z:space()
    if self:on_legacy() then
        local what, text = self.legacy:space()
        self.assoc_list = self.legacy.assoc_list
        self.assoc_prefix = self.legacy.assoc_prefix
        return what, text
    end
    if next(self.cur) then
        self:send("s", "ˉ")
        return "taken"
    end
    if not self:empty() then
        return "commit", self:commit()
    end
    self.assoc_list = nil
    return nil
end

function Z:backspace()
    self.assoc_list = nil
    if self:on_legacy() then return self.legacy:backspace() end
    if self:empty() then return false end
    self:send("k", "Backspace")
    return true
end

-- Any error on the engine side must not take KOReader down: the method falls back to the old input method for
-- the rest of the session (what was being typed is lost) and logs why.
for _, name in ipairs({ "reset", "empty", "preedit", "candidates", "choose", "commit", "symbol", "space",
                        "backspace", "save" }) do
    local f = Z[name]
    Z[name] = function(self, ...)
        local res = { pcall(f, self, ...) }
        if res[1] then return unpack(res, 2) end
        logger.warn("chatgpt: zhuyin input failed, using the dictionary input method:", res[2])
        self.use_engine = false
        self.st, self.syl, self.cur = nil, {}, {}
        local lf = Legacy[name]
        if lf then return lf(self.legacy, ...) end
    end
end

return Z
