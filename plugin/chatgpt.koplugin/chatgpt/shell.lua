-- Runs shell commands without blocking KOReader: the command goes to the background, its output and exit code to
-- files in /tmp, and a timer picks them up. Shell.read is for the quick ones (kill, a file).
local UIManager = require("ui/uimanager")

local Shell = {}

local POLL = 0.4
local seq = 0

function Shell.quote(s)
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function read_file(path)
    local f = io.open(path, "r")
    if not f then
        return nil
    end
    local text = f:read("*a")
    f:close()
    return text
end
Shell.read_file = read_file

-- callback(ok, output, rc), once. timeout (seconds) wraps the command in timeout(1).
function Shell.run(cmd, callback, timeout)
    seq = seq + 1
    local base = string.format("/tmp/chatgpt-run-%d-%d", os.time() % 100000, seq)
    os.remove(base .. ".rc")
    if timeout then
        cmd = string.format("timeout %d sh -c %s", timeout, Shell.quote(cmd))
    end
    os.execute(string.format("( ( %s ) >%s.out 2>&1 </dev/null; echo $? >%s.tmp; mv -f %s.tmp %s.rc ) >/dev/null 2>&1 &",
        cmd, base, base, base, base))
    local function poll()
        local rc = read_file(base .. ".rc")
        if not rc then
            UIManager:scheduleIn(POLL, poll)
            return
        end
        local out = read_file(base .. ".out") or ""
        os.remove(base .. ".rc")
        os.remove(base .. ".out")
        rc = tonumber(rc) or -1
        if callback then
            callback(rc == 0, out, rc)
        end
    end
    UIManager:scheduleIn(POLL, poll)
end

-- Output of a quick command, at once.
function Shell.read(cmd)
    local p = io.popen(cmd .. " 2>/dev/null")
    if not p then
        return ""
    end
    local out = p:read("*a") or ""
    p:close()
    return out
end

-- The "msg: ..." line a script left for the screen, if any.
function Shell.message(out)
    return out and out:match("msg: ([^\n]+)") or nil
end

return Shell
