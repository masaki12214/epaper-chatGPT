-- Lays Markdown blocks out into draw operations for e-ink: CJK line breaking with kinsoku (no 。，at a line start,
-- no 「（ at an end), Latin words kept whole, real bold, code boxes, tables, quotes, citation chips, and for book
-- mode justified lines with a first-line indent. Coordinates are relative to the block's top-left corner.
--
-- ops: { k = "t", x, y (baseline), top, bot, s, face, bold, c }  text
--      { k = "r", x, y, w, h, c } fill · { k = "rr", x, y, w, h, c, r } rounded fill · { k = "u", x, y, w, c } underline
-- links: { x, y, w, h, url, cite }
local Blitbuffer = require("ffi/blitbuffer")
local RenderText = require("ui/rendertext")

local Fonts = require("chatgpt/fonts")
local MD = require("chatgpt/md")

local L = {}

L.BLACK = Blitbuffer.COLOR_BLACK
L.WHITE = Blitbuffer.COLOR_WHITE
L.TEXT = Blitbuffer.Color8(0x0D)
L.MUTED = Blitbuffer.Color8(0x5D)
L.FAINT = Blitbuffer.Color8(0x8F)
L.LINE = Blitbuffer.Color8(0xE3)
L.SOFT = Blitbuffer.Color8(0xF0)
L.CHIP = Blitbuffer.Color8(0xE8)
L.CODEBG = Blitbuffer.Color8(0xF2)

local NO_START = {}
for ch in ("，。、；：？！）」』〉》】〕…—～·,.;:?!)]}%」』”’ー々ぁぃぅぇぉっゃゅょ"):gmatch("[%z\1-\127\194-\244][\128-\191]*") do
    NO_START[ch] = true
end
local NO_END = {}
for ch in ("（「『〈《【〔([{“‘"):gmatch("[%z\1-\127\194-\244][\128-\191]*") do
    NO_END[ch] = true
end

local function is_wide(cp)
    return cp >= 0x2E80 and (cp <= 0x9FFF or (cp >= 0xAC00 and cp <= 0xD7AF) or (cp >= 0xF900 and cp <= 0xFAFF)
        or (cp >= 0xFE30 and cp <= 0xFE4F) or (cp >= 0xFF00 and cp <= 0xFFEF) or cp >= 0x20000)
end

-- The code point of one UTF-8 character.
local byte = string.byte
local function cp_of(ch)
    local c1, c2, c3, c4 = byte(ch, 1, 4)
    if not c1 then return 0 end
    if c1 < 0x80 then return c1 end
    if c1 < 0xE0 then return (c1 % 0x20) * 0x40 + (c2 or 0) % 0x40 end
    if c1 < 0xF0 then return (c1 % 0x10) * 0x1000 + ((c2 or 0) % 0x40) * 0x40 + (c3 or 0) % 0x40 end
    return (c1 % 0x08) * 0x40000 + ((c2 or 0) % 0x40) * 0x1000 + ((c3 or 0) % 0x40) * 0x40 + (c4 or 0) % 0x40
end
L.cp = cp_of

local function adv(face, ch, bold)
    local g = RenderText:getGlyph(face, cp_of(ch), bold)
    return g and g.ax or 0
end
L.adv = adv

function L.width(face, text, bold)
    local w = 0
    for ch in text:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
        w = w + adv(face, ch, bold)
    end
    return w
end

-- The site name shown on a citation chip: www.cna.com.tw → cna, zh.wikipedia.org → wikipedia.
local GENERIC = { com = 1, org = 1, net = 1, gov = 1, edu = 1, tw = 1, co = 1, uk = 1, jp = 1, io = 1, cn = 1,
                  hk = 1, info = 1, news = 1, ai = 1, app = 1, dev = 1, me = 1, us = 1, de = 1, fr = 1 }
function L.site(url)
    local host = MD.host_of(url or "")
    local parts = {}
    for p in host:gmatch("[^%.]+") do parts[#parts + 1] = p end
    while #parts > 1 and GENERIC[parts[#parts]] do table.remove(parts) end
    return parts[#parts] or host
end

-- ------------------------------------------------------------------ themes

-- size: body text px. book: serif, justified, indented paragraphs.
function L.theme(size, book)
    local t = { size = size, book = book }
    t.regular = Fonts.get(book and "serif" or "sans", size)
    t.bold = Fonts.get(book and "serif_bold" or "sans_bold", size)
    t.mono = Fonts.get("mono", math.floor(size * 0.8))
    t.small = Fonts.get("sans", math.floor(size * 0.66))
    t.small_bold = Fonts.get("sans_bold", math.floor(size * 0.66))
    t.line_h = math.floor(size * (book and 1.75 or 1.62))
    t.gap = math.floor(size * (book and 0.55 or 0.8))
    t.heads = {}
    for level, f in ipairs({ 1.42, 1.24, 1.1, 1.0 }) do
        local px = math.floor(size * f)
        t.heads[level] = { face = Fonts.get(book and "serif_bold" or "sans_bold", px), line_h = math.floor(px * 1.45) }
    end
    return t
end

local function face_for(theme, run, base_face, base_bold_face)
    if run.code then return theme.mono, false end
    if run.cite then return theme.small, false end
    if run.b then
        local f = base_bold_face or theme.bold
        return f, f.synth_bold or false
    end
    return base_face or theme.regular, false
end

-- ------------------------------------------------------------------ paragraphs

-- Atoms: one wide character, a word, a space, a forced break, or a chip; glued into units that never split.
local function atoms_of(runs, theme, base_face, base_bold_face)
    local atoms = {}
    for _, run in ipairs(runs) do
        local face, bold = face_for(theme, run, base_face, base_bold_face)
        local color = run.cite and L.MUTED or (run.link and L.TEXT) or nil
        if run.cite then
            local label = L.site(run.link) or run.text
            local w = L.width(face, label) + math.floor(theme.size * 0.5)
            atoms[#atoms + 1] = { s = label, w = w, face = face, chip = true, link = run.link }
        else
            local word = nil
            local function end_word()
                if word then
                    atoms[#atoms + 1] = word
                    word = nil
                end
            end
            for ch in run.text:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
                if ch == "\n" then
                    end_word()
                    atoms[#atoms + 1] = { br = true }
                elseif ch == " " or ch == "\t" then
                    end_word()
                    atoms[#atoms + 1] = { s = " ", w = adv(face, " ", bold), face = face, bold = bold, space = true,
                                          code = run.code, link = run.link }
                else
                    local cp = cp_of(ch)
                    if is_wide(cp) then
                        end_word()
                        atoms[#atoms + 1] = { s = ch, w = adv(face, ch, bold), face = face, bold = bold,
                                              wide = true, code = run.code, link = run.link, c = color }
                    else
                        if not word then
                            word = { s = "", w = 0, face = face, bold = bold, code = run.code, link = run.link,
                                     c = color }
                        end
                        word.s = word.s .. ch
                        word.w = word.w + adv(face, ch, bold)
                    end
                end
            end
            end_word()
        end
    end
    -- units
    local units = {}
    local prev = nil
    for _, a in ipairs(atoms) do
        local first = a.s and a.s:match("^[%z\1-\127\194-\244][\128-\191]*")
        local glue = prev and not prev.br and not a.br and not a.space and not prev.space and
            ((first and NO_START[first]) or (prev.last and NO_END[prev.last]))
        if glue and units[#units] then
            local u = units[#units]
            u.atoms[#u.atoms + 1] = a
            u.w = u.w + a.w
        else
            units[#units + 1] = { atoms = { a }, w = a.w or 0, br = a.br, space = a.space }
        end
        a.last = a.s and a.s:match("[%z\1-\127\194-\244][\128-\191]*$")
        prev = a
    end
    return units
end

-- Splits a unit wider than the line into single characters.
local function explode(u)
    local out = {}
    for _, a in ipairs(u.atoms) do
        if a.s and not a.chip and #a.s > 1 and not a.wide then
            for ch in a.s:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
                local w = adv(a.face, ch, a.bold)
                out[#out + 1] = { atoms = { { s = ch, w = w, face = a.face, bold = a.bold, code = a.code,
                                              link = a.link, c = a.c } }, w = w }
            end
        else
            out[#out + 1] = { atoms = { a }, w = a.w }
        end
    end
    return out
end

-- Lays runs into lines of `width`; appends ops at (x0, y) and returns the new y.
-- opts: line_h, base_face, base_bold, indent (first line), justify, color, center, hang (x of later lines)
function L.paragraph(ops, links, runs, theme, x0, y, width, opts)
    opts = opts or {}
    local line_h = opts.line_h or theme.line_h
    local units = atoms_of(runs, theme, opts.base_face, opts.base_bold)
    local lines = {}
    local cur = { units = {}, w = 0, indent = opts.indent or 0 }
    local function newline(forced)
        -- trailing spaces do not count
        while #cur.units > 0 and cur.units[#cur.units].space do
            cur.w = cur.w - cur.units[#cur.units].w
            table.remove(cur.units)
        end
        cur.forced = forced
        lines[#lines + 1] = cur
        cur = { units = {}, w = 0, indent = 0 }
    end
    local i = 1
    while i <= #units do
        local u = units[i]
        local avail = width - cur.indent
        if u.br then
            newline(true)
            i = i + 1
        elseif u.space and #cur.units == 0 then
            i = i + 1 -- no space at a line start
        elseif cur.w + u.w <= avail then
            cur.units[#cur.units + 1] = u
            cur.w = cur.w + u.w
            i = i + 1
        elseif u.w > avail then
            -- too long for any line: split into characters in place
            local parts = explode(u)
            table.remove(units, i)
            for k = #parts, 1, -1 do table.insert(units, i, parts[k]) end
            if #parts == 1 then
                -- a single glyph wider than the line: put it alone
                if #cur.units > 0 then newline(false) end
                cur.units[1] = parts[1]
                cur.w = parts[1].w
                newline(false)
                i = i + 1
            end
        else
            newline(false)
        end
    end
    if #cur.units > 0 or #lines == 0 then
        cur.last = true
        lines[#lines + 1] = cur
    end
    lines[#lines].last = true
    local base_face = opts.base_face or theme.regular
    local h, asc = Fonts.metrics(base_face)
    for _, line in ipairs(lines) do
        local x = x0 + line.indent
        local extra = 0
        local n_gaps = 0
        if opts.justify and not line.last and not line.forced then
            for k = 1, #line.units - 1 do
                n_gaps = n_gaps + #line.units[k].atoms
            end
            local slack = width - line.indent - line.w
            if n_gaps > 0 and slack > 0 and slack < width * 0.25 then
                extra = slack / n_gaps
            end
        elseif opts.center then
            x = x0 + math.floor((width - line.w) / 2)
        end
        local baseline = y + math.floor((line_h - h) / 2) + asc
        local gx = x
        for k, u in ipairs(line.units) do
            for _, a in ipairs(u.atoms) do
                if a.chip then
                    local ch_h = math.floor(theme.size * 0.95)
                    local top = baseline - asc + math.floor((h - ch_h) / 2)
                    ops[#ops + 1] = { k = "rr", x = math.floor(gx + 4), y = top, w = math.floor(a.w - 8), h = ch_h,
                                      c = L.CHIP, r = math.floor(ch_h / 2) }
                    local fh, fasc = Fonts.metrics(a.face)
                    ops[#ops + 1] = { k = "t", x = math.floor(gx + theme.size * 0.25), y = top + math.floor((ch_h - fh) / 2) + fasc,
                                      top = top, bot = top + ch_h, s = a.s, face = a.face, c = L.MUTED }
                    links[#links + 1] = { x = math.floor(gx), y = top - 8, w = math.floor(a.w), h = ch_h + 16,
                                          url = a.link, cite = true }
                elseif a.s and not (a.space and opts.justify and extra > 0) then
                    if a.code then
                        ops[#ops + 1] = { k = "rr", x = math.floor(gx - 2), y = baseline - asc + 2, w = math.ceil(a.w + 4),
                                          h = h - 4, c = L.CODEBG, r = 6 }
                    end
                    local last = ops[#ops]
                    -- merge with the previous text op of the same style on the same line (fewer draw calls)
                    if extra == 0 and last and last.k == "t" and last.y == baseline and last.face == a.face and
                            last.bold == (a.bold or false) and last.c == (a.c or opts.color) and not a.code and
                            not last.code and last.link == a.link and last.endx == math.floor(gx) then
                        last.s = last.s .. a.s
                        last.endx = math.floor(gx + a.w)
                    else
                        ops[#ops + 1] = { k = "t", x = math.floor(gx), y = baseline, top = baseline - asc,
                                          bot = baseline - asc + h, s = a.s, face = a.face, bold = a.bold or false,
                                          c = a.c or opts.color, code = a.code, link = a.link,
                                          endx = math.floor(gx + a.w) }
                    end
                    if a.link then
                        ops[#ops + 1] = { k = "u", x = math.floor(gx), y = baseline + math.floor(h * 0.12),
                                          w = math.ceil(a.w), c = L.MUTED }
                        links[#links + 1] = { x = math.floor(gx), y = baseline - asc, w = math.ceil(a.w), h = h,
                                              url = a.link }
                    end
                end
                gx = gx + a.w
                if extra > 0 and (k < #line.units) then
                    gx = gx + extra
                end
            end
        end
        y = y + line_h
    end
    return y
end

-- ------------------------------------------------------------------ blocks

local function table_block(ops, links, b, theme, x0, y, width)
    local rows = b.rows
    local ncol = 0
    for _, r in ipairs(rows) do ncol = math.max(ncol, #r) end
    if ncol == 0 then return y end
    local pad = math.floor(theme.size * 0.4)
    local natural = {}
    for c = 1, ncol do
        local w = theme.size * 2
        for _, r in ipairs(rows) do
            local cell = r[c]
            if cell then
                local cw = 0
                for _, run in ipairs(cell) do
                    local f, bold = face_for(theme, run)
                    cw = cw + L.width(f, run.text, bold)
                end
                w = math.max(w, cw + 2 * pad)
            end
        end
        natural[c] = w
    end
    local total = 0
    for c = 1, ncol do total = total + natural[c] end
    local widths = {}
    if total <= width then
        for c = 1, ncol do widths[c] = natural[c] end
    else
        local minw = theme.size * 2.2
        local flex = 0
        for c = 1, ncol do flex = flex + math.max(0, natural[c] - minw) end
        local room = width - minw * ncol
        for c = 1, ncol do
            widths[c] = minw + (flex > 0 and math.max(0, natural[c] - minw) / flex * math.max(0, room) or 0)
        end
    end
    for ri, r in ipairs(rows) do
        local row_ops, row_links = {}, {}
        local x = x0
        local bottom = y
        for c = 1, ncol do
            local cell = r[c] or {}
            local yy = L.paragraph(row_ops, row_links, cell, theme, x + pad, y + pad, math.floor(widths[c] - 2 * pad),
                { line_h = math.floor(theme.line_h * 0.92) })
            bottom = math.max(bottom, yy + pad)
            x = x + widths[c]
        end
        if ri == 1 then
            ops[#ops + 1] = { k = "r", x = x0, y = y, w = math.floor(x - x0), h = bottom - y, c = L.SOFT }
        end
        for _, op in ipairs(row_ops) do ops[#ops + 1] = op end
        for _, l in ipairs(row_links) do links[#links + 1] = l end
        ops[#ops + 1] = { k = "r", x = x0, y = bottom - (ri == 1 and 2 or 1), w = math.floor(x - x0),
                          h = ri == 1 and 2 or 1, c = ri == 1 and L.FAINT or L.LINE }
        y = bottom
    end
    return y
end

-- Lays out a whole message. Returns { h, ops, links }.
-- opts: book (indent paragraphs, justify), color
function L.blocks(blocks, theme, width, opts)
    opts = opts or {}
    local ops, links = {}, {}
    local y = 0
    local size = theme.size
    for bi, b in ipairs(blocks) do
        local first = bi == 1
        if b.type == "p" then
            if not first then y = y + theme.gap end
            y = L.paragraph(ops, links, b.runs, theme, 0, y, width, {
                indent = (theme.book and not b.center) and size * 2 or 0, justify = theme.book and not b.center,
                center = b.center, color = opts.color })
        elseif b.type == "h" then
            local hd = theme.heads[b.level] or theme.heads[4]
            if not first then y = y + math.floor(theme.gap * (b.level <= 2 and 1.6 or 1.2)) end
            y = L.paragraph(ops, links, b.runs, theme, 0, y, width, {
                line_h = hd.line_h, base_face = hd.face, base_bold = hd.face, center = theme.book and b.level <= 2 })
            y = y + math.floor(theme.gap * 0.2)
        elseif b.type == "li" then
            local prev = blocks[bi - 1]
            if not first then y = y + (prev and prev.type == "li" and math.floor(theme.gap * 0.35) or theme.gap) end
            local ind = math.floor(size * 1.5) * b.depth
            local mw = b.marker == "•" and math.floor(size * 1.25) or math.floor(L.width(theme.regular, b.marker .. " ") + size * 0.35)
            local h, asc = Fonts.metrics(theme.regular)
            local baseline = y + math.floor((theme.line_h - h) / 2) + asc
            local mark = b.marker
            if mark == "•" and b.depth > 0 then mark = b.depth == 1 and "◦" or "▪" end
            ops[#ops + 1] = { k = "t", x = ind + (b.marker == "•" and math.floor(size * 0.3) or 0), y = baseline,
                              top = baseline - asc, bot = baseline - asc + h, s = mark, face = theme.regular,
                              c = opts.color }
            y = L.paragraph(ops, links, b.runs, theme, ind + mw, y, width - ind - mw, { color = opts.color })
        elseif b.type == "quote" then
            if not first then y = y + theme.gap end
            local top = y
            local pad = math.floor(size * 0.7)
            y = L.paragraph(ops, links, b.runs, theme, pad, y, width - pad, { color = L.MUTED })
            ops[#ops + 1] = { k = "r", x = 0, y = top + 4, w = 5, h = y - top - 8, c = L.FAINT }
        elseif b.type == "code" then
            if not first then y = y + theme.gap end
            local pad = math.floor(size * 0.55)
            local top = y
            local head = math.floor(size * 1.25)
            local code_ops, code_links = {}, {}
            local yy = L.paragraph(code_ops, code_links, { { text = b.text, code = false } }, theme, pad,
                y + head + math.floor(pad * 0.5), width - 2 * pad,
                { base_face = theme.mono, base_bold = theme.mono, line_h = math.floor(theme.mono.size * 1.5) })
            local bottom = yy + pad
            ops[#ops + 1] = { k = "rr", x = 0, y = top, w = width, h = bottom - top, c = L.CODEBG, r = 18 }
            local fh, fasc = Fonts.metrics(theme.small)
            ops[#ops + 1] = { k = "t", x = pad, y = top + math.floor((head - fh) / 2) + fasc, top = top, bot = top + head,
                              s = (b.lang ~= "" and b.lang or "code"), face = theme.small, c = L.MUTED }
            ops[#ops + 1] = { k = "r", x = 0, y = top + head, w = width, h = 1, c = L.LINE }
            for _, op in ipairs(code_ops) do ops[#ops + 1] = op end
            y = bottom
        elseif b.type == "table" then
            if not first then y = y + theme.gap end
            y = table_block(ops, links, b, theme, 0, y, width)
        elseif b.type == "hr" then
            y = y + theme.gap
            ops[#ops + 1] = { k = "r", x = 0, y = y + math.floor(theme.gap / 2), w = width, h = 2, c = L.LINE }
            y = y + theme.gap
        end
    end
    return { h = y, ops = ops, links = links }
end

-- Draws ops shifted by (dx, dy), skipping those outside [clip_top, clip_bot) (in bb coordinates).
function L.draw(bb, ops, dx, dy, clip_top, clip_bot)
    for _, op in ipairs(ops) do
        local k = op.k
        if k == "t" then
            local top, bot = op.top + dy, op.bot + dy
            if bot > clip_top and top < clip_bot then
                RenderText:renderUtf8Text(bb, op.x + dx, op.y + dy, op.face, op.s, false, op.bold, op.c or L.TEXT)
            end
        else
            local y, h = op.y + dy, op.h or 2
            if y + h > clip_top and y < clip_bot then
                if k == "r" then
                    bb:paintRect(op.x + dx, y, op.w, h, op.c)
                elseif k == "rr" then
                    bb:paintRoundedRect(op.x + dx, y, op.w, h, op.c, op.r)
                elseif k == "u" then
                    bb:paintRect(op.x + dx, y, op.w, 2, op.c)
                elseif k == "b" then
                    bb:paintBorder(op.x + dx, y, op.w, h, op.bw or 2, op.c, op.r)
                end
            end
        end
    end
end

return L
