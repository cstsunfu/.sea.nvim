-- Mermaid diagrams for snacks.nvim's image module, rendered the same way as the
-- formulas of util.latex_math: asynchronously, one at a time, at background
-- priority, content-addressed in a cache, and sized in whole terminal cells.
--
-- snacks converts ```mermaid blocks itself, but it starts up to three `mmdc`
-- (each launches a headless Chrome) at normal priority, keys its cache by the
-- file name rather than the diagram, shows nothing when a diagram is invalid, and
-- has no way to size a diagram. This module replaces that conversion.
--
-- Look: diagrams use mermaid's `base` theme with the editor's own colours (text
-- colour, background, and mixes of the two for node fills, borders and lines), so
-- a diagram reads like the page around it and follows a colour scheme change.
-- Nodes the author styled (`style X fill:...`) keep their colours.
--
-- Sharpness: a diagram is rendered with as many device pixels as it will be
-- shown with (the browser scale follows the text width of the window), so the
-- terminal never has to enlarge it.
--
-- Width: a diagram is drawn as wide as the text area of its window by default
-- (the full width of the page). A fence can say otherwise in its info string:
--
--   ```mermaid width=60%     60% of the text area
--   ```mermaid width=80      80 cells
--   ```mermaid {width=50%}   the same, in braces
--   ```mermaid fit           as wide as the diagram itself (never wider than the area)
--
-- The height follows the diagram's proportions. Nothing is ever enlarged beyond
-- the width asked for, and a diagram is never cut off.
local M = {}

local TIMEOUT_MS = 60000 -- a diagram that takes longer than this is given up
local MAX_BLOCKS = 40 -- a buffer with more diagrams than this is left as source
local VERSION = "5" -- bump to invalidate every cached picture
local PAGE_PX = 800 -- mmdc's default page width: a wider diagram is fitted into it
local MIN_SCALE, MAX_SCALE = 2, 5 -- browser device scale
local MAX_PIXELS = 12 * 1000 * 1000 -- a picture is never enlarged past this many pixels (4 bytes each once decoded)
local FONT =
    '"PingFang SC","Hiragino Sans GB","Noto Sans CJK SC","Microsoft YaHei",-apple-system,"Helvetica Neue",Arial,sans-serif'

local util = require("util.image_util")
local lm = require("util.latex_math")

local queue -- created by attach(): util.render_queue
-- Required at module level, not inside attach(): the doc.find wrapper below
-- closes over this name, and a module state written by hand once left the
-- closure reading a global `hold` (attempt to index global 'hold').
local hold = require("util.block_hold")

--- Whether `mmdc` exists. Without a browser mermaid-cli tries to download one when
--- it runs; here that is a failure with a clear message, so no download is ever
--- started by opening a markdown file.
local available
function M.available()
    if available == nil then
        available = vim.fn.executable("mmdc") == 1
    end
    return available
end

local function cache_dir()
    local dir = vim.fn.stdpath("cache") .. "/mermaid"
    vim.fn.mkdir(dir, "p")
    return dir
end

--- What a picture depends on besides the diagram: the ink and background of the
--- editor, so a diagram follows a colour scheme change.
local function look()
    return table.concat({ lm.ink(), ("%06x"):format(lm.background()), lm.is_dark() and "d" or "l" }, ":")
end

--- mermaid `base` theme made from the editor's colours.
local function theme_config()
    local ink = tonumber(lm.ink(), 16)
    local bg = lm.background()
    local text = ("#%06x"):format(ink)
    local backdrop = ("#%06x"):format(bg)
    local function mix(t)
        return util.blend(bg, ink, t)
    end
    local variables = {
        darkMode = lm.is_dark(),
        background = "transparent",
        fontFamily = FONT,
        fontSize = "16px",
        primaryColor = mix(0.10),
        primaryTextColor = text,
        primaryBorderColor = mix(0.50),
        secondaryColor = mix(0.16),
        secondaryTextColor = text,
        secondaryBorderColor = mix(0.50),
        tertiaryColor = mix(0.06),
        tertiaryTextColor = text,
        tertiaryBorderColor = mix(0.35),
        lineColor = mix(0.60),
        textColor = text,
        edgeLabelBackground = backdrop,
        clusterBkg = mix(0.05),
        clusterBorder = mix(0.35),
        noteBkgColor = mix(0.12),
        noteTextColor = text,
        noteBorderColor = mix(0.40),
    }
    -- Rounded nodes without the theme's drop shadow (a grey halo on a dark page); an
    -- edge label hides the line behind it in the editor's background, not a grey slab.
    local css = table.concat({
        ".node rect,.node polygon,.node path{rx:8px;ry:8px;stroke-width:1.5px}",
        ".node,.node *,.cluster,.cluster *,.edgePaths *,.edgeLabel *{filter:none !important;box-shadow:none !important}",
        ".cluster rect{rx:10px;ry:10px;stroke-width:1.2px}",
        (".labelBkg,.edgeLabel{background-color:%s !important}"):format(backdrop),
        ".flowchart-link,.messageLine0,.messageLine1,.relation{stroke-width:1.6px}",
    })
    return vim.json.encode({ theme = "base", themeVariables = variables, themeCSS = css })
end

--- Width setting of a fence line: { cells = n } | { fraction = f } | { fit = true } | nil
---@param fence string the opening line, e.g. "```mermaid width=60%"
local function parse_width(fence)
    local info = fence:gsub("^%s*[`~]+%s*mermaid", "")
    if info:find("%f[%w]fit%f[%W]") then
        return { fit = true }
    end
    local value, percent = info:match('width%s*=%s*"?(%d+%.?%d*)(%%?)')
    value = tonumber(value)
    if not value or value <= 0 then
        return nil
    end
    if percent == "%" then
        return { fraction = math.min(1, value / 100) }
    end
    return { cells = value }
end

--- Cells a diagram should span for a width setting in a text area of `room` cells,
--- or nil for `fit` (as wide as the diagram itself).
local function wanted_cols(width, room)
    if width and width.fit then
        return nil
    elseif width and width.cells then
        return math.min(width.cells, room)
    elseif width and width.fraction then
        return math.max(1, math.floor(room * width.fraction))
    end
    return room -- the default: the whole page width
end

--- Limits of a diagram that has no width in its fence; tunable from lua/core/local.lua with
--- require("util.mermaid").limits. `height` is the fraction of the window it may fill, and
--- `min_cols` the narrowest it is made to satisfy that. A mermaid page is 784 CSS px wide, so the
--- text of a diagram is as tall as an editor row at about 98 cells and 80% of that at 80 cells,
--- so 100 cells read like the text around it and anything narrower is too small. The width
--- therefore wins over the height: a tall flowchart is taller than the window and is scrolled
--- through.
M.limits = { height = 0.7, min_cols = 100 }

--- Tallest a diagram may be, in rows, when its fence sets no width: a tall diagram (a
--- vertical flowchart) at the full text width would fill several screens, so it is
--- drawn narrower instead. An explicit width or `fit` is what the author asked for and
--- has no cap.
---@param wins? number[]
---@param width? table width setting from parse_width
---@return number?
local function row_cap(wins, width)
    if width then
        return nil
    end
    local tallest
    for _, win in ipairs(wins or {}) do
        if vim.api.nvim_win_is_valid(win) then
            local height = vim.api.nvim_win_get_height(win)
            tallest = math.min(tallest or height, height)
        end
    end
    return tallest and math.max(8, math.floor(tallest * M.limits.height)) or nil
end

--- Text of a mermaid block of the buffer, from its match range, without the fences.
---@return string? source, string? fence
local function block_source(buf, m)
    local lines = vim.api.nvim_buf_get_lines(buf, m.range[1] - 1, m.range[3], false)
    if #lines < 3 then
        return
    end
    local fence = lines[1]
    local last = lines[#lines]
    local body = vim.list_slice(lines, 2, last:match("^%s*[`~]+%s*$") and #lines - 1 or #lines)
    return table.concat(body, "\n"), fence
end

---@class sea.mermaid.Job
---@field stem string
---@field source string
---@field look string
---@field scale number browser scale to start with
---@field target_px? number pixels the diagram is shown with (nil for `fit`)
---@field buf number
---@field line number
---@field probe string

--- Describe the picture a snacks `chart` match needs, or nil when it is not a diagram.
function M.job(buf, m)
    local source, fence = block_source(buf, m)
    if not source or vim.trim(source) == "" then
        return
    end
    local wins = vim.fn.win_findbuf(buf)
    local room = util.room(buf, wins) or 100
    local cell_w = util.cell_size()
    local width = parse_width(fence)
    local cols = wanted_cols(width, room)
    local target_px = cols and cols * cell_w
    local scale = MIN_SCALE
    if target_px then
        scale = math.min(MAX_SCALE, math.max(MIN_SCALE, math.ceil(target_px / PAGE_PX)))
    end
    local the_look = look()
    -- a diagram with a height cap is also sized by the narrowest width it may be shrunk to
    local least = row_cap(wins, width) and M.limits.min_cols or ""
    -- the stem names everything that changes the pixels: diagram, colours, scale, and
    -- the pixel cap of the terminal when it shrinks the picture (a herdr pane takes
    -- fewer pixels than a plain kitty); a picture that already fits is shared
    local function stem_of(cap)
        return vim.fn.sha256(table.concat({ VERSION, the_look, scale, least, cap, source }, "\n")):sub(1, 20)
    end
    local stem = util.fitting_stem(cache_dir(), "mm", stem_of(""), stem_of(util.pixel_cap() or ""))
    return {
        stem = stem,
        source = source,
        look = the_look,
        scale = scale,
        target_px = target_px,
        buf = buf,
        line = m.range[1],
        last = m.range[3],
        probe = fence,
        width = width,
        room = room,
        max_rows = row_cap(wins, width),
    }
end

--- The rendered picture of a stem: { path, w, h, scale } (pixels), or nil.
function M.lookup(stem)
    if not queue then
        return
    end
    local hit = queue.ready[stem]
    if hit then
        return hit
    end
    if queue.failed[stem] or queue.pending[stem] then
        return
    end
    local found = util.cached(cache_dir(), "mm", stem)
    local w, h, s, n = (found or ""):match("%.(%d+)x(%d+)s(%d+)n(%d+)%.png$")
    if not w then -- a picture stored before the natural width was kept
        w, h, s = (found or ""):match("%.(%d+)x(%d+)s(%d+)%.png$")
    end
    if w then
        if util.too_big(found) then
            return -- made for a terminal without the cap: fitting_stem asks for the capped one
        end
        hit = {
            path = found,
            w = tonumber(w),
            h = tonumber(h),
            scale = tonumber(s),
            natural = tonumber(n),
        }
        queue.ready[stem] = hit
        util.touch(found)
        return hit
    end
end

--- Why a diagram failed to render, or nil.
function M.failed(stem)
    return queue and queue.failed[stem]
end

--- One line out of a multi-line mmdc error.
local function reason_of(text)
    for _, pattern in ipairs({
        "(Parse error[^\n]*)",
        "(%w+DiagramError:[^\n]*)",
        "(Error: Could not find [^\n]*)",
        "(Error:[^\n]*)",
    }) do
        local found = (text or ""):match(pattern)
        if found then
            found = found:gsub("%s+", " ")
            if found:find("Could not find", 1, true) then
                return "no browser for mmdc (set PUPPETEER_EXECUTABLE_PATH)"
            end
            return found:sub(1, 110)
        end
    end
    local first = vim.trim((text or ""):match("[^\n]+") or "")
    return first ~= "" and first:sub(1, 110) or "mmdc failed"
end

--- Whether the diagram is still on the page and near enough to the window.
local function wanted(job)
    if not vim.api.nvim_buf_is_valid(job.buf) then
        return false
    end
    local line = vim.api.nvim_buf_get_lines(job.buf, job.line - 1, job.line, false)[1]
    if line ~= job.probe or job.look ~= look() then
        return false -- moved, or queued before the colours changed (the next scan asks again)
    end
    -- the diagram changed while it waited: the next scan asks for the new text
    local text = block_source(job.buf, { range = { job.line, 0, job.last, 0 } })
    if text ~= job.source then
        return false
    end
    -- never typeset what is being typed: every keystroke would start a Chrome
    if vim.api.nvim_get_mode().mode:sub(1, 1) == "i" and vim.api.nvim_get_current_buf() == job.buf then
        local row = vim.api.nvim_win_get_cursor(0)[1]
        if row >= job.line and row <= job.last then
            return false
        end
    end
    for _, win in ipairs(vim.fn.win_findbuf(job.buf)) do
        local info = vim.fn.getwininfo(win)[1]
        if info and job.line >= info.topline - 40 and job.line <= info.botline + 40 then
            return true
        end
    end
    return false
end

--- Pixel size of a PNG, from its IHDR chunk.
local function png_size(path)
    local fh = io.open(path, "rb")
    local head = fh and fh:read(24)
    if fh then
        fh:close()
    end
    if not head or #head < 24 then
        return
    end
    local function u32(i)
        local a, b, c, d = head:byte(i, i + 3)
        return ((a * 256 + b) * 256 + c) * 256 + d
    end
    return u32(17), u32(21)
end

local function run(job, done)
    local dir = cache_dir()
    local work = vim.fn.tempname()
    vim.fn.mkdir(work, "p")
    local function finish(hit, reason)
        vim.fn.delete(work, "rf")
        done(hit, reason)
    end
    local function write(path, text)
        local fd = io.open(path, "w")
        if not fd then
            return false
        end
        fd:write(text, "\n")
        fd:close()
        return true
    end
    if not (write(work .. "/d.mmd", job.source) and write(work .. "/c.json", theme_config())) then
        return finish(nil, "cannot write the diagram")
    end

    --- One mmdc run at `scale`; calls back with (w, h), or (nil, nil, reason).
    local function mmdc(scale, cb)
        local cmd = lm.lowprio()
        vim.list_extend(cmd, {
            "mmdc",
            "-q",
            "-i",
            work .. "/d.mmd",
            "-o",
            work .. "/d.png",
            "-c",
            work .. "/c.json",
            "-b",
            "transparent",
            "-s",
            tostring(scale),
        })
        local ok = pcall(vim.system, cmd, { text = true, timeout = TIMEOUT_MS }, function(out)
            vim.schedule(function()
                local w, h = png_size(work .. "/d.png")
                if out.code ~= 0 or not w then
                    local reason = (out.signal or 0) ~= 0 and "mmdc timed out"
                        or reason_of((out.stderr or "") .. (out.stdout or ""))
                    return cb(nil, nil, reason)
                end
                cb(w, h)
            end)
        end)
        if not ok then
            cb(nil, nil, "cannot start mmdc")
        end
    end

    --- One picture at `scale`, through the shared worker when it can draw it and
    --- through mmdc otherwise; calls back with (w, h), or (nil, nil, reason).
    local function render(scale, cb)
        local worker = require("util.render_worker")
        worker.request({
            kind = "mermaid",
            source = job.source,
            config = vim.json.decode(theme_config()),
            scale = scale,
            out = work .. "/d.png",
            timeout = TIMEOUT_MS,
        }, function(ok, err, delivered)
            vim.schedule(function()
                local w, h
                if ok then
                    w, h = png_size(work .. "/d.png") -- `ok and png_size(...)` keeps only w
                end
                if w then
                    return cb(w, h)
                end
                if delivered then -- the worker drew nothing: the diagram or the page is at fault
                    return cb(nil, nil, reason_of(err or ""))
                end
                mmdc(scale, cb)
            end)
        end)
    end

    --- Store the picture `png` (w x h pixels, drawn at browser scale `scale`) under the
    --- job's stem, refusing one with no visible pixel (it would hide the fence and leave
    --- a blank gap: the diagram stays source text instead). `natural` is the diagram's
    --- width at browser scale 1, kept apart from the pixels because a picture that was
    --- resampled down no longer carries it (the `fit` width needs the diagram, not the
    --- shrunk file).
    local function store_as(png, w, h, scale, natural)
        local dest = ("%s/mm-%s.%dx%ds%dn%d.png"):format(dir, job.stem, w, h, scale, natural)
        local uv = vim.uv or vim.loop
        local function install()
            -- A rename only works within one filesystem, and the work directory is in
            -- the system temp dir (tmpfs on Linux) while the cache usually is not. So
            -- copy into the cache first, then rename beside the target.
            local stage = dest .. "." .. uv.os_getpid() .. ".part"
            if uv.fs_copyfile(png, stage) and uv.fs_rename(stage, dest) then
                finish({ path = dest, w = w, h = h, scale = scale, natural = natural })
            else
                pcall(uv.fs_unlink, stage)
                finish(nil, "cannot store the picture")
            end
        end
        local magick = lm.magick()
        if not magick then
            return install()
        end
        local cmd = lm.lowprio()
        vim.list_extend(cmd, { magick, png, "-format", "%[fx:maxima.a]\n", "info:" })
        local ok = pcall(vim.system, cmd, { text = true, timeout = TIMEOUT_MS }, function(out)
            vim.schedule(function()
                if (tonumber((out.stdout or ""):match("%S+")) or 0) == 0 then
                    return finish(nil, "the diagram came out blank")
                end
                install()
            end)
        end)
        if not ok then
            finish(nil, "cannot check the picture")
        end
    end

    local function store(w, h, scale)
        -- The diagram's width at scale 1, taken before any resampling: `fit` sizes the
        -- picture by the diagram, and a shrunk file would look narrower than it is.
        local natural = math.max(1, math.floor(w / scale + 0.5))
        -- A picture the terminal cannot carry is dropped (util.image_util.pixel_cap; a
        -- herdr pane takes 4 M pixels), which leaves a blank gap instead of the diagram.
        -- Shrink it instead of drawing the page again at the next smaller browser scale:
        -- resampling keeps the detail, a smaller scale loses up to half the width. The
        -- first picture is bounded by MAX_PIXELS too, not only the enlargement.
        local cap = math.min(util.pixel_cap() or MAX_PIXELS, MAX_PIXELS)
        if cap and w * h > cap then
            local magick = lm.magick()
            if not magick then
                return finish(nil, "the picture is too large to show here")
            end
            local k = math.sqrt(cap / (w * h))
            local nw, nh = math.max(1, math.floor(w * k)), math.max(1, math.floor(h * k))
            local cmd = lm.lowprio()
            vim.list_extend(cmd, { magick, work .. "/d.png", "-resize", ("%dx%d!"):format(nw, nh), work .. "/s.png" })
            local ok = pcall(vim.system, cmd, { text = true, timeout = TIMEOUT_MS }, function(out)
                vim.schedule(function()
                    if out.code ~= 0 then
                        return finish(nil, "cannot shrink the picture")
                    end
                    store_as(work .. "/s.png", nw, nh, scale, natural)
                end)
            end)
            if not ok then
                finish(nil, "cannot shrink the picture")
            end
            return
        end
        store_as(work .. "/d.png", w, h, scale, natural)
    end

    -- Start at the smallest scale when the diagram has a height cap: that shows how the
    -- diagram is proportioned, and so how wide it is really drawn (a tall one is made
    -- narrower to fit the window). A tall flowchart used to be rendered for the full text
    -- width, at 5x: 100 MB of pixels that were then shown 30 cells wide.
    local first = job.max_rows and MIN_SCALE or job.scale
    render(first, function(w, h, reason)
        if not w then
            return finish(nil, reason)
        end
        local target_px = job.target_px
        if target_px and job.max_rows then
            local cols = M.cells({ w = w, h = h, scale = first }, job.width, job.room, job.max_rows)
            target_px = cols * util.cell_size()
        end
        local need = first
        if target_px then
            need = math.max(first, math.min(MAX_SCALE, math.ceil(target_px / (w / first))))
        end
        -- A decoded picture takes 4 bytes a pixel in the terminal, which keeps every picture
        -- of the page in one quota: a tall flowchart enlarged to 5x used to be 100 MB.
        if need > first then
            local limit = math.floor(first * math.sqrt(MAX_PIXELS / (w * h)))
            need = math.max(first, math.min(need, limit))
        end
        -- A diagram narrower than the width it is shown with has fewer pixels (natural
        -- width x scale) than it needs. One more run at the scale that fills it keeps it
        -- sharp; large diagrams never need it.
        if target_px and target_px > w * 1.15 and need > first then
            return render(need, function(w2, h2)
                if w2 then
                    store(w2, h2, need)
                else
                    store(w, h, first) -- the first picture is still good
                end
            end)
        end
        store(w, h, first)
    end)
end

--- Ask for pictures. Nothing is started at once: requests of one scan are gathered
--- for a moment, then diagrams render one at a time.
function M.want(jobs)
    if queue and M.available() then
        queue:want(jobs)
    end
end

--- Number of cells wide and high a picture should occupy in a window.
---@param hit { w: number, h: number, scale: number, natural?: number }
---@param width? table width setting from parse_width
---@param room number cells available in the window (text area)
---@param max_rows? number tallest the picture may be; a taller one is made narrower
---@return number cols, number rows
function M.cells(hit, width, room, max_rows)
    local cell_w, cell_h = util.cell_size()
    local cols = wanted_cols(width, room)
    if not cols then -- fit: the diagram at 1x, never wider than the area
        local natural = hit.natural or hit.w / hit.scale
        cols = math.min(math.max(1, math.ceil(natural / cell_w)), room)
    end
    cols = math.max(1, math.floor(cols))
    local function rows_of(n)
        return math.max(1, math.ceil(hit.h / hit.w * n * cell_w / cell_h))
    end
    local rows = rows_of(cols)
    if max_rows and rows > max_rows then
        -- a tall diagram (a vertical flowchart) at full width would fill several screens, so it is
        -- made narrower; but not narrower than `limits.min_cols`, where its text stops being
        -- readable: it then runs past the cap and the rest is scrolled to
        local capped = math.max(1, math.floor(cols * max_rows / rows))
        local least = math.min(cols, M.limits.min_cols)
        if capped >= least then
            cols, rows = capped, math.min(max_rows, rows_of(capped))
        else
            cols, rows = least, rows_of(least)
        end
    end
    return cols, rows
end

local counts = {} -- buf -> { tick, n }

--- Diagrams in a buffer, counted from its text (cached per change).
local function count_blocks(buf)
    local tick = vim.api.nvim_buf_get_changedtick(buf)
    local hit = counts[buf]
    if hit and hit.tick == tick then
        return hit.n
    end
    local n = 0
    for _, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
        if line:find("^%s*[`~][`~][`~]+%s*mermaid") then
            n = n + 1
        end
    end
    counts[buf] = { tick = tick, n = n }
    return n
end

local ns_err = vim.api.nvim_create_namespace("sea_mermaid_error")

--- Make snacks.image draw mermaid blocks with this renderer. Call once, after
--- util.latex_math.attach() (which provides the inline managers it rescans).
---
--- * doc.find: a `chart` match with a picture is handed on with `src` pointing at
---   it; without one it is dropped, so the source stays visible, and a request is
---   queued. A diagram that failed shows its reason after the opening fence.
--- * placement.state: the picture is sized in cells from the fence's width setting,
---   by default the full text area of the window.
function M.attach()
    if not M.available() then
        return
    end
    local doc = require("snacks.image.doc")
    if doc._sea_mermaid then
        return
    end
    doc._sea_mermaid = true
    queue = require("util.render_queue").new({
        run = run,
        wanted = wanted,
        cache = { dir = cache_dir, prefix = "mm", lookup = M.lookup },
    })
    hold.setup()
    vim.defer_fn(function()
        pcall(util.trim, cache_dir(), "mm-", 100)
    end, 5000)
    util.conceal_block_lines()

    -- conceal the source of a rendered diagram like that of a formula (the cursor
    -- line still shows it, which is how a diagram is edited)
    local config = require("snacks").image.config.doc
    local inner = config.conceal
    config.conceal = function(lang, kind) -- `kind`, not `type`: the global must stay callable
        if kind == "chart" then
            return true
        end
        if type(inner) == "function" then
            return inner(lang, kind)
        end
        return inner
    end

    queue:on_ready(function()
        for buf, manager in pairs(lm.managers or {}) do
            if vim.api.nvim_buf_is_valid(buf) then
                manager:update()
            end
        end
    end)

    local find = doc.find
    doc.find = function(buf, cb, opts)
        return find(buf, function(matches)
            local ret, jobs = {}, {}
            local off = count_blocks(buf) > MAX_BLOCKS
            local ranges = {}
            for _, m in ipairs(matches or {}) do
                if m.type == "chart" then
                    ranges[#ranges + 1] = { first = m.range[1], last = m.range[3] }
                end
            end
            hold.note(buf, ranges, opts, "chart")
            for _, m in ipairs(matches or {}) do
                if m.type ~= "chart" then
                    ret[#ret + 1] = m
                elseif hold.hidden(buf, m.range[1], m.range[3]) then
                    -- the cursor is inside this diagram in insert/visual mode, or was
                    -- when that mode ended: keep the source, not the picture
                    pcall(vim.api.nvim_buf_clear_namespace, buf, ns_err, m.range[1] - 1, m.range[1])
                else
                    local job = not off and M.job(buf, m)
                    local hit = job and M.lookup(job.stem)
                    pcall(vim.api.nvim_buf_clear_namespace, buf, ns_err, m.range[1] - 1, m.range[1])
                    if hit then
                        lm.seed_info(hit.path)
                        m.src = hit.path
                        ret[#ret + 1] = m
                    elseif job then
                        local reason = M.failed(job.stem)
                        if reason then
                            pcall(vim.api.nvim_buf_set_extmark, buf, ns_err, m.range[1] - 1, 0, {
                                virt_text = { { "  mermaid: " .. reason, "DiagnosticWarn" } },
                                virt_text_pos = "eol",
                                hl_mode = "combine",
                            })
                        else
                            jobs[#jobs + 1] = job
                        end
                    end
                end
            end
            if #jobs > 0 then
                M.want(jobs)
            end
            cb(ret)
        end, opts)
    end

    local placement = require("snacks.image.placement")
    local state_fn = placement.state
    placement.state = function(self)
        local ret = state_fn(self)
        local path = self.img and self.img.src
        if type(path) ~= "string" or not path:find("/mermaid/mm-", 1, true) then
            return ret
        end
        local w, h, s, n = path:match("%.(%d+)x(%d+)s(%d+)n(%d+)%.png$")
        if not w then -- a picture stored before the natural width was kept
            w, h, s = path:match("%.(%d+)x(%d+)s(%d+)%.png$")
        end
        -- `range` exists only for a picture anchored to a doc match. The hover
        -- float (snacks.image.doc) makes a placement without one, and it sizes
        -- itself from this state; there is no fence and no text area to fit.
        if not (w and ret and ret.loc and self.opts.range) then
            return ret
        end
        local pos = self.opts.pos or { self.opts.range[1], 0 }
        local room = util.room(self.buf, ret.wins, pos[1], pos[2])
        if not room or room < 1 then
            return ret
        end
        local fence = vim.api.nvim_buf_get_lines(self.buf, self.opts.range[1] - 1, self.opts.range[1], false)[1] or ""
        local width = parse_width(fence)
        -- Only the default (whole page) width is limited in height: a tall diagram, such as a
        -- vertical flowchart, would otherwise fill several screens. An explicit width or `fit`
        -- is what the author asked for and is kept.
        local max_rows = row_cap(ret.wins, width)
        local cols, rows = M.cells(
            { w = tonumber(w), h = tonumber(h), scale = tonumber(s), natural = tonumber(n) },
            width,
            room,
            max_rows
        )
        if rows > 200 then -- a placeholder grid is at most ~290 rows tall
            cols, rows = math.max(1, math.floor(cols * 200 / rows)), 200
        end
        ret.loc.width, ret.loc.height = cols, rows
        return ret
    end
end

return M
