-- Excalidraw scenes in Markdown, drawn by the shared render worker.
--
-- A scene is the JSON of an .excalidraw file (or of the drawing the Obsidian
-- Excalidraw plugin keeps in an .excalidraw.md under `## Drawing`). It is drawn
-- by the vendored Excalidraw export code (`lua/util/excalidraw/renderer.js`,
-- taken from @excalidraw/cli, MIT) inside the one Chrome of util/render_worker,
-- so the hand-drawn look, fonts and embedded images are exactly what
-- excalidraw.com would export: no lookalike renderer, nothing downloaded.
--
-- Recognised blocks:
--   * a fenced block whose info string is `excalidraw` (a raw scene), and
--   * a fenced block whose info string is `json` and whose body is an
--     Excalidraw scene (`"type": "excalidraw"`), which is what the Obsidian
--     plugin writes under `## Drawing`.
-- The scene is rendered on a transparent background in the editor's theme
-- (light scenes get dark ink in a dark editor), cached by content, and sized in
-- whole terminal cells; the fence's source is concealed under the picture like
-- a mermaid diagram's, and util.block_hold keeps it visible while it is edited.
--
-- **A scene is never drawn on its own.** Rendering one starts a Chrome (the
-- shared worker) and the bundle's export code, which is too much to spend on a
-- file that merely passes by: `:ExcalidrawRender` draws the scene under the
-- cursor and `:ExcalidrawRender!` every scene of the buffer. A picture already
-- in the cache is shown as soon as its block is on screen, so scrolling back to
-- a scene you have drawn once costs nothing.
local M = {}

--- Tunable from lua/core/local.lua: require("util.excalidraw").limits.max_width = 1000
M.limits = {
    max_width = 1100, -- CSS px: the widest a scene is drawn (at device scale 2)
    height = 0.7, -- a scene may fill this much of the window before it is narrowed
    min_cols = 60, -- never narrower than this when the height cap applies
}

local VERSION = "1" -- bump to invalidate every cached picture
local TIMEOUT_MS = 45000
local MAX_ROWS = 200 -- a placeholder grid is at most ~290 rows tall
local SCALE = 2 -- device pixels per CSS pixel, like util.html_block

local util = require("util.image_util")
local lm = require("util.latex_math")
-- Module level: the doc.find wrapper below closes over it (see util/mermaid.lua).
local hold = require("util.block_hold")

local queue -- created by attach(): util.render_queue
local ns_err = vim.api.nvim_create_namespace("sea_excalidraw_error")
local scans = {} -- buf -> { tick = number, blocks = sea.excalidraw.Block[] }

--- The vendored renderer. No scene is drawn without it.
local function assets()
    return vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h") .. "/excalidraw"
end

function M.available()
    return vim.fn.executable("node") == 1
        and vim.fn.filereadable(assets() .. "/renderer.js") == 1
        and lm.magick() ~= false
        and lm.magick() ~= nil
end

local cache_path
local function cache_dir()
    if not cache_path then
        cache_path = vim.fn.stdpath("cache") .. "/excalidraw"
        vim.fn.mkdir(cache_path, "p")
    end
    return cache_path
end

--- Whether a JSON body is an Excalidraw scene. Cheap text test: the plugin's
--- scenes always carry both markers, and the body must start like an object.
local function is_scene(text)
    return text:find('"elements"', 1, true) ~= nil
        and text:find('"type"%s*:%s*"excalidraw"') ~= nil
end

--- The scenes of a buffer, scanned from the text and cached per changedtick.
---@return sea.excalidraw.Block[]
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
        if mark then
            if not fence then
                -- opening fence: remember it; look at the body when it closes
                fence = { mark = mark, line = i, info = line:match("^%s*[`~]+%s*(.-)%s*$") or "" }
            elseif mark:sub(1, 1) == fence.mark:sub(1, 1) and #mark >= #fence.mark then
                local close = i
                local lang = (fence.info:match("^(%S+)") or ""):lower()
                if lang == "excalidraw" or lang == "json" then
                    local body = table.concat(vim.list_slice(lines, fence.line + 1, close - 1), "\n")
                    if lang == "excalidraw" or is_scene(body) then
                        blocks[#blocks + 1] = {
                            first = fence.line,
                            last = close,
                            first_len = #lines[fence.line],
                            last_len = #lines[close],
                            text = body,
                        }
                    end
                end
                fence = nil
            end
        end
        i = i + 1
    end
    scans[buf] = { tick = tick, blocks = blocks }
    return blocks
end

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

--- Describe the picture a block needs, or nil when it must stay source.
--- `target_px` is the device-pixel width the scene is drawn at.
---@param buf number
---@param block sea.excalidraw.Block
function M.job(buf, block)
    if vim.trim(block.text) == "" then
        return
    end
    local cell_w, cell_h = util.cell_size()
    if not cell_w or not cell_h then
        return
    end
    local room = util.room(buf, vim.fn.win_findbuf(buf), block.first, 0) or 100
    local target = math.max(200, math.min(room * cell_w, M.limits.max_width * SCALE))
    local theme = lm.is_dark() and "dark" or "light"
    -- the cap lowers the scale of a large drawing; one that already fits is shared
    local cap = util.pixel_cap() or 12000000
    local function stem_of(c)
        return vim.fn.sha256(table.concat({ VERSION, theme, target, c, block.text }, "\n")):sub(1, 20)
    end
    local stem = util.fitting_stem(cache_dir(), "ex", stem_of(12000000), stem_of(cap))
    return {
        stem = stem,
        scene = block.text,
        theme = theme,
        target_px = target,
        max_pixels = cap,
        cell_w = cell_w,
        cell_h = cell_h,
        buf = buf,
        line = block.first,
        last = block.last,
    }
end

--- A finished picture for a job (from the memory of the queue or the cache).
---@param stem string
---@return { path: string, cols: number, rows: number }?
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
    local found = util.cached(cache_dir(), "ex", stem)
    local cols, rows = (found or ""):match("%.hc(%d+)r(%d+)%.png$")
    if not found or not cols or util.too_big(found) then
        return -- a picture made for a terminal without the cap is not shown here
    end
    local result = { path = found, cols = tonumber(cols), rows = tonumber(rows) }
    queue.ready[stem] = result
    util.touch(found)
    return result
end

function M.failed(stem)
    return queue and queue.failed[stem]
end

--- Whether the job still matters: its source is unchanged, it is not being
--- typed in, and (unless the user asked for it by name) its first line is near
--- the window like the other renderers.
local function wanted(job)
    if not vim.api.nvim_buf_is_valid(job.buf) then
        return false
    end
    local block
    for _, b in ipairs(M.blocks(job.buf)) do
        if b.first == job.line then
            block = b
            break
        end
    end
    if not block or block.text ~= job.scene then
        return false
    end
    if job.explicit then
        return true
    end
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

--- One scene through the shared worker; calls back with (w, h) or (nil, nil, reason).
local function draw(job, target, out, cb)
    require("util.render_worker").request({
        kind = "excalidraw",
        scene = job.scene,
        scale = 4,
        target_px = target,
        max_pixels = job.max_pixels,
        theme = job.theme,
        out = out,
        timeout = TIMEOUT_MS,
    }, function(ok, err)
        vim.schedule(function()
            local w, h = png_size(out)
            if ok and w then
                return cb(w, h)
            end
            cb(nil, nil, (err or "the drawing came out blank"):sub(1, 200))
        end)
    end)
end

--- Rows the picture may fill in the window before it is narrowed.
local function row_cap(wins)
    local height
    for _, win in pairs(wins) do
        local info = vim.fn.getwininfo(win)[1]
        if info then
            height = math.max(height or 0, info.height - 2)
        end
    end
    if not height then
        return
    end
    return math.max(10, math.floor(height * M.limits.height))
end

local function run(job, done)
    local work = vim.fn.tempname()
    vim.fn.mkdir(work, "p")
    local function finish(hit, reason)
        vim.fn.delete(work, "rf")
        done(hit, reason)
    end
    local magick = lm.magick()
    if not magick then
        return finish(nil, "ImageMagick is needed")
    end
    local out = work .. "/shot.png"
    local wins = vim.fn.win_findbuf(job.buf)
    local cap_rows = row_cap(wins)
    local min_px = math.max(200, M.limits.min_cols * job.cell_w)

    --- Pad the picture to whole cells so nothing is rescaled.
    local function store(w, h)
        local cols, rows = math.ceil(w / job.cell_w), math.ceil(h / job.cell_h)
        if rows > MAX_ROWS or cols > 400 then
            return finish(nil, "the drawing is too large to show here")
        end
        local cap = util.pixel_cap()
        if cap and cols * job.cell_w * rows * job.cell_h > cap then
            return finish(nil, "the drawing is too large to show here")
        end
        local dest = ("%s/ex-%s.hc%dr%d.png"):format(cache_dir(), job.stem, cols, rows)
        local cmd = lm.lowprio()
        vim.list_extend(cmd, {
            magick,
            out,
            "-background",
            "none",
            "-gravity",
            "NorthWest",
            "-extent",
            ("%dx%d"):format(cols * job.cell_w, rows * job.cell_h),
            work .. "/padded.png",
        })
        vim.system(cmd, { text = true, timeout = TIMEOUT_MS }, function(p)
            vim.schedule(function()
                local uv = vim.uv or vim.loop
                local stage = dest .. "." .. uv.os_getpid() .. ".part"
                if p.code == 0 and uv.fs_copyfile(work .. "/padded.png", stage) and uv.fs_rename(stage, dest) then
                    finish({ path = dest, cols = cols, rows = rows })
                else
                    pcall(uv.fs_unlink, stage)
                    finish(nil, "cannot store the picture")
                end
            end)
        end)
    end

    --- Draw once; if the picture would be taller than the window, draw again at
    --- the narrower width the cap allows (the scene is vector, a second pass is
    --- cheaper than resampling a raster).
    local function first_pass()
        draw(job, job.target_px, out, function(w, h, reason)
            if not w then
                return finish(nil, reason)
            end
            local rows = math.ceil(h / job.cell_h)
            if cap_rows and rows > cap_rows and job.target_px > min_px then
                local target = math.max(min_px, math.floor(job.target_px * cap_rows / rows))
                return draw(job, target, out, function(w2, h2, reason2)
                    if not w2 then
                        return finish(nil, reason2)
                    end
                    store(w2, h2)
                end)
            end
            store(w, h)
        end)
    end

    first_pass()
end

--- Draw the scenes of `buf` now: the ones the cursor is in, or every scene when
--- `all` is set. Nothing is drawn without this call; a scene whose picture is
--- already cached is shown by the scan without it. Returns the number of scenes
--- handed to the render queue.
---@param buf number
---@param all? boolean
---@return number
function M.start(buf, all)
    if not queue or not vim.api.nvim_buf_is_valid(buf) then
        return 0
    end
    local blocks = M.blocks(buf)
    if #blocks == 0 then
        return 0
    end
    local row
    for _, win in ipairs(vim.fn.win_findbuf(buf)) do
        if win == vim.api.nvim_get_current_win() then
            row = vim.api.nvim_win_get_cursor(win)[1]
        end
    end
    local jobs = {}
    for _, b in ipairs(blocks) do
        local inside = row ~= nil and row >= b.first and row <= b.last
        if all or inside then
            local job = M.job(buf, b)
            if job and not M.lookup(job.stem) and not M.failed(job.stem) then
                job.explicit = true
                jobs[#jobs + 1] = job
            end
        end
    end
    if #jobs > 0 then
        queue:want(jobs)
    end
    return #jobs
end

--- Register `:ExcalidrawRender` (the scene under the cursor) and
--- `:ExcalidrawRender!` (every scene of the buffer). Called even when the
--- renderer is missing, so the command explains itself instead of not existing.
local function command()
    vim.api.nvim_create_user_command("ExcalidrawRender", function(opts)
        if not M.available() then
            vim.notify("excalidraw: no renderer on this machine (needs node)", vim.log.levels.WARN)
            return
        end
        local buf = vim.api.nvim_get_current_buf()
        if #M.blocks(buf) == 0 then
            vim.notify("excalidraw: no scene in this buffer", vim.log.levels.INFO)
            return
        end
        local queued = M.start(buf, opts.bang)
        if queued == 0 and not opts.bang then
            vim.notify("excalidraw: no scene under the cursor (use :ExcalidrawRender! for all)", vim.log.levels.INFO)
        end
    end, { bang = true, desc = "Render the Excalidraw scene under the cursor (bang: every scene)" })
end

--- Make snacks.image draw Excalidraw scenes. Call once, after the other
--- renderers (they share the same doc.find chain and inline managers).
function M.attach()
    command()
    if not M.available() then
        return
    end
    local doc = require("snacks.image.doc")
    if doc._sea_excalidraw then
        return
    end
    doc._sea_excalidraw = true
    queue = require("util.render_queue").new({
        run = run,
        wanted = wanted,
        cache = { dir = cache_dir, prefix = "ex", lookup = M.lookup },
    })
    hold.setup()
    util.conceal_block_lines()
    -- The scene's picture is handed to snacks as an "html" match (that is the
    -- type whose source rows conceal_block_lines hides); make sure its source is
    -- concealed even when util.html_block is not attached on this machine.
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
    vim.defer_fn(function()
        pcall(util.trim, cache_dir(), "ex-", 100)
    end, 5000)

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
            local ranges = {}
            for _, b in ipairs(blocks) do
                ranges[#ranges + 1] = { first = b.first, last = b.last }
            end
            hold.note(buf, ranges, opts, "excalidraw")
            if #blocks == 0 then
                return cb(matches)
            end
            local ret = matches
            local from, to = opts and opts.from, opts and opts.to
            pcall(vim.api.nvim_buf_clear_namespace, buf, ns_err, 0, -1)
            for _, b in ipairs(blocks) do
                if
                    -- the cursor is inside this scene in insert/visual mode, or was
                    -- when that mode ended: keep the source, not the picture
                    not hold.hidden(buf, b.first, b.last)
                    and not (from and to and (b.last < from or b.first > to))
                then
                    local job = M.job(buf, b)
                    -- a cached picture is shown; a scene is otherwise left as source
                    -- until `:ExcalidrawRender` asks for it
                    local hit = job and M.lookup(job.stem)
                    if hit then
                        lm.seed_info(hit.path)
                        ret[#ret + 1] = {
                            id = "excalidraw:" .. b.first,
                            lang = "excalidraw",
                            type = "html",
                            ext = "png",
                            src = hit.path,
                            range = { b.first, 0, b.last, b.last_len },
                            pos = { b.first, 0 },
                        }
                    else
                        local reason = job and M.failed(job.stem)
                        if reason then
                            pcall(vim.api.nvim_buf_set_extmark, buf, ns_err, b.first - 1, 0, {
                                virt_text = { { "  excalidraw: " .. reason, "DiagnosticWarn" } },
                                virt_text_pos = "eol",
                                hl_mode = "combine",
                            })
                        end
                    end
                end
            end
            cb(ret)
        end, opts)
    end

    local placement = require("snacks.image.placement")
    local state_fn = placement.state
    placement.state = function(self)
        local ret = state_fn(self)
        local path = self.img and self.img.src
        if type(path) ~= "string" or not path:find("/excalidraw/ex-", 1, true) then
            return ret
        end
        local cols, rows = path:match("%.hc(%d+)r(%d+)%.png$")
        -- No range: a hover float, not a picture anchored to text (see util/mermaid.lua).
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
