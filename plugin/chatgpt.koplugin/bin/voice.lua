-- ChatGPT for KOReader: moves voice between the headset and the Pi, as a process of its own (KOReader's luajit,
-- run from KOReader's folder so LuaSocket is found). The Sage may have no nc, so this does it:
--
--   luajit voice.lua live HOST PORT HEADER     mic PCM on stdin → Pi; the Pi's voice → stdout (to the headset)
--   luajit voice.lua tts HOST PORT TOKEN PATH  GET PATH from the Pi's HTTP port, the body (raw PCM) → stdout
--
-- HEADER is the relay's first line, "SCG1 <token> <session> <mode> <rate>". Ends when the Pi closes the
-- connection, or on SIGTERM. Messages go to stderr.
package.path = "common/?.lua;" .. package.path
package.cpath = "common/?.so;" .. package.cpath
local bit = require("bit")
local ffi = require("ffi")
local socket = require("socket")

ffi.cdef [[
struct pollfd { int fd; short events; short revents; };
int poll(struct pollfd *fds, unsigned long nfds, int timeout);
long read(int fd, void *buf, unsigned long count);
long write(int fd, const void *buf, unsigned long count);
]]
local C = ffi.C
local POLLIN, POLLERR, POLLHUP = 1, 8, 16

local function log(...)
    io.stderr:write(os.date("%H:%M:%S "), table.concat({ ... }, " "), "\n")
end

local function write_all(fd, s)
    local p = ffi.cast("const char *", s)
    local left, off = #s, 0
    while left > 0 do
        local n = tonumber(C.write(fd, p + off, left))
        if n <= 0 then return false end
        off, left = off + n, left - n
    end
    return true
end

local function connect(host, port)
    local sock = socket.tcp()
    sock:settimeout(8)
    local ok, err = sock:connect(host, tonumber(port))
    if not ok then
        log("connect failed", host, port, tostring(err))
        os.exit(3)
    end
    sock:setoption("tcp-nodelay", true)
    return sock
end

local mode = arg[1]

if mode == "tts" then
    local host, port, token, path = arg[2], arg[3], arg[4], arg[5]
    local sock = connect(host, port)
    sock:send("GET " .. path .. " HTTP/1.0\r\nHost: " .. host .. "\r\nAuthorization: Bearer " .. token ..
        "\r\nConnection: close\r\n\r\n")
    sock:settimeout(60)
    local status = sock:receive("*l")
    if not status or not status:match(" 200") then
        log("tts:", tostring(status))
        os.exit(4)
    end
    repeat
        local line = sock:receive("*l")
    until not line or line == ""
    while true do
        local data, err, partial = sock:receive(8192)
        local chunk = data or partial
        if chunk and #chunk > 0 then
            if not write_all(1, chunk) then break end
        end
        if not data then
            if err ~= "timeout" then break end
        end
    end
    os.exit(0)
end

-- live / dictate / rec
local host, port, header = arg[2], arg[3], arg[4]
local sock = connect(host, port)
sock:send(header .. "\n")
sock:settimeout(0)
local fd = sock:getfd()
local fds = ffi.new("struct pollfd[2]")
fds[0].fd, fds[0].events = 0, POLLIN
fds[1].fd, fds[1].events = fd, POLLIN
local buf = ffi.new("char[4096]")
local mic_open = true
-- CHATGPT_FAKE_MIC: a raw 16 kHz file instead of the headset, at real time, then silence (emulator tests)
local fake = os.getenv("CHATGPT_FAKE_MIC")
local fake_data, fake_pos, fake_next = nil, 1, socket.gettime()
if fake then
    local f = io.open(fake, "rb")
    fake_data = f and f:read("*a") or ""
    if f then f:close() end
    mic_open = false
end
local sent, received = 0, 0
local last_log = os.time()
while true do
    fds[0].fd = mic_open and 0 or -1
    local n = C.poll(fds, 2, fake and 50 or 500)
    if n < 0 then break end
    if fake and socket.gettime() >= fake_next then
        fake_next = fake_next + 0.1
        local chunk = fake_data:sub(fake_pos, fake_pos + 3199)
        fake_pos = fake_pos + 3200
        if #chunk < 3200 then chunk = chunk .. string.rep("\0", 3200 - #chunk) end
        sock:settimeout(5)
        local ok = sock:send(chunk)
        sock:settimeout(0)
        if not ok then break end
        sent = sent + #chunk
        if fake_pos > #fake_data + 32000 * 90 then break end
    end
    if mic_open and bit.band(fds[0].revents, POLLIN + POLLERR + POLLHUP) ~= 0 then
        local got = tonumber(C.read(0, buf, 4096))
        if got <= 0 then
            mic_open = false
            log("mic ended")
            sock:shutdown("send")
        else
            local data = ffi.string(buf, got)
            sock:settimeout(5)
            local ok, err = sock:send(data)
            sock:settimeout(0)
            if not ok then
                log("send:", tostring(err))
                break
            end
            sent = sent + got
        end
    end
    if bit.band(fds[1].revents, POLLIN + POLLERR + POLLHUP) ~= 0 then
        local data, err, partial = sock:receive(8192)
        local chunk = data or partial
        if chunk and #chunk > 0 then
            received = received + #chunk
            if not write_all(1, chunk) then
                log("speaker closed")
                -- keep the mic going (dictation and recording have no speaker)
            end
        end
        if not data and err == "closed" then
            log("pi closed")
            break
        end
    end
    if os.time() - last_log >= 30 then
        last_log = os.time()
        log("sent", sent, "received", received)
    end
end
log("end: sent", sent, "received", received)
sock:close()
os.exit(0)
