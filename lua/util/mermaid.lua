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
local VERSION = "2" -- bump to invalidate every cached picture
local PAGE_PX = 800 -- mmdc's default page width: a wider diagram is fitted into it
local MIN_SCALE, MAX_SCALE = 2, 5 -- browser device scale
local FONT =
    '"PingFang SC","Hiragino Sans GB","Noto Sans CJK SC","Microsoft YaHei",-apple-system,"Helvetica Neue",Arial,sans-serif'

local util = require("util.image_util")
local lm = require("util.latex_math")

local queue -- created by attach(): util.render_queue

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
    local room = util.room(buf, vim.fn.win_findbuf(buf)) or 100
    local cell_w = util.cell_size()
    local cols = wanted_cols(parse_width(fence), room)
    local target_px = cols and cols * cell_w
    local scale = MIN_SCALE
    if target_px then
        scale = math.min(MAX_SCALE, math.max(MIN_SCALE, math.ceil(target_px / PAGE_PX)))
    end
    local the_look = look()
    -- the stem names everything that changes the pixels: diagram, colours, scale
    local stem = vim.fn.sha256(table.concat({ VERSION, the_look, scale, source }, "\n")):sub(1, 20)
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
    local function render(scale, cb)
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

    local function store(w, h, scale)
        local dest = ("%s/mm-%s.%dx%ds%d.png"):format(dir, job.stem, w, h, scale)
        if (vim.uv or vim.loop).fs_rename(work .. "/d.png", dest) then
            finish({ path = dest, w = w, h = h, scale = scale })
        else
            finish(nil, "cannot store the picture")
        end
    end

    render(job.scale, function(w, h, reason)
        if not w then
            return finish(nil, reason)
        end
        -- A small diagram is narrower than the page: its pixels (natural width x
        -- scale) fall short of the width it is shown with. One more run at the scale
        -- that fills it keeps it sharp; large diagrams never need it.
        local need = job.scale
        if job.target_px then
            need = math.min(MAX_SCALE, math.ceil(job.target_px / (w / job.scale)))
        end
        if job.target_px and job.target_px > w * 1.15 and need > job.scale then
            return render(need, function(w2, h2)
                if w2 then
                    store(w2, h2, need)
                else
                    store(w, h, job.scale) -- the first picture is still good
                end
            end)
        end
        store(w, h, job.scale)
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
---@param hit { w: number, h: number, scale: number }
---@param width? table width setting from parse_width
---@param room number cells available in the window (text area)
---@param max_rows? number tallest the picture may be; a taller one is made narrower
---@return number cols, number rows
function M.cells(hit, width, room, max_rows)
    local cell_w, cell_h = util.cell_size()
    local cols = wanted_cols(width, room)
    if not cols then -- fit: the diagram at 1x, never wider than the area
        cols = math.min(math.max(1, math.ceil(hit.w / hit.scale / cell_w)), room)
    end
    cols = math.max(1, math.floor(cols))
    local function rows_of(n)
        return math.max(1, math.ceil(hit.h / hit.w * n * cell_w / cell_h))
    end
    local rows = rows_of(cols)
    if max_rows and rows > max_rows then
        -- a tall diagram (a vertical flowchart) at full width would fill several screens
        cols = math.max(1, math.floor(cols * max_rows / rows))
        rows = math.min(max_rows, rows_of(cols))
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
    queue = require("util.render_queue").new({ run = run, wanted = wanted })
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
            for _, m in ipairs(matches or {}) do
                if m.type ~= "chart" then
                    ret[#ret + 1] = m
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
        local w, h, s = path:match("%.(%d+)x(%d+)s(%d+)%.png$")
        if not (w and ret and ret.loc) then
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
        local max_rows
        if not width then
            local tallest
            for _, win in ipairs(ret.wins or {}) do
                local height = vim.api.nvim_win_get_height(win)
                tallest = math.min(tallest or height, height)
            end
            max_rows = tallest and math.max(8, math.floor(tallest * 0.7)) or nil
        end
        local cols, rows = M.cells({ w = tonumber(w), h = tonumber(h), scale = tonumber(s) }, width, room, max_rows)
        if rows > 200 then -- a placeholder grid is at most ~290 rows tall
            cols, rows = math.max(1, math.floor(cols * 200 / rows)), 200
        end
        ret.loc.width, ret.loc.height = cols, rows
        return ret
    end
end

return M
