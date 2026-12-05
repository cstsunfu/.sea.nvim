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
}

local VERSION = "1" -- bump to invalidate every cached picture
local SCALE = 2 -- device pixels per CSS pixel
local TIMEOUT_MS = 30000
local MAX_LINES = 400 -- longest block looked for
local MAX_ROWS = 200 -- a placeholder grid is at most ~290 rows tall
local TAGS = { div = true, svg = true, table = true }
local FONT =
    '-apple-system,"PingFang SC","Hiragino Sans GB","Noto Sans CJK SC","Microsoft YaHei","Helvetica Neue",Arial,sans-serif'

local util = require("util.image_util")
local lm = require("util.latex_math")

local queue -- created by attach(): util.render_queue

local chrome_path
--- The Chrome to use, or false. Looked up once.
local function chrome()
    if chrome_path == nil then
        chrome_path = false
        for _, candidate in ipairs({ vim.env.PUPPETEER_EXECUTABLE_PATH, vim.env.CHROME_PATH }) do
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
    end
    return chrome_path
end

--- Whether blocks can be rendered: a Chrome and ImageMagick (checked by latex_math).
function M.available()
    return chrome() ~= false and lm.available() and lm.magick() ~= nil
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

---@class sea.html.Job
---@field stem string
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
    local width = math.floor(cols * cell_w / SCALE) -- whole cells: width x SCALE = cols x cell_w
    local ink = lm.ink()
    local stem =
        vim.fn.sha256(table.concat({ VERSION, width, SCALE, cell_w, cell_h, ink, block.text }, "\n")):sub(1, 20)
    return {
        stem = stem,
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
    if lines[1] ~= job.probe or table.concat(lines, "\n") ~= job.text then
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
        if info and job.line >= info.topline - 40 and job.last <= info.botline + 40 then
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
        ("#sea{width:%dpx;display:flow-root}svg{fill:currentColor}</style>"):format(job.width),
        '<div id="sea">',
        job.text,
        "</div>",
    }, "\n")
end

local function run(job, done)
    local work = vim.fn.tempname()
    vim.fn.mkdir(work, "p")
    local function finish(hit, reason)
        vim.fn.delete(work, "rf")
        done(hit, reason)
    end
    local fd = io.open(work .. "/p.html", "w")
    if not fd then
        return finish(nil, "cannot write the block")
    end
    fd:write(page(job), "\n")
    fd:close()

    local binary = chrome()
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

    local magick = lm.magick()
    local ok = pcall(vim.system, cmd, { text = true, timeout = TIMEOUT_MS }, function(out)
        vim.schedule(function()
            if not png_size(work .. "/shot.png") then
                return finish(nil, (out.signal or 0) ~= 0 and "Chrome timed out" or "Chrome made no picture")
            end
            -- crop to the block, then pad to whole cells so nothing is rescaled
            local trim = lm.lowprio()
            vim.list_extend(trim, { magick, work .. "/shot.png", "-trim", "+repage", work .. "/trim.png" })
            vim.system(trim, { text = true, timeout = TIMEOUT_MS }, function(t)
                vim.schedule(function()
                    local w, h = png_size(work .. "/trim.png")
                    if t.code ~= 0 or not w then
                        return finish(nil, "the block is empty")
                    end
                    local cols, rows = math.ceil(w / job.cell_w), math.ceil(h / job.cell_h)
                    if rows > MAX_ROWS then
                        return finish(nil, "the block is too tall")
                    end
                    local dest = ("%s/hb-%s.hc%dr%d.png"):format(cache_dir(), job.stem, cols, rows)
                    local pad = lm.lowprio()
                    vim.list_extend(pad, {
                        magick,
                        work .. "/trim.png",
                        "-background",
                        "none",
                        "-gravity",
                        "NorthWest",
                        "-extent",
                        ("%dx%d"):format(cols * job.cell_w, rows * job.cell_h),
                        work .. "/out.png",
                    })
                    vim.system(pad, { text = true, timeout = TIMEOUT_MS }, function(p)
                        vim.schedule(function()
                            if p.code == 0 and (vim.uv or vim.loop).fs_rename(work .. "/out.png", dest) then
                                finish({ path = dest, cols = cols, rows = rows })
                            else
                                finish(nil, "cannot store the picture")
                            end
                        end)
                    end)
                end)
            end)
        end)
    end)
    if not ok then
        finish(nil, "cannot start Chrome")
    end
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
    queue = require("util.render_queue").new({ run = run, wanted = wanted })
    vim.defer_fn(function()
        pcall(util.trim, cache_dir(), "hb-", 100)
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

    local find = doc.find
    doc.find = function(buf, cb, opts)
        return find(buf, function(matches)
            if vim.bo[buf].filetype ~= "markdown" then
                return cb(matches)
            end
            local blocks = M.blocks(buf)
            if #blocks == 0 then
                return cb(matches)
            end
            local ret, jobs = {}, {}
            -- what snacks found inside a block (its <svg>) is replaced by the block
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
                if not inside then
                    ret[#ret + 1] = m
                end
            end
            local off = #blocks > M.limits.max_blocks
            local from, to = opts and opts.from, opts and opts.to
            pcall(vim.api.nvim_buf_clear_namespace, buf, ns_err, 0, -1)
            for _, b in ipairs(blocks) do
                if not off and not (from and to and (b.last < from or b.first > to)) then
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
                    elseif job then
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
        if not (cols and ret and ret.loc) then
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
