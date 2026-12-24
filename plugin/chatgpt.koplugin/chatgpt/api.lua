-- The relay (server.py on a small home server): finding it (home LAN, else the tailnet, bringing Tailscale up
-- through InkVT's tailscale.sh when it is there), JSON calls, reply streams that pick up again after a drop,
-- and a small cache so the chat list and the last chats open instantly and offline.
local DataStorage = require("datastorage")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local rapidjson = require("rapidjson")

local Net = require("chatgpt/net")
local Shell = require("chatgpt/shell")

local Api = {
    port = tonumber(os.getenv("CHATGPT_PORT") or "") or 8690,
    host = nil,
    checked = 0,
}

-- Where the relay is: not in the code, so that nobody's addresses are published. Read from the first of
--   CHATGPT_HOSTS (comma-separated, replaces the rest), koreader/settings/chatgpt_hosts, or hosts.txt next to
--   main.lua (kept out of git; see hosts.example.txt). Lines: "lan 192.168.1.20" (any number) and
--   "tailnet 100.x.y.z" (one, tried last and brought up through Tailscale when away from home).
local LAN, TAILNET = {}, nil
local TS_SH = "/mnt/onboard/.adds/inkvt/ts.sh"
local NETLOG = "/tmp/chatgpt-net.log"

local SETTINGS = DataStorage:getSettingsDir()
local CACHE = SETTINGS .. "/chatgpt"

local function read_file(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

local PLUGIN_DIR = debug.getinfo(1, "S").source:gsub("^@", ""):gsub("/chatgpt/api%.lua$", "")
local hosts_loaded = false

local function load_hosts()
    if hosts_loaded then return end
    hosts_loaded = true
    local text = read_file(SETTINGS .. "/chatgpt_hosts") or read_file(PLUGIN_DIR .. "/hosts.txt") or ""
    for line in text:gmatch("[^\r\n]+") do
        local kind, addr = line:match("^%s*(%a+)%s+(%S+)")
        if kind == "lan" then
            LAN[#LAN + 1] = addr
        elseif kind == "tailnet" then
            TAILNET = addr
        end
    end
end

local function write_file(path, data)
    local tmp = path .. ".tmp"
    local f = io.open(tmp, "wb")
    if not f then return false end
    f:write(data)
    f:close()
    return os.rename(tmp, path)
end

function Api.token()
    if Api._token then return Api._token end
    local t = os.getenv("CHATGPT_TOKEN") or read_file(SETTINGS .. "/chatgpt_token") or ""
    Api._token = t:gsub("%s+", "")
    return Api._token
end

function Api.hosts()
    local env = os.getenv("CHATGPT_HOSTS")
    if env then
        local list = {}
        for h in env:gmatch("[^,]+") do list[#list + 1] = h end
        return list
    end
    load_hosts()
    local list = {}
    if Api.host then list[1] = Api.host end
    for _, h in ipairs(LAN) do
        if h ~= Api.host then list[#list + 1] = h end
    end
    if TAILNET and TAILNET ~= Api.host then list[#list + 1] = TAILNET end
    return list
end

local function decode(s)
    local ok, v = pcall(rapidjson.decode, s)
    if ok then return v end
    return nil
end
Api.decode = decode

function Api.encode(v)
    return rapidjson.encode(v)
end

-- ------------------------------------------------------------------ finding the Pi

local probing = nil

local function probe(hosts, timeout, cb)
    local left, done = #hosts, false
    local handles = {}
    if left == 0 then return cb(nil) end
    for _, host in ipairs(hosts) do
        handles[#handles + 1] = Net.request{
            host = host, port = Api.port, method = "GET", path = "/api/ping",
            headers = { Authorization = "Bearer " .. Api.token() },
            connect_timeout = timeout, timeout = timeout + 2,
            on_done = function(status, body)
                left = left - 1
                if done then return end
                if status == 200 then
                    done = true
                    for _, other in ipairs(handles) do other:cancel() end
                    cb(host)
                elseif status == 401 then
                    done = true
                    cb(nil, "unauthorized")
                elseif left == 0 then
                    cb(nil)
                end
            end,
            on_error = function()
                left = left - 1
                if not done and left == 0 then cb(nil) end
            end,
        }
    end
end

local function tailscale_running()
    local p = io.popen("pidof tailscaled 2>/dev/null")
    local out = p and p:read("*a") or ""
    if p then p:close() end
    return out:match("%d") ~= nil
end

local function netlog(text)
    local f = io.open(NETLOG, "a")
    if f then
        f:write(os.date("%H:%M:%S "), text, "\n")
        f:close()
    end
end

-- Outside: Tailscale (InkVT's ts.sh; leaving InkVT stops it). Started here and left running, waited for up to
-- ~100 s while the Pi is tried every 3 s, restarted once if still not through after 45 s. (12/15: tailscale.sh up
-- gave up after 30 s and stopped tailscaled again, and the screen only said "都試過了".) cb(host) or cb(nil, msg).
local function bring_tailnet(status, cb)
    local t0, restarted = os.time(), false
    local q = Shell.quote(TS_SH)
    local check
    local function start(after)
        Shell.run("sh " .. q .. " start", function(_, out)
            netlog("ts start: " .. (out or ""):gsub("\n", " "))
            after()
        end, 30)
    end
    check = function()
        local elapsed = os.time() - t0
        if status then status(string.format("在外面：連 Tailscale…（%d 秒）", elapsed)) end
        probe({ TAILNET }, 3, function(host)
            if host then
                netlog("tailnet ok after " .. elapsed .. " s")
                return cb(host)
            end
            Shell.run("sh " .. q .. " state", function(_, out)
                local st = (out or ""):match("%S+") or "Stopped"
                netlog("state " .. st .. " at " .. elapsed .. " s")
                if st == "NeedsLogin" then
                    return cb(nil, "Tailscale 要重新登入：打開 InkVT，執行 sh ts.sh login")
                end
                if elapsed >= 45 and not restarted then
                    restarted = true
                    netlog("restart tailscaled")
                    return Shell.run("sh " .. q .. " stop", function() start(check) end, 30)
                end
                if elapsed >= 100 then
                    return cb(nil, "Tailscale 連不上（" .. st .. "）。這個 Wi-Fi 能上網嗎？")
                end
                if st == "Stopped" and not restarted and elapsed >= 6 then
                    restarted = true
                    return start(check)
                end
                UIManager:scheduleIn(3, check)
            end, 10)
        end)
    end
    if tailscale_running() then check() else start(check) end
end

-- cb(ok, message). status(text) is told what is going on, for the screen.
function Api.connect(cb, status)
    if Api.host and os.time() - Api.checked < 45 then
        return cb(true)
    end
    if probing then
        table.insert(probing, cb)
        return
    end
    probing = { cb }
    local function done(ok, msg)
        local list = probing
        probing = nil
        for _, f in ipairs(list) do f(ok, msg) end
    end
    local function attempt()
        if status then status("連線中…") end
        probe(Api.hosts(), 2.5, function(host, why)
            if host then
                Api.host, Api.checked = host, os.time()
                return done(true)
            end
            if why == "unauthorized" then
                return done(false, "Pi 不認得這台 Kobo（金鑰不對），請重新執行 chatgpt-install.sh")
            end
            if TAILNET and lfs.attributes(TS_SH, "mode") == "file" then
                netlog("LAN and tailnet not answering, bringing Tailscale up")
                return bring_tailnet(status, function(h2, msg)
                    if h2 then
                        Api.host, Api.checked = h2, os.time()
                        return done(true)
                    end
                    done(false, msg)
                end)
            end
            if #Api.hosts() == 0 then
                return done(false, "還沒設定中繼的位址：在 koreader/settings/chatgpt_hosts 寫上 lan <IP>（見 README）。")
            end
            done(false, "連不到 Pi。家裡的 Wi-Fi 有開嗎？在外面需要 Tailscale（InkVT 裡 sh ts-install.sh）。")
        end)
    end
    if os.getenv("CHATGPT_HOSTS") or NetworkMgr:isConnected() then
        attempt()
    else
        if status then status("開啟 Wi-Fi…") end
        NetworkMgr:runWhenConnected(attempt)
    end
end

function Api.forget_host()
    Api.checked = 0
end

-- ------------------------------------------------------------------ calls

-- cb(ok, data or message)
function Api.call(method, path, body, cb, opts)
    opts = opts or {}
    Api.connect(function(ok, msg)
        if not ok then return cb(false, msg) end
        local payload = body and rapidjson.encode(body) or nil
        Net.request{
            host = Api.host, port = Api.port, method = method, path = path,
            headers = { Authorization = "Bearer " .. Api.token(), ["Content-Type"] = "application/json" },
            body = payload, timeout = opts.timeout or 40, connect_timeout = 4,
            on_done = function(status, text)
                local data = decode(text or "")
                if status == 200 and data then
                    Api.checked = os.time()
                    return cb(true, data)
                end
                if status == 401 then
                    return cb(false, "Pi 不認得這台 Kobo（金鑰不對）")
                end
                cb(false, (data and data.error) or ("Pi 回應錯誤 " .. tostring(status)))
            end,
            on_error = function(err)
                logger.warn("ChatGPT: request failed", path, err)
                Api.forget_host()
                if not opts.retried then
                    opts.retried = true
                    return Api.call(method, path, body, cb, opts)
                end
                cb(false, "連線中斷：" .. tostring(err))
            end,
        }
    end, opts.status)
end

function Api.get(path, cb, opts) return Api.call("GET", path, nil, cb, opts) end
function Api.post(path, body, cb, opts) return Api.call("POST", path, body, cb, opts) end

-- Follows the events of a reply or a voice session. h.on_event(ev) for each; h.on_close() after the last one
-- ("done"/"end") or when it gave up (h.on_fail(message) first). Drops are picked up again with the count so far.
function Api.follow(id, h)
    local f = { count = h.from or 0, stopped = false, tries = 0 }
    local terminal = { done = true, ["end"] = true }
    local current
    local function open()
        if f.stopped then return end
        Api.connect(function(ok, msg)
            if f.stopped then return end
            if not ok then
                f.tries = f.tries + 1
                if f.tries > 6 then
                    if h.on_fail then h.on_fail(msg) end
                    return
                end
                return UIManager:scheduleIn(2, open)
            end
            local finished = false
            current = Net.request{
                host = Api.host, port = Api.port, method = "GET",
                path = "/api/stream?id=" .. id .. "&from=" .. f.count,
                headers = { Authorization = "Bearer " .. Api.token() },
                stream = true, timeout = 35, connect_timeout = 4,
                on_line = function(line)
                    local ev = decode(line)
                    if not ev then return end
                    f.count = f.count + 1
                    f.tries = 0
                    if ev.t == "hb" then f.count = f.count - 1 return end
                    if h.on_event then h.on_event(ev) end
                    if terminal[ev.t] then finished = true end
                end,
                on_done = function(status)
                    if f.stopped then return end
                    if finished then
                        f.stopped = true
                        if h.on_close then h.on_close() end
                        return
                    end
                    if status == 404 then
                        f.stopped = true
                        if h.on_fail then h.on_fail("回覆不見了") end
                        return
                    end
                    f.tries = f.tries + 1
                    if f.tries > 8 then
                        if h.on_fail then h.on_fail("回覆的連線一直中斷") end
                        return
                    end
                    UIManager:scheduleIn(1.5, open)
                end,
                on_error = function()
                    if f.stopped then return end
                    Api.forget_host()
                    f.tries = f.tries + 1
                    if f.tries > 8 then
                        if h.on_fail then h.on_fail("回覆的連線一直中斷") end
                        return
                    end
                    UIManager:scheduleIn(1.5, open)
                end,
            }
        end, h.status)
    end
    open()
    function f:stop()
        self.stopped = true
        if current then current:cancel() end
    end
    return f
end

-- ------------------------------------------------------------------ cache (settings/chatgpt/)

function Api.cache_get(name)
    local s = read_file(CACHE .. "/" .. name .. ".json")
    return s and decode(s) or nil
end

function Api.cache_put(name, value)
    if lfs.attributes(CACHE, "mode") ~= "directory" then lfs.mkdir(CACHE) end
    local ok, s = pcall(rapidjson.encode, value)
    if ok then write_file(CACHE .. "/" .. name .. ".json", s) end
end

function Api.cache_drop(name)
    os.remove(CACHE .. "/" .. name .. ".json")
end

-- ------------------------------------------------------------------ pictures (settings/chatgpt/img/)

local IMG_DIR = CACHE .. "/img"
local IMG_KEEP = 80  -- files kept on the Kobo (about 20 MB); the oldest go first

local function prune_img_dir()
    local files = {}
    for f in lfs.dir(IMG_DIR) do
        if f:match("%.jpg$") then
            files[#files + 1] = { f = f, t = lfs.attributes(IMG_DIR .. "/" .. f, "modification") or 0 }
        end
    end
    if #files <= IMG_KEEP then return end
    table.sort(files, function(a, b) return a.t < b.t end)
    for i = 1, #files - IMG_KEEP do os.remove(IMG_DIR .. "/" .. files[i].f) end
end

-- A picture as JPEG bytes, w pixels wide, grayscale: from the Kobo's own copy, else from the Pi (then kept).
-- cb(data) or cb(nil, message).
function Api.image(id, w, cb)
    if not tostring(id):match("^[0-9a-f]+$") then return cb(nil, "bad id") end
    local path = string.format("%s/%s_%d.jpg", IMG_DIR, id, w)
    local data = read_file(path)
    if data and #data > 0 then return cb(data) end
    Api.connect(function(ok, msg)
        if not ok then return cb(nil, msg) end
        Net.request{
            host = Api.host, port = Api.port, method = "GET",
            path = string.format("/api/img?id=%s&w=%d", id, w),
            headers = { Authorization = "Bearer " .. Api.token() },
            timeout = 60, connect_timeout = 4,
            on_done = function(status, body)
                if status ~= 200 or not body or #body < 100 then
                    return cb(nil, "Pi 回應錯誤 " .. tostring(status))
                end
                if lfs.attributes(CACHE, "mode") ~= "directory" then lfs.mkdir(CACHE) end
                if lfs.attributes(IMG_DIR, "mode") ~= "directory" then lfs.mkdir(IMG_DIR) end
                write_file(path, body)
                pcall(prune_img_dir)
                cb(body)
            end,
            on_error = function(err)
                Api.forget_host()
                cb(nil, "連線中斷：" .. tostring(err))
            end,
        }
    end)
end

Api.CACHE = CACHE
Api.SETTINGS = SETTINGS
-- The first configured address, for links shown before a connection is made.
function Api.default_host()
    if Api.host then return Api.host end
    return Api.hosts()[1] or "relay"
end

return Api
