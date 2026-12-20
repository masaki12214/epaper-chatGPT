-- Voice on the Sage: starts bin/voice.sh in its own session (a headset's microphone to the Pi, the Pi's voice back
-- to the headset), watches its state file, and stops the whole pipeline. One at a time: a new one stops the old.
local UIManager = require("ui/uimanager")
local logger = require("logger")

local Api = require("chatgpt/api")
local Shell = require("chatgpt/shell")

local Audio = {}

local BIN = (debug.getinfo(1, "S").source:match("^@(.*)/chatgpt/audio%.lua$") or ".") .. "/bin"
Audio.BIN = BIN
local current = nil

local function read(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

local function fake_env()
    local fake = os.getenv("CHATGPT_FAKE_MIC")
    return fake and ("CHATGPT_FAKE_MIC=" .. Shell.quote(fake) .. " ") or ""
end

function Audio.headset_mac()
    return G_reader_settings:readSetting("chatgpt_headset")
end

-- what: "run" (mode live|dictate|rec, id = session, cbs.port = the relay's audio port from /api/live/start) or
-- "tts" (id = message, over the HTTP port). cbs.on_state("running"|"ended"|"error", detail). Returns a handle
-- with :stop().
function Audio.start(what, id, mode, cbs)
    Audio.stop()
    local port = what == "run" and (cbs.port or 8691) or Api.port
    local state = string.format("/tmp/chatgpt-voice-%d", os.time() % 100000)
    os.remove(state)
    os.remove(state .. ".pid")
    local args = { "sh", Shell.quote(BIN .. "/voice.sh"), what, Shell.quote(Api.host), tostring(port),
                   Shell.quote(Api.token()), Shell.quote(id) }
    if what == "run" then args[#args + 1] = mode end
    args[#args + 1] = Shell.quote(state)
    args[#args + 1] = Shell.quote(Audio.headset_mac() or "")
    local cmd = fake_env() .. table.concat(args, " ")
    os.execute("setsid sh -c " .. Shell.quote(cmd) .. " </dev/null >/dev/null 2>&1 &")
    local h = { state = state, stopped = false, last = nil, what = what }
    current = h
    local started = os.time()
    local function poll()
        if h.stopped then return end
        local s = read(state)
        if s and s ~= h.last then
            h.last = s
            local kind, rest = s:match("^(%S+)%s*(.-)%s*$")
            if kind == "running" then
                if cbs.on_state then cbs.on_state("running", tonumber(rest)) end
            elseif kind == "ended" or kind == "error" then
                h.stopped = true
                if current == h then current = nil end
                os.remove(state)
                -- every voice session tells the Pi how the Bluetooth side went (codec, rate, errors): the user has
                -- no way to show the screen
                if kind == "error" or what == "run" then
                    Audio.diag("voice-" .. tostring(what) .. "-" .. kind, rest)
                end
                if cbs.on_state then cbs.on_state(kind, rest ~= "" and rest or nil) end
                return
            end
        end
        if not s and os.time() - started > 60 then
            -- voice.sh never got going (Bluetooth stuck)
            Audio.stop()
            if cbs.on_state then cbs.on_state("error", "藍牙沒有回應") end
            return
        end
        UIManager:scheduleIn(0.5, poll)
    end
    UIManager:scheduleIn(0.5, poll)
    function h:stop()
        if self.stopped then return end
        self.stopped = true
        local pid = read(self.state .. ".pid")
        pid = pid and pid:match("%d+")
        if pid then
            -- the whole session: voice.sh, bluealsa-cli and luajit
            os.execute("kill -TERM -" .. pid .. " 2>/dev/null; kill -TERM " .. pid .. " 2>/dev/null")
        end
        os.remove(self.state .. ".pid")
        os.remove(self.state)
        if current == self then current = nil end
        -- stopped from outside (a new voice session, the user): on_state is not called any more
        if cbs.on_stop then cbs.on_stop() end
    end
    return h
end

function Audio.stop()
    if current then
        local was = current
        current:stop()
        current = nil
        -- a voice session stopped by the user: its Bluetooth side (codec, rate, errors) goes to the Pi too
        if was.what == "run" then UIManager:scheduleIn(3, function() Audio.diag("voice-run-stop") end) end
    end
end

function Audio.busy()
    return current ~= nil
end

-- Bluetooth helpers (bin/bt.sh), callback(ok, output)
function Audio.bt(args, cb, timeout)
    Shell.run("sh " .. Shell.quote(BIN .. "/bt.sh") .. " " .. args, function(ok, out)
        if not ok then logger.warn("ChatGPT: bt.sh", args, out) end
        if cb then cb(ok, out) end
    end, timeout or 120)
end

-- What went wrong with Bluetooth or a keyboard, sent to the Pi (data/diag there): the user has no phone to show the
-- screen with, so the Pi has to see it. At most once a minute for each reason.
local last_diag = {}
function Audio.diag(reason, extra)
    local now = os.time()
    if last_diag[reason] and now - last_diag[reason] < 60 then return end
    last_diag[reason] = now
    Shell.run("sh " .. Shell.quote(BIN .. "/bt.sh") .. " diag", function(_, out) pcall(function()
        local Hw = require("chatgpt/hwkbd")
        local klog = ""
        local ok_ds, DataStorage = pcall(require, "datastorage")
        local f = ok_ds and io.open(DataStorage:getDataDir() .. "/crash.log", "r")
        if f then
            local size = f:seek("end") or 0
            f:seek("set", math.max(0, size - 80000))
            local t = f:read("*a") or ""
            f:close()
            local lines = {}
            for line in t:gmatch("[^\n]+") do
                if line:find("ChatGPT", 1, true) or line:find("eyboard") or line:find("nput") then
                    lines[#lines + 1] = line
                end
            end
            klog = table.concat(lines, "\n", math.max(1, #lines - 40))
        end
        Api.post("/api/diag", { reason = reason, extra = extra, bt = out, keyboards = Hw.state(),
                                keyboard_count = Hw.count(), koreader = klog }, function() end)
    end) end, 60)
end

-- Paired headsets: { { mac, connected, name } }
function Audio.parse_list(out)
    local list = {}
    for line in (out or ""):gmatch("[^\n]+") do
        local mac, c, name = line:match("^(%x%x:%x%x:%x%x:%x%x:%x%x:%x%x)\t(%S+)\t(.*)$")
        if mac then list[#list + 1] = { mac = mac, connected = c == "1", name = name, icon = c } end
    end
    return list
end

return Audio
