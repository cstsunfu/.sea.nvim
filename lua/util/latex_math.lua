-- LaTeX math for snacks.nvim's image module, typeset the way the
-- claude-latex-math plugin does it: `latex` + `dvipng` render every formula at
-- one fixed scale (an 11pt line is exactly one terminal row), inline formulas
-- are set in text style with their baseline on the text's, and every picture is
-- padded to whole terminal cells so the terminal never rescales it.
local M = {}

--- Tunable from lua/core/local.lua: require("util.latex_math").limits.batch = 100
M.limits = {
    batch = 200, -- most formulas typeset by one latex run; more is barely faster
    max_formulas = 500, -- a buffer with more formulas than this is not rendered at all
}

--- Look of the pictures, also settable from lua/core/local.lua:
---   weight = "bold" (default) sets every formula in the bold math fonts. Strokes
---   are heavier, which reads better on a dark background (claude-latex-math has
---   the same option and it is what makes its formulas look crisp); "normal" is
---   the plain Computer Modern weight.
---   color  = "#rrggbb" to override the colour, nil to follow the Normal highlight.
M.look = {
    weight = "bold",
    color = nil,
}

local BS = "\\" -- one backslash; keeps the TeX patterns below readable
local VERSION = "3" -- bump to invalidate every cached picture
local RES = 2 -- picture pixels per base pixel; 2 keeps glyphs sharp on retina
local FIRST_MS = 60 -- wait this long so one scan's requests share a batch
local GAP_MS = 120 -- breathing room between two batches
local MAX_CELLS = 255 -- the largest placeholder grid kitty can address
local TIMEOUT_MS = 30000

-- Formulas come from arbitrary markdown and LaTeX is a programming language
-- that can read any file the user can. A formula is typeset only when every
-- command in it is on an allowlist of math commands (latex_math_commands.lua);
-- any other formula simply stays source text.
local allowed = require("util.latex_math_commands")

-- Shorthand the math snippets write and the browser preview (KaTeX) knows, but
-- plain LaTeX does not: \N \Z \R and \bra \ket \braket. They are defined by
-- `document` below, never by the formula, so they do not open the door to a macro
-- of the author's. \braket takes `{a|b}` (KaTeX) or `{a}{b}` (physics).
local OWN_MACROS = { N = true, Z = true, R = true, bra = true, ket = true, braket = true }
local OWN_PREAMBLE = {
    [[\providecommand{\N}{\mathbb{N}}\providecommand{\Z}{\mathbb{Z}}\providecommand{\R}{\mathbb{R}}]],
    [[\providecommand{\bra}[1]{\langle #1|}\providecommand{\ket}[1]{|#1\rangle}]],
    [[\makeatletter\providecommand{\braket}[1]{\langle #1\@ifnextchar\bgroup{\sea@braketii}{\rangle}}]]
        .. [[\providecommand{\sea@braketii}[1]{|#1\rangle}\makeatother]],
}

--- Why a formula is refused, or nil when it uses only allowed commands.
local function refusal(tex)
    -- TeX turns ^^ and what follows into another character before reading commands
    if tex:find("^^", 1, true) then
        return "the ^^ notation is not allowed"
    end
    local at = 1
    while true do
        local s, e, name = tex:find(BS .. "(%a+)", at)
        if not s then
            return
        end
        if not allowed.commands[name] and not OWN_MACROS[name] then
            return BS .. name .. " is not a math command"
        end
        if name == "begin" or name == "end" then
            -- \begin and \end run the command their argument names
            local env = tex:match("^%s*{(%a+%*?)}", e + 1)
            if not env or not allowed.environments[env] then
                return "environment " .. tostring(env) .. " is not allowed"
            end
        end
        at = e + 1
    end
end
local DISPLAY_ENVS = {}
for name in ("equation align gather multline alignat flalign eqnarray"):gmatch("%S+") do
    DISPLAY_ENVS[name] = true
end

local magick -- "magick" (ImageMagick 7) or "convert" (ImageMagick 6)
local state = {
    ready = {}, -- stem -> { path, mode, cols, rows }
    failed = {}, -- stem -> reason
    pending = {}, -- stem -> job, queued or inside the running batch
    queue = { inline = {}, display = {} }, -- jobs waiting for a batch, in request order
    running = false, -- one batch at a time: the renderer must stay light on the machine
    timer = nil, -- the single-shot timer that starts the next batch
    listeners = {}, -- called once per finished batch
    disabled = false,
}

local lowprio_cmd
--- Launcher prefix that runs a child process at the lowest priority, so a render
--- never competes with the machine's resident tasks: `taskpolicy -b` on macOS
--- (background QoS: lowest CPU class, throttled I/O, efficiency cores), `nice`
--- (plus the idle I/O class when `ionice` exists) elsewhere. Empty when neither
--- exists. Shared with util.mermaid.
---@return string[]
function M.lowprio()
    if lowprio_cmd == nil then
        lowprio_cmd = {}
        if vim.fn.executable("taskpolicy") == 1 then
            lowprio_cmd = { "taskpolicy", "-b" }
        elseif vim.fn.executable("nice") == 1 then
            lowprio_cmd = { "nice", "-n", "19" }
            if vim.fn.executable("ionice") == 1 then
                lowprio_cmd = { "ionice", "-c", "3", "nice", "-n", "19" }
            end
        end
    end
    return vim.deepcopy(lowprio_cmd)
end

--- True when the whole toolchain exists: latex, dvipng, ImageMagick and the
--- LaTeX packages the preamble loads. Tools are found through PATH only. The
--- answer is computed once, because the check starts a process.
function M.available()
    if state.available ~= nil then
        return state.available
    end
    state.available = false
    local im = M.magick()
    if not im or vim.fn.executable("latex") == 0 or vim.fn.executable("dvipng") == 0 then
        return false
    end
    if vim.fn.executable("kpsewhich") == 1 then
        local want = { "amsmath.sty", "amssymb.sty", "mathtools.sty", "bm.sty", "preview.sty" }
        local found = vim.fn.systemlist(vim.list_extend({ "kpsewhich" }, want))
        found = vim.tbl_filter(function(line)
            return line ~= ""
        end, found)
        if #found < #want then
            return false
        end
    end
    state.lowprio = M.lowprio()
    state.available = true
    return true
end

--- ImageMagick's command ("magick", or "convert" from version 6), or nil. It is
--- probed on its own: the mermaid and HTML renderers need it without TeX.
function M.magick()
    if magick == nil then
        magick = (vim.fn.executable("magick") == 1 and "magick")
            or (vim.fn.executable("convert") == 1 and "convert")
            or false
    end
    return magick or nil
end

--- Pixels of one terminal cell inside the pictures. The width is fixed; the
--- height follows the real cell ratio, so the terminal never letterboxes a cell.
local function cell_px()
    local ratio = 2
    local ok, size = pcall(function()
        return require("snacks").image.terminal.size()
    end)
    if ok and size and (size.cell_width or 0) > 0 and (size.cell_height or 0) > 0 then
        ratio = math.min(2.6, math.max(1.6, size.cell_height / size.cell_width))
    end
    local cw = 20 * RES
    return cw, math.floor(cw * ratio + 0.5)
end

--- Formulas take the text colour, so they read like the prose around them.
--- WCAG relative luminance of 0xRRGGBB.
local function luminance(rgb)
    local function channel(v)
        v = v / 255
        return v <= 0.03928 and v / 12.92 or ((v + 0.055) / 1.055) ^ 2.4
    end
    local r, g, b = math.floor(rgb / 65536) % 256, math.floor(rgb / 256) % 256, rgb % 256
    return 0.2126 * channel(r) + 0.7152 * channel(g) + 0.0722 * channel(b)
end

local function contrast(a, b)
    local la, lb = luminance(a), luminance(b)
    if la < lb then
        la, lb = lb, la
    end
    return (la + 0.05) / (lb + 0.05)
end

local LIGHT_INK, DARK_INK = 0xe0e0e0, 0x1f1f1f -- readable neutrals for dark / light backgrounds

--- What the editor draws behind and in its text: the Normal highlight. A
--- transparent theme shows the terminal's own background, which only 'background'
--- describes, so a stand-in colour is used then.
---@return number bg, number? fg
local function normal_colors()
    local hl = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
    local bg = type(hl.bg) == "number" and hl.bg or (vim.o.background == "light" and 0xffffff or 0x1e1e1e)
    return bg, type(hl.fg) == "number" and hl.fg or nil
end

--- Whether light ink reads better than dark ink on the editor's background (what
--- makes it "dark"). Judged from the colours that are really drawn, not from
--- 'background', which a colour scheme may leave at its default. Shared with util.mermaid.
function M.is_dark()
    local bg = normal_colors()
    return contrast(LIGHT_INK, bg) >= contrast(DARK_INK, bg)
end

--- Background of the editor as 0xRRGGBB (a stand-in for a transparent theme). Shared
--- with util.mermaid, which draws its diagrams in the same palette.
function M.background()
    return (normal_colors())
end

--- Colour of the formulas: the editor's text colour, adapted to its background.
--- A picture is a fixed colour, so it must read on the background it is drawn on:
--- when the text colour is missing (no colour scheme yet) or too close to the
--- background (contrast below 4.5), the readable neutral for that background is
--- used instead. The colour is part of a picture's identity, so a theme change
--- makes new pictures and never reuses one that was drawn for another background.
local function foreground()
    local fixed = type(M.look.color) == "string" and M.look.color:match("^#?(%x%x%x%x%x%x)$")
    if fixed then
        return fixed:lower()
    end
    -- Normal is the colour of the prose around a formula, which is what the
    -- Claude Code plugin matches too (its theme's `text`). The "math" highlights
    -- of colour schemes are accent colours (often yellow) meant for source text.
    local bg, fg = normal_colors()
    if fg and contrast(fg, bg) >= 4.5 then
        return ("%06x"):format(fg)
    end
    return ("%06x"):format(contrast(LIGHT_INK, bg) >= contrast(DARK_INK, bg) and LIGHT_INK or DARK_INK)
end

--- Ink colour as "rrggbb", for the other renderers that draw next to formulas.
function M.ink()
    return foreground()
end

-- CJK text inside a formula (`\text{常见}`) cannot go through TeX: latex has no CJK
-- font here, and pdfTeX-style engines are not installed everywhere. Instead each
-- CJK run is typeset as an invisible coloured gap of exactly its width, and after
-- dvipng the real glyphs are drawn into the gaps with ImageMagick and a system
-- CJK font. The gap colour (255,0,8*k) names the run; its position is read back
-- from the picture, so TeX decides every size and position, even in scripts.
local CJK_RANGES = {
    { 0x2E80, 0x9FFF }, -- radicals, CJK symbols and punctuation, kana, ideographs
    { 0xAC00, 0xD7AF }, -- Hangul syllables
    { 0xF900, 0xFAFF }, -- compatibility ideographs
    { 0xFE30, 0xFE4F }, -- vertical forms
    { 0xFF00, 0xFFEF }, -- full-width forms
    { 0x20000, 0x2FA1F }, -- ideograph extensions
}
local MAX_RUNS = 30

--- Width in em of a CJK code point, or nil when it is not one.
local function cjk_width(cp)
    if (cp >= 0xFF61 and cp <= 0xFF9F) or (cp >= 0xFFE8 and cp <= 0xFFEE) then
        return 0.5 -- half-width forms
    end
    for _, range in ipairs(CJK_RANGES) do
        if cp >= range[1] and cp <= range[2] then
            return 1
        end
    end
end

local function codepoint(ch)
    local b1, b2, b3, b4 = ch:byte(1, 4)
    if not b2 then
        return b1
    elseif not b3 then
        return (b1 - 0xC0) * 64 + (b2 - 0x80)
    elseif not b4 then
        return (b1 - 0xE0) * 4096 + (b2 - 0x80) * 64 + (b3 - 0x80)
    end
    return (b1 - 0xF0) * 262144 + (b2 - 0x80) * 4096 + (b3 - 0x80) * 64 + (b4 - 0x80)
end

--- A system font that can draw CJK, found once through PATH and the usual font
--- folders; false when there is none (such formulas then stay source text).
local cjk_font_path
local function cjk_font()
    if cjk_font_path ~= nil then
        return cjk_font_path
    end
    cjk_font_path = false
    local function ok(file)
        return type(file) == "string" and file ~= "" and (vim.uv or vim.loop).fs_stat(file) ~= nil
    end
    local candidates = {
        "/System/Library/Fonts/PingFang.ttc",
        "/System/Library/Fonts/Hiragino Sans GB.ttc",
        "/System/Library/Fonts/STHeiti Medium.ttc",
        "/System/Library/Fonts/Supplemental/Arial Unicode.ttf",
        "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
        "/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc",
        "/usr/share/fonts/truetype/wqy/wqy-microhei.ttc",
        "/usr/share/fonts/wenquanyi/wqy-microhei/wqy-microhei.ttc",
    }
    for _, file in ipairs(candidates) do
        if ok(file) then
            cjk_font_path = file
            return file
        end
    end
    if vim.fn.executable("fc-match") == 1 then
        local found = vim.trim(vim.fn.system({ "fc-match", "-f", "%{file}", ":lang=zh-cn" }))
        if vim.v.shell_error == 0 and ok(found) then
            cjk_font_path = found
        end
    end
    return cjk_font_path
end

--- Replace every CJK run of `body` by a coloured gap of its width. Returns the new
--- body and the list of runs (text, in order), or `body` alone when it has none,
--- or nil when it has CJK that cannot be handled (no font, too many runs).
local function mark_cjk(body)
    if not body:find("[\194-\244]") then
        return body
    end
    local out, runs, run, width = {}, {}, nil, 0
    local function close()
        if run then
            runs[#runs + 1] = table.concat(run)
            -- A raw `color` special, not xcolor: loading xcolor makes TeX reset the
            -- text colour to black at every page start, which overrides dvipng's -fg
            -- and turned every formula with CJK text pure black.
            out[#out + 1] = ("{\\special{color push rgb 1 0 %.6f}\\rule[-.12em]{%gem}{1em}\\special{color pop}}"):format(
                #runs * 8 / 255,
                width
            )
            run, width = nil, 0
        end
    end
    for ch in body:gmatch("[%z\1-\127\194-\253][\128-\191]*") do
        local w = #ch > 1 and cjk_width(codepoint(ch))
        if w then
            run = run or {}
            run[#run + 1] = ch
            width = width + w
        else
            close()
            out[#out + 1] = ch
        end
    end
    close()
    if #runs == 0 then
        return body
    end
    if #runs > MAX_RUNS or not cjk_font() then
        return nil
    end
    return table.concat(out), runs
end

--- TeX body and mode of one snacks math match, read from the buffer; nil when it
--- cannot be typeset safely. Only a formula that owns its line (or a math fence)
--- is "display"; anything inside a sentence is typeset inline, whatever its
--- delimiters were.
local function parse(buf, m)
    local r = m.range
    local ok, lines = pcall(vim.api.nvim_buf_get_text, buf, r[1] - 1, r[2], r[3] - 1, r[4], {})
    if not ok or #lines == 0 then
        return
    end
    local text = vim.trim(table.concat(lines, "\n"))
    local first = vim.api.nvim_buf_get_lines(buf, r[1] - 1, r[1], false)[1] or ""
    local last = vim.api.nvim_buf_get_lines(buf, r[3] - 1, r[3], false)[1] or ""
    local alone = r[1] ~= r[3] or (first:sub(1, r[2]):find("%S") == nil and last:sub(r[4] + 1):find("%S") == nil)

    local body = text:match("^```[^\n]*\n(.*)\n```$")
    local display = body ~= nil
    if not body then
        body = text:match("^%$%$(.*)%$%$$") or text:match("^" .. BS .. "%[(.*)" .. BS .. "%]$")
        display = body ~= nil
    end
    if not body then
        body = text:match("^" .. BS .. "%((.*)" .. BS .. "%)$")
        if not body then
            body = text:match("^%$(.*)%$$")
            -- "costs $5 and $10" is prose, not math: a dollar opens math only
            -- before a non-space and closes it only after one that is not a
            -- backslash, and a closing dollar is never followed by a digit
            if body and (body:find("^%s") or body:find("[%s\\]$") or last:sub(r[4] + 1, r[4] + 1):find("%d")) then
                return
            end
        end
    end
    if not body then
        return
    end
    body = vim.trim(body):gsub("\n%s*\n", "\n") -- a blank line would end the paragraph
    if body == "" or refusal(body) then
        return
    end
    local probe = first:sub(r[2] + 1, r[1] == r[3] and r[4] or #first)
    local runs
    body, runs = mark_cjk(body)
    if not body then
        return
    end
    if display and alone then
        local env = body:match("^" .. BS .. "begin{(%a+)%*?}")
        return DISPLAY_ENVS[env or ""] and body or (BS .. "[ " .. body .. " " .. BS .. "]"), "display", probe, runs
    end
    return BS .. "(" .. body .. BS .. ")", "inline", probe, runs
end

local seed_info, png_size -- defined below
local cache_path
local function cache_dir()
    if not cache_path then
        cache_path = vim.fn.stdpath("cache") .. "/latex-math"
        vim.fn.mkdir(cache_path, "p")
    end
    return cache_path
end

local counts, warned = {}, {} -- buf -> { tick, count, time }; buf -> true

--- Rough number of formulas in a buffer, from its text alone (no parsing): about
--- a millisecond per thousand lines. Recounted at most every 2 s while editing.
local function count_formulas(buf)
    local tick = vim.api.nvim_buf_get_changedtick(buf)
    local now = (vim.uv or vim.loop).now()
    local cached = counts[buf]
    if cached and (cached.tick == tick or now - cached.time < 2000) then
        return cached.count
    end
    local display, single, parens, fence = 0, 0, 0, nil
    for _, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
        local mark = line:match("^%s*(```+)") or line:match("^%s*(~~~+)")
        if mark then
            if fence then
                fence = nil
            else
                fence = mark
                if line:find("^%s*```math") then
                    display = display + 2
                end
            end
        elseif not fence and (line:find("$", 1, true) or line:find("\\(", 1, true)) then
            line = line:gsub("\\%$", "")
            local dd, ss, pp
            line, dd = line:gsub("%$%$", "")
            _, ss = line:gsub("%$", "")
            _, pp = line:gsub("\\%(", "")
            display, single, parens = display + dd, single + ss, parens + pp
        end
    end
    local count = math.ceil(display / 2) + math.ceil(single / 2) + parens
    counts[buf] = { tick = tick, count = count, time = now }
    return count
end

--- True when the buffer has more formulas than `limits.max_formulas`: it is then
--- not rendered at all (typesetting hundreds of formulas is not worth the load on
--- the machine). Said once per buffer; the buffer is rendered again when it
--- shrinks under the limit.
function M.over_limit(buf)
    local count = count_formulas(buf)
    local over = count > M.limits.max_formulas
    if over and not warned[buf] then
        warned[buf] = true
        vim.schedule(function()
            vim.notify(
                ("latex_math: about %d formulas (limit %d): not rendered in this buffer"):format(
                    count,
                    M.limits.max_formulas
                ),
                vim.log.levels.INFO
            )
        end)
    elseif not over then
        warned[buf] = nil
    end
    return over
end

--- Describe the picture a snacks match needs, or nil when it is not typeset.
function M.job(buf, m)
    local tex, mode, probe, runs = parse(buf, m)
    if not tex then
        return
    end
    local cw, ch = cell_px()
    local fg = foreground()
    local font = runs and cjk_font() or ""
    local stem = vim.fn
        .sha256(table.concat({
            VERSION,
            mode,
            fg,
            cw,
            ch,
            M.look.weight,
            tex,
            runs and table.concat(runs, "\1") or "",
            font,
            -- Was the pixel cap of the terminal. The cap never changes the pixels, it
            -- only refuses a picture (layout, lookup), so every terminal shares one
            -- picture; the empty field keeps the stems of the existing cache.
            "",
        }, "\n"))
        :sub(1, 20)
    return {
        tex = tex,
        mode = mode,
        fg = fg,
        cw = cw,
        ch = ch,
        stem = stem,
        weight = M.look.weight,
        runs = runs,
        font = font,
        buf = buf,
        line = m.range[1],
        last = m.range[3],
        col1 = m.range[2],
        col2 = m.range[4],
        probe = probe,
    }
end

--- The rendered picture of a job stem: { path, mode, cols, rows }, or nil.
--- The cell size is part of the file name, so snacks never has to guess it. The
--- disk is read at most once per stem: a stem that is queued, failed or already
--- loaded is answered from memory.
function M.lookup(stem)
    local hit = state.ready[stem]
    if hit then
        return hit
    end
    if state.failed[stem] or state.pending[stem] then
        return
    end
    local util = require("util.image_util")
    local found = util.cached(cache_dir(), "lm", stem)
    local mode, cols, rows = (found or ""):match("%.([id])c(%d+)r(%d+)%.png$")
    if mode then
        if util.too_big(found) then
            -- made for a terminal without the cap
            state.failed[stem] = "the formula is too large to show here"
            return
        end
        hit = { path = found, mode = mode, cols = tonumber(cols), rows = tonumber(rows) }
        state.ready[stem] = hit
        seed_info(hit)
        -- trim_cache drops the oldest files first, so a use counts as a use (once
        -- per session and picture: the memory table answers every later lookup)
        local now = os.time()
        pcall((vim.uv or vim.loop).fs_utime, found, now, now)
        return hit
    end
end

--- Why a stem failed to render in this session, or nil.
function M.failed(stem)
    return state.failed[stem]
end

--- TeX source of a batch: the claude-latex-math preamble, so a formula is set
--- exactly as it is in Claude Code. An inline formula is one `preview` box (its
--- tight page is what lets dvipng report the baseline); a display formula is one
--- page, which dvipng crops to the ink.
local function document(mode, jobs)
    local lines = {
        [[\documentclass[10pt,fleqn]{article}]],
        [[\usepackage{amsmath,amssymb,mathtools,bm}]],
        [[\setlength{\mathindent}{0pt}\pagestyle{empty}]],
        [[\makeatletter\renewcommand{\tagform@}[1]{}\makeatother]],
    }
    vim.list_extend(lines, OWN_PREAMBLE)
    if jobs[1].weight == "bold" then
        lines[#lines + 1] = [[\AtBeginDocument{\boldmath}]]
    end
    if mode == "inline" then
        lines[#lines + 1] = [[\usepackage[active,tightpage]{preview}\setlength{\PreviewBorder}{0pt}]]
        lines[#lines + 1] = [[\begin{document}]]
        for _, job in ipairs(jobs) do
            vim.list_extend(lines, { [[\begin{preview}]], job.tex, [[\end{preview}]] })
        end
    else
        lines[#lines + 1] = [[\begin{document}]]
        for i, job in ipairs(jobs) do
            lines[#lines + 1] = job.tex
            if i < #jobs then
                lines[#lines + 1] = [[\newpage]]
            end
        end
    end
    lines[#lines + 1] = [[\end{document}]]
    return table.concat(lines, "\n") .. "\n"
end

local function rgb(hex)
    local r, g, b = hex:match("^(%x%x)(%x%x)(%x%x)$")
    return ("rgb %.3f %.3f %.3f"):format(tonumber(r, 16) / 255, tonumber(g, 16) / 255, tonumber(b, 16) / 255)
end

--- Width and height of a PNG, read from its IHDR chunk.
png_size = function(path)
    local fd = io.open(path, "rb")
    if not fd then
        return
    end
    local head = fd:read(24)
    fd:close()
    if not head or #head < 24 or head:sub(2, 4) ~= "PNG" then
        return
    end
    local function u32(i)
        local a, b, c, d = head:byte(i, i + 3)
        return ((a * 256 + b) * 256 + c) * 256 + d
    end
    return u32(17), u32(21)
end

--- Pages written and the first TeX error of a batch, from its log.
local function read_log(work)
    local ok, lines = pcall(vim.fn.readfile, work .. "/f.log")
    local pages, err = 0, nil
    for _, line in ipairs(ok and lines or {}) do
        local n = line:match("^Output written on f%.dvi %((%d+) page")
        if n then
            pages = tonumber(n)
        end
        if not err and line:sub(1, 1) == "!" then
            err = line
        end
    end
    return pages, err
end

--- Run a command without blocking; `callback` gets the result on the main loop.
--- Everything runs at the lowest priority (see M.available).
local function run(cmd, opts, callback)
    if state.lowprio and #state.lowprio > 0 then
        cmd = vim.list_extend(vim.deepcopy(state.lowprio), cmd)
    end
    opts.text = true
    opts.timeout = TIMEOUT_MS
    local ok, err = pcall(vim.system, cmd, opts, function(out)
        vim.schedule(function()
            callback(out)
        end)
    end)
    if not ok then
        vim.schedule(function()
            callback({ code = -1, signal = 0, stdout = "", stderr = tostring(err) })
        end)
    end
end

--- Under a relay the terminal never receives a picture bigger than
--- util.image_util.pixel_cap() (herdr drops it silently), and a formula that
--- large cannot be shrunk without turning its glyphs into mush, so it stays
--- source text instead.
local function over_cap(cols, rows, cw, ch)
    local cap = require("util.image_util").pixel_cap()
    return cap ~= nil and cols * cw * rows * ch > cap
end

--- Pixel geometry of one picture, ported from claude-latex-math's render.sh:
--- the magick arguments that pad it to whole cells, with its columns and rows,
--- or nil and a reason when it is too large for the terminal to address.
local function layout(job, w, h, depth, height)
    local cw, ch = job.cw, job.ch
    if w > MAX_CELLS * cw or h > MAX_CELLS * ch then
        return nil, ("the formula is too large: %dx%d pixels"):format(w, h)
    end
    if job.mode == "display" then
        local cols = math.ceil(w / cw)
        local rows = math.ceil((h + 0.2 * ch) / ch)
        if over_cap(cols, rows, cw, ch) then
            return nil, ("the formula is too large to show here: %dx%d pixels"):format(cols * cw, rows * ch)
        end
        local extent = ("%dx%d"):format(cols * cw, rows * ch)
        return { "-background", "none", "-gravity", "west", "-extent", extent }, cols, rows
    end
    -- An inline formula is one row tall with its baseline on the text's. One
    -- taller than the row is scaled to fit it, and a width a few pixels over
    -- whole cells is pressed into them, so a lone letter takes one cell.
    local base, squeeze = ch * 31 / 40, cw * 0.2
    local s = (height + depth > ch) and ch / (height + depth) or 1
    local hs, ds = height * s, depth * s
    local ws = math.max(1, math.floor(w * s + 0.5))
    local b = math.max(hs, math.min(base, ch - ds))
    local cols = math.max(1, math.floor((ws + cw - 1 - squeeze) / cw))
    if ws > cols * cw then
        s = s * cols * cw / ws
        hs = height * s
        ws = cols * cw
    end
    local x = math.floor((cols * cw - ws) / 2)
    local y = math.floor(b - hs + 0.5)
    if over_cap(cols, 1, cw, ch) then
        return nil, ("the formula is too large to show here: %dx%d pixels"):format(cols * cw, ch)
    end
    return {
        "-resize",
        ("%.2f%%"):format(s * 100),
        "-background",
        "none",
        "-gravity",
        "northwest",
        "-extent",
        ("%dx%d-%d-%d"):format(cols * cw, ch, x, y),
    },
        cols,
        1
end

local schedule_flush -- defined below

--- Record the outcome of one job and drop it from the pending set.
local function settle(job, hit, err)
    state.pending[job.stem] = nil
    if hit then
        state.ready[job.stem] = hit
    else
        state.failed[job.stem] = err or "failed"
    end
end

--- Stop rendering for this session (a broken toolchain): every queued formula
--- stays source text. Reported once.
local function disable(reason)
    state.disabled = true
    for stem in pairs(state.pending) do
        state.failed[stem] = reason
    end
    state.pending = {}
    state.queue = { inline = {}, display = {} }
    vim.schedule(function()
        vim.notify("latex_math: formula rendering is off: " .. reason, vim.log.levels.WARN)
    end)
end

local function notify()
    for _, listener in ipairs(state.listeners) do
        pcall(listener)
    end
end

--- The formula the cursor is editing, per buffer: { row1, col1, row2, col2 }
--- (1-based rows, 0-based byte columns, col2 exclusive) of a match's range. It
--- is drawn as source text, never as a picture, from the moment the cursor is
--- inside it in insert, replace or visual mode until the cursor leaves that
--- range again — leaving insert mode alone does not bring the picture back,
--- because a hand edit of the result often starts right there. See update_hold().
local held = {}

--- Modes in which the text is being edited and a picture would be in the way.
---@param mode string vim.api.nvim_get_mode().mode
local function editing_mode(mode)
    local first = mode:sub(1, 1)
    return first == "i" or first == "R" or first == "v" or first == "V" or first == "\22"
end

--- Whether the cursor is inside a match range. The end column itself counts as
--- inside: it is where the cursor sits right after typing the closing `$` / `\]`,
--- and that formula must not be drawn before the cursor moves away.
local function contains(range, row, col)
    if row < range[1] or row > range[3] then
        return false
    end
    if row == range[1] and col < range[2] then
        return false
    end
    if row == range[3] and col > range[4] then
        return false
    end
    return true
end

local function same_range(a, b)
    return a ~= nil and b ~= nil and a[1] == b[1] and a[2] == b[2] and a[3] == b[3] and a[4] == b[4]
end

--- How soon a queued formula is worth typesetting: 3 when it is on screen, 2
--- when it is within a screen of the window, 1 when it only waits for idle time
--- (`job.far`, the rest of a buffer that is shown), and 0 when it is not worth it
--- now: the buffer is gone or too big, the text moved, the formula is being
--- typed, or it scrolled away. A dropped formula is asked for again by the next
--- scan. The second result is the distance in lines from the window.
---@param views table window ranges per buffer number, plus the current `fg` and `weight`; shared by one take()
local function zone(job, views)
    if not vim.api.nvim_buf_is_valid(job.buf) or M.over_limit(job.buf) then
        return 0
    end
    -- queued before the colour scheme or the weight changed: its picture would not
    -- match the rest of the page (the rescan asks for the current look instead)
    if job.fg ~= views.fg or job.weight ~= views.weight then
        return 0
    end
    local line = vim.api.nvim_buf_get_lines(job.buf, job.line - 1, job.line, false)[1]
    if not line or not line:find(job.probe, 1, true) then
        return 0
    end
    -- a formula is not typeset while it is being typed: every keystroke would
    -- start a render. Leaving insert mode rescans (see attach).
    if editing_mode(vim.api.nvim_get_mode().mode) and vim.api.nvim_get_current_buf() == job.buf then
        local row = vim.api.nvim_win_get_cursor(0)[1]
        if row >= job.line and row <= job.last then
            return 0
        end
    end
    -- ... and a formula that is still held while its text is edited stays source
    -- text until the cursor leaves it, whatever the mode. Only the job of the
    -- held formula itself is dropped: the other formulas of the buffer still
    -- typeset normally while the cursor sits in the held one.
    local hold = held[job.buf]
    if
        hold
        and vim.api.nvim_get_current_buf() == job.buf
        and job.line == hold[1]
        and job.last == hold[3]
        and job.col1 == hold[2]
        and job.col2 == hold[4]
    then
        return 0
    end
    local view = views[job.buf]
    if not view then
        view = {}
        for _, win in ipairs(vim.fn.win_findbuf(job.buf)) do
            local info = vim.fn.getwininfo(win)[1]
            if info then
                view[#view + 1] = { info.topline, info.botline }
            end
        end
        views[job.buf] = view
    end
    local level, dist = 0, math.huge
    for _, range in ipairs(view) do
        local d = math.max(range[1] - job.line, job.line - range[2], 0)
        dist = math.min(dist, d)
        if d == 0 then
            level = 3
        elseif d <= math.max(10, range[2] - range[1]) then
            level = math.max(level, 2)
        end
    end
    if level == 0 and job.far and #view > 0 then
        level = 1
    end
    return level, dist
end

--- The next batch: up to `limits.batch` queued formulas of one mode and one look
--- (colour and cell size are fixed for a whole dvipng run). Inline first. The most
--- urgent formulas go first and alone, nearest to the window first: a batch only
--- shows its pictures when all of it is done, so what the user looks at must not
--- wait for the formulas below it.
local function pick()
    local views = { fg = foreground(), weight = M.look.weight }
    for _, mode in ipairs({ "inline", "display" }) do
        local live, top = {}, 1
        for index, job in ipairs(state.queue[mode]) do
            local level, dist = zone(job, views)
            if level == 0 then
                state.pending[job.stem] = nil
            else
                live[#live + 1] = { job = job, level = level, dist = dist, index = index }
                top = math.max(top, level)
            end
        end
        table.sort(live, function(a, b)
            if a.level ~= b.level then
                return a.level > b.level
            end
            if a.dist ~= b.dist then
                return a.dist < b.dist
            end
            return a.index < b.index
        end)
        local batch, rest, key, limit = {}, {}, nil, M.limits.batch
        for _, item in ipairs(live) do
            local job = item.job
            local look = job.fg .. job.cw .. "x" .. job.ch .. job.weight .. (job.runs and "c" or "")
            -- a job that failed in a larger batch is only retried in a smaller one
            local cap = math.min(limit, job.cap or limit)
            if item.level < top or #batch + 1 > cap or (key and look ~= key) then
                rest[#rest + 1] = job
            else
                key, limit = look, cap
                batch[#batch + 1] = job
            end
        end
        state.queue[mode] = rest
        if #batch > 0 then
            return mode, batch
        end
    end
end

--- The next batch, without the formulas another nvim has typeset meanwhile (they
--- are taken from the cache) or is typesetting now (asked for again once it is
--- done). Each formula of the batch is claimed for this nvim until run_batch ends.
local function take()
    local util = require("util.image_util")
    while true do
        local mode, batch = pick()
        if not mode then
            return
        end
        local mine, found, busy = {}, false, false
        for _, job in ipairs(batch) do
            state.pending[job.stem] = nil
            if M.lookup(job.stem) or state.failed[job.stem] then
                found = true
            elseif util.claim(cache_dir(), "lm", job.stem) then
                state.pending[job.stem] = job
                mine[#mine + 1] = job
            else
                busy = true
            end
        end
        if #mine > 0 then
            -- the cache index can be a second old: one fresh listing per batch, so a
            -- formula another nvim just finished is not typeset twice
            util.cached(cache_dir(), "lm", mine[1].stem, true)
            local left = {}
            for _, job in ipairs(mine) do
                state.pending[job.stem] = nil
                if M.lookup(job.stem) then
                    util.release(cache_dir(), "lm", job.stem)
                    found = true
                else
                    state.pending[job.stem] = job
                    left[#left + 1] = job
                end
            end
            mine = left
        end
        if found then
            vim.schedule(notify)
        end
        if busy then
            vim.defer_fn(notify, 2000) -- the rescan asks for them again
        end
        if #mine > 0 then
            return mode, mine
        end
    end
end

--- snacks asks ImageMagick for the size and density of every PNG it shows: one
--- process per picture. The answer is cached in a ".info" file next to its
--- converted copy, so writing that file here means the process never starts.
--- The name mirrors Convert.new in snacks: sha256(src .. page):sub(1, 8) .. "-" .. basename.
seed_info = function(hit)
    pcall(function()
        local dir = require("snacks").image.config.cache
        local src = vim.fs.normalize(vim.fn.fnamemodify(hit.path, ":p"))
        local base = vim.fn.fnamemodify(src, ":t:r"):gsub("[^%w%.]+", "-")
        local file = ("%s/%s-%s.png.info"):format(dir, vim.fn.sha256(src .. 0):sub(1, 8), base)
        if (vim.uv or vim.loop).fs_stat(file) then
            return
        end
        local w, h = png_size(hit.path)
        if w then
            vim.fn.mkdir(dir, "p")
            vim.fn.writefile({ ("PNG %dx%d 96x96"):format(w, h) }, file)
        end
    end)
end

--- Typeset one batch: a single latex run, a single dvipng run and a single
--- ImageMagick run, however many formulas it holds.
local function run_batch(mode, batch)
    state.running = true
    local cache = cache_dir()
    local work = vim.fn.tempname()
    vim.fn.mkdir(work, "p")

    local function finish()
        vim.fn.delete(work, "rf")
        for _, job in ipairs(batch) do
            require("util.image_util").release(cache, "lm", job.stem)
        end
        state.running = false
        notify()
        schedule_flush(GAP_MS)
    end
    local function abandon(reason)
        for _, job in ipairs(batch) do
            if state.pending[job.stem] then
                settle(job, nil, reason)
            end
        end
        finish()
    end
    --- A Lua error in a step must not leave `running` set: that would end all rendering.
    local function step(fn)
        return function(...)
            local ok, err = pcall(fn, ...)
            if not ok then
                abandon("internal error: " .. tostring(err))
            end
        end
    end
    --- Something is wrong with one formula of this batch and TeX cannot say which:
    --- typeset it again in halves, and those in halves, until the culprit is alone.
    local function bisect(jobs)
        local half = math.ceil(#jobs / 2)
        for i = #jobs, 1, -1 do
            jobs[i].cap = half
            table.insert(state.queue[mode], 1, jobs[i])
        end
        finish()
    end

    local fd = io.open(work .. "/f.tex", "w")
    if not fd then
        return abandon("cannot write the tex file")
    end
    fd:write(document(mode, batch))
    fd:close()

    -- No shell escape, and TeX may write only inside the work folder.
    local latex = { "latex", "-no-shell-escape", "-interaction=nonstopmode", "-halt-on-error", "f.tex" }
    run(
        latex,
        { cwd = work, env = { openin_any = "p", openout_any = "p" } },
        step(function(out)
            local timed_out = (out.signal or 0) ~= 0 or out.code == 124
            local count = #batch
            local pages, err = read_log(work)
            if timed_out then
                if count > 1 then
                    return bisect(batch)
                end
                return abandon("latex timed out")
            end
            if out.code == -1 then
                disable("latex did not start: " .. vim.trim(out.stderr or ""))
                return finish()
            end
            if err and err:find("LaTeX Error: File", 1, true) then
                disable(err) -- a missing package: nothing can render
                return finish()
            end
            local good = count
            if out.code ~= 0 then
                if pages >= count then
                    return abandon(err or "latex failed")
                end
                -- TeX stopped inside formula pages+1: the ones before it have their
                -- page, the one behind it never ran and goes back to the queue
                if pages == 0 and not err then
                    return abandon("latex produced no output")
                end
                settle(batch[pages + 1], nil, err or "latex failed")
                for i = count, pages + 2, -1 do
                    table.insert(state.queue[mode], 1, batch[i])
                end
                good = pages
            elseif pages ~= count then
                -- pages and formulas do not line up (one was taller than a page, or empty)
                if count > 1 then
                    return bisect(batch)
                end
                return abandon("the formula did not produce one page")
            end
            if good == 0 then
                return finish()
            end

            -- 11pt of TeX is exactly one cell row high
            local dpi = math.floor(batch[1].ch * 72 / 11 + 0.5)
            local dvipng = {
                "dvipng",
                "-D",
                tostring(dpi),
                "-T",
                "tight",
                "--depth",
                "--height",
                "--truecolor",
                "--nogs",
                "-bg",
                "Transparent",
                "-fg",
                rgb(batch[1].fg),
                "-o",
                "f%d.png",
                "f.dvi",
            }
            run(
                dvipng,
                { cwd = work },
                step(function(png)
                    if png.code ~= 0 then
                        return abandon("dvipng failed: " .. vim.trim((png.stderr or ""):sub(1, 200)))
                    end
                    local pages_info = {}
                    for page, rest in ((png.stdout or "") .. (png.stderr or "")):gmatch("%[(%d+)([^%]]*)%]") do
                        local depth, height = rest:match("depth=(%-?%d+) height=(%-?%d+)")
                        pages_info[#pages_info + 1] =
                            { page = page, depth = tonumber(depth), height = tonumber(height) }
                    end

                    -- Pages that hold CJK text: the glyphs are drawn into the gaps TeX left for
                    -- them (see mark_cjk). One ImageMagick process finds every gap of the batch.
                    local function compose(boxes)
                        -- one ImageMagick process pads every picture of the batch
                        local cmd = { magick }
                        local made = {}
                        for i = 1, good do
                            local job, info = batch[i], pages_info[i]
                            local file = info and ("%s/f%s.png"):format(work, info.page)
                            local w, h
                            if file then
                                w, h = png_size(file)
                            end
                            if boxes[i] == false then
                                settle(job, nil, "the CJK text could not be placed")
                            elseif not w or (job.mode == "inline" and not info.depth) then
                                settle(job, nil, "dvipng wrote no usable picture")
                            else
                                local args, cols, rows = layout(job, w, h, info.depth or 0, info.height or h)
                                if not args then
                                    settle(job, nil, cols)
                                else
                                    local kind = job.mode == "inline" and "i" or "d"
                                    local part = ("%s/lm-%s.%d.part"):format(cache, job.stem, vim.fn.getpid())
                                    local dest = ("%s/lm-%s.%sc%dr%d.png"):format(cache, job.stem, kind, cols, rows)
                                    vim.list_extend(cmd, { "(", file })
                                    -- the gaps become transparent (exact colour, no fuzz: the
                                    -- glyph pixels of the formula are never this colour)
                                    for n = 1, #(boxes[i] or {}) do
                                        vim.list_extend(
                                            cmd,
                                            { "-fuzz", "0", "-transparent", ("rgb(255,0,%d)"):format(n * 8) }
                                        )
                                    end
                                    for n, box in ipairs(boxes[i] or {}) do
                                        -- the glyphs of one run, centred in its gap, in the text colour
                                        vim.list_extend(cmd, {
                                            "(",
                                            "-background",
                                            "none",
                                            "-fill",
                                            "#" .. job.fg,
                                            "-font",
                                            job.font,
                                            "-pointsize",
                                            tostring(box.h),
                                            "-stroke",
                                            job.weight == "bold" and ("#" .. job.fg) or "none",
                                            "-strokewidth",
                                            job.weight == "bold" and tostring(math.max(0.4, box.h / 38)) or "0",
                                            "label:" .. job.runs[n],
                                            "-gravity",
                                            "center",
                                            "-extent",
                                            ("%dx%d"):format(box.w, box.h),
                                            ")",
                                            "-gravity",
                                            "northwest",
                                            "-geometry",
                                            ("+%d+%d"):format(box.x, box.y),
                                            "-composite",
                                        })
                                    end
                                    vim.list_extend(cmd, args)
                                    vim.list_extend(cmd, { "+write", "PNG32:" .. part, "+delete", ")" })
                                    made[#made + 1] = {
                                        job = job,
                                        part = part,
                                        dest = dest,
                                        hit = { path = dest, mode = kind, cols = cols, rows = rows },
                                    }
                                end
                            end
                        end
                        if #made == 0 then
                            return finish()
                        end
                        cmd[#cmd + 1] = "null:"
                        run(
                            cmd,
                            {},
                            step(function(pad)
                                local uv = vim.uv or vim.loop
                                local function accept(invisible)
                                    for i, item in ipairs(made) do
                                        if
                                            pad.code == 0
                                            and not invisible[i]
                                            and uv.fs_rename(item.part, item.dest)
                                        then
                                            seed_info(item.hit)
                                            settle(item.job, item.hit)
                                        else
                                            vim.fn.delete(item.part)
                                            settle(
                                                item.job,
                                                nil,
                                                invisible[i] and "the picture came out blank"
                                                    or ("magick failed: " .. vim.trim((pad.stderr or ""):sub(1, 200)))
                                            )
                                        end
                                    end
                                    finish()
                                end
                                if pad.code ~= 0 then
                                    return accept({})
                                end
                                -- A picture with no visible pixel would hide its formula and leave a
                                -- blank gap: refuse it, so the source stays on screen. Measured in
                                -- one ImageMagick process for the whole batch, before anything is
                                -- installed in the cache.
                                local probe = { magick }
                                local paths = {}
                                for _, item in ipairs(made) do
                                    paths[#paths + 1] = item.part
                                end
                                vim.list_extend(probe, paths)
                                vim.list_extend(probe, { "-format", "%[fx:maxima.a]\n", "info:" })
                                run(
                                    probe,
                                    {},
                                    step(function(ink)
                                        local invisible, line = {}, 1
                                        for value in (ink.stdout or ""):gmatch("%S+") do
                                            invisible[line] = tonumber(value) == 0
                                            line = line + 1
                                        end
                                        accept(invisible)
                                    end)
                                )
                            end)
                        )
                    end

                    local locate = { magick }
                    local wanted_pages = {}
                    for i = 1, good do
                        local job, info = batch[i], pages_info[i]
                        if job.runs and info then
                            wanted_pages[#wanted_pages + 1] = i
                            -- a 2 px border keeps a gap that fills the whole page measurable
                            vim.list_extend(locate, {
                                "(",
                                ("%s/f%s.png"):format(work, info.page),
                                "-alpha",
                                "off",
                                "-bordercolor",
                                "black",
                                "-border",
                                "2",
                            })
                            for n = 1, #job.runs do
                                vim.list_extend(locate, {
                                    "(",
                                    "+clone",
                                    "-fill",
                                    "black",
                                    "+opaque",
                                    ("rgb(255,0,%d)"):format(n * 8),
                                    "-format",
                                    ("B%d_%d %%@\\n"):format(i, n),
                                    "-write",
                                    "info:",
                                    "+delete",
                                    ")",
                                })
                            end
                            vim.list_extend(locate, { "+delete", ")" })
                        end
                    end
                    if #wanted_pages == 0 then
                        return compose({})
                    end
                    locate[#locate + 1] = "null:"
                    run(
                        locate,
                        {},
                        step(function(found)
                            local boxes = {}
                            for _, i in ipairs(wanted_pages) do
                                boxes[i] = {}
                            end
                            for i, n, w, h, x, y in
                                (found.stdout or ""):gmatch("B(%d+)_(%d+) (%d+)x(%d+)%+(%d+)%+(%d+)")
                            do
                                i, n = tonumber(i), tonumber(n)
                                if boxes[i] then
                                    boxes[i][n] =
                                        { w = tonumber(w), h = tonumber(h), x = tonumber(x) - 2, y = tonumber(y) - 2 }
                                end
                            end
                            for _, i in ipairs(wanted_pages) do
                                -- every run must have been found; otherwise the formula stays source text
                                if found.code ~= 0 or #boxes[i] ~= #batch[i].runs then
                                    boxes[i] = false
                                end
                            end
                            compose(boxes)
                        end)
                    )
                end)
            )
        end)
    )
end

local function flush()
    state.timer = nil
    if state.running or state.disabled then
        return
    end
    local mode, batch = take()
    if mode then
        run_batch(mode, batch)
    end
end

schedule_flush = function(delay)
    if state.timer or state.running or state.disabled then
        return
    end
    if #state.queue.inline == 0 and #state.queue.display == 0 then
        return
    end
    state.timer = vim.defer_fn(flush, delay or FIRST_MS)
end

--- Ask for the pictures of these jobs. Nothing runs at once: the requests of one
--- scan are gathered for a moment and typeset together, one batch at a time. The
--- newest scan goes to the front, so what is on screen now is served first.
function M.want(jobs)
    if state.disabled or not M.available() then
        return
    end
    local added = {}
    for _, job in ipairs(jobs) do
        local stem = job.stem
        if not (state.ready[stem] or state.failed[stem] or state.pending[stem]) then
            state.pending[stem] = job
            added[job.mode] = added[job.mode] or {}
            table.insert(added[job.mode], job)
        end
    end
    for mode, list in pairs(added) do
        for i = #list, 1, -1 do
            table.insert(state.queue[mode], 1, list[i])
        end
    end
    schedule_flush()
end

--- Call `fn` after every batch, to rescan for pictures that now exist.
function M.on_ready(fn)
    table.insert(state.listeners, fn)
end

--- "i" or "d" for a picture made here, from its file name.
local function path_mode(path)
    return type(path) == "string" and path:match("/latex%-math/lm%-[^/]*%.([id])c%d+r%d+%.png$") or nil
end

--- Cell grid of a picture made here, read from its file name.
local function grid_of(path)
    if type(path) ~= "string" or not path:find("/latex-math/lm-", 1, true) then
        return
    end
    local cols, rows = path:match("%.[id]c(%d+)r(%d+)%.png$")
    if cols then
        return tonumber(cols), tonumber(rows)
    end
end

--- Cells that the inline formulas inside one stretch of a line save on screen: the
--- source of a formula is concealed and its picture takes `cols` cells, so a row of a
--- pipe table that holds one is shorter than its text says. render-markdown measures
--- the text (it only knows the conceals of treesitter), which left the borders of the
--- rows with formulas short of the others.
---@param buf number
---@param row number 0-based line
---@param first number 0-based byte column the stretch starts at
---@param last number 0-based byte column it ends before
---@return number cells source cells minus picture cells (negative when the picture is wider)
function M.cells_saved(buf, row, first, last)
    local manager = M.managers and M.managers[buf]
    if not manager then
        return 0
    end
    local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
    local saved = 0
    for _, p in pairs(manager.imgs) do
        local r = p.opts and p.opts.range
        local src = p.img and p.img.src
        local cols = grid_of(src)
        if
            r
            and cols
            and p.opts.conceal
            and path_mode(src) == "i"
            and r[1] == row + 1
            and r[3] == row + 1
            and r[2] >= first
            and r[4] <= last
        then
            saved = saved + vim.fn.strdisplaywidth(line:sub(r[2] + 1, r[4])) - cols
        end
    end
    return saved
end

--- Delete the least recently used pictures until the cache is under `max_mb`.
--- Runs once per session from attach(); a deleted picture is typeset again the
--- next time a formula needs it.
local function trim_cache(max_mb)
    local uv = vim.uv or vim.loop
    local files, total = {}, 0
    for _, path in ipairs(vim.fn.glob(cache_dir() .. "/lm-*", false, true)) do
        local stat = uv.fs_stat(path)
        if stat then
            files[#files + 1] = { path = path, size = stat.size, time = stat.mtime.sec }
            total = total + stat.size
        end
    end
    table.sort(files, function(a, b)
        return a.time < b.time
    end)
    for _, file in ipairs(files) do
        if total <= max_mb * 1024 * 1024 then
            break
        end
        vim.fn.delete(file.path)
        total = total - file.size
    end
end

--- Make snacks.image draw math with this renderer. Call once, after
--- require("snacks").setup(), from configure/snacks.lua.
---
--- * doc.find: every math match is turned into a picture request. A match whose
---   picture exists is handed on with `src` pointing at it, so snacks' own inline
---   manager places it (and reveals the source on the cursor line). A match that
---   is still rendering, was refused or failed is dropped, so its source stays
---   visible. The requests of one scan are queued together; when a batch is
---   done the manager is asked to scan again, once.
--- * placement.state: a picture made here already has the exact size in cells, so
---   the size is taken from it instead of being fitted by snacks, which would
---   widen a one-row image by two cells.
function M.attach()
    -- Deliberately not gated on M.available(): the same attach captures the snacks
    -- inline managers that util.mermaid and util.html_block rescans through, and they
    -- need no TeX. Without the toolchain snacks never reports a math match (`image.math`
    -- is off), so the formula work below simply never runs.
    local doc = require("snacks.image.doc")
    if doc._sea_latex_math then
        return
    end
    doc._sea_latex_math = true
    vim.defer_fn(function()
        pcall(trim_cache, 100)
    end, 5000)

    local managers = {} -- buf -> snacks.image.inline
    M.managers = managers -- shared with util.mermaid, which rescans the same managers
    local inline = require("snacks.image.inline")
    local new = inline.new
    inline.new = function(buf)
        local self = new(buf)
        managers[buf] = self
        return self
    end

    -- render-markdown measures the cells of a pipe table from their text, but the source
    -- of a formula is concealed and its picture is narrower (see cells_saved), so a table
    -- with formulas is drawn again once its pictures are placed.
    local uv = vim.uv or vim.loop
    local table_seen, table_timers = {}, {} -- buf -> signature of the pictures; buf -> timer
    local function table_signature(buf)
        local manager = managers[buf]
        local parts = {}
        for _, p in pairs(manager and manager.imgs or {}) do
            local r = p.opts and p.opts.range
            local cols = grid_of(p.img and p.img.src)
            if r and cols and path_mode(p.img.src) == "i" then
                local line = vim.api.nvim_buf_get_lines(buf, r[1] - 1, r[1], false)[1] or ""
                if line:find("^%s*|") then
                    parts[#parts + 1] = ("%d:%d:%d"):format(r[1], r[2], cols)
                end
            end
        end
        table.sort(parts)
        return table.concat(parts, ",")
    end
    local function sync_tables(buf)
        if not vim.api.nvim_buf_is_valid(buf) or vim.bo[buf].filetype ~= "markdown" then
            return
        end
        local signature = table_signature(buf)
        if signature == (table_seen[buf] or "") then
            return
        end
        table_seen[buf] = signature
        local ok, api = pcall(require, "render-markdown.api")
        if ok then
            pcall(api.render, { buf = buf, event = "sea_formulas" })
        end
    end
    local inline_update = inline.update
    inline.update = function(self, ...)
        local ret = inline_update(self, ...)
        local buf = self.buf
        local timer = table_timers[buf]
        if not timer then
            timer = uv.new_timer()
            table_timers[buf] = timer
        end
        timer:stop()
        timer:start(
            400,
            0,
            vim.schedule_wrap(function()
                pcall(sync_tables, buf)
            end)
        )
        return ret
    end

    local find = doc.find
    local prefetched, timers = {}, {} -- buf -> changedtick of the last whole-buffer scan; buf -> timer
    local ranges = {} -- buf -> math ranges of the last scan, to see a cursor enter a formula without a scan
    local hold_next = {} -- buf -> { row, col, tick }: the formula being edited when insert mode ended

    --- The range of a formula at this position, from the last scan. Used when
    --- the cursor is moved into a formula while in insert mode: no InsertEnter
    --- fires for that, and a treesitter scan per keystroke is too much.
    local function range_at(buf, row, col)
        for _, r in ipairs(ranges[buf] or {}) do
            if contains(r, row, col) then
                return r
            end
        end
    end

    --- Decide which formula (if any) the cursor must not have a picture over.
    --- Called with every scan's matches, before any of them is dropped: while
    --- the cursor is inside a formula in insert, replace or visual mode its range
    --- is held, and it stays held after the mode ends until the cursor leaves the
    --- range.
    ---
    --- `opts` is the range that scan was made for (nil = the whole buffer).
    --- snacks scans every window of the buffer separately, so a scan of a window
    --- that does not show the cursor's line must not decide about that cursor (it
    --- would release the hold of the window being edited). A formula is released
    --- only when the cursor is really outside the stored range: a window scan can
    --- start below the first line of a tall formula, and then the query does not
    --- report it at all.
    local function update_hold(buf, matches, opts)
        if not vim.api.nvim_buf_is_valid(buf) then
            return
        end
        local cur
        if vim.api.nvim_get_current_buf() == buf then
            local pos = vim.api.nvim_win_get_cursor(0)
            cur = { pos[1], pos[2] }
        end
        if not cur then
            -- this buffer is not current: its cursor cannot be judged here, and
            -- a scan of it (another window on the same buffer) must not drop a
            -- hold that a later scan will evaluate
            return
        end
        if opts and opts.from and opts.to and (cur[1] < opts.from or cur[1] > opts.to) then
            return
        end

        --- The range of the math match containing this position, in this scan.
        local function at(row, col)
            for _, m in ipairs(matches or {}) do
                if m.type == "math" and contains(m.range, row, col) then
                    return m.range
                end
            end
        end

        -- The text was changed in insert mode: the formula at the position
        -- recorded when insert mode ended was being edited, even if no scan
        -- caught the cursor while insert mode was on (the first scan runs 100 ms
        -- after the last keystroke, and Esc can come sooner). Only that position
        -- is confirmed, and only while the text is still the one that was edited.
        local pending = hold_next[buf]
        hold_next[buf] = nil
        if pending then
            if
                pending.tick == vim.api.nvim_buf_get_changedtick(buf)
                and pending.row == cur[1]
                and math.abs(pending.col - cur[2]) <= 1 -- the cursor moves one left on InsertLeave
            then
                local range = at(pending.row, pending.col)
                if range then
                    held[buf] = range
                    return
                end
            end
        end

        local found = at(cur[1], cur[2])
        if editing_mode(vim.api.nvim_get_mode().mode) then
            if found then
                held[buf] = found -- follow the parse while the text changes
            elseif held[buf] and not contains(held[buf], cur[1], cur[2]) then
                held[buf] = nil
            end
            -- without a match at the cursor an existing hold stays: the scan may
            -- simply not cover the whole formula, and the cursor has not left it
            return
        end
        local hold = held[buf]
        if hold then
            if contains(hold, cur[1], cur[2]) then
                held[buf] = found or hold -- refresh against the current parse
            else
                held[buf] = nil -- the cursor has left the formula: draw it again
            end
        end
    end

    --- Typeset the rest of a shown buffer, nearest to the window first, once its
    --- visible formulas are done. snacks only scans the window; this scans the whole
    --- buffer (about 20-100 ms of main thread for up to 500 formulas, asynchronous
    --- parse), so later scrolling meets cached pictures. Bounded by limits.max_formulas.
    local function prefetch(buf)
        if not vim.api.nvim_buf_is_valid(buf) or #vim.fn.win_findbuf(buf) == 0 or M.over_limit(buf) then
            return
        end
        local tick = vim.api.nvim_buf_get_changedtick(buf)
        if prefetched[buf] == tick then
            return
        end
        prefetched[buf] = tick
        find(buf, function(matches)
            if not vim.api.nvim_buf_is_valid(buf) then
                return
            end
            local hold = held[buf]
            local jobs = {}
            for _, m in ipairs(matches or {}) do
                local job = m.type == "math" and M.job(buf, m)
                if job and not (hold and same_range(hold, m.range)) and not M.lookup(job.stem) then
                    job.far = true
                    jobs[#jobs + 1] = job
                end
            end
            if #jobs > 0 then
                M.want(jobs)
            end
        end, nil)
    end

    --- Prefetch after the buffer has been quiet for a moment (so not on every keystroke).
    local function schedule_prefetch(buf)
        local timer = timers[buf]
        if timer then
            timer:stop()
        else
            timer = (vim.uv or vim.loop).new_timer()
            timers[buf] = timer
        end
        timer:start(
            400,
            0,
            vim.schedule_wrap(function()
                pcall(prefetch, buf)
            end)
        )
    end

    -- A finished batch changes what a scan finds, so every open manager rescans
    -- (snacks debounces update() itself).
    M.on_ready(function()
        for buf, manager in pairs(managers) do
            if vim.api.nvim_buf_is_valid(buf) then
                manager:update()
                schedule_prefetch(buf)
            else
                managers[buf] = nil
            end
        end
    end)

    -- The formula being edited is kept as source text (update_hold). Entering
    -- insert or visual mode inside it must take its picture away at once, before
    -- a key is pressed; leaving the range must bring it back, whether the mode
    -- has ended or not.
    local group = vim.api.nvim_create_augroup("sea_latex_math", { clear = true })
    local queued = {} -- buf -> true while a rescan is already scheduled
    --- Ask for a rescan, at most once per buffer per event loop turn: several
    --- events can arrive together (InsertLeave and ModeChanged, a burst of
    --- CursorMoved) and each manager:update() parses the window again.
    local function refresh(ev)
        local buf = ev.buf
        if queued[buf] or not managers[buf] then
            return
        end
        queued[buf] = true
        vim.schedule(function()
            queued[buf] = nil
            local manager = managers[buf]
            if manager and vim.api.nvim_buf_is_valid(buf) then
                manager:update()
            end
        end)
    end
    --- There is nothing to take away when no picture of this buffer is placed;
    --- the hold is then set by the next scan and zone() already keeps the
    --- formula being typed out of a batch.
    local function refresh_if_drawn(ev)
        local manager = managers[ev.buf]
        if manager and next(manager.imgs) then
            refresh(ev)
        end
    end
    local insert_tick = {} -- buf -> changedtick at InsertEnter, to tell an edit from a mode round trip
    vim.api.nvim_create_autocmd("InsertEnter", {
        group = group,
        callback = function(ev)
            insert_tick[ev.buf] = vim.api.nvim_buf_get_changedtick(ev.buf)
            refresh_if_drawn(ev)
        end,
    })
    vim.api.nvim_create_autocmd("InsertLeave", {
        group = group,
        callback = function(ev)
            local tick = insert_tick[ev.buf]
            insert_tick[ev.buf] = nil
            local now = vim.api.nvim_buf_get_changedtick(ev.buf)
            if tick and tick ~= now and vim.api.nvim_get_current_buf() == ev.buf then
                -- The text was changed: the formula at this position was being
                -- edited, and leaving insert mode is not the signal to draw it
                -- (a hand edit often starts right there). The position and
                -- changedtick are recorded because the scan that runs next may
                -- already see a cursor that has moved on; only the formula at
                -- this position, with this text, is confirmed.
                local pos = vim.api.nvim_win_get_cursor(0)
                local range = range_at(ev.buf, pos[1], pos[2])
                if range then
                    held[ev.buf] = range -- the last scan already knew it
                else
                    hold_next[ev.buf] = { row = pos[1], col = pos[2], tick = now }
                end
            end
            refresh(ev)
        end,
    })
    vim.api.nvim_create_autocmd("ModeChanged", {
        group = group,
        callback = function(ev)
            local old = (ev.match or ""):match("^(.-):") or ""
            if old:sub(1, 1) == "i" then
                return -- the end of insert mode is handled by InsertLeave
            end
            local new = vim.api.nvim_get_mode().mode
            if new == "v" or new == "V" or new == "\22" then
                refresh_if_drawn(ev) -- entering visual mode over a picture
            elseif held[ev.buf] then
                refresh(ev) -- leaving visual mode: decide whether it is released
            end
        end,
    })
    --- Release a hold when the cursor has left it; take one when the cursor is
    --- moved into a formula while insert or visual mode is already on (moving
    --- into it does not fire InsertEnter). The check is synchronous and cheap:
    --- the ranges come from the last scan, so no parse runs per keystroke. The
    --- hold is cleared here, not in the scan, so a burst of movements schedules
    --- one rescan instead of one per move.
    local function cursor_moved(ev)
        if vim.api.nvim_get_current_buf() ~= ev.buf then
            return
        end
        local pos = vim.api.nvim_win_get_cursor(0)
        local hold = held[ev.buf]
        if hold then
            if not contains(hold, pos[1], pos[2]) then
                held[ev.buf] = nil
                refresh(ev)
            end
        elseif editing_mode(vim.api.nvim_get_mode().mode) then
            local range = range_at(ev.buf, pos[1], pos[2])
            if range then
                held[ev.buf] = range
                refresh(ev)
            end
        end
    end
    vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI", "WinEnter", "BufEnter" }, {
        group = group,
        callback = cursor_moved,
    })
    vim.api.nvim_create_autocmd({ "BufWipeout", "BufDelete", "BufUnload" }, {
        group = group,
        callback = function(ev)
            held[ev.buf] = nil
            ranges[ev.buf] = nil
            hold_next[ev.buf] = nil
            insert_tick[ev.buf] = nil
        end,
    })

    -- A new colour scheme or background makes every picture the wrong colour for
    -- what is behind it. Pictures are keyed by their colour, so nothing stale is
    -- reused: forget the whole-buffer scans and rescan, which asks for pictures in
    -- the new colour; the page then switches look as a whole once they exist.
    -- Delayed a moment, because schemes (and core/after.lua) still adjust
    -- highlights right after the event.
    local look_timer
    local function look_changed()
        look_timer = look_timer or (vim.uv or vim.loop).new_timer()
        look_timer:stop()
        look_timer:start(
            200,
            0,
            vim.schedule_wrap(function()
                for buf, manager in pairs(managers) do
                    if vim.api.nvim_buf_is_valid(buf) then
                        prefetched[buf] = nil
                        manager:update()
                    end
                end
            end)
        )
    end
    local theme_group = vim.api.nvim_create_augroup("sea_latex_math_theme", { clear = true })
    vim.api.nvim_create_autocmd("ColorScheme", { group = theme_group, callback = look_changed })
    vim.api.nvim_create_autocmd("OptionSet", { group = theme_group, pattern = "background", callback = look_changed })

    doc.find = function(buf, cb, opts)
        -- No TeX on this machine: formulas stay source text. Scanning them would
        -- only count, prefetch and queue work that can never run; mermaid and
        -- html_block wrap this same function and are unaffected.
        if not M.available() then
            return find(buf, cb, opts)
        end
        return find(buf, function(matches)
            if not vim.api.nvim_buf_is_valid(buf) then
                return -- the buffer went away while this scan was parsing
            end
            -- the ranges are used to see the cursor enter a formula without a
            -- parse; a scan of another window may cover only part of the buffer,
            -- so only a scan that covers the cursor's line may replace them
            local cur
            if vim.api.nvim_get_current_buf() == buf then
                cur = vim.api.nvim_win_get_cursor(0)[1]
            end
            if not opts or not opts.from or not opts.to or (cur and cur >= opts.from and cur <= opts.to) then
                local math_ranges = {}
                for _, m in ipairs(matches or {}) do
                    if m.type == "math" then
                        math_ranges[#math_ranges + 1] = m.range
                    end
                end
                ranges[buf] = math_ranges
            end
            update_hold(buf, matches, opts)
            local hold = held[buf]
            local ret, jobs = {}, {}
            local off = M.over_limit(buf)
            for _, m in ipairs(matches or {}) do
                if m.type ~= "math" then
                    ret[#ret + 1] = m
                elseif not off and not (hold and same_range(hold, m.range)) then
                    local job = M.job(buf, m)
                    local hit = job and M.lookup(job.stem)
                    if hit then
                        m.src = hit.path
                        ret[#ret + 1] = m
                    elseif job then
                        jobs[#jobs + 1] = job
                    end
                end
            end
            if #jobs > 0 then
                M.want(jobs)
            elseif not off then
                schedule_prefetch(buf) -- everything in the window is ready
            end
            cb(ret)
        end, opts)
    end

    local placement = require("snacks.image.placement")
    local state = placement.state
    placement.state = function(self)
        local ret = state(self)
        local cols, rows = grid_of(self.img and self.img.src)
        if not (cols and ret and ret.loc) then
            return ret
        end
        -- A formula wider than the text area is scaled down, never clipped. Only a
        -- display formula is limited by its start column; an inline one flows (and
        -- wraps) with the text, so it may use the whole width. The start column is a
        -- byte offset: counting it as cells shrank formulas after CJK text to specks.
        local pos = self.opts.pos or { 1, 0 }
        local inline = path_mode(self.img.src) == "i"
        local avail = require("util.image_util").room(self.buf, ret.wins, pos[1], not inline and pos[2] or nil)
        if avail and avail >= 1 and cols > avail then
            rows = math.max(1, math.floor(rows * avail / cols + 0.5))
            cols = avail
        end
        ret.loc.width, ret.loc.height = cols, rows
        return ret
    end
end

--- Write the size sidecar snacks would otherwise start `magick identify` for.
---@param path string a PNG made by this repository's renderers
function M.seed_info(path)
    seed_info({ path = path })
end

return M
