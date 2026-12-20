-- The messages of a conversation as ChatGPT shows them: the user's in a gray bubble on the right, the replies
-- across the page with their status (thinking, searching, the searches made), memory notes, sources and the
-- action icons under them. Laid out once per message (the streaming one again as it grows), scrolled by pages.
local Blitbuffer = require("ffi/blitbuffer")

local D = require("chatgpt/ui/draw")
local Fonts = require("chatgpt/fonts")
local L = require("chatgpt/layout")
local MD = require("chatgpt/md")

local CV = {}
CV.__index = CV

local BUBBLE = Blitbuffer.Color8(0xEC)

local STATUS_TEXT = {
    waiting = "", thinking = "思考中", searching = "搜尋網頁中", writing = "", connecting = "連線中", drawing = "",
}

-- Decoded pictures, shared by every view: key "<id>_<width>" -> { bb } | { loading = true } | { failed = true }.
CV.imgs = {}

local function img_key(id, w) return (id or "") .. "_" .. w end

function CV.new(opts)
    local self = setmetatable({}, CV)
    self.w = opts.w
    self.margin = opts.margin
    self.theme = opts.theme
    self.small = Fonts.get("sans", math.floor(opts.theme.size * 0.74))
    self.small_bold = Fonts.get("sans_medium", math.floor(opts.theme.size * 0.74))
    self.blocks = {}
    self.total_h = 0
    self.scroll = 0
    self.view_h = opts.view_h
    self.img_max_h = opts.img_max_h or math.floor(opts.w * 1.1)
    return self
end

-- Frees the pictures no message of `msgs` shows (switching conversations keeps memory small).
local function prune_imgs(msgs)
    local keep = {}
    for _, m in ipairs(msgs or {}) do
        for _, img in ipairs(m.images or {}) do
            if img.id then keep[img.id] = true end
        end
    end
    for k, v in pairs(CV.imgs) do
        local id = k:match("^(.*)_%d+$")
        if not keep[id] and not v.loading then
            if v.bb then v.bb:free() end
            CV.imgs[k] = nil
        end
    end
end

function CV:set_messages(msgs, conv)
    if conv ~= self.conv then
        self.pin_index = nil
        prune_imgs(msgs)
    end
    self.msgs = msgs or {}
    self.conv = conv
    self.cache = {}
    self:relayout()
end

local function msg_key(m, cv)
    local k = (m.id or "") .. "|" .. #(m.text or "") .. "|" .. (m.status or "") .. "|" .. (m.live_status or "") ..
        "|" .. tostring(m.live_label) .. #(m.notes or {}) .. "|" .. #(m.searched or {}) .. "|" .. #(m.sources or {}) .. "|" ..
        tostring(m.expanded) .. "|" .. tostring(m.think_secs) .. "|" .. tostring(m.speaking)
    for _, img in ipairs(m.images or {}) do
        local c = img.id and CV.imgs[img_key(img.id, cv:img_size(img))]
        k = k .. "|i" .. (img.state or "") .. (img.id or "") .. (c and (c.bb and "B" or c.failed and "F" or "L") or "-")
    end
    return k
end

-- The size a picture is shown at: the column's width, at most img_max_h tall.
function CV:img_size(img)
    local maxw = self.w - 2 * self.margin
    local w, h = tonumber(img.w) or 1024, tonumber(img.h) or 1024
    local dw = maxw
    local dh = math.floor(dw * h / w + 0.5)
    if dh > self.img_max_h then
        dh = self.img_max_h
        dw = math.floor(dh * w / h + 0.5)
    end
    return dw, dh
end

-- The pictures of a reply (ChatGPT puts them above its text): the picture, or a box while it is being made,
-- fetched or when it failed. Returns the new y.
function CV:layout_images(m, ops, actions, x0, y)
    local t = self.theme
    local width = self.w - 2 * self.margin
    for _, img in ipairs(m.images or {}) do
        local dw, dh
        if img.state == "done" and img.id then
            dw, dh = self:img_size(img)
        else
            -- the box has the shape asked for (an edit keeps the original's, unknown here: square)
            local sw, sh = 1, 1
            if img.shape == "landscape" then sw, sh = 3, 2 elseif img.shape == "portrait" then sw, sh = 2, 3 end
            dw, dh = self:img_size({ w = sw * 512, h = sh * 512 })
            dw, dh = math.floor(dw * 0.8), math.floor(dh * 0.8)
        end
        local c = img.id and CV.imgs[img_key(img.id, dw)]
        if img.state == "done" and c and c.bb then
            local bw, bh = c.bb:getWidth(), c.bb:getHeight()
            ops[#ops + 1] = { k = "img", bb = c.bb, x = x0, y = y, w = bw, h = bh }
            ops[#ops + 1] = { k = "b", x = x0, y = y, w = bw, h = bh, c = L.LINE, r = 0, bw = 2 }
            actions[#actions + 1] = { x = x0, y = y, w = bw, h = bh, act = "image", img = img }
            y = y + bh
        elseif img.state == "error" then
            local bh = math.floor(t.size * 2.6)
            ops[#ops + 1] = { k = "b", x = x0, y = y, w = width, h = bh, c = L.FAINT, r = 18, bw = 2 }
            ops[#ops + 1] = { k = "icon", name = "notes", x = x0 + 24, y = y + math.floor((bh - t.size * 0.9) / 2),
                              size = math.floor(t.size * 0.9), c = L.MUTED }
            ops[#ops + 1] = { k = "txt", x = x0 + 24 + math.floor(t.size * 1.3), y = y, h = bh,
                              s = "沒有畫出來：" .. (img.error or "生圖失敗"), face = self.small, c = L.TEXT,
                              max_w = width - math.floor(t.size * 2) }
            y = y + bh
        else
            local label
            if img.state == "running" then
                label = img.edit and "正在修改圖片…" or "正在建立圖片…"
            elseif c and c.failed then
                label = "圖片載入失敗，點一下重試"
                actions[#actions + 1] = { x = x0, y = y, w = dw, h = dh, act = "image_retry", img = img }
            else
                label = "載入圖片中…"
                if self.on_image_needed and not c then self.on_image_needed(img, dw) end
            end
            ops[#ops + 1] = { k = "rr", x = x0, y = y, w = dw, h = dh, c = L.SOFT, r = 24 }
            ops[#ops + 1] = { k = "icon", name = "sparkle", x = x0 + math.floor((dw - t.size * 1.6) / 2),
                              y = y + math.floor(dh / 2 - t.size * 1.9), size = math.floor(t.size * 1.6), c = L.MUTED }
            ops[#ops + 1] = { k = "txt", x = x0 + math.floor(dw / 2), y = y + math.floor(dh / 2), h = math.floor(t.size * 1.6),
                              s = label, face = self.small, c = L.MUTED, align = "center" }
            y = y + dh
        end
        y = y + math.floor(t.size * 0.6)
    end
    return y
end

-- ------------------------------------------------------------------ one message

function CV:layout_user(m)
    local t = self.theme
    local maxw = math.floor((self.w - 2 * self.margin) * 0.8)
    local pad_x, pad_y = math.floor(t.size * 0.75), math.floor(t.size * 0.42)
    local runs = { { text = m.text or "" } }
    -- natural width: the longest line
    local natural = 0
    for line in ((m.text or "") .. "\n"):gmatch("(.-)\n") do
        natural = math.max(natural, L.width(t.regular, line))
    end
    local inner = math.min(maxw - 2 * pad_x, natural + 2)
    local ops, links = {}, {}
    local y = L.paragraph(ops, links, runs, t, 0, pad_y, inner, {})
    local bw = inner + 2 * pad_x
    local bh = y + pad_y
    local x0 = self.w - self.margin - bw
    local out = { { k = "rr", x = x0, y = 0, w = bw, h = bh, c = BUBBLE, r = math.min(math.floor(t.line_h * 0.62), math.floor(bh / 2)) } }
    for _, op in ipairs(ops) do
        op.x = op.x + x0 + pad_x
        out[#out + 1] = op
    end
    local h = bh
    local actions = {}
    if m.voice then
        -- a spoken message: a small mark under the bubble
        h = h + math.floor(t.size * 0.2)
    end
    return { ops = out, links = {}, h = h, actions = actions, kind = "user", bubble = { x = x0, w = bw, h = bh } }
end

-- The line over a reply: "思考中…", "搜尋網頁中…", "已搜尋「…」", "已思考 12 秒".
function CV:status_lines(m)
    local lines = {}
    local streaming = m.status == "streaming"
    if m.searched and #m.searched > 0 then
        if streaming and m.live_status == "searching" then
            lines[#lines + 1] = { icon = "globe", text = "搜尋「" .. m.searched[#m.searched] .. "」" }
        else
            local q = m.searched[1]
            local more = #m.searched > 1 and ("等 " .. #m.searched .. " 項") or ""
            lines[#lines + 1] = { icon = "globe", text = "已搜尋「" .. q .. "」" .. more }
        end
    elseif streaming and m.live_status == "searching" then
        lines[#lines + 1] = { icon = "globe", text = "搜尋網頁中…" }
    end
    if m.think_secs and m.think_secs > 0 and not streaming then
        lines[#lines + 1] = { icon = "bulb", text = "已思考 " .. m.think_secs .. " 秒" }
    elseif streaming and m.live_status == "thinking" then
        lines[#lines + 1] = { icon = "bulb", text = "思考中…" }
    end
    for _, n in ipairs(m.notes or {}) do
        lines[#lines + 1] = { icon = n:find("記憶") and "sparkle" or "notes", text = n }
    end
    if m.live_label then
        lines[#lines + 1] = { dot = true, text = m.live_label }
    elseif streaming and (m.text or "") == "" and #lines == 0 and not (m.images and #m.images > 0) then
        local s = STATUS_TEXT[m.live_status or "waiting"]
        lines[#lines + 1] = { dot = true, text = s ~= "" and (s .. "…") or "" }
    end
    return lines
end

function CV:layout_assistant(m, is_last)
    local t = self.theme
    local width = self.w - 2 * self.margin
    local x0 = self.margin
    local ops, links, actions = {}, {}, {}
    local y = 0
    local fh = Fonts.metrics(self.small)
    local sl_h = math.floor(t.size * 1.35)
    for _, sl in ipairs(self:status_lines(m)) do
        if sl.dot then
            ops[#ops + 1] = { k = "circle", x = x0 + math.floor(t.size * 0.45), y = y + math.floor(sl_h / 2),
                              r = math.floor(t.size * 0.38) }
            if sl.text ~= "" then
                ops[#ops + 1] = { k = "txt", x = x0 + math.floor(t.size * 1.3), y = y, h = sl_h, s = sl.text,
                                  face = self.small, c = L.MUTED }
            end
        else
            ops[#ops + 1] = { k = "icon", name = sl.icon, x = x0, y = y + math.floor((sl_h - t.size * 0.9) / 2),
                              size = math.floor(t.size * 0.9), c = L.MUTED }
            ops[#ops + 1] = { k = "txt", x = x0 + math.floor(t.size * 1.25), y = y, h = sl_h, s = sl.text,
                              face = self.small, c = L.MUTED, max_w = width - math.floor(t.size * 1.3) }
        end
        y = y + sl_h + math.floor(t.size * 0.15)
    end
    if y > 0 then y = y + math.floor(t.size * 0.3) end
    if m.images and #m.images > 0 then y = self:layout_images(m, ops, actions, x0, y) end
    local text = m.text or ""
    if text ~= "" then
        local lay = L.blocks(MD.parse(text), t, width, {})
        for _, op in ipairs(lay.ops) do
            op.x = op.x + x0
            op.y = op.y + y
            if op.top then op.top, op.bot = op.top + y, op.bot + y end
            ops[#ops + 1] = op
        end
        for _, l in ipairs(lay.links) do
            l.x = l.x + x0
            l.y = l.y + y
            links[#links + 1] = l
        end
        y = y + lay.h
    end
    if m.status == "streaming" and text ~= "" then
        -- the dot ChatGPT shows while writing
        ops[#ops + 1] = { k = "circle", x = x0 + math.floor(t.size * 0.4), y = y + math.floor(t.size * 0.7),
                          r = math.floor(t.size * 0.3) }
        y = y + math.floor(t.size * 1.3)
    end
    if m.status == "error" then
        y = y + math.floor(t.size * 0.5)
        local bh = math.floor(t.size * 2.6)
        ops[#ops + 1] = { k = "b", x = x0, y = y, w = width, h = bh, c = L.FAINT, r = 18, bw = 2 }
        ops[#ops + 1] = { k = "txt", x = x0 + 24, y = y, h = bh, s = m.error or "出了點問題", face = self.small,
                          c = L.TEXT, max_w = width - 260 }
        -- a class recording that failed cannot be sent again from here (its audio is the Pi's to keep or drop)
        local can_retry = m.id ~= "proc" and not (self.conv and self.conv.kind == "class")
        if can_retry then
            ops[#ops + 1] = { k = "txt", x = x0 + width - 24, y = y, h = bh, s = "重試", face = self.small_bold,
                              c = L.BLACK, align = "right" }
            actions[#actions + 1] = { x = x0 + width - 220, y = y, w = 220, h = bh, act = "retry" }
        end
        y = y + bh
    elseif m.status == "stopped" and text == "" then
        ops[#ops + 1] = { k = "txt", x = x0, y = y, h = sl_h, s = "已停止", face = self.small, c = L.MUTED }
        y = y + sl_h
    end
    -- a class recording's transcript, folded
    if m.transcript and m.transcript ~= "" then
        y = y + math.floor(t.size * 0.6)
        local rh = math.floor(t.size * 2.2)
        ops[#ops + 1] = { k = "rr", x = x0, y = y, w = width, h = rh, c = L.SOFT, r = 18 }
        ops[#ops + 1] = { k = "icon", name = "captions", x = x0 + 22, y = y + math.floor((rh - t.size) / 2),
                          size = t.size, c = L.TEXT }
        ops[#ops + 1] = { k = "txt", x = x0 + 22 + t.size + 18, y = y, h = rh,
                          s = m.expanded and "收起逐字稿" or ("展開原始逐字稿（" .. select(2, m.transcript:gsub("[%z\1-\127\194-\244][\128-\191]*", "")) .. " 字）"),
                          face = self.small_bold, c = L.TEXT }
        ops[#ops + 1] = { k = "icon", name = m.expanded and "chevron_up" or "chevron_down",
                          x = x0 + width - 22 - t.size, y = y + math.floor((rh - t.size) / 2), size = t.size, c = L.TEXT }
        actions[#actions + 1] = { x = x0, y = y, w = width, h = rh, act = "transcript" }
        y = y + rh
        if m.expanded then
            y = y + math.floor(t.size * 0.5)
            local tl = L.blocks(MD.parse(m.transcript), self.small_theme or self:smalltheme(), width, {})
            for _, op in ipairs(tl.ops) do
                op.x = op.x + x0
                op.y = op.y + y
                if op.top then op.top, op.bot = op.top + y, op.bot + y end
                op.c = op.c or L.MUTED
                ops[#ops + 1] = op
            end
            y = y + tl.h
        end
    end
    -- sources: a row of chips, "來源" first
    if m.sources and #m.sources > 0 and m.status ~= "streaming" then
        y = y + math.floor(t.size * 0.55)
        local ch = math.floor(t.size * 1.45)
        local cx = x0
        local label_w = L.width(self.small_bold, "來源") + 40
        ops[#ops + 1] = { k = "b", x = cx, y = y, w = label_w + math.floor(t.size * 0.9), h = ch, c = L.LINE, r = math.floor(ch / 2), bw = 2 }
        ops[#ops + 1] = { k = "icon", name = "link", x = cx + 16, y = y + math.floor((ch - t.size * 0.75) / 2),
                          size = math.floor(t.size * 0.75), c = L.TEXT }
        ops[#ops + 1] = { k = "txt", x = cx + 22 + math.floor(t.size * 0.75), y = y, h = ch, s = "來源", face = self.small_bold, c = L.TEXT }
        actions[#actions + 1] = { x = cx, y = y, w = label_w + math.floor(t.size * 0.9), h = ch, act = "sources" }
        cx = cx + label_w + math.floor(t.size * 0.9) + 14
        for i, s in ipairs(m.sources) do
            local name = L.site(s.url)
            local cw = L.width(self.small, name) + 40
            if cx + cw > x0 + width then break end
            ops[#ops + 1] = { k = "rr", x = cx, y = y, w = cw, h = ch, c = L.SOFT, r = math.floor(ch / 2) }
            ops[#ops + 1] = { k = "txt", x = cx + 20, y = y, h = ch, s = name, face = self.small, c = L.MUTED }
            links[#links + 1] = { x = cx, y = y, w = cw, h = ch, url = s.url, title = s.title, cite = true, index = i }
            cx = cx + cw + 12
        end
        y = y + ch
    end
    -- action icons
    if m.status ~= "streaming" and (text ~= "" or m.status == "stopped" or (m.images and #m.images > 0)) then
        y = y + math.floor(t.size * 0.45)
        local isz = math.floor(t.size * 0.92)
        local cell = math.floor(t.size * 2.1)
        -- while it is read aloud the speaker is a stop button, as in the app
        local icons = { { "copy", "copy" }, { m.speaking and "stop" or "speaker", "speak" } }
        if is_last and self.conv and self.conv.kind ~= "class" and not m.voice then
            icons[#icons + 1] = { "refresh", "regenerate" }
        end
        icons[#icons + 1] = { "more", "more" }
        local ax = x0 - math.floor((cell - isz) / 2)
        for _, ic in ipairs(icons) do
            ops[#ops + 1] = { k = "icon", name = ic[1], x = ax + math.floor((cell - isz) / 2),
                              y = y + math.floor((cell - isz) / 2), size = isz, c = L.MUTED }
            actions[#actions + 1] = { x = ax, y = y, w = cell, h = cell, act = ic[2] }
            ax = ax + cell
        end
        if m.model then
            local label = m.model_name or ""
            if label ~= "" then
                ops[#ops + 1] = { k = "txt", x = x0 + width, y = y, h = cell, s = label, face = self.small, c = L.FAINT,
                                  align = "right" }
            end
        end
        y = y + cell
    end
    return { ops = ops, links = links, h = y, actions = actions, kind = "assistant" }
end

function CV:smalltheme()
    if not self.small_theme then
        self.small_theme = L.theme(math.floor(self.theme.size * 0.78), false)
    end
    return self.small_theme
end

-- ------------------------------------------------------------------ the whole list

function CV:relayout()
    local blocks = {}
    local y = math.floor(self.theme.size * 0.8)
    local last_asst = nil
    for i = #self.msgs, 1, -1 do
        if self.msgs[i].role == "assistant" then last_asst = i break end
    end
    for i, m in ipairs(self.msgs) do
        local key = msg_key(m, self) .. (i == last_asst and "L" or "")
        local b = self.cache[m.id or i]
        if not b or b.key ~= key then
            if m.role == "user" then
                b = self:layout_user(m)
            else
                b = self:layout_assistant(m, i == last_asst)
            end
            b.key = key
            self.cache[m.id or i] = b
        end
        b.msg = m
        b.index = i
        local prev = self.msgs[i - 1]
        if i > 1 then
            y = y + ((m.role == "user") and math.floor(self.theme.size * 1.6) or math.floor(self.theme.size * 1.0))
            if prev and prev.role == m.role then y = y + math.floor(self.theme.size * 0.4) end
        end
        b.y = y
        blocks[#blocks + 1] = b
        y = y + b.h
    end
    self.blocks = blocks
    self.base_h = y + math.floor(self.theme.size * 1.2)
    self.total_h = self.base_h
    self:clamp()
end

-- After a question is sent, ChatGPT keeps it at the top of the view and lets the reply grow under it: the
-- content is made at least tall enough for that, for as long as this conversation is shown.
function CV:apply_pin()
    self.total_h = self.base_h or self.total_h or 0
    local b = self.pin_index and self.blocks and self.blocks[self.pin_index]
    if b and b.msg and b.msg.role == "user" and self.view_h then
        self.total_h = math.max(self.total_h, b.y - math.floor(self.theme.size * 0.8) + self.view_h)
    end
end

function CV:max_scroll()
    return math.max(0, self.total_h - self.view_h)
end

function CV:clamp()
    self:apply_pin()  -- the view's height may have changed (keyboard shown or hidden)
    self.scroll = math.max(0, math.min(self:max_scroll(), self.scroll))
end

function CV:at_bottom()
    return self.scroll >= self:max_scroll() - 4
end

function CV:to_bottom()
    self.scroll = self:max_scroll()
end

-- Scrolls so the message (by index) starts at the top of the view, ChatGPT's way with a new question.
function CV:to_message(index, pin)
    if pin then
        self.pin_index = index
        self:apply_pin()
    end
    for _, b in ipairs(self.blocks) do
        if b.index == index then
            self.scroll = b.y - math.floor(self.theme.size * 0.8)
            self:clamp()
            return
        end
    end
end

-- One page down or up (keeps a few lines of overlap). Returns true when it moved.
function CV:page(dir)
    local old = self.scroll
    self.scroll = self.scroll + dir * math.floor(self.view_h * 0.82)
    self:clamp()
    return self.scroll ~= old
end

-- Can there be more below the view (for the ↓ button)?
function CV:more_below()
    return self.scroll < self:max_scroll() - 8
end

-- ------------------------------------------------------------------ drawing and taps

local function draw_ops(bb, ops, dx, dy, top, bot)
    for _, op in ipairs(ops) do
        local k = op.k
        if k == "icon" then
            local y = op.y + dy
            if y + op.size > top and y < bot then D.icon(bb, op.name, op.x + dx, y, op.size, op.c) end
        elseif k == "txt" then
            local y = op.y + dy
            if y + op.h > top and y < bot then
                D.text(bb, op.s, op.x + dx, y + op.h / 2, op.face, op.c, op.align or "left", op.max_w)
            end
        elseif k == "circle" then
            local y = op.y + dy
            if y + op.r > top and y - op.r < bot then D.circle(bb, op.x + dx, y, op.r, L.BLACK) end
        elseif k == "img" then
            -- only the rows inside the view (the bars above and below are drawn over it anyway)
            local y = op.y + dy
            local sy = math.max(0, top - y)
            local vh = math.min(op.h, bot - y) - sy
            if vh > 0 then bb:blitFrom(op.bb, op.x + dx, y + sy, 0, sy, op.w, vh) end
        else
            L.draw(bb, { op }, dx, dy, top, bot)
        end
    end
end

-- Draws the visible part into bb at (x, top), height view_h. Content outside is covered by the caller's bars.
function CV:draw(bb, x, top)
    self.top = top
    local bot = top + self.view_h
    local dy = top - self.scroll
    for _, b in ipairs(self.blocks) do
        local by = b.y + dy
        if by + b.h > top and by < bot then
            draw_ops(bb, b.ops, x, by, top, bot)
        end
    end
end

-- What is under a tap at screen (px, py): { act, msg, block } or { url, cite, msg } or nil.
function CV:hit(px, py)
    if not self.top then return nil end
    local cy = py - self.top + self.scroll
    for _, b in ipairs(self.blocks) do
        if cy >= b.y - 10 and cy <= b.y + b.h + 10 then
            local ly = cy - b.y
            for _, a in ipairs(b.actions) do
                if px >= a.x and px < a.x + a.w and ly >= a.y - 8 and ly < a.y + a.h + 8 then
                    return { act = a.act, msg = b.msg, block = b, img = a.img }
                end
            end
            for _, l in ipairs(b.links) do
                if px >= l.x and px < l.x + l.w and ly >= l.y and ly < l.y + l.h then
                    return { url = l.url, title = l.title, cite = l.cite, msg = b.msg, block = b }
                end
            end
            if b.kind == "user" and b.bubble and px >= b.bubble.x then
                return { act = "user", msg = b.msg, block = b }
            end
            return { msg = b.msg, block = b }
        end
    end
    return nil
end

-- Marks an action area (for the black flash a tap gets). Returns its screen rectangle.
function CV:rect_of(hit)
    if not hit or not hit.block then return nil end
    local a
    for _, x in ipairs(hit.block.actions) do
        if x.act == hit.act then a = x break end
    end
    if not a then return nil end
    return { x = a.x, y = self.top + hit.block.y - self.scroll + a.y, w = a.w, h = a.h }
end

return CV
