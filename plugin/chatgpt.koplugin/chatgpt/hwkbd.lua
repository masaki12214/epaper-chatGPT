-- A Bluetooth or USB keyboard while ChatGPT is open. KOReader's External keyboard plugin only works over USB OTG,
-- and koreader.sh stops Bluetooth, so this opens keyboards itself: at start, when one appears (KOReader's hotplug
-- event, or a poll after bin/bt.sh connected one), with the full key map (plus - = [ ] ` that KOReader leaves out,
-- which 注音 needs). When ChatGPT closes, the devices it opened are closed and the key map is given back.
local Device = require("device")
local bit = require("bit")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")

local Hw = { opened = {}, saved = nil }

local EXTRA = { [12] = "-", [13] = "=", [26] = "[", [27] = "]", [41] = "`" }

local function keymap()
    local ok, map = pcall(dofile, "plugins/externalkeyboard.koplugin/event_map_keyboard.lua")
    if not ok or type(map) ~= "table" then
        map = {
            [1] = "Back", [2] = "1", [3] = "2", [4] = "3", [5] = "4", [6] = "5", [7] = "6", [8] = "7", [9] = "8",
            [10] = "9", [11] = "0", [14] = "Backspace", [15] = "Tab", [16] = "Q", [17] = "W", [18] = "E",
            [19] = "R", [20] = "T", [21] = "Y", [22] = "U", [23] = "I", [24] = "O", [25] = "P", [28] = "Press",
            [29] = "LCtrl", [30] = "A", [31] = "S", [32] = "D", [33] = "F", [34] = "G", [35] = "H", [36] = "J",
            [37] = "K", [38] = "L", [39] = ":", [40] = "'", [42] = "Shift", [43] = "\\", [44] = "Z", [45] = "X",
            [46] = "C", [47] = "V", [48] = "B", [49] = "N", [50] = "M", [51] = ",", [52] = ".", [53] = "/",
            [54] = "Shift", [56] = "LAlt", [57] = " ", [58] = "CapsLock", [96] = "Press", [97] = "Ctrl",
            [100] = "RAlt", [102] = "Home", [103] = "Up", [104] = "LPgBack", [105] = "Left", [106] = "Right",
            [107] = "End", [108] = "Down", [109] = "LPgFwd", [111] = "Del",
        }
    end
    for code, name in pairs(EXTRA) do map[code] = map[code] or name end
    -- Shift as a key of its own (KOReader swallows modifier presses), so a lone Shift can switch 中/英
    map[42], map[54] = "ShiftL", "ShiftR"
    return map
end

local function apply_map()
    if not Hw.saved then
        Hw.saved = { event_map = Device.input.event_map, hasKeyboard = Device.hasKeyboard, hasKeys = Device.hasKeys }
    end
    local merged = {}
    for k, v in pairs(Device.input.event_map) do merged[k] = v end
    for k, v in pairs(keymap()) do merged[k] = v end
    Device.input.event_map = merged
    -- the device caps KOReader's External keyboard plugin sets for a keyboard (the Sage has no keys of its own)
    local yes = function() return true end
    Device.hasKeyboard = yes
    Device.hasKeys = yes
end

-- Keyboards by /proc/bus/input/devices: handlers with an eventN and a long KEY bitmap (letters).
local function scan_proc()
    local f = io.open("/proc/bus/input/devices", "r")
    if not f then return {} end
    local text = f:read("*a")
    f:close()
    local found = {}
    for dev in (text .. "\n\n"):gmatch("(.-)\n\n") do
        local name = dev:match('N: Name="([^"]*)"') or "?"
        local sysfs = dev:match("S: Sysfs=([^\n]*)") or ""
        local ev = dev:match("H: Handlers=[^\n]*(event%d+)")
        local keys = dev:match("B: KEY=([%x ]+)")
        local evbits = dev:match("B: EV=(%x+)")
        if ev and keys and evbits then
            -- letters live in the first word of the bitmap (codes 16–50); a keyboard has a full one
            local words = {}
            for w in keys:gmatch("%x+") do words[#words + 1] = w end
            local low = words[#words] or "0"
            local has_letters = #low >= 8 and tonumber(low:sub(-8), 16) and
                bit.band(tonumber(low:sub(-8), 16), 0x03FF0000) == 0x03FF0000 -- q..p (codes 16..25)
            local lname = name:lower()
            local builtin = lname:find("gpio") or lname:find("touch") or lname:find("cyttsp") or lname:find("elan") or
                lname:find("power") or lname:find("hall") or lname:find("mtk") or lname:find("pmic") or lname:find("rtc")
            if has_letters and not builtin then
                found[#found + 1] = { path = "/dev/input/" .. ev, name = name, id = sysfs }
            end
        end
    end
    return found
end

-- Opens every keyboard not open yet. Returns how many keyboards there are. A Bluetooth keyboard that went to sleep
-- and woke up is a new input device, often under the same /dev/input/eventN: the old file descriptor is dead, so a
-- device is known by its sysfs path (inputN, new every time), and a changed one is closed and opened again.
-- force: close and open them all (ChatGPT opening, the "connect" button), because whatever was open before may be
-- dead. (12/15: a keyboard already connected when ChatGPT opened could not type until it was connected again.)
local function close_path(path)
    pcall(Device.input.close, Device.input, path)
    -- KOReader keeps the path when its close reports no success: then it would never open the new device
    if Device.input.opened_devices then Device.input.opened_devices[path] = nil end
end

function Hw.refresh(force)
    if not Device:isKobo() and not os.getenv("CHATGPT_HWKBD") then
        return Hw.count()
    end
    local found = scan_proc()
    Hw.seen = #found
    Hw.ids = Hw.ids or {}
    for _, k in ipairs(found) do
        local stale = Hw.opened[k.path] and (force or Hw.ids[k.path] ~= k.id)
        if (stale or not Hw.opened[k.path]) and lfs.attributes(k.path, "mode") then
            if stale or (Device.input.opened_devices and Device.input.opened_devices[k.path]) then
                close_path(k.path)
                Hw.opened[k.path] = nil
            end
            local ok, fd = pcall(Device.input.open, Device.input, k.path, k.name)
            if ok and fd then
                Hw.opened[k.path] = k.name
                Hw.ids[k.path] = k.id
                Hw.last_error = nil
                logger.info("ChatGPT: keyboard", k.name, "@", k.path, k.id, stale and "(reopened)" or "")
            else
                Hw.last_error = k.name .. "：" .. tostring(fd)
                logger.warn("ChatGPT: could not open keyboard", k.path, fd)
            end
            apply_map()
        end
    end
    -- gone ones
    local here = {}
    for _, k in ipairs(found) do here[k.path] = true end
    for path in pairs(Hw.opened) do
        if not here[path] or not lfs.attributes(path, "mode") then
            Hw.forget(path)
        end
    end
    return Hw.count()
end

function Hw.forget(path)
    if not Hw.opened[path] then return end
    close_path(path)
    Hw.opened[path] = nil
    if Hw.ids then Hw.ids[path] = nil end
end

-- What KOReader has open, for /api/diag.
function Hw.state()
    local t = {}
    for path, name in pairs(Hw.opened) do t[#t + 1] = path .. " " .. name .. " " .. tostring(Hw.ids and Hw.ids[path]) end
    local o = {}
    for path in pairs(Device.input.opened_devices or {}) do o[#o + 1] = path end
    return "ours: " .. table.concat(t, "; ") .. " | KOReader open: " .. table.concat(o, " ") ..
        " | last error: " .. tostring(Hw.last_error)
end

-- The keyboards open now. (Not Device.hasKeyboard: KOReader's own keyboard support sets it when the hereu shows up
-- and never clears it, so a keyboard turned off still counted and the screen keyboard stayed hidden. The Sage has
-- no keyboard of its own.)
function Hw.count()
    local n = 0
    for _ in pairs(Hw.opened) do n = n + 1 end
    return n
end

function Hw.names()
    local t = {}
    for _, name in pairs(Hw.opened) do t[#t + 1] = name end
    return t
end

-- On close of ChatGPT: our devices closed, the key map back.
function Hw.release()
    for path in pairs(Hw.opened) do Hw.forget(path) end
    if Hw.saved then
        Device.input.event_map = Hw.saved.event_map
        Device.hasKeyboard = Hw.saved.hasKeyboard
        Device.hasKeys = Hw.saved.hasKeys
        Hw.saved = nil
    end
end

-- ------------------------------------------------------------------ keys → text

local SHIFTED = {
    ["1"] = "!", ["2"] = "@", ["3"] = "#", ["4"] = "$", ["5"] = "%", ["6"] = "^", ["7"] = "&", ["8"] = "*",
    ["9"] = "(", ["0"] = ")", ["-"] = "_", ["="] = "+", ["["] = "{", ["]"] = "}", ["\\"] = "|", [";"] = ":",
    ["'"] = "\"", [","] = "<", ["."] = ">", ["/"] = "?", ["`"] = "~",
}

-- The character of a key event, as typed on a US keyboard, or nil (not a character key).
-- Returns ch (lowercase for letters without Shift), and whether Shift was down.
function Hw.char(key, caps, shift_held)
    local name = key.key
    if type(name) ~= "string" then return nil end
    local shift = shift_held or (key.modifiers and key.modifiers.Shift)
    if key.modifiers and (key.modifiers.Ctrl or key.modifiers.Alt or key.modifiers.Meta) then return nil end
    if name == ":" then name = ";" end -- KOReader's map names the ;: key ":"
    if #name ~= 1 then return nil end
    if name:match("%a") then
        local up = (shift and not caps) or (caps and not shift)
        return up and name:upper() or name:lower(), shift
    end
    if shift then return SHIFTED[name] or name, true end
    return name, false
end

return Hw
