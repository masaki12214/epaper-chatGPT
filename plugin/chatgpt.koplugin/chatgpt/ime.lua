-- Zhuyin (注音) input: syllables are built from the symbols typed (initial, medial, final, tone; space is the
-- first tone), converted as a whole sentence with McBopomofo's phrase frequencies (dict/zhuyin.dict, binary
-- searched on disk), and can be chosen from the front, phrase by phrase, like the phone keyboards. After a commit
-- it offers phrases that usually follow (聯想). Words the user picks are remembered and rank higher next time.
local DataStorage = require("datastorage")
local rapidjson = require("rapidjson")

local Ime = {}
Ime.__index = Ime

local DIR = (debug.getinfo(1, "S").source:match("^@(.*)/chatgpt/ime%.lua$") or ".") .. "/dict"
local USER_FILE = DataStorage:getSettingsDir() .. "/chatgpt/ime_user.json"
local LOG_TOTAL = 7.354503
local MAX_PHRASE = 6

local CLASS = {}
for ch in ("ㄅㄆㄇㄈㄉㄊㄋㄌㄍㄎㄏㄐㄑㄒㄓㄔㄕㄖㄗㄘㄙ"):gmatch("[%z\1-\127\194-\244][\128-\191]*") do CLASS[ch] = "i" end
for ch in ("ㄧㄨㄩ"):gmatch("[%z\1-\127\194-\244][\128-\191]*") do CLASS[ch] = "m" end
for ch in ("ㄚㄛㄜㄝㄞㄟㄠㄡㄢㄣㄤㄥㄦ"):gmatch("[%z\1-\127\194-\244][\128-\191]*") do CLASS[ch] = "f" end
for ch in ("ˊˇˋ˙"):gmatch("[%z\1-\127\194-\244][\128-\191]*") do CLASS[ch] = "t" end
Ime.CLASS = CLASS

-- Standard (大千) layout of a physical keyboard.
Ime.KEYMAP = {
    ["1"] = "ㄅ", q = "ㄆ", a = "ㄇ", z = "ㄈ", ["2"] = "ㄉ", w = "ㄊ", s = "ㄋ", x = "ㄌ", e = "ㄍ", d = "ㄎ",
    c = "ㄏ", r = "ㄐ", f = "ㄑ", v = "ㄒ", ["5"] = "ㄓ", t = "ㄔ", g = "ㄕ", b = "ㄖ", y = "ㄗ", h = "ㄘ", n = "ㄙ",
    u = "ㄧ", j = "ㄨ", m = "ㄩ", ["8"] = "ㄚ", i = "ㄛ", k = "ㄜ", [","] = "ㄝ", ["9"] = "ㄞ", o = "ㄟ", l = "ㄠ",
    ["."] = "ㄡ", ["0"] = "ㄢ", p = "ㄣ", [";"] = "ㄤ", ["/"] = "ㄥ", ["-"] = "ㄦ", ["3"] = "ˇ", ["4"] = "ˋ",
    ["6"] = "ˊ", ["7"] = "˙",
}

-- ------------------------------------------------------------------ dictionary files

local Dict = {}
Dict.__index = Dict

function Dict.open(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local size = f:seek("end")
    return setmetatable({ f = f, size = size, cache = {}, n = 0 }, Dict)
end

function Dict:find(key)
    local hit = self.cache[key]
    if hit ~= nil then return hit or nil end
    local f, lo, hi = self.f, 0, self.size
    while lo < hi do
        local mid = math.floor((lo + hi) / 2)
        f:seek("set", mid)
        if mid > 0 then f:read("*l") end
        local line = f:read("*l")
        if not line then
            hi = mid
        else
            local k = line:match("^[^\t]*")
            if k < key then lo = mid + 1 else hi = mid end
        end
    end
    f:seek("set", lo)
    if lo > 0 then f:read("*l") end
    local line = f:read("*l")
    local rest = line and line:match("^([^\t]*)\t(.*)$") and select(2, line:match("^([^\t]*)\t(.*)$"))
    if not (line and line:match("^[^\t]*") == key) then rest = nil end
    self.n = self.n + 1
    if self.n > 3000 then
        self.cache, self.n = {}, 0
    end
    self.cache[key] = rest or false
    return rest
end

-- ------------------------------------------------------------------ engine

function Ime.new()
    local self = setmetatable({}, Ime)
    self.dict = Dict.open(DIR .. "/zhuyin.dict")
    self.assoc_dict = Dict.open(DIR .. "/assoc.dict")
    self.user = {}
    local f = io.open(USER_FILE, "rb")
    if f then
        local ok, t = pcall(rapidjson.decode, f:read("*a"))
        f:close()
        if ok and type(t) == "table" then self.user = t end
    end
    self:reset()
    return self
end

function Ime:available()
    return self.dict ~= nil
end

function Ime:reset()
    self.syl = {}
    self.cur = {}
    self.assoc_list = nil
end

function Ime:empty()
    return #self.syl == 0 and not next(self.cur)
end

local function cur_text(cur)
    return (cur.i or "") .. (cur.m or "") .. (cur.f or "")
end

-- Words for a reading: { { w = word, c = count } ... } best first, with the user's picks on top.
function Ime:entries(key)
    if not self.dict then return {} end
    local rest = self.dict:find(key)
    local out = {}
    local user = self.user[key]
    if rest then
        for w, c in rest:gmatch("([^ :]+):(%d+)") do
            local u = user and user[w] or 0
            out[#out + 1] = { w = w, c = tonumber(c) * (1 + u * 4) + u * 1000 }
        end
    end
    if user then
        for w, u in pairs(user) do
            local found = false
            for _, e in ipairs(out) do
                if e.w == w then found = true break end
            end
            if not found then out[#out + 1] = { w = w, c = u * 1000 } end
        end
    end
    table.sort(out, function(a, b) return a.c > b.c end)
    return out
end

local function join(syl, i, j)
    return table.concat(syl, " ", i, j)
end

-- Best sentence for syllables[a..b] (Viterbi over the phrase frequencies).
function Ime:convert(a, b)
    a, b = a or 1, b or #self.syl
    local best, back, word = { [a - 1] = 0 }, {}, {}
    for i = a, b do
        best[i] = -math.huge
        for j = math.max(a - 1, i - MAX_PHRASE), i - 1 do
            if best[j] > -math.huge then
                local e = self:entries(join(self.syl, j + 1, i))[1]
                local score
                local w
                if e then
                    score = best[j] + math.log10(e.c + 1) - LOG_TOTAL
                    w = e.w
                elseif i == j + 1 then
                    score = best[j] - 12
                    w = self.syl[i]
                end
                if score and score > best[i] then
                    best[i], back[i], word[i] = score, j, w
                end
            end
        end
    end
    local parts = {}
    local i = b
    while i >= a do
        table.insert(parts, 1, word[i] or self.syl[i])
        i = back[i] or (i - 1)
    end
    return table.concat(parts)
end

-- What the composer shows while typing: the conversion so far, then the syllable being typed.
function Ime:preedit()
    local s = #self.syl > 0 and self:convert() or ""
    return s .. cur_text(self.cur), #s
end

-- Candidates: { text, n } where n syllables from the front are used (the whole sentence first).
function Ime:candidates()
    if self.assoc_list and self:empty() then
        local out = {}
        for _, w in ipairs(self.assoc_list) do out[#out + 1] = { text = w, assoc = true } end
        return out
    end
    local n = #self.syl
    if n == 0 then return {} end
    local out, seen = {}, {}
    local function add(text, k)
        if not seen[text] then
            seen[text] = true
            out[#out + 1] = { text = text, n = k }
        end
    end
    if n > 1 then add(self:convert(1, n), n) end
    for k = n, 1, -1 do
        for _, e in ipairs(self:entries(join(self.syl, 1, k))) do
            add(e.w, k)
            if #out > 120 then return out end
        end
    end
    if #out == 0 then add(self.syl[1], 1) end
    return out
end

function Ime:learn(cand)
    if not cand.n or cand.n < 1 then return end
    local key = join(self.syl, 1, cand.n)
    self.user[key] = self.user[key] or {}
    self.user[key][cand.text] = (self.user[key][cand.text] or 0) + 1
    self.dirty = true
end

function Ime:save()
    if not self.dirty then return end
    self.dirty = false
    local dir = USER_FILE:match("^(.*)/")
    os.execute("mkdir -p '" .. dir .. "'")
    local f = io.open(USER_FILE .. ".tmp", "wb")
    if f then
        f:write(rapidjson.encode(self.user))
        f:close()
        os.rename(USER_FILE .. ".tmp", USER_FILE)
    end
end

-- Picks a candidate: returns the text to insert.
function Ime:choose(cand)
    if cand.assoc then
        self.assoc_list = nil
        local prefix = self.assoc_prefix or ""
        return cand.text:sub(#prefix + 1)
    end
    local only_part = cand.n < #self.syl or next(self.cur)
    -- the full-sentence conversion is not a word to learn
    if cand.n == 1 or not (cand.n == #self.syl and #self.syl > 1 and cand.text == self:convert()) then
        self:learn(cand)
    end
    for _ = 1, cand.n do table.remove(self.syl, 1) end
    if not only_part then self:set_assoc(cand.text) end
    return cand.text
end

function Ime:set_assoc(text)
    self.assoc_list = nil
    self.assoc_prefix = nil
    if not self.assoc_dict or not text or text == "" then return end
    local last = text:match("[%z\1-\127\194-\244][\128-\191]*$")
    local rest = self.assoc_dict:find(last)
    if not rest then return end
    local list = {}
    for w in rest:gmatch("%S+") do
        list[#list + 1] = w
    end
    self.assoc_list = list
    self.assoc_prefix = last
end

-- Commits everything as converted. Returns the text.
function Ime:commit()
    local cur = cur_text(self.cur)
    if cur ~= "" then
        self.syl[#self.syl + 1] = cur
        self.cur = {}
    end
    if #self.syl == 0 then return "" end
    local text = self:convert()
    self.syl = {}
    self:set_assoc(text)
    return text
end

-- A Zhuyin symbol. Returns true when it was taken.
function Ime:symbol(sym)
    local class = CLASS[sym]
    if not class then return false end
    self.assoc_list = nil
    local cur = self.cur
    if class == "t" then
        if not next(cur) then
            -- a tone right after a finished syllable changes its tone
            local last = self.syl[#self.syl]
            if last then
                self.syl[#self.syl] = last:gsub("[ˊˇˋ˙]$", "") .. (sym)
                return true
            end
            return true
        end
        self.syl[#self.syl + 1] = cur_text(cur) .. sym
        self.cur = {}
        return true
    end
    -- an initial after a medial or final: the user skipped the first tone
    if class == "i" and (cur.m or cur.f) then
        self.syl[#self.syl + 1] = cur_text(cur)
        self.cur = { i = sym }
        return true
    end
    cur[class] = sym
    return true
end

-- Space: first tone, or choose the first candidate. Returns "taken", "commit" (text) or nil (a real space).
function Ime:space()
    if next(self.cur) then
        self.syl[#self.syl + 1] = cur_text(self.cur)
        self.cur = {}
        return "taken"
    end
    if #self.syl > 0 then
        return "commit", self:commit()
    end
    self.assoc_list = nil
    return nil
end

-- Backspace inside the composition. Returns true when it was taken.
function Ime:backspace()
    self.assoc_list = nil
    local cur = self.cur
    if cur.f then cur.f = nil return true end
    if cur.m then cur.m = nil return true end
    if cur.i then cur.i = nil return true end
    local last = table.remove(self.syl)
    if last then
        -- the syllable comes back without its tone, to be finished again
        local base = last:gsub("[ˊˇˋ˙]$", "")
        if base ~= last then
            for ch in base:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
                local c = CLASS[ch]
                if c then self.cur[c] = ch end
            end
        end
        return true
    end
    return false
end

return Ime
