-- Non-blocking HTTP/1.0 over LuaSocket, polled from UIManager timers: KOReader never waits on the network, so
-- taps are answered while a reply streams in. Plain HTTP to the Pi (LAN or tailnet), Connection: close.
local UIManager = require("ui/uimanager")
local socket = require("socket")

local Net = {}

local TICK = 0.08

local function now()
    return socket.gettime()
end

-- req: host, port, method, path, headers (table), body (string), timeout (s, whole request; idle for streams),
-- connect_timeout, stream (true: on_line for every line of the body as it arrives),
-- on_line(line), on_done(status, body), on_error(message). Returns a handle with :cancel().
function Net.request(req)
    local h = { cancelled = false }
    local sock = socket.tcp()
    sock:settimeout(0)
    local state = "connecting"
    local started, last_data = now(), now()
    local out = {}
    local body = (req.body or "")
    local lines = { string.format("%s %s HTTP/1.0", req.method or "GET", req.path), "Host: " .. req.host }
    for k, v in pairs(req.headers or {}) do
        lines[#lines + 1] = k .. ": " .. v
    end
    if req.method == "POST" or req.method == "PUT" then
        lines[#lines + 1] = "Content-Length: " .. #body
    end
    lines[#lines + 1] = "Connection: close"
    local payload = table.concat(lines, "\r\n") .. "\r\n\r\n" .. body
    local sent = 0
    local buf, head_done, status, clen = "", false, nil, nil
    local body_parts, body_len = {}, 0
    local finished = false

    local function finish(ok, a, b)
        if finished then return end
        finished = true
        pcall(sock.close, sock)
        if h.cancelled then return end
        if ok then
            if req.on_done then req.on_done(a, b) end
        elseif req.on_error then
            req.on_error(a)
        end
    end

    local function feed(data)
        last_data = now()
        if not head_done then
            buf = buf .. data
            local i = buf:find("\r\n\r\n", 1, true)
            if not i then return end
            local head = buf:sub(1, i - 1)
            data = buf:sub(i + 4)
            buf = ""
            head_done = true
            status = tonumber(head:match("^HTTP/%d%.%d (%d+)")) or 0
            clen = tonumber(head:lower():match("\ncontent%-length:%s*(%d+)"))
        end
        if data == "" then return end
        if req.stream and status == 200 then
            buf = buf .. data
            while true do
                local j = buf:find("\n", 1, true)
                if not j then break end
                local line = buf:sub(1, j - 1)
                buf = buf:sub(j + 1)
                if line ~= "" and req.on_line and not h.cancelled then
                    req.on_line(line)
                end
            end
        else
            body_parts[#body_parts + 1] = data
            body_len = body_len + #data
        end
    end

    local poll
    poll = function()
        if h.cancelled or finished then return end
        local t = now()
        if state == "connecting" then
            local _, w = socket.select(nil, { sock }, 0)
            if w and #w > 0 then
                local ok, err = sock:connect(req.host, req.port)
                if ok or err == "already connected" then
                    state = "sending"
                elseif err ~= "timeout" and err ~= "Operation already in progress" then
                    return finish(false, "connect: " .. tostring(err))
                end
            end
            if state == "connecting" and t - started > (req.connect_timeout or 4) then
                return finish(false, "timeout")
            end
        end
        if state == "sending" then
            local i, err, partial = sock:send(payload, sent + 1)
            if i then
                sent = i
            elseif err == "timeout" then
                sent = partial or sent
            else
                return finish(false, "send: " .. tostring(err))
            end
            if sent >= #payload then
                state = "receiving"
                last_data = t
            end
        end
        if state == "receiving" then
            for _ = 1, 16 do
                local data, err, partial = sock:receive(16384)
                local got = data or partial
                if got and got ~= "" then feed(got) end
                if h.cancelled then return end
                if err == "closed" then
                    if req.stream and status == 200 and buf ~= "" and req.on_line then
                        req.on_line(buf)
                        buf = ""
                    end
                    if not head_done then
                        return finish(false, "closed")
                    end
                    return finish(true, status, table.concat(body_parts))
                elseif err == "timeout" then
                    break
                elseif err then
                    return finish(false, "receive: " .. tostring(err))
                end
            end
            if clen and head_done and body_len >= clen and not req.stream then
                return finish(true, status, table.concat(body_parts))
            end
            local limit = req.timeout or 30
            if (req.stream and t - last_data > limit) or (not req.stream and t - started > limit) then
                return finish(false, "timeout")
            end
        end
        UIManager:scheduleIn(TICK, poll)
    end

    local ok, err = sock:connect(req.host, req.port)
    if ok then
        state = "sending"
    elseif err ~= "timeout" and err ~= "Operation already in progress" then
        UIManager:nextTick(function() finish(false, "connect: " .. tostring(err)) end)
        return h
    end
    UIManager:nextTick(poll)

    function h:cancel()
        if self.cancelled then return end
        self.cancelled = true
        UIManager:unschedule(poll)
        pcall(sock.close, sock)
    end

    return h
end

return Net
