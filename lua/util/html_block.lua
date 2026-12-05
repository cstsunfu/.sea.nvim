-- HTML blocks (`<div>`, `<svg>`, `<table>` at the start of a line) in Markdown,
-- drawn as pictures through snacks.nvim's image module.
--
-- snacks only knows `<img>` and `<svg>` elements, and converts an svg with
-- ImageMagick's built-in renderer: no CJK text, no CSS, a low resolution. A card
-- made of a styled `<div>` around an `<svg>` was therefore drawn without its
-- captions, with its Chinese labels missing and fuzzy. Here the whole block is
-- screenshotted by a headless Chrome instead, which renders it as a browser would:
--
--   * the page is laid out at the width of the text area (at most
--     `limits.max_width` CSS px, like a reading column) and shot at device scale 2;
--   * the picture is cropped to the block and padded to whole terminal cells, so
--     the terminal never rescales it;
--   * text without a colour of its own takes the editor's text colour (a block
--     written for a white page stays as the author coloured it).
--
-- Same discipline as the other renderers: one Chrome at a time at background
-- priority, content-addressed cache, a buffer with many blocks is left as source,
-- and nothing happens without a Chrome (found through PUPPETEER_EXECUTABLE_PATH,
-- CHROME_PATH or PATH) and ImageMagick. The page is sandboxed by a content
-- security policy (no script, no network, no files) and blocks that carry
-- scripts, frames, forms or event handlers are not rendered at all.
local M = {}

--- Tunable from lua/core/local.lua: require("util.html_block").limits.max_width = 1000
M.limits = {
    max_width = 900, -- CSS px: the widest a block is laid out
    max_blocks = 40, -- a buffer with more blocks is left as source
    max_table_width = 1100, -- CSS px: the widest a table picture is laid out
}

local VERSION = "2" -- bump to invalidate every cached picture
local TABLE_VERSION = "1" -- bump to invalidate the cached table pictures only
local SCALE = 2 -- device pixels per CSS pixel
local TIMEOUT_MS = 30000
local MAX_LINES = 400 -- longest block looked for
local MAX_ROWS = 200 -- a placeholder grid is at most ~290 rows tall
local TAGS = { div = true, svg = true, table = true }
local FONT =
    '-apple-system,"PingFang SC","Hiragino Sans GB","Noto Sans CJK SC","Microsoft YaHei","Helvetica Neue",Arial,sans-serif'

local util = require("util.image_util")
local lm = require("util.latex_math")
local md_table = require("util.md_table")

local queue -- created by attach(): util.render_queue
-- Required at module level, not inside attach(): the doc.find wrapper below
-- closes over this name (see util/mermaid.lua for the failure it prevents).
local hold = require("util.block_hold")
-- Set once no browser can be found anywhere: the worker said it cannot draw and
-- there is no local Chrome either. A missing dependency is not a per-block
-- failure, so blocks then stay source text without a note for each one.
local browserless = false

local chrome_path
--- The Chrome to use, or false. Looked up once, in the same order as the shared
--- render worker (util/render_worker.js): the same browser must be found on both
--- sides, otherwise a Chrome only the worker can start would never be used.
--- Environment first, then PATH, then where this system installs it — a browser
--- the package manager put on PATH is found everywhere, the extra places below
--- are only what that system does not put on PATH.
local function chrome()
    if chrome_path == nil then
        chrome_path = false
        for _, name in ipairs({ "SEA_CHROME", "PUPPETEER_EXECUTABLE_PATH", "CHROME_PATH" }) do
            local candidate = vim.env[name]
            if type(candidate) == "string" and candidate ~= "" and vim.fn.executable(candidate) == 1 then
                chrome_path = candidate
                break
            end
        end
        if not chrome_path then
            for _, name in ipairs({
                "google-chrome",
                "google-chrome-stable",
                "chromium",
                "chromium-browser",
                "chrome",
                "chrome-headless-shell",
            }) do
                local found = vim.fn.exepath(name)
                if found ~= "" then
                    chrome_path = found
                    break
                end
            end
        end
        if not chrome_path then
            local system = {}
            if vim.fn.has("mac") == 1 then
                system = {
                    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
                    "/Applications/Chromium.app/Contents/MacOS/Chromium",
                }
            elseif vim.fn.has("win32") == 1 then
                for _, root in ipairs({ vim.env.ProgramFiles, vim.env["ProgramFiles(x86)"], vim.env.LOCALAPPDATA }) do
                    if root and root ~= "" then
                        system[#system + 1] = root .. "\\Google\\Chrome\\Application\\chrome.exe"
                        system[#system + 1] = root .. "\\Chromium\\Application\\chrome.exe"
                    end
                end
            end
            for _, candidate in ipairs(system) do
                if vim.fn.executable(candidate) == 1 then
                    chrome_path = candidate
                    break
                end
            end
        end
    end
    return chrome_path
end

--- Whether blocks can be rendered: ImageMagick, and a browser that is either on
--- this machine (chrome()) or one the shared worker can start on its own (a
--- Chromium that puppeteer downloaded is not on PATH, and the worker finds it
--- through puppeteer). Without any browser each block is refused with a note
--- instead of silently staying source text.
function M.available()
    if not lm.magick() then
        return false
    end
    return chrome() ~= false or vim.fn.executable("node") == 1
end

local cache_path
local function cache_dir()
    if not cache_path then
        cache_path = vim.fn.stdpath("cache") .. "/html-block"
        vim.fn.mkdir(cache_path, "p")
    end
    return cache_path
end

-- A block is rendered by a browser, so anything that could run or fetch is out.
-- The content security policy of the page is the real barrier; this list keeps such
-- blocks as plain source text.
local UNSAFE = {
    "<script",
    "<iframe",
    "<object",
    "<embed",
    "<link",
    "<meta",
    "<base",
    "<form",
    "<input",
    "<button",
    "<frame",
    "javascript:",
    "@import",
    "expression(",
}

---@param text string
local function unsafe(text)
    local lower = text:lower()
    for _, bad in ipairs(UNSAFE) do
        if lower:find(bad, 1, true) then
            return true
        end
    end
    return lower:find("[%s\"'/]on%a+%s*=") ~= nil
end

---@class sea.html.Block
---@field first number 1-based first line
---@field last number 1-based last line
---@field last_len number byte length of the last line
---@field text string
---@field probe string the first line

local scans = {} -- buf -> { tick, blocks }

--- Blocks of a buffer: a line that starts with `<div`, `<svg` or `<table`, up to the
--- line that closes it. Fenced code is skipped. Cached per change.
---@return sea.html.Block[]
function M.blocks(buf)
    local tick = vim.api.nvim_buf_get_changedtick(buf)
    local hit = scans[buf]
    if hit and hit.tick == tick then
        return hit.blocks
    end
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local blocks, fence = {}, nil
    local i = 1
    while i <= #lines do
        local line = lines[i]
        local mark = line:match("^%s*(```+)") or line:match("^%s*(~~~+)")
        local tag = not fence and not mark and line:match("^ ? ? ?<(%a+)[%s>/]")
        tag = tag and tag:lower()
        if mark then
            if not fence then
                fence = mark
            elseif mark:sub(1, 1) == fence:sub(1, 1) and #mark >= #fence then
                fence = nil
            end
            i = i + 1
        elseif tag and TAGS[tag] then
            local depth, last = 0, nil
            for j = i, math.min(#lines, i + MAX_LINES) do
                local lower = lines[j]:lower()
                local _, opens = lower:gsub("<" .. tag .. "[%s>/]", "")
                local _, closes = lower:gsub("</" .. tag .. "%s*>", "")
                depth = depth + opens - closes
                if depth <= 0 then
                    last = j
                    break
                end
            end
            -- text after the closing tag would belong to the block: leave such a block alone
            local tail = last and lines[last]:lower():match(".*</" .. tag .. "%s*>(.*)$")
            if last and tail and tail:find("%S") == nil then
                local text = table.concat(lines, "\n", i, last)
                blocks[#blocks + 1] = { first = i, last = last, last_len = #lines[last], text = text, probe = line }
                i = last + 1
            else
                i = i + 1
            end
        else
            i = i + 1
        end
    end
    scans[buf] = { tick = tick, blocks = blocks }
    return blocks
end

--- Drop the blank lines inside the blocks of `buf`. markdown-preview.nvim
--- parses the page with markdown-it, which follows CommonMark: a raw HTML block
--- ends at the first blank line, so the rest of a diagram is read as Markdown —
--- a line such as `  <text ...>label</text>` becomes a paragraph, and an unknown
--- `<p>` inside an `<svg>` draws nothing, so the labels disappear. This renderer
--- reads a block up to its closing tag, so a preview copy of the same file must
--- not keep those blank lines (they are whitespace only). Used by
--- util.obsidian_preview for the scratch buffer it hands to markdown-preview.
--- Elements whose text keeps its whitespace. A blank line inside one is content.
--- markdown-it still ends a raw HTML block at a blank line, so inside <pre> the
--- line is replaced by an HTML comment: it renders as the same blank line (the
--- browser shows nothing for it) while the block stays one block. A <textarea>
--- shows its content as text, comment and all, so its blank lines are kept and
--- the block may end there — showing the content as written wins there.
local KEEP_WHITESPACE = { pre = true, textarea = true }

function M.compact(buf)
    local blocks = M.blocks(buf)
    -- backwards: deleting lines of a later block never moves an earlier one
    for i = #blocks, 1, -1 do
        local b = blocks[i]
        local body = vim.api.nvim_buf_get_lines(buf, b.first - 1, b.last, false)
        local kept, open = {}, {}
        for _, line in ipairs(body) do
            local pre = (open.pre or 0) > 0
            local textarea = (open.textarea or 0) > 0
            if line:find("%S") ~= nil then
                kept[#kept + 1] = line
            elseif pre then
                kept[#kept + 1] = "<!-- -->" -- a blank line inside <pre>
            elseif textarea then
                kept[#kept + 1] = line
            end
            local lower = line:lower()
            for tag in pairs(KEEP_WHITESPACE) do
                local _, opens = lower:gsub("<" .. tag .. "[%s>]", "")
                local _, closes = lower:gsub("</" .. tag .. "%s*>", "")
                open[tag] = math.max(0, (open[tag] or 0) + opens - closes)
            end
        end
        if #kept ~= #body then
            vim.api.nvim_buf_set_lines(buf, b.first - 1, b.last, false, kept)
        end
    end
    scans[buf] = nil -- the ranges above no longer describe the text
end

---@class sea.html.Job
---@field stem string
---@field shot string
---@field text string
---@field width number CSS px the block is laid out at
---@field ink string
---@field cell_w number
---@field cell_h number
---@field buf number
---@field line number
---@field last number
---@field probe string

--- Describe the picture a block needs, or nil when it must stay source.
---@param buf number
---@param block sea.html.Block
function M.job(buf, block)
    if unsafe(block.text) then
        return
    end
    local cell_w, cell_h = util.cell_size()
    local room = util.room(buf, vim.fn.win_findbuf(buf)) or 100
    local cols = math.max(20, math.min(room, math.floor(M.limits.max_width * SCALE / cell_w)))
    -- Quantise the layout width: a font zoom changes the cell size and the column
    -- count together, so the same page comes out a few pixels wider or narrower and
    -- would miss its cached screenshot. Whole cells absorb the remainder anyway.
    local width = math.max(8, math.floor(cols * cell_w / SCALE / 8) * 8)
    local ink = lm.ink()
    local key = table.concat({ VERSION, width, SCALE, ink, block.text }, "\n")
    -- The cap only decides whether the padded picture may be made at all (pad, and
    -- lookup for a picture made under another terminal), so every terminal shares
    -- one picture; the empty field keeps the stems of the existing cache.
    local stem = vim.fn.sha256(table.concat({ key, cell_w, cell_h, "" }, "\n")):sub(1, 20)
    -- The page Chrome draws depends on the layout width and the look, not on the
    -- terminal's cell size: a font zoom can pad the same cropped page into the new
    -- cells instead of starting Chrome again.
    local shot = vim.fn.sha256(key):sub(1, 20)
    return {
        stem = stem,
        shot = shot,
        text = block.text,
        width = width,
        ink = ink,
        cell_w = cell_w,
        cell_h = cell_h,
        buf = buf,
        line = block.first,
        last = block.last,
        probe = block.probe,
    }
end

--- The rendered picture of a stem: { path, cols, rows }, or nil.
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
    local found = util.cached(cache_dir(), "hb", stem)
    local cols, rows = (found or ""):match("%.hc(%d+)r(%d+)%.png$")
    if cols then
        if util.too_big(found) then
            queue.failed[stem] = "the block is too large to show here"
            return
        end
        hit = { path = found, cols = tonumber(cols), rows = tonumber(rows) }
        queue.ready[stem] = hit
        util.touch(found)
        return hit
    end
end

--- Why a block failed to render, or nil.
function M.failed(stem)
    return queue and queue.failed[stem]
end

--- Whether the block is still on the page, unchanged, and near the window.
local function wanted(job)
    if not vim.api.nvim_buf_is_valid(job.buf) then
        return false
    end
    if job.ink ~= lm.ink() then
        return false -- queued before the colours changed: the next scan asks again
    end
    local lines = vim.api.nvim_buf_get_lines(job.buf, job.line - 1, job.last, false)
    if lines[1] ~= job.probe or table.concat(lines, "\n") ~= (job.raw or job.text) then
        return false
    end
    -- never typeset what is being typed
    if vim.api.nvim_get_mode().mode:sub(1, 1) == "i" and vim.api.nvim_get_current_buf() == job.buf then
        local row = vim.api.nvim_win_get_cursor(0)[1]
        if row >= job.line and row <= job.last then
            return false
        end
    end
    for _, win in ipairs(vim.fn.win_findbuf(job.buf)) do
        local info = vim.fn.getwininfo(win)[1]
        -- The block's first line, like util.mermaid: a block taller than the window
        -- (a large card) would otherwise never be drawn while its top is on screen —
        -- `job.last` only came within reach after scrolling near the end.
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
    if not head or #head < 24 or head:sub(2, 4) ~= "PNG" then
        return
    end
    local function u32(i)
        local a, b, c, d = head:byte(i, i + 3)
        return ((a * 256 + b) * 256 + c) * 256 + d
    end
    return u32(17), u32(21)
end

--- The page Chrome shoots: the block alone on a transparent background.
local function page(job)
    return table.concat({
        '<!doctype html><meta charset="utf-8">',
        "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:\">",
        "<style>html,body{margin:0;background:transparent}",
        ("body{font:16px/1.5 %s;color:#%s;-webkit-font-smoothing:antialiased}"):format(FONT, job.ink),
        ("#sea{width:%dpx;display:flow-root}svg{fill:currentColor}%s</style>"):format(job.width, job.css or ""),
        '<div id="sea">',
        job.build and job.build() or job.text,
        "</div>",
    }, "\n")
end

local function run(job, done)
    if browserless then
        -- no browser on either path: jobs queued before that was known do not
        -- each start a Node process or write a page of their own
        return done(nil, "no browser")
    end
    local work = vim.fn.tempname()
    vim.fn.mkdir(work, "p")
    local function finish(hit, reason)
        vim.fn.delete(work, "rf")
        done(hit, reason)
    end
    local magick = lm.magick()
    local trimmed = work .. "/trim.png"
    local shot_file = cache_dir() .. "/shot-" .. job.shot .. ".png"

    --- Pad the cropped block to whole cells so nothing is rescaled.
    local function pad()
        local w, h = png_size(trimmed)
        local cols, rows = math.ceil(w / job.cell_w), math.ceil(h / job.cell_h)
        if rows > MAX_ROWS then
            return finish(nil, "the block is too tall")
        end
        -- The padded picture is the block's area on screen in pixels; where the
        -- terminal caps picture size (util.image_util.pixel_cap) it would be
        -- dropped and leave a blank gap, so the source stays instead.
        local cap = util.pixel_cap()
        if cap and cols * job.cell_w * rows * job.cell_h > cap then
            return finish(nil, "the block is too large to show here")
        end
        local dest = ("%s/hb-%s.hc%dr%d.png"):format(cache_dir(), job.stem, cols, rows)
        local cmd = lm.lowprio()
        vim.list_extend(cmd, {
            magick,
            trimmed,
            "-background",
            "none",
            "-gravity",
            "NorthWest",
            "-extent",
            ("%dx%d"):format(cols * job.cell_w, rows * job.cell_h),
            work .. "/out.png",
        })
        vim.system(cmd, { text = true, timeout = TIMEOUT_MS }, function(p)
            vim.schedule(function()
                -- A rename only works within one filesystem (the work dir is in the
                -- system temp dir, tmpfs on Linux); copy beside the target first.
                local uv = vim.uv or vim.loop
                local stage = dest .. "." .. uv.os_getpid() .. ".part"
                if p.code == 0 and uv.fs_copyfile(work .. "/out.png", stage) and uv.fs_rename(stage, dest) then
                    finish({ path = dest, cols = cols, rows = rows })
                else
                    pcall(uv.fs_unlink, stage)
                    finish(nil, "cannot store the picture")
                end
            end)
        end)
    end

    --- Crop the shot to the block; the same pass reports the strongest alpha, so a
    --- block that drew nothing is refused instead of hiding its source behind a
    --- blank picture.
    local function crop(shot)
        local trim = lm.lowprio()
        vim.list_extend(trim, {
            magick,
            shot,
            "-trim",
            "+repage",
            "-write",
            trimmed,
            "-format",
            "%[fx:maxima.a]\n",
            "-write",
            "info:",
            "null:",
        })
        vim.system(trim, { text = true, timeout = TIMEOUT_MS }, function(t)
            vim.schedule(function()
                local w = png_size(trimmed)
                if t.code ~= 0 or not w or (tonumber((t.stdout or ""):match("%S+")) or 0) == 0 then
                    return finish(nil, "the block is empty")
                end
                -- keep the cropped page: it does not depend on the cell size, so a
                -- font zoom pads it again instead of starting Chrome
                pcall((vim.uv or vim.loop).fs_copyfile, trimmed, shot_file)
                pad()
            end)
        end)
    end

    --- Shoot the block with a Chrome of our own, then crop it to its ink. Used
    --- when the shared worker cannot be reached.
    local function shoot()
        -- Probe before writing anything: with no browser on either path this is
        -- the missing dependency, not this block's fault.
        local binary = chrome()
        if not binary then
            browserless = true
            md_table.active = false -- no picture can come: render-markdown draws the tables again
            vim.schedule(function()
                for buf in pairs(lm.managers or {}) do
                    if vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].filetype == "markdown" then
                        pcall(function()
                            require("render-markdown.api").render({ buf = buf })
                        end)
                    end
                end
            end)
            return finish(nil, "no browser")
        end
        local fd = io.open(work .. "/p.html", "w")
        if not fd then
            return finish(nil, "cannot write the block")
        end
        fd:write(page(job), "\n")
        fd:close()

        local lines = job.last - job.line + 1
        local height = math.min(4000, math.max(600, 60 * lines + 300)) -- CSS px; cropped afterwards
        local cmd = lm.lowprio()
        vim.list_extend(cmd, {
            binary,
            binary:find("headless%-shell") and "--headless" or "--headless=new",
            "--disable-gpu",
            "--hide-scrollbars",
            "--no-first-run",
            "--no-default-browser-check",
            "--disable-extensions",
            "--disable-background-networking",
            "--disable-sync",
            "--disable-dev-shm-usage",
            "--user-data-dir=" .. work .. "/profile",
            "--force-device-scale-factor=" .. SCALE,
            "--default-background-color=00000000",
            ("--window-size=%d,%d"):format(job.width, height),
            "--screenshot=" .. work .. "/shot.png",
            "file://" .. work .. "/p.html",
        })
        -- Chrome refuses to start as root without this; the page can neither run script
        -- nor load anything (content security policy above)
        if ((vim.uv or vim.loop).os_get_passwd() or {}).uid == 0 then
            table.insert(cmd, #cmd, "--no-sandbox")
        end

        local ok = pcall(vim.system, cmd, { text = true, timeout = TIMEOUT_MS }, function(out)
            vim.schedule(function()
                if not png_size(work .. "/shot.png") then
                    return finish(nil, (out.signal or 0) ~= 0 and "Chrome timed out" or "Chrome made no picture")
                end
                crop(work .. "/shot.png")
            end)
        end)
        if not ok then
            finish(nil, "cannot start Chrome")
        end
    end

    --- Ask the shared worker: one Node process and one Chrome serve every Neovim
    --- on the machine. Without it, a Chrome is started here for this block.
    local function through_worker()
        require("util.render_worker").request({
            kind = "html",
            html = page(job),
            width = job.width,
            scale = SCALE,
            out = work .. "/shot.png",
            timeout = TIMEOUT_MS,
        }, function(ok, err, delivered)
            vim.schedule(function()
                if ok and png_size(work .. "/shot.png") then
                    return crop(work .. "/shot.png")
                end
                if delivered then
                    return finish(nil, (err or "Chrome made no picture"):sub(1, 200))
                end
                shoot()
            end)
        end)
    end

    -- A font zoom changes the cell size but not the page: reuse the cropped shot.
    local uv = vim.uv or vim.loop
    if uv.fs_stat(shot_file) and uv.fs_copyfile(shot_file, trimmed) then
        return pad()
    end
    through_worker()
end

-- Pipe tables that do not fit the window (util.md_table decides which) are drawn
-- as a picture of an HTML table: the browser wraps the text inside the cells, so
-- the columns stay aligned at any width. The cell text is converted to HTML here
-- with every character escaped first, so nothing in a table can inject markup.
-- A `$..$` formula in a cell is the picture util.latex_math typeset for it,
-- embedded as a data URI and sized in terminal cells, so it reads like the one
-- in the text. A table waits as source until its formulas are typeset.

local function esc(s)
    return (s:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"))
end

--- Inline Markdown of a cell as HTML: code, escapes, links, **bold**, *italic*,
--- ~~strike~~ and <br>. Everything else is plain text.
---@param text string
---@param subs? string[] HTML for the placeholders `\4n\5` of formulas
local function inline(text, subs)
    local keep = {}
    local function hold(html)
        keep[#keep + 1] = html
        return "\2" .. #keep .. "\3"
    end
    text = text:gsub("[\2\3\4\5]", function(c)
        return (subs and (c == "\4" or c == "\5")) and c or ""
    end)
    text = text:gsub("<[bB][rR]%s*/?>", function()
        return hold("<br>")
    end)
    text = text:gsub("(`+)(.-)%1", function(_, code)
        if code == "" then
            return nil
        end
        -- GFM: inside a table `\|` is a pipe, in a code span too
        return hold("<code>" .. esc(vim.trim((code:gsub("\\|", "|")))) .. "</code>")
    end)
    text = text:gsub("\\(%p)", function(c)
        return hold(esc(c))
    end)
    text = text:gsub("!%[([^%]]*)%]%b()", "%1")
    text = text:gsub("%[([^%]]+)%]%b()", "%1")
    text = esc(text)
    text = text:gsub("%*%*(%S.-)%*%*", "<strong>%1</strong>")
    text = text:gsub("%*([^%s%*][^%*]-)%*", function(c)
        if c:find("%s$") then
            return nil
        end
        return "<em>" .. c .. "</em>"
    end)
    text = text:gsub("~~(.-)~~", "<del>%1</del>")
    text = text:gsub("\2(%d+)\3", function(n)
        return keep[tonumber(n)]
    end)
    return (text:gsub("\4(%d+)\5", function(n)
        return subs and subs[tonumber(n)] or ""
    end))
end

--- Split a cell into plain and `$..$` / `$$..$$` parts. A part that looks like
--- math but is not (`$5 and $10`) is told apart later, by util.latex_math.
---@param text string
---@return table[] parts { text, math?, from?, to? } (from/to: 1-based byte span of a formula)
local function split_math(text)
    local parts, i, plain, n = {}, 1, 1, #text
    while i <= n do
        local b = text:byte(i)
        if b == 92 then
            i = i + 2
        elseif b == 36 then
            local double = text:sub(i, i + 1) == "$$"
            local j, close = i + (double and 2 or 1), nil
            while j <= n do
                local c = text:byte(j)
                if c == 92 then
                    j = j + 2
                elseif c == 36 and (not double or text:sub(j, j + 1) == "$$") then
                    close = j + (double and 1 or 0)
                    break
                else
                    j = j + 1
                end
            end
            if close then
                if i > plain then
                    parts[#parts + 1] = { text = text:sub(plain, i - 1) }
                end
                parts[#parts + 1] = { text = text:sub(i, close), math = true, from = i, to = close }
                i, plain = close + 1, close + 1
            else
                i = i + 1
            end
        else
            i = i + 1
        end
    end
    if plain <= n then
        parts[#parts + 1] = { text = text:sub(plain) }
    end
    return parts
end

local function slurp(path)
    local fh = io.open(path, "rb")
    if not fh then
        return
    end
    local data = fh:read("*a")
    fh:close()
    return data
end

--- The picture a pipe table needs, or nil. With nil, a second result lists the
--- formula jobs of its cells that are not typeset yet (the table waits for them).
---@param buf number
---@param t sea.md.Table
---@return sea.html.Job?, table[]?
function M.table_job(buf, t)
    local cell_w, cell_h = util.cell_size()
    local room = util.room(buf, vim.fn.win_findbuf(buf)) or 100
    local cols = math.max(20, math.min(room, math.floor(M.limits.max_table_width * SCALE / cell_w)))
    local width = math.max(8, math.floor(cols * cell_w / SCALE / 8) * 8)
    local lines = vim.api.nvim_buf_get_lines(buf, t.first - 1, t.last, false)
    local raw = table.concat(lines, "\n")
    local ink = lm.ink()
    local typeset = lm.available()

    local grid, missing, stems = {}, {}, {}
    for r, row in ipairs(t.rows) do
        local line = r == 1 and t.first or t.first + r -- the rule sits between the header and the body
        grid[r] = {}
        for c, cell in ipairs(row) do
            local parts = split_math(cell.text)
            if typeset then
                for _, p in ipairs(parts) do
                    if p.math then
                        local fj = lm.job(buf, { range = { line, cell.start + p.from - 1, line, cell.start + p.to } })
                        if fj and fj.mode == "inline" then
                            local hit = lm.lookup(fj.stem)
                            if hit and hit.mode == "i" then
                                p.hit = hit
                                stems[#stems + 1] = fj.stem
                            elseif not lm.failed(fj.stem) then
                                missing[#missing + 1] = fj
                            end
                        end
                    end
                end
            end
            grid[r][c] = parts
        end
    end
    if #missing > 0 then
        return nil, missing
    end

    -- Text as large as the terminal's own, a formula one terminal row tall with the
    -- baseline where util.latex_math puts it (31/40 of the row).
    local font = math.max(12, math.floor(cell_h / SCALE * 0.8 + 0.5))
    local key = table.concat({ "t" .. VERSION .. "." .. TABLE_VERSION, width, SCALE, ink, font, cell_w, cell_h, raw, table.concat(stems, ",") }, "\n")
    local n = tonumber(ink, 16) or 0xdddddd
    local function tint(alpha)
        return ("rgba(%d,%d,%d,%s)"):format(math.floor(n / 65536) % 256, math.floor(n / 256) % 256, n % 256, alpha)
    end
    local css = ("#sea{font-size:%dpx;line-height:1.5}"
        .. "table{border-collapse:collapse;max-width:100%%}"
        .. "th,td{border:1px solid %s;padding:4px 10px;vertical-align:top;overflow-wrap:anywhere;text-align:left}"
        .. "th{background:%s;font-weight:600}"
        .. "code{font-family:Menlo,Monaco,monospace;font-size:.9em;background:%s;padding:0 3px;border-radius:3px}"
        .. "img{max-width:none}"):format(font, tint(".35"), tint(".10"), tint(".12"))

    local function build()
        local out = { "<table>" }
        for r, row in ipairs(grid) do
            if r == 1 then
                out[#out + 1] = "<thead>"
            elseif r == 2 then
                out[#out + 1] = "<tbody>"
            end
            out[#out + 1] = "<tr>"
            local tag = r == 1 and "th" or "td"
            for c, parts in ipairs(row) do
                local align = t.aligns[c]
                local style = (align == "left" or align == "right" or align == "center")
                        and (' style="text-align:' .. align .. '"')
                    or ""
                -- one string per cell, a formula being a placeholder: emphasis such as
                -- `**text $x$**` spans the formula's picture
                local subs, text = {}, {}
                for _, p in ipairs(parts) do
                    local data = p.hit and slurp(p.hit.path)
                    if data then
                        subs[#subs + 1] = ('<img alt="" style="width:%.2fpx;height:%.2fpx;vertical-align:%.2fpx" src="data:image/png;base64,%s">'):format(
                            p.hit.cols * cell_w / SCALE,
                            cell_h / SCALE,
                            -0.225 * cell_h / SCALE,
                            vim.base64.encode(data)
                        )
                        text[#text + 1] = "\4" .. #subs .. "\5"
                    elseif p.math then
                        subs[#subs + 1] = esc(p.text)
                        text[#text + 1] = "\4" .. #subs .. "\5"
                    else
                        text[#text + 1] = p.text
                    end
                end
                local html = { inline(vim.trim(table.concat(text)), subs) }
                out[#out + 1] = "<" .. tag .. style .. ">" .. table.concat(html) .. "</" .. tag .. ">"
            end
            out[#out + 1] = "</tr>"
            if r == 1 then
                out[#out + 1] = "</thead>"
            end
        end
        if #grid > 1 then
            out[#out + 1] = "</tbody>"
        end
        out[#out + 1] = "</table>"
        return table.concat(out, "\n")
    end

    return {
        stem = vim.fn.sha256(key .. "\n"):sub(1, 20), -- the cap is checked as for blocks
        shot = vim.fn.sha256(key):sub(1, 20),
        text = raw,
        build = build,
        css = css,
        width = width,
        ink = ink,
        cell_w = cell_w,
        cell_h = cell_h,
        buf = buf,
        line = t.first,
        last = t.last,
        probe = lines[1],
    }
end

--- The picture tables of a buffer that are not inside an HTML block (a table in a
--- `<div>` is HTML, not Markdown).
---@param buf number
---@param blocks sea.html.Block[]
---@return sea.md.Table[]
local function picture_tables(buf, blocks)
    local out = {}
    for _, t in ipairs(md_table.pictures(buf)) do
        local inside = false
        for _, b in ipairs(blocks) do
            if t.first <= b.last and t.last >= b.first then
                inside = true
                break
            end
        end
        if not inside then
            out[#out + 1] = t
        end
    end
    return out
end

local ns_err = vim.api.nvim_create_namespace("sea_html_block_error")

--- Make snacks.image draw HTML blocks with this renderer. Call once, after
--- util.latex_math.attach() (which provides the inline managers it rescans).
---
--- * doc.find (Markdown buffers only): the `<svg>` matches snacks finds inside a
---   block are dropped, and the block itself becomes one match whose `src` is its
---   picture. While the picture does not exist the source stays visible and a
---   request is queued.
--- * placement.state: a picture made here carries its grid in its file name; it is
---   only scaled down when it is wider than the text area.
function M.attach()
    if not M.available() then
        return
    end
    local doc = require("snacks.image.doc")
    if doc._sea_html then
        return
    end
    doc._sea_html = true
    queue = require("util.render_queue").new({
        run = run,
        wanted = wanted,
        cache = { dir = cache_dir, prefix = "hb", lookup = M.lookup },
    })
    md_table.active = true
    hold.setup()
    vim.defer_fn(function()
        pcall(util.trim, cache_dir(), "hb-", 100)
        pcall(util.trim, cache_dir(), "shot-", 50)
    end, 5000)
    util.conceal_block_lines()

    local config = require("snacks").image.config.doc
    local inner = config.conceal
    config.conceal = function(lang, kind)
        if kind == "html" then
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

    -- A table picture is laid out at the width of the window, and snacks only
    -- rescans on scroll, cursor and mode events. After a resize, rescan the
    -- buffers whose text width or set of picture tables changed (debounced: a
    -- resize arrives as a burst, and nothing is parsed when neither changed).
    local seen, resize = {}, nil
    local function signature(buf)
        local parts = { tostring(util.room(buf, vim.fn.win_findbuf(buf))) }
        for _, t in ipairs(md_table.pictures(buf)) do
            parts[#parts + 1] = t.first
        end
        return table.concat(parts, ",")
    end
    vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
        group = vim.api.nvim_create_augroup("sea.html_block.resize", { clear = true }),
        callback = function()
            resize = resize or (vim.uv or vim.loop).new_timer()
            resize:stop()
            resize:start(
                150,
                0,
                vim.schedule_wrap(function()
                    for buf, manager in pairs(lm.managers or {}) do
                        if
                            vim.api.nvim_buf_is_valid(buf)
                            and vim.bo[buf].filetype == "markdown"
                            and #vim.fn.win_findbuf(buf) > 0
                        then
                            local now = signature(buf)
                            if seen[buf] ~= now then
                                seen[buf] = now
                                manager:update()
                            end
                        end
                    end
                end)
            )
        end,
    })

    local find = doc.find
    doc.find = function(buf, cb, opts)
        return find(buf, function(matches)
            if vim.bo[buf].filetype ~= "markdown" then
                return cb(matches)
            end
            local blocks = M.blocks(buf)
            local tables = browserless and {} or picture_tables(buf, blocks)
            local ranges = {}
            for _, b in ipairs(blocks) do
                ranges[#ranges + 1] = { first = b.first, last = b.last }
            end
            for _, t in ipairs(tables) do
                ranges[#ranges + 1] = { first = t.first, last = t.last }
            end
            hold.note(buf, ranges, opts, "html")
            if #blocks == 0 and #tables == 0 then
                return cb(matches)
            end
            local ret, jobs = {}, {}
            -- what snacks found inside a block (its <svg>) is replaced by the block,
            -- and the formulas inside a picture table are part of its picture
            for _, m in ipairs(matches or {}) do
                local inside = false
                if m.lang == "html" then
                    for _, b in ipairs(blocks) do
                        if m.range[1] >= b.first and m.range[3] <= b.last then
                            inside = true
                            break
                        end
                    end
                end
                for _, t in ipairs(tables) do
                    if m.range[1] >= t.first and m.range[3] <= t.last then
                        inside = true
                        break
                    end
                end
                if not inside then
                    ret[#ret + 1] = m
                end
            end
            local off = #blocks > M.limits.max_blocks
            local from, to = opts and opts.from, opts and opts.to
            pcall(vim.api.nvim_buf_clear_namespace, buf, ns_err, 0, -1)
            for _, b in ipairs(blocks) do
                if
                    not off
                    -- the cursor is inside this block in insert/visual mode, or was
                    -- when that mode ended: keep the source, not the picture
                    and not hold.hidden(buf, b.first, b.last)
                    and not (from and to and (b.last < from or b.first > to))
                then
                    local job = M.job(buf, b)
                    local hit = job and M.lookup(job.stem)
                    if hit then
                        lm.seed_info(hit.path)
                        ret[#ret + 1] = {
                            id = "html:" .. b.first,
                            lang = "html",
                            type = "html",
                            ext = "png",
                            src = hit.path,
                            range = { b.first, 0, b.last, b.last_len },
                            pos = { b.first, 0 },
                        }
                    elseif job and not browserless then
                        -- (browserless: no browser on either path — every block would
                        -- fail the same way, so they stay source text without a note
                        -- each; pictures cached earlier still show above)
                        local reason = M.failed(job.stem)
                        if reason then
                            pcall(vim.api.nvim_buf_set_extmark, buf, ns_err, b.first - 1, 0, {
                                virt_text = { { "  html: " .. reason, "DiagnosticWarn" } },
                                virt_text_pos = "eol",
                                hl_mode = "combine",
                            })
                        else
                            jobs[#jobs + 1] = job
                        end
                    end
                end
            end
            for _, t in ipairs(tables) do
                if not hold.hidden(buf, t.first, t.last) and not (from and to and (t.last < from or t.first > to)) then
                    local job, missing = M.table_job(buf, t)
                    if missing then
                        lm.want(missing) -- the table is drawn once its formulas are
                    elseif job then
                        local hit = M.lookup(job.stem)
                        if hit then
                            lm.seed_info(hit.path)
                            local last = vim.api.nvim_buf_get_lines(buf, t.last - 1, t.last, false)[1] or ""
                            ret[#ret + 1] = {
                                id = "html:" .. t.first,
                                lang = "html",
                                type = "html",
                                ext = "png",
                                src = hit.path,
                                range = { t.first, 0, t.last, #last },
                                pos = { t.first, 0 },
                            }
                        else
                            local reason = M.failed(job.stem)
                            if reason then
                                pcall(vim.api.nvim_buf_set_extmark, buf, ns_err, t.first - 1, 0, {
                                    virt_text = { { "  table: " .. reason, "DiagnosticWarn" } },
                                    virt_text_pos = "eol",
                                    hl_mode = "combine",
                                })
                            else
                                jobs[#jobs + 1] = job
                            end
                        end
                    end
                end
            end
            if #jobs > 0 and queue then
                queue:want(jobs)
            end
            cb(ret)
        end, opts)
    end

    local placement = require("snacks.image.placement")
    local state_fn = placement.state
    placement.state = function(self)
        local ret = state_fn(self)
        local path = self.img and self.img.src
        if type(path) ~= "string" or not path:find("/html-block/hb-", 1, true) then
            return ret
        end
        local cols, rows = path:match("%.hc(%d+)r(%d+)%.png$")
        -- No range: a hover float, not a picture anchored to text (see
        -- util/mermaid.lua); it sizes itself from this state.
        if not (cols and ret and ret.loc and self.opts.range) then
            return ret
        end
        cols, rows = tonumber(cols), tonumber(rows)
        local pos = self.opts.pos or { self.opts.range[1], 0 }
        local room = util.room(self.buf, ret.wins, pos[1], pos[2])
        if room and room >= 1 and cols > room then -- the window shrank since the picture was made
            rows = math.max(1, math.floor(rows * room / cols + 0.5))
            cols = room
        end
        ret.loc.width, ret.loc.height = cols, rows
        return ret
    end
end

return M
