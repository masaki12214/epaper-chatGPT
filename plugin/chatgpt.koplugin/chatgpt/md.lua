-- Markdown as ChatGPT writes it → blocks of styled runs, for the e-ink layout. Also LaTeX → Unicode (the model is
-- asked for Unicode math, this catches the rest), emoji dropped (the fonts have none), citations as chips.
--
-- Blocks: { type = "p"|"h"|"li"|"quote"|"code"|"table"|"hr", level, depth, marker, runs, text, rows, lang }
-- Runs:   { text, b, i, code, link, cite }
local MD = {}

local GREEK = {
    alpha = "α", beta = "β", gamma = "γ", delta = "δ", epsilon = "ε", varepsilon = "ε", zeta = "ζ", eta = "η",
    theta = "θ", vartheta = "ϑ", iota = "ι", kappa = "κ", lambda = "λ", mu = "μ", nu = "ν", xi = "ξ", pi = "π",
    rho = "ρ", sigma = "σ", tau = "τ", upsilon = "υ", phi = "φ", varphi = "φ", chi = "χ", psi = "ψ", omega = "ω",
    Gamma = "Γ", Delta = "Δ", Theta = "Θ", Lambda = "Λ", Xi = "Ξ", Pi = "Π", Sigma = "Σ", Phi = "Φ", Psi = "Ψ",
    Omega = "Ω",
}
local SYMBOLS = {
    times = "×", cdot = "·", div = "÷", pm = "±", mp = "∓", le = "≤", leq = "≤", ge = "≥", geq = "≥", neq = "≠",
    ne = "≠", approx = "≈", equiv = "≡", sim = "∼", propto = "∝", infty = "∞", to = "→", rightarrow = "→",
    leftarrow = "←", Rightarrow = "⇒", Leftarrow = "⇐", leftrightarrow = "↔", Leftrightarrow = "⇔",
    implies = "⇒", iff = "⇔", circ = "°", degree = "°", angle = "∠", triangle = "△", perp = "⊥", parallel = "∥",
    sum = "∑", prod = "∏", int = "∫", oint = "∮", partial = "∂", nabla = "∇", forall = "∀", exists = "∃",
    ["in"] = "∈", notin = "∉", subset = "⊂", subseteq = "⊆", supset = "⊃", cup = "∪", cap = "∩", emptyset = "∅",
    therefore = "∴", because = "∵", ldots = "…", cdots = "⋯", dots = "…", quad = "  ", qquad = "    ",
    ["%"] = "%", ["$"] = "$", ["{"] = "{", ["}"] = "}", ["\\"] = "\n", [","] = " ", [";"] = " ", ["!"] = "",
    neg = "¬", land = "∧", lor = "∨", oplus = "⊕", star = "⋆", prime = "′", hbar = "ħ", ell = "ℓ",
    langle = "⟨", rangle = "⟩", lfloor = "⌊", rfloor = "⌋", lceil = "⌈", rceil = "⌉", mid = "|",
}
local SUP = { ["0"] = "⁰", ["1"] = "¹", ["2"] = "²", ["3"] = "³", ["4"] = "⁴", ["5"] = "⁵", ["6"] = "⁶",
    ["7"] = "⁷", ["8"] = "⁸", ["9"] = "⁹", ["+"] = "⁺", ["-"] = "⁻", ["="] = "⁼", ["("] = "⁽", [")"] = "⁾",
    n = "ⁿ", i = "ⁱ", x = "ˣ", y = "ʸ", a = "ᵃ", b = "ᵇ", c = "ᶜ", d = "ᵈ", e = "ᵉ", k = "ᵏ", m = "ᵐ", t = "ᵗ", ["°"] = "°", ["′"] = "′", ["*"] = "*" }
local SUB = { ["0"] = "₀", ["1"] = "₁", ["2"] = "₂", ["3"] = "₃", ["4"] = "₄", ["5"] = "₅", ["6"] = "₆",
    ["7"] = "₇", ["8"] = "₈", ["9"] = "₉", ["+"] = "₊", ["-"] = "₋", ["="] = "₌", ["("] = "₍", [")"] = "₎",
    a = "ₐ", e = "ₑ", o = "ₒ", x = "ₓ", i = "ᵢ", j = "ⱼ", n = "ₙ", m = "ₘ", k = "ₖ", t = "ₜ" }

local function script(s, map, mark)
    local out = {}
    for ch in s:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
        local m = map[ch]
        if not m then
            return mark .. (#s > 1 and "(" .. s .. ")" or s)
        end
        out[#out + 1] = m
    end
    return table.concat(out)
end

-- {…} group starting at position i (the "{"); returns content, next position
local function group(s, i)
    if s:sub(i, i) ~= "{" then
        local ch = s:match("^[%z\1-\127\194-\244][\128-\191]*", i)
        if s:sub(i, i) == "\\" then
            local name = s:match("^\\(%a+)", i)
            if name then return "\\" .. name, i + 1 + #name end
        end
        return ch or "", i + #(ch or "")
    end
    local depth, j = 0, i
    while j <= #s do
        local c = s:sub(j, j)
        if c == "{" then depth = depth + 1
        elseif c == "}" then
            depth = depth - 1
            if depth == 0 then return s:sub(i + 1, j - 1), j + 1 end
        end
        j = j + 1
    end
    return s:sub(i + 1), #s + 1
end

function MD.latex(s)
    local out, i = {}, 1
    while i <= #s do
        local c = s:sub(i, i)
        if c == "\\" then
            local name = s:match("^\\(%a+)", i)
            if name then
                i = i + 1 + #name
                if name == "frac" or name == "dfrac" or name == "tfrac" then
                    local a, j = group(s, i)
                    local b, k = group(s, j)
                    a, b = MD.latex(a), MD.latex(b)
                    if #a > 1 and not a:match("^%w+$") then a = "(" .. a .. ")" end
                    if #b > 1 and not b:match("^%w+$") then b = "(" .. b .. ")" end
                    out[#out + 1] = a .. "/" .. b
                    i = k
                elseif name == "sqrt" then
                    local a, j = group(s, i)
                    a = MD.latex(a)
                    out[#out + 1] = "√" .. ((#a > 1 and not a:match("^%w+$")) and "(" .. a .. ")" or a)
                    i = j
                elseif name == "text" or name == "mathrm" or name == "mathbf" or name == "mathit" or name == "operatorname"
                        or name == "textbf" or name == "boldsymbol" or name == "mathbb" or name == "mathcal" then
                    local a, j = group(s, i)
                    out[#out + 1] = MD.latex(a)
                    i = j
                elseif name == "left" or name == "right" or name == "big" or name == "Big" or name == "bigl"
                        or name == "bigr" or name == "displaystyle" then
                    -- the bracket after it is written as is
                elseif name == "overline" or name == "bar" or name == "vec" or name == "hat" or name == "overrightarrow" then
                    local a, j = group(s, i)
                    out[#out + 1] = MD.latex(a) .. (name == "vec" and "⃗" or name == "hat" and "̂" or "̄")
                    i = j
                elseif GREEK[name] then out[#out + 1] = GREEK[name]
                elseif SYMBOLS[name] then out[#out + 1] = SYMBOLS[name]
                elseif name == "sin" or name == "cos" or name == "tan" or name == "log" or name == "ln" or name == "lim"
                        or name == "max" or name == "min" or name == "exp" or name == "det" then
                    out[#out + 1] = name
                else
                    out[#out + 1] = name
                end
            else
                local nxt = s:sub(i + 1, i + 1)
                out[#out + 1] = SYMBOLS[nxt] or nxt
                i = i + 2
            end
        elseif c == "^" or c == "_" then
            local a, j = group(s, i + 1)
            a = MD.latex(a)
            out[#out + 1] = script(a, c == "^" and SUP or SUB, c)
            i = j
        elseif c == "{" or c == "}" then
            i = i + 1
        else
            local ch = s:match("^[%z\1-\127\194-\244][\128-\191]*", i)
            out[#out + 1] = ch
            i = i + #ch
        end
    end
    return (table.concat(out):gsub("  +", " "))
end

-- Drops emoji, variation selectors and joiners; keeps ✓ ✗ ★ ☆ and arrows, which the fonts have.
local function strip_emoji(s)
    if not s:find("[\226\240\239]") then return s end
    s = s:gsub("\240\159[\128-\191][\128-\191]", "")      -- U+1F000..1FFFF
    s = s:gsub("\226\128\141", "")                         -- ZWJ
    s = s:gsub("\239\184\143", "")                         -- VS16
    s = s:gsub("\226\156[\128-\191]", function(c)          -- U+2700..273F dingbats: keep check/cross marks
        if c == "\226\156\147" or c == "\226\156\148" or c == "\226\156\151" or c == "\226\156\152" then return c end
        return ""
    end)
    return s
end
MD.strip_emoji = strip_emoji

local function host_of(url)
    local h = url:match("^%a+://([^/%?#]+)") or url
    return (h:gsub("^www%.", ""))
end
MD.host_of = host_of

-- Inline: **b**, __b__, *i*, _i_, `code`, [t](u), ([site](u)) citations, bare URLs, \( \) and $ $ math.
function MD.inline(text, base)
    base = base or {}
    local runs = {}
    local function push(t, style)
        if t == "" then return end
        local r = { text = t, b = base.b or style.b, i = base.i or style.i, code = style.code, link = style.link,
                    cite = style.cite }
        local last = runs[#runs]
        if last and last.b == r.b and last.i == r.i and not last.code and not r.code and not last.link
                and not r.link and not last.cite and not r.cite then
            last.text = last.text .. t
        else
            runs[#runs + 1] = r
        end
    end
    local style = { b = false, i = false }
    local i, n = 1, #text
    local plain = {}
    local function flush()
        if #plain > 0 then
            push(strip_emoji(table.concat(plain)), style)
            plain = {}
        end
    end
    while i <= n do
        local c = text:sub(i, i)
        local two = text:sub(i, i + 1)
        if c == "`" then
            local j = text:find("`", i + 1, true)
            if j then
                flush()
                push(text:sub(i + 1, j - 1), { b = style.b, code = true })
                i = j + 1
            else
                plain[#plain + 1] = c
                i = i + 1
            end
        elseif two == "**" or two == "__" then
            local j = text:find(two, i + 2, true)
            if style.b or j then
                flush()
                style.b = not style.b
                i = i + 2
            else
                plain[#plain + 1] = two
                i = i + 2
            end
        elseif (c == "*" or c == "_") and (
                (not style.i and text:sub(i + 1, i + 1):match("%S") and text:find(c, i + 2, true)
                    and (c == "*" or i == 1 or not text:sub(i - 1, i - 1):match("[%w]")))
                or (style.i == c and text:sub(i - 1, i - 1):match("%S")
                    and (c == "*" or not text:sub(i + 1, i + 1):match("[%w]")))) then
            flush()
            style.i = (not style.i) and c or false
            i = i + 1
        elseif two == "\\(" or two == "\\[" then
            local close = two == "\\(" and "\\)" or "\\]"
            local j = text:find(close, i + 2, true)
            if j then
                flush()
                push(MD.latex(text:sub(i + 2, j - 1)), style)
                i = j + 2
            else
                plain[#plain + 1] = c
                i = i + 1
            end
        elseif c == "$" then
            local dd = text:sub(i, i + 1) == "$$"
            local close = dd and "$$" or "$"
            local j = text:find(close, i + #close, true)
            local inner = j and text:sub(i + #close, j - 1)
            if inner and inner ~= "" and (dd or inner:find("[\\^_{}=]")) and not inner:find("\n") then
                flush()
                push(MD.latex(inner), style)
                i = j + #close
            else
                plain[#plain + 1] = c
                i = i + 1
            end
        elseif c == "(" and text:sub(i, i + 1) == "([" then
            local label, url, stop = text:match("^%(%[([^%]]+)%]%(([^%)%s]+)%)%)()", i)
            if label then
                flush()
                url = url:gsub("[%?&]utm_source=openai", "")
                push(label, { cite = true, link = url })
                i = stop
            else
                plain[#plain + 1] = c
                i = i + 1
            end
        elseif c == "[" then
            local label, url, stop = text:match("^%[([^%]]+)%]%(([^%)%s]+)%)()", i)
            if label then
                flush()
                url = url:gsub("[%?&]utm_source=openai", "")
                -- a link whose text is its site is a citation, as ChatGPT draws it
                if label == host_of(url) or label:match("^[%w%-%.]+%.%a%a+$") then
                    push(host_of(url), { cite = true, link = url })
                else
                    push(label, { b = style.b, i = style.i, link = url })
                end
                i = stop
            else
                plain[#plain + 1] = c
                i = i + 1
            end
        elseif c == "h" and text:match("^https?://", i) then
            local url = text:match("^https?://[^%s%)%]>）」，。]+", i)
            flush()
            local clean = url:gsub("[%.,;:]+$", "")
            push(clean, { link = clean })
            i = i + #clean
        elseif c == "<" and text:match("^<br%s*/?>", i) then
            plain[#plain + 1] = "\n"
            i = i + #text:match("^<br%s*/?>", i)
        else
            plain[#plain + 1] = c
            i = i + 1
        end
    end
    flush()
    return runs
end

local function is_table_sep(line)
    return line:match("^%s*|?%s*:?%-+:?%s*|") ~= nil and line:match("^[%s|:%-]+$") ~= nil
end

local function split_row(line)
    line = line:gsub("^%s*|", ""):gsub("|%s*$", "")
    local cells = {}
    for cell in (line .. "|"):gmatch("(.-)|") do
        cells[#cells + 1] = cell:match("^%s*(.-)%s*$")
    end
    return cells
end

function MD.parse(text)
    local blocks = {}
    local lines = {}
    for line in ((text or "") .. "\n"):gmatch("(.-)\r?\n") do
        lines[#lines + 1] = line
    end
    local i = 1
    local para = nil
    local function end_para()
        if para then
            blocks[#blocks + 1] = { type = "p", runs = MD.inline(table.concat(para, "\n")) }
            para = nil
        end
    end
    while i <= #lines do
        local line = lines[i]
        local fence = line:match("^%s*```+%s*([%w%+%-#_]*)")
        if fence then
            end_para()
            local code = {}
            i = i + 1
            while i <= #lines and not lines[i]:match("^%s*```") do
                code[#code + 1] = lines[i]
                i = i + 1
            end
            blocks[#blocks + 1] = { type = "code", lang = fence, text = table.concat(code, "\n") }
            i = i + 1
        elseif line:match("^%s*$") then
            end_para()
            i = i + 1
        elseif line:match("^%s*%$%$%s*$") or line:match("^%s*\\%[%s*$") then
            end_para()
            local close = line:match("%$%$") and "^%s*%$%$%s*$" or "^%s*\\%]%s*$"
            local math = {}
            i = i + 1
            while i <= #lines and not lines[i]:match(close) do
                math[#math + 1] = lines[i]
                i = i + 1
            end
            blocks[#blocks + 1] = { type = "p", runs = { { text = MD.latex(table.concat(math, " ")) } }, center = true }
            i = i + 1
        elseif line:match("^%s*#+%s") then
            end_para()
            local hashes, rest = line:match("^%s*(#+)%s+(.-)%s*#*%s*$")
            blocks[#blocks + 1] = { type = "h", level = math.min(#hashes, 4), runs = MD.inline(rest, { b = true }) }
            i = i + 1
        elseif line:match("^%s*[-*_]%s*[-*_]%s*[-*_][-*_%s]*$") then
            end_para()
            blocks[#blocks + 1] = { type = "hr" }
            i = i + 1
        elseif line:match("^%s*>") then
            end_para()
            local q = {}
            while i <= #lines and lines[i]:match("^%s*>") do
                q[#q + 1] = lines[i]:gsub("^%s*>%s?", "")
                i = i + 1
            end
            blocks[#blocks + 1] = { type = "quote", runs = MD.inline(table.concat(q, "\n")) }
        elseif line:find("|", 1, true) and lines[i + 1] and is_table_sep(lines[i + 1]) then
            end_para()
            local rows = { split_row(line) }
            i = i + 2
            while i <= #lines and lines[i]:find("|", 1, true) and not lines[i]:match("^%s*$") do
                rows[#rows + 1] = split_row(lines[i])
                i = i + 1
            end
            for r, row in ipairs(rows) do
                for c, cell in ipairs(row) do
                    row[c] = MD.inline(cell, { b = r == 1 })
                end
            end
            blocks[#blocks + 1] = { type = "table", rows = rows }
        else
            local indent, marker, rest = line:match("^(%s*)([-*+•])%s+(.*)$")
            if not marker then
                indent, marker, rest = line:match("^(%s*)(%d+[.)])%s+(.*)$")
            end
            if marker then
                end_para()
                local depth = math.floor(#indent:gsub("\t", "    ") / 2)
                if depth > 3 then depth = 3 end
                local item = { rest }
                i = i + 1
                -- continuation lines of the same item (indented, not a new item)
                while i <= #lines and lines[i]:match("^%s+%S") and not lines[i]:match("^%s*[-*+•]%s")
                        and not lines[i]:match("^%s*%d+[.)]%s") and not lines[i]:match("^%s*```") do
                    item[#item + 1] = lines[i]:match("^%s*(.-)$")
                    i = i + 1
                end
                local mk = marker:match("%d") and marker:gsub("%)", ".") or "•"
                blocks[#blocks + 1] = { type = "li", depth = depth, marker = mk,
                                        runs = MD.inline(table.concat(item, "\n")) }
            else
                para = para or {}
                para[#para + 1] = line
                i = i + 1
            end
        end
    end
    end_para()
    return blocks
end

-- Plain text of a message (for copying, the book and the list).
function MD.plain(text)
    local out = {}
    for _, b in ipairs(MD.parse(text)) do
        if b.type == "code" then
            out[#out + 1] = b.text
        elseif b.type == "table" then
            for _, row in ipairs(b.rows) do
                local cells = {}
                for _, cell in ipairs(row) do
                    local t = {}
                    for _, r in ipairs(cell) do t[#t + 1] = r.text end
                    cells[#cells + 1] = table.concat(t)
                end
                out[#out + 1] = table.concat(cells, "　")
            end
        elseif b.runs then
            local t = {}
            for _, r in ipairs(b.runs) do
                if not r.cite then t[#t + 1] = r.text end
            end
            out[#out + 1] = (b.type == "li" and (b.marker .. " ") or "") .. table.concat(t)
        end
    end
    return table.concat(out, "\n")
end

return MD
