-- Small helpers shared by the picture renderers (util.latex_math, util.mermaid,
-- util.html_block): text-area measurements, colour mixing and cache trimming.
local M = {}

--- Cells of the text area a picture may use: the width of a window without its
--- sign/number columns, the smallest over the windows that show the buffer.
--- With `col` (a byte column in line `row`) a picture that starts there only gets the
--- rest of the row, measured in display cells (not bytes: CJK text is three bytes
--- per cell-pair).
---@param buf number
---@param wins number[]
---@param row? number 1-based line
---@param col? number byte column in that line
---@return number? room nil when no window shows the buffer
function M.room(buf, wins, row, col)
    local room
    for _, win in ipairs(wins or {}) do
        local info = vim.fn.getwininfo(win)[1]
        if info then
            local width = info.width - (info.textoff or 0)
            local cells = width
            if row and col and col > 0 then
                local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
                local offset = vim.fn.strdisplaywidth(line:sub(1, col))
                if vim.wo[win].wrap and offset >= width then
                    offset = offset % width -- the picture starts on a later screen row of a wrapped line
                end
                cells = width - offset
                if cells < 1 then
                    cells = width
                end
            end
            room = math.min(room or cells, cells)
        end
    end
    return room
end

--- Pixels of one terminal cell (kitty's answer, or a typical retina cell).
---@return number width, number height
function M.cell_size()
    local ok, size = pcall(function()
        return require("snacks").image.terminal.size()
    end)
    if ok and size and (size.cell_width or 0) > 0 and (size.cell_height or 0) > 0 then
        return size.cell_width, size.cell_height
    end
    return 16, 32
end

--- Whether the editor's pictures reach the graphics terminal through a relay that
--- drops a picture it cannot carry (a herdr pane: herdr holds the pane and draws
--- its pictures with the outer terminal itself).
---@return boolean
function M.relayed()
    return vim.env.HERDR_ENV ~= nil or vim.env.TERM_PROGRAM == "herdr"
end

--- Largest picture, in pixels, the terminal is known to show, or nil when it
--- takes any size. A picture is RGBA, 4 bytes a pixel. herdr passes one on in a
--- file of at most 16 MiB (4 M pixels) or inline in a frame of at most 32 MiB of
--- base64, and drops a picture that fits neither without a word — the page then
--- shows a blank gap instead of the picture.
---@return number?
function M.pixel_cap()
    if M.relayed() then
        return 4 * 1024 * 1024
    end
    return nil
end

--- Pixels of a PNG (width × height, from its IHDR chunk), or nil.
---@param path string
---@return number?
function M.png_pixels(path)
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
    return u32(17) * u32(21)
end

--- Whether a cached picture is larger than this terminal shows (see pixel_cap).
--- Pictures are shared by every terminal; only this check differs between them.
---@param path string
function M.too_big(path)
    local cap = M.pixel_cap()
    if not cap then
        return false
    end
    local px = M.png_pixels(path)
    return px ~= nil and px > cap
end

local indexes = {} -- dir .. "\0" .. prefix -> { time, names = { stem -> path } }
local RESCAN_MS = 1000

--- The cached picture `<dir>/<prefix>-<stem>.*.png`, or nil. The directory is listed
--- once and then answered from memory (a glob lists all of it for every stem: 4 ms
--- per lookup in a cache of 5000 formulas); a miss lists it again at most once a
--- second, so a picture another nvim made meanwhile is found. `fresh` lists it now.
---@param dir string
---@param prefix string
---@param stem string
---@param fresh? boolean
---@return string?
function M.cached(dir, prefix, stem, fresh)
    local uv = vim.uv or vim.loop
    local key = dir .. "\0" .. prefix
    local index = indexes[key]
    local now = uv.now()
    local function scan()
        local names, lead = {}, prefix .. "-"
        local handle = uv.fs_scandir(dir)
        while handle do
            local name = uv.fs_scandir_next(handle)
            if not name then
                break
            end
            if name:sub(1, #lead) == lead and name:sub(-4) == ".png" then
                names[name:match("^[^.]+", #lead + 1)] = dir .. "/" .. name
            end
        end
        index = { time = now, names = names }
        indexes[key] = index
    end
    if not index or fresh then
        scan()
    end
    local path = index.names[stem]
    if path and not uv.fs_stat(path) then
        index.names[stem], path = nil, nil -- trimmed by another nvim
    end
    if not path and not fresh and now - index.time >= RESCAN_MS then
        scan()
        path = index.names[stem]
    end
    return path
end

local oversized = {} -- path, size and mtime -> whether the file is over the cap

--- The stem of a picture that is only shrunk when it is larger than the terminal's
--- pixel cap (`plain`: made without the cap, `capped`: made under it). Under a cap
--- the plain picture is the same file whenever it fits, so it is reused.
---@param dir string
---@param prefix string
---@param plain string
---@param capped string
function M.fitting_stem(dir, prefix, plain, capped)
    if not M.pixel_cap() or plain == capped then
        return plain
    end
    local path = M.cached(dir, prefix, plain)
    local stat = path and (vim.uv or vim.loop).fs_stat(path)
    if stat then
        -- by file identity: a picture written again under the same name (a rename
        -- installs a new inode) is measured again
        local key = ("%s:%d:%d:%d:%d.%09d"):format(
            path,
            stat.dev,
            stat.ino,
            stat.size,
            stat.mtime.sec,
            stat.mtime.nsec or 0
        )
        if oversized[key] == nil then
            oversized[key] = M.too_big(path)
        end
        if not oversized[key] then
            return plain
        end
    end
    return capped
end

local LOCK_EX, LOCK_NB = 2, 4 -- the same on Linux and macOS
local locks = {} -- lock path -> fd, the claims of this nvim
local flock -- ffi.C.flock, or false where there is none

local function lock_path(dir, prefix, stem)
    return ("%s/.locks/%s-%s"):format(dir, prefix, stem)
end

--- Claim the rendering of one picture across nvim processes: true when this nvim
--- may render it, false while another nvim is rendering it (its picture shows up in
--- the cache soon; ask `cached` again later). The claim is a kernel lock (flock) on
--- a file in `<dir>/.locks`: it ends with its process, so a crashed nvim leaves no
--- claim behind. Without flock every claim succeeds (a picture is installed by a
--- rename, so a second render is only wasted work).
---@param dir string
---@param prefix string
---@param stem string
---@return boolean
function M.claim(dir, prefix, stem)
    if flock == nil then
        flock = false
        local ok, ffi = pcall(require, "ffi")
        if ok then
            pcall(ffi.cdef, "int flock(int fd, int operation);") -- fails when already declared
            local found, fn = pcall(function()
                return ffi.C.flock
            end)
            if found then
                flock = fn
            end
        end
    end
    local path = lock_path(dir, prefix, stem)
    if not flock or locks[path] then
        return true
    end
    local uv = vim.uv or vim.loop
    for _ = 1, 3 do
        local fd = uv.fs_open(path, "a", 420)
        if not fd then
            vim.fn.mkdir(dir .. "/.locks", "p")
            fd = uv.fs_open(path, "a", 420)
            if not fd then
                return true
            end
        end
        if flock(fd, LOCK_EX + LOCK_NB) ~= 0 then
            uv.fs_close(fd)
            return false
        end
        -- The owner before may have removed the file after it was opened here: the
        -- lock is then on a file nobody else can find. Open the path again.
        local mine, now = uv.fs_fstat(fd), uv.fs_stat(path)
        if mine and now and mine.ino == now.ino and mine.dev == now.dev then
            locks[path] = fd
            return true
        end
        uv.fs_close(fd)
    end
    return false
end

--- Give up a claim made by `claim`.
function M.release(dir, prefix, stem)
    local path = lock_path(dir, prefix, stem)
    local fd = locks[path]
    if fd then
        locks[path] = nil
        local uv = vim.uv or vim.loop
        -- removed while still held: a waiter that opened it finds the file gone
        pcall(uv.fs_unlink, path)
        uv.fs_close(fd)
    end
end

--- Mix two 0xRRGGBB colours: t = 0 gives `a`, t = 1 gives `b`. Returns "#rrggbb".
---@param a number
---@param b number
---@param t number
function M.blend(a, b, t)
    local out = 0
    for shift = 16, 0, -8 do
        local ca = math.floor(a / 2 ^ shift) % 256
        local cb = math.floor(b / 2 ^ shift) % 256
        out = out * 256 + math.floor(ca + (cb - ca) * t + 0.5)
    end
    return ("#%06x"):format(out)
end

--- Delete the least recently used files `<dir>/<prefix>*` until they take at most
--- `max_mb` megabytes. A deleted picture is rendered again the next time it is needed.
---@param dir string
---@param prefix string
---@param max_mb number
function M.trim(dir, prefix, max_mb)
    local uv = vim.uv or vim.loop
    local files, total = {}, 0
    for _, path in ipairs(vim.fn.glob(dir .. "/" .. prefix .. "*", false, true)) do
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

--- Mark a cached file as used now, so `trim` keeps it.
---@param path string
function M.touch(path)
    local now = os.time()
    pcall((vim.uv or vim.loop).fs_utime, path, now, now)
end

local MiB = 1024 * 1024

--- Terminal memory for picture data, per nvim, counted as decoded RGBA (what kitty
--- and herdr each hold for a picture). Up to `high` nothing is freed. Above it the
--- pictures that are not on screen are freed, the longest unseen first, until `low`
--- is reached. A freed picture shows its source until a scan places it again (and
--- uploads it then), never a blank: its placements are closed with the data. When
--- the pictures placed around the windows (M.margin) alone overflow `high`, the
--- margin is halved until they fit, and widened again when there is room. A
--- picture on screen is never freed, so a screen full of large pictures may hold
--- more than `high` (a 200×48 screen of 17×40 cells is 26 MiB of pixels).
--- kitty keeps 320 MB per window, shared by every herdr pane in it, and when it is
--- full it evicts pictures that are on screen (they then draw nothing): the default
--- `high` leaves room for three nvims with pictures at once. Tunable from
--- lua/core/local.lua:
---   require("util.image_util").budget = { low = 32 * 1024 * 1024, high = 64 * 1024 * 1024 }
M.budget = { low = 48 * MiB, high = 96 * MiB }

--- Lines above and below each window whose pictures stay placed, so scrolling back
--- only draws them again; further away they are closed (their data is left to the
--- budget). The scan of a window covers this margin too, so pictures are made, and
--- uploaded while the budget has room, before they scroll in.
M.margin = 100

--- Whether placements ask the terminal for errors (`q=1`), so a picture it evicted
--- on its own is noticed and uploaded again (see `lost`, `check_screen`). nil: only
--- where it was checked that the error reply reaches nvim as a TermResponse and is
--- not typed into the buffer, kitty itself and a herdr pane (not through tmux). Set
--- true or false in lua/core/local.lua to decide for another terminal.
M.verify = nil

--- The last 20 error replies of the terminal other than ENOENT, newest first.
M.graphics_errors = {}

function M.verifying()
    if M.verify ~= nil then
        return M.verify
    end
    if vim.env.TMUX then
        return false
    end
    if M.relayed() then
        return true
    end
    -- Read what snacks found, never ask for it: terminal.env() keeps its first answer,
    -- and called before the terminal answered snacks' query it would keep an empty
    -- one (no pictures for the whole session). Not known yet: no.
    local env = require("snacks.image.terminal")._env
    return type(env) == "table" and (env.name or ""):lower():find("kitty", 1, true) ~= nil
end

--- How long after the editor loses focus every picture's data is freed in the
--- terminal (the cached files stay). Focus brings them back.
M.blur_free_ms = 60 * 60 * 1000

local tracked = {} -- snacks.Image -> true: pictures whose data is in the terminal
local used = 0 -- bytes of the tracked pictures
local registry = setmetatable({}, { __mode = "k" }) -- every snacks placement, for place_all
local managers = {} -- buf -> snacks.image.inline
local refresh -- defined below; set_margin schedules it
local shrunk -- the margin while the budget has narrowed it (nil: M.margin)
local shrunk_for -- the buffer that was current when it was narrowed
local probe -- { view, good, bad }: margins that fit / overflowed while the windows stand still
local budget_timer
local schedule_budget -- defined below

--- Lines of margin in use: M.margin, or less while the budget has narrowed it.
local function margin()
    return shrunk and math.min(shrunk, M.margin) or M.margin
end

--- What the windows of the current tab show, as one string (changes when any scrolls).
local function view_key()
    local parts = {}
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        local info = vim.fn.getwininfo(win)[1]
        if info then
            -- the height, not botline: concealed lines move botline without a scroll; the
            -- changedtick: an edit or a new picture changes what a margin holds
            local tick = vim.api.nvim_buf_is_valid(info.bufnr) and vim.api.nvim_buf_get_changedtick(info.bufnr) or 0
            parts[#parts + 1] = ("%d:%d:%d:%d"):format(info.bufnr, info.topline, info.height, tick)
        end
    end
    return table.concat(parts, ",")
end

--- Set the margin, and drop the scans that are still parsing with the old one: they
--- would place pictures the new margin leaves out (or miss what it takes in). The
--- displayed buffers are scanned again with the new margin.
local function set_margin(m)
    if m ~= nil and m >= M.margin then
        m = nil
    end
    if m == shrunk then
        return
    end
    shrunk = m
    if not m then
        shrunk_for = nil
    end
    for _, manager in pairs(managers) do
        manager._sea_gen = (manager._sea_gen or 0) + 1
    end
    vim.schedule(refresh)
end

--- The lines the windows of the current tab show, by buffer: { [buf] = { {top, bot}, ... } }.
local function screen()
    local ret = {}
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        local info = vim.fn.getwininfo(win)[1]
        if info then
            ret[info.bufnr] = ret[info.bufnr] or {}
            table.insert(ret[info.bufnr], { info.topline, info.botline })
        end
    end
    return ret
end

--- First and last buffer line of a placement.
local function lines_of(p)
    local first = p.opts and p.opts.pos and p.opts.pos[1] or 1
    local last = p.opts and p.opts.range and p.opts.range[3] or first
    return first, last
end

--- Whether a placement is drawn now: on a line a window of the current tab shows,
--- or (a picture in a float, which is not inline) whenever its buffer is shown.
local function on_screen(p, view)
    if p.closed or not p.buf or not view[p.buf] then
        return false
    end
    if not (p.opts and p.opts.inline) then
        return true
    end
    local first, last = lines_of(p)
    for _, r in ipairs(view[p.buf]) do
        if last >= r[1] - 1 and first <= r[2] then
            return true
        end
    end
    return false
end

--- Decoded size of a picture, from its file (4 bytes a pixel).
local function bytes(img)
    if not img._sea_bytes then
        img._sea_bytes = (img.file and M.png_pixels(img.file) or 0) * 4
    end
    return img._sea_bytes
end

local function track(img)
    if not tracked[img] then
        tracked[img] = true
        used = used + bytes(img)
    end
    img._sea_seen = img._sea_seen or 0 -- uploaded ahead, never looked at yet
    schedule_budget()
end

local function untrack(img)
    if tracked[img] then
        tracked[img] = nil
        used = used - bytes(img)
    end
end

--- Free a picture's data in the terminal. Its inline placements are closed with it,
--- so the source shows where it was and the next scan that covers it places it again
--- (uploading the data then); never a conceal over pixels that are gone. A placement
--- of a float forgets its state instead, so its next update uploads the data first.
local function free(img)
    untrack(img)
    if img.sent then
        require("snacks.image.terminal").request({ a = "d", d = "I", i = img.id })
        img.sent = false
    end
    for _, p in ipairs(vim.tbl_values(img.placements or {})) do
        if p.opts and p.opts.inline then
            local manager = managers[p.buf]
            if manager and manager.imgs then
                manager.imgs[p.id] = nil
            end
            pcall(p.close, p)
        else
            p._state = nil
        end
    end
end

local CHECK_MS = 2000 -- a picture on screen is checked at most this often
local CHECK_EVERY_MS = 10 * 1000 -- and at least this often while it stays there

--- Place the pictures on screen again, with errors reported (see `lost`): a picture
--- the terminal evicted on its own is then answered with ENOENT and uploaded again.
--- A placement of a picture the terminal has changes nothing. Placeholder pictures
--- only (a direct placement would be drawn a second time).
local function check_screen()
    local terminal = require("snacks.image.terminal")
    if not M.verifying() or not terminal.env().placeholders then
        return
    end
    local view = screen()
    local now = (vim.uv or vim.loop).now()
    for img in pairs(tracked) do
        if img.sent then
            for _, p in pairs(img.placements or {}) do
                local state = p._state
                if
                    state
                    and state.loc
                    and not p.hidden
                    and now - (p._sea_checked or 0) >= CHECK_MS
                    and on_screen(p, view)
                then
                    p._sea_checked = now
                    terminal.request({
                        a = "p",
                        U = 1,
                        i = img.id,
                        p = p.id,
                        C = 1,
                        c = state.loc.width,
                        r = state.loc.height,
                    })
                end
            end
        end
    end
end

--- Run the scan of every displayed buffer again.
function refresh()
    for buf, manager in pairs(managers) do
        if not vim.api.nvim_buf_is_valid(buf) then
            managers[buf] = nil
        elseif #vim.fn.win_findbuf(buf) > 0 then
            pcall(manager.update, manager)
        end
    end
end

local sweep_timer

--- After the terminal reported a lost picture it has likely evicted others too, and
--- it does not say which. A picture that is not on screen is freed here as well: its
--- inline placements close (the source shows) and the scan that brings it back places
--- it and uploads it. Pictures on screen are checked by check_screen at once.
local function schedule_sweep()
    local uv = vim.uv or vim.loop
    sweep_timer = sweep_timer or uv.new_timer()
    sweep_timer:stop()
    sweep_timer:start(
        100,
        0,
        vim.schedule_wrap(function()
            local view = screen()
            for img in pairs(tracked) do
                local seen = false
                for _, p in pairs(img.placements or {}) do
                    if on_screen(p, view) then
                        seen = true
                        break
                    end
                end
                if not seen then
                    pcall(free, img)
                end
            end
            -- the pictures on screen too, now rather than at the next 10 s check
            pcall(check_screen)
        end)
    )
end

local LOST_RETRIES = 3 -- uploads again of a picture the terminal lost, per minute
local LOST_WINDOW_MS = 60 * 1000
local losses = setmetatable({}, { __mode = "k" }) -- snacks.Image -> { count, since }

-- Upload markers. A query (`a=q`) with an id of its own is sent right after every
-- upload, before any placement of the new data; the terminal answers every request
-- in order (checked in a herdr pane: an ENOENT sent between two queries arrives
-- between their two OKs). An ENOENT that arrives before the marker's OK answers a
-- placement sent before that upload: it is stale. A marker that is never answered
-- stops counting after MARKER_MS.
-- Marker ids are above every snacks image id (24 bits). Each nvim takes a block of
-- its own (from its pid), and only the markers it has pending count: a reply to
-- another nvim's marker is ignored.
local MARKER_BASE = 0xF0000000 + (vim.fn.getpid() % 0x1000) * 0x10000
local MARKER_MS = 5000
local marker_seq = 0
local markers = {} -- marker id -> { img, at }

--- Forget the markers the terminal never answered (a terminal that drops query
--- replies, or a UI that went away): after MARKER_MS they no longer count.
local function prune_markers()
    local now = (vim.uv or vim.loop).now()
    for id, m in pairs(markers) do
        if now - m.at >= MARKER_MS then
            markers[id] = nil
            if m.img._sea_marker == id then
                m.img._sea_marker = nil
            end
        end
    end
end

--- Send a marker for an upload of `img` (see above).
local function mark(img)
    prune_markers()
    marker_seq = (marker_seq + 1) % 0x10000
    local id = MARKER_BASE + marker_seq
    markers[id] = { img = img, at = (vim.uv or vim.loop).now() }
    img._sea_marker = id
    require("snacks.image.terminal").request({ a = "q", i = id, s = 1, v = 1, t = "d", f = 24, q = false, data = "AAAA" })
end

--- Whether an ENOENT for `img` arriving now answers a placement sent before its last
--- upload. Asked when the reply arrives, in the order of the replies: a marker OK
--- that comes right after it must not change the answer before `lost` runs.
local function stale(img)
    local m = img._sea_marker and markers[img._sea_marker]
    return m ~= nil and (vim.uv or vim.loop).now() - m.at < MARKER_MS
end

--- The terminal answered a marker. False for an id that is not a pending marker of
--- this nvim.
local function marked(id)
    local m = markers[id]
    if not m then
        return false
    end
    markers[id] = nil
    if m.img._sea_marker == id then
        m.img._sea_marker = nil
    end
    return true
end

--- The terminal answered a placement with ENOENT: it no longer has the picture
--- (evicted on its own). Upload it again and place it again; a picture lost more
--- than LOST_RETRIES times within a minute shows its source instead, and is tried
--- again after that minute.
---
--- Replies say nothing about which upload they were about. One that comes before the
--- marker of the picture's last upload is answered (see `mark`) answers a placement
--- of the data before it, and is ignored; so every upload counts at most one loss, and
--- a picture that was uploaded again is not given up for the answers to its old
--- placements, while a placement of the new data that fails is noticed at once.
---@param img snacks.Image the picture, as it was when the reply arrived
---@param upload number its upload count then: a newer upload makes the reply old news
local function lost(img, upload)
    if not tracked[img] or img._sea_gave_up or img._sea_upload ~= upload then
        return -- freed or uploaded again meanwhile (the next placement uploads it), or given up
    end
    local now = (vim.uv or vim.loop).now()
    local loss = losses[img]
    if not loss or now - loss.since > LOST_WINDOW_MS then
        loss = { count = 0, since = now }
        losses[img] = loss
    end
    loss.count = loss.count + 1
    schedule_sweep()
    if loss.count <= LOST_RETRIES then
        untrack(img)
        img.sent = false
        for _, p in ipairs(vim.tbl_values(img.placements or {})) do
            p._state = nil
            pcall(p.update, p) -- uploads it first: `sent` is false
        end
        return
    end
    -- Give up for now. An inline placement is closed: its source shows, and the scans
    -- create no placement while the picture is not ready. A float or a picture buffer
    -- (no source to show) is hidden while the picture is still ready, drawn at once
    -- (the instance's update is debounced), and shown again after the minute.
    img._sea_gave_up = true
    local placement = require("snacks.image.placement")
    local hidden = {}
    for _, p in ipairs(vim.tbl_values(img.placements or {})) do
        if p.opts and p.opts.inline then
            local manager = managers[p.buf]
            if manager and manager.imgs then
                manager.imgs[p.id] = nil
            end
            pcall(p.close, p)
        elseif not p.closed and not p.hidden then
            p.hidden = true
            p._state = nil
            pcall(placement.update, p)
            hidden[#hidden + 1] = p
        end
    end
    untrack(img)
    img.sent = false
    img.ready = function()
        return false
    end
    vim.defer_fn(function()
        img.ready = nil -- the method of snacks.Image again
        img._sea_gave_up = nil
        losses[img] = nil
        for _, p in ipairs(hidden) do
            if not p.closed and p.hidden then
                p._state = nil
                pcall(p.show, p) -- uploads it first: `sent` is false
            end
        end
        refresh()
    end, LOST_WINDOW_MS)
end

--- Close the placements of displayed buffers that are further than the margin from
--- every window of their buffer. snacks only closes what a scan of the window's own
--- lines did not match, so a picture scrolled far away kept its placement for as
--- long as the buffer was shown. Also drops the extmark index entries of closed
--- placements: their extmarks are gone, so snacks' lazy cleanup never meets them.
local function prune()
    local m = margin()
    for buf, manager in pairs(managers) do
        if not vim.api.nvim_buf_is_valid(buf) then
            managers[buf] = nil
        else
            local ranges = {}
            for _, win in ipairs(vim.fn.win_findbuf(buf)) do
                local info = vim.fn.getwininfo(win)[1]
                if info then
                    ranges[#ranges + 1] = { info.topline - 1 - m, info.botline + m }
                end
            end
            -- a buffer no window shows keeps its placements: they only hide, and
            -- showing it again draws them without a scan
            if #ranges > 0 then
                for id, p in pairs(manager.imgs or {}) do
                    local first, last = lines_of(p)
                    local near = false
                    for _, r in ipairs(ranges) do
                        if last >= r[1] and first <= r[2] then
                            near = true
                            break
                        end
                    end
                    if not near then
                        manager.imgs[id] = nil
                        pcall(p.close, p)
                    end
                end
            end
            for eid, p in pairs(manager.idx or {}) do
                if p.closed then
                    manager.idx[eid] = nil
                end
            end
        end
    end
end

local function run_budget()
    prune()
    check_screen()
    local view = screen()
    -- `far`: no placement in a window of this tab (pruned, another tab, a hidden
    -- buffer), freed the longest unseen first. `near`: placed in the margin of a
    -- window but not on screen, given up only by narrowing the margin.
    local far, near = {}, 0
    for img in pairs(tracked) do
        if not img.sent then
            untrack(img)
        else
            local placed, seen = false, false
            for _, p in pairs(img.placements or {}) do
                if not p.closed and p.buf and view[p.buf] then
                    placed = true
                    seen = seen or on_screen(p, view)
                end
            end
            if not placed then
                far[#far + 1] = img
            elseif not seen then
                near = near + bytes(img)
            end
        end
    end
    local high = M.budget.high
    local low = math.min(M.budget.low, high)
    if used > high then
        table.sort(far, function(a, b)
            return (a._sea_seen or 0) < (b._sea_seen or 0)
        end)
        for _, img in ipairs(far) do
            if used <= low then
                break
            end
            free(img)
        end
        -- What is left is on screen or around it: the margin holds more than the
        -- budget. Narrow it; the next run prunes to it and frees what left it. The
        -- margin that overflowed is remembered for this view, so a page that stands
        -- still does not widen into the same overflow again.
        local m = margin()
        if used > high and near > 0 and m > 0 then
            local key = view_key()
            if not probe or probe.view ~= key then
                probe = { view = key, good = 0 }
            end
            if probe.good >= m then
                probe.good = 0 -- it fit before, not now (a picture finished meanwhile)
            end
            probe.bad = math.min(probe.bad or math.huge, m)
            shrunk_for = vim.api.nvim_get_current_buf()
            -- strictly narrower every time, so this ends at 0 at the latest
            set_margin(math.min(m - 1, math.floor((probe.good + m) / 2)))
            schedule_budget()
        end
    elseif shrunk and used + near <= low then
        -- Room again. Without a probe (the windows moved) widen step by step. While
        -- they stand still, search between the largest margin that fit and the
        -- smallest that overflowed, and stop once the step left is not worth another
        -- round of uploads and frees.
        local m = margin()
        if probe and probe.view ~= view_key() then
            probe = nil
        end
        local wider
        if probe then
            probe.good = math.max(probe.good, m)
            local bad = probe.bad
            if bad - probe.good > math.max(2, math.floor(bad / 8)) then
                wider = math.floor((probe.good + bad) / 2)
            end
        else
            wider = math.max(1, m * 2)
        end
        if wider and wider > m then
            set_margin(wider)
        end
    end
end

schedule_budget = function()
    local uv = vim.uv or vim.loop
    budget_timer = budget_timer or uv.new_timer()
    budget_timer:stop()
    budget_timer:start(
        used > M.budget.high and 0 or 200, -- over budget: free now, not after the burst
        0,
        vim.schedule_wrap(function()
            local ok, err = pcall(run_budget)
            if not ok and not M._budget_warned then
                M._budget_warned = true
                vim.notify("image_util: picture memory budget failed: " .. tostring(err), vim.log.levels.WARN)
            end
        end)
    )
end

--- Picture memory of this nvim: { pictures, bytes, on_screen, low, high, margin }.
--- For checking the budget by hand: `:lua =require("util.image_util").memory()`.
function M.memory()
    local view = screen()
    local ret =
        { pictures = 0, bytes = used, on_screen = 0, low = M.budget.low, high = M.budget.high, margin = margin() }
    for img in pairs(tracked) do
        ret.pictures = ret.pictures + 1
        for _, p in pairs(img.placements or {}) do
            if on_screen(p, view) then
                ret.on_screen = ret.on_screen + bytes(img)
                break
            end
        end
    end
    return ret
end

--- Free the data of every uploaded picture in the terminal (their inline pictures
--- show the source until `place_all`).
function M.free_all()
    for img in pairs(tracked) do
        free(img)
    end
end

--- Draw every picture again: scan the displayed buffers (which places and uploads
--- what they show) and update the other open placements (floats).
function M.place_all()
    refresh()
    for p in pairs(registry) do
        if not p.closed then
            p._state = nil -- or update() sees nothing changed
            pcall(p.update, p)
        end
    end
end

--- Keep a picture's terminal state consistent with its placements. One picture is
--- either fully drawn — its data in the terminal, its placement on the cells, its
--- source concealed — or fully the source text; never a conceal over pixels that
--- are gone. Apply once per session, before any Markdown buffer is attached.
---
--- Two gaps in snacks (as of the pinned version) break that contract:
---
--- 1. `Image:del` deletes the terminal's copy of the data with the last placement
---    but keeps `sent`, so the placement a later scan creates from the cached
---    `Image` object only sends `a=p` and never the data: the source stays hidden
---    over a picture the terminal no longer has — the formula that "turned blank
---    after scrolling". It also passes the array index of a placement as its id
---    (`p = id` under `ipairs`), so a placement closed while others remain is
---    never removed from the screen. The method is replaced with a corrected one:
---    each placement is deleted by its own id, and the data is left to the budget
---    (M.budget), which clears `sent` whenever it frees the data, so the next
---    placement uploads it again.
---
--- 2. `inline:update` asks `doc.find_visible` for the matches of the windows as
---    they were before its asynchronous parse, then compares them with what is on
---    screen as it is in the callback. A scroll in between (several `WinScrolled`
---    bursts are debounced into one update) makes it close placements that are on
---    screen: the source flashes, the picture is built again — the flicker while
---    scrolling — and closing the last placement of an image also deleted its
---    data (see 1). The viewport of the scan is captured once and used for both
---    sides, so a placement is only closed when the scan that covers its lines
---    did not ask for it.
function M.fix_lifecycle()
    local placement = require("snacks.image.placement")
    if placement._sea_lifecycle then
        return
    end
    placement._sea_lifecycle = true

    local terminal = require("snacks.image.terminal")
    local image = require("snacks.image.image")
    image.del = function(self, pid)
        for _, p in ipairs(pid and { pid } or vim.tbl_keys(self.placements)) do
            local item = self.placements[p]
            if item then
                terminal.request({ a = "d", d = "i", i = self.id, p = p })
                self.placements[p] = nil
                if not (item.opts and item.opts.inline) then
                    self._sea_seen = (vim.uv or vim.loop).now() -- a float was looked at
                end
            end
        end
        if not next(self.placements) then
            -- The data stays in the terminal (`sent` too), so scrolling back only
            -- places the picture again; the budget frees it when memory runs short.
            schedule_budget()
        end
    end

    -- Account for every upload, and keep snacks' own 200 MB LRU out of the way: it
    -- skips a picture without a size, and when it does act it only forgets `sent`,
    -- leaving the terminal's copy behind and the next placement uploading a second.
    local on_send = image.on_send
    image.on_send = function(self)
        self.fsize = 0
        self._sea_upload = (self._sea_upload or 0) + 1 -- see `lost`
        if M.verifying() then
            mark(self) -- before snacks places the new data (see `lost`)
        end
        track(self)
        return on_send(self)
    end

    -- The terminal can lose a picture this nvim still counts as sent: kitty and herdr
    -- evict on their own past their quota (shared with other nvims), and they evict
    -- pictures on screen. snacks then only sends `a=p` and conceals the source over
    -- cells that draw nothing. Placements ask for errors (`q=1`, no OK replies): the
    -- terminal answers a placement of a missing picture with ENOENT (kitty, and a
    -- herdr pane for what the pane lost; a picture the herdr pane still has but the
    -- outer kitty evicted is not reported to nvim), and the picture is uploaded
    -- again, at most LOST_RETRIES times a minute; after that its source is shown
    -- instead. A picture that stays on screen gets no new placement from snacks, so
    -- check_screen places it again now and then.
    local request = terminal.request
    terminal.request = function(opts)
        if opts.a == "p" and opts.U == 1 and opts.q == nil and M.verifying() then
            opts.q = 1
        end
        return request(opts)
    end
    vim.api.nvim_create_autocmd("TermResponse", {
        group = vim.api.nvim_create_augroup("sea.image.lost", { clear = true }),
        callback = function(ev)
            local seq = type(ev.data) == "table" and ev.data.sequence or ""
            local head, msg = seq:match("^\27_G([^;]*);(.*)$")
            if not head or not M.verifying() then
                return -- not a graphics reply, or this nvim asked for none: someone else's
            end
            local keys = {} -- any order of the control keys
            for k, v in head:gmatch("(%a)=(%d+)") do
                keys[k] = tonumber(v)
            end
            msg = msg:gsub("\27\\$", "")
            if keys.i and keys.i >= 0xF0000000 then
                marked(keys.i) -- a marker (its OK, or an error where queries fail), maybe another nvim's
            elseif msg:sub(1, 6) == "ENOENT" and keys.i then
                -- Judged now, in the order of the replies: by the time a scheduled
                -- callback runs, the marker OK behind this reply may have arrived.
                local img
                for candidate in pairs(tracked) do
                    if candidate.id == keys.i then
                        img = candidate
                        break
                    end
                end
                if img and not stale(img) then
                    local upload = img._sea_upload
                    vim.schedule(function()
                        pcall(lost, img, upload)
                    end)
                end
            elseif msg ~= "OK" then
                -- for diagnosis: `:lua =require("util.image_util").graphics_errors`
                table.insert(M.graphics_errors, 1, ("%s %s"):format(os.date("%H:%M:%S"), seq:sub(2, 200)))
                M.graphics_errors[21] = nil
            end
        end,
    })

    local new_placement = placement.new
    placement.new = function(...)
        local p = new_placement(...)
        registry[p] = true
        return p
    end

    local inline = require("snacks.image.inline")
    local doc = require("snacks.image.doc")
    local new = inline.new
    inline.new = function(buf)
        local manager = new(buf)
        managers[buf] = manager
        return manager
    end

    local function view_of(buf)
        local view = {}
        for _, win in ipairs(vim.fn.win_findbuf(buf)) do
            local info = vim.fn.getwininfo(win)[1]
            if info then
                local m = margin()
                view[#view + 1] = { math.max(info.topline - 1 - m, 1), info.botline + m }
            end
        end
        return view
    end

    -- Every scan holds its own viewport and a generation: inline:update compares
    -- the matches of its scan with the placements in the same viewport, and a scan
    -- that a newer one overtook is dropped (it would close what the newer one
    -- placed, or place again what the budget pruned).
    local update = inline.update
    inline.update = function(self)
        self._sea_gen = (self._sea_gen or 0) + 1
        self._sea_next = { gen = self._sea_gen, view = view_of(self.buf) }
        -- the budget frees the longest unseen pictures first: on screen counts as seen
        local now = (vim.uv or vim.loop).now()
        for _, win in ipairs(vim.fn.win_findbuf(self.buf)) do
            local info = vim.fn.getwininfo(win)[1]
            if info then
                for _, p in pairs(self:get(math.max(info.topline - 1, 1), info.botline)) do
                    p.img._sea_seen = now
                end
            end
        end
        schedule_budget() -- prunes what scrolled out of the margin
        return update(self)
    end

    local visible = inline.visible
    inline.visible = function(self)
        local view = self._sea_view
        if not view then
            return visible(self)
        end
        local ret = {}
        for _, range in ipairs(view) do
            for id, p in pairs(self:get(range[1], range[2])) do
                ret[id] = p
            end
        end
        return ret
    end

    -- the scan covers the margin too: what it does not match there is closed
    doc.find_visible = function(buf, cb)
        local manager = managers[buf]
        local scan = manager and manager._sea_next
        if manager then
            manager._sea_next = nil
        end
        local view = scan and scan.view or view_of(buf)
        local found, count = {}, #view
        local function done()
            if manager and scan and manager._sea_gen ~= scan.gen then
                return -- overtaken: the newer scan decides
            end
            if not cb then
                return
            end
            if manager then
                manager._sea_view = view
            end
            local ok, err = pcall(cb, vim.tbl_values(found))
            if manager then
                manager._sea_view = nil
            end
            if not ok then
                error(err, 0)
            end
        end
        if count == 0 then
            return done()
        end
        for _, range in ipairs(view) do
            doc.find(buf, function(matches)
                for _, m in ipairs(matches) do
                    found[m.id] = m
                end
                count = count - 1
                if count == 0 then
                    done()
                end
            end, { from = range[1], to = range[2] })
        end
    end

    local group = vim.api.nvim_create_augroup("sea.image.budget", { clear = true })
    -- another nvim (a herdr pane shares the outer kitty's quota) can make the
    -- terminal evict a picture this one shows while nothing happens here
    local uv = vim.uv or vim.loop
    local check_timer = uv.new_timer()
    check_timer:start(
        CHECK_EVERY_MS,
        CHECK_EVERY_MS,
        vim.schedule_wrap(function()
            prune_markers()
            if next(tracked) then
                pcall(check_screen)
            end
        end)
    )
    -- another document: the full margin again (the budget narrows it if needed);
    -- not for a float or a split of the same one
    vim.api.nvim_create_autocmd("BufWinEnter", {
        group = group,
        callback = function(ev)
            if shrunk and ev.buf ~= shrunk_for and managers[ev.buf] then
                probe = nil
                set_margin(nil)
            end
        end,
    })
    -- pictures of another tab may have been freed: the scans upload what is on screen
    vim.api.nvim_create_autocmd("TabEnter", {
        group = group,
        callback = function()
            vim.schedule(refresh)
        end,
    })
    -- Pictures whose last placement is gone keep their data in the terminal (see
    -- image.del); free all of it when nvim leaves, or the terminal keeps it.
    vim.api.nvim_create_autocmd("VimLeavePre", {
        group = group,
        callback = function()
            check_timer:stop()
            pcall(M.free_all)
        end,
    })

    M.free_on_blur()
end

--- After the editor has been out of focus for `M.blur_free_ms`, free all picture
--- data in the terminal; on focus put it back. Once per session.
function M.free_on_blur()
    if M._blur then
        return
    end
    local uv = vim.uv or vim.loop
    local timer = uv.new_timer()
    local freed, gen = false, 0
    M._blur = timer
    local group = vim.api.nvim_create_augroup("sea.image.blur", { clear = true })
    vim.api.nvim_create_autocmd("FocusLost", {
        group = group,
        callback = function()
            gen = gen + 1
            local mine = gen
            timer:stop()
            timer:start(
                M.blur_free_ms,
                0,
                vim.schedule_wrap(function()
                    -- the callback may already be queued when focus comes back
                    if mine ~= gen then
                        return
                    end
                    freed = true
                    M.free_all()
                end)
            )
        end,
    })
    vim.api.nvim_create_autocmd("FocusGained", {
        group = group,
        callback = function()
            gen = gen + 1
            timer:stop()
            if freed then
                freed = false
                M.place_all()
            end
        end,
    })
end

--- A multi-line block (mermaid diagram, HTML card) whose source lines are too long to
--- be overlaid by the picture is drawn below its first line, and snacks only hides the
--- text of the lines, leaving one blank row per source line under the picture. Hide
--- those lines altogether (the first line stays, so the cursor can still enter the
--- block, which reveals its source). Needs `conceal_lines` (Neovim 0.11.4+); older
--- versions keep the blank rows. Once per session.
function M.conceal_block_lines()
    if vim.fn.has("nvim-0.11.4") ~= 1 then
        return
    end
    local placement = require("snacks.image.placement")
    if placement._sea_block_lines then
        return
    end
    placement._sea_block_lines = true
    local render = placement._render
    placement._render = function(self, extmarks)
        local kind = self.opts.type
        local e = extmarks[1]
        if self.hidden then
            -- A hidden picture must reveal the whole source. snacks clears
            -- `virt_text` and `conceal` but not `conceal_lines`, the mark that
            -- hides the rows a block picture shorter than its source leaves under
            -- it (render_grid adds it) — those rows then stay blank.
            for _, mark in ipairs(extmarks) do
                mark.conceal_lines = nil
            end
        elseif
            (kind == "chart" or kind == "html")
            and #extmarks == 1
            and e.virt_lines
            and e.conceal ~= nil
            and e.end_row
            and e.end_row > e.row
        then
            extmarks[2] = { row = e.row + 1, col = 0, end_row = e.end_row, conceal_lines = "", virt_text_hide = false }
        end
        return render(self, extmarks)
    end
end

--- Place a picture again. Called shortly after it appeared, and after the window
--- changed size.
---
--- A placement is a Kitty graphics command (`a=p`) plus a grid of placeholder cells in
--- the text. Terminals that relay the graphics of a pane (multiplexers) learn about
--- the picture's data and its placement separately, and a frame drawn in between shows
--- the concealed source as blank space that nothing repaints later; selecting the
--- text (which hides and shows the picture) was the only way to bring it back. Placing
--- again once things have settled costs one small command per picture and does
--- nothing visible where the first placement worked.
---
--- A relay that re-emits graphics (a terminal manager, whose pane is a plain
--- `xterm-256color` and not the graphics terminal itself) keeps a cache of what it has
--- already sent. herdr replays every placement on each graphics encode
--- (`request_placement_replay` in its client shell), so re-sending the placement is
--- enough there. What it does *not* re-send is image data: a picture's pixels are
--- deduped by their signature, so an upload the client makes again (after the picture
--- scrolled out and its data could be reclaimed by the terminal) is dropped and the
--- picture stays blank; that side is herdr's (a client re-upload for an image with no
--- placement must be forwarded). A relay whose replay is unknown still gets the
--- hide/show dance, because for it seeing the picture disappear is the only way to
--- rebuild the placement; hiding a picture *is* a frame without it on screen, so it is
--- never done where a re-sent placement is enough.
---
--- The same replay runs after `VimResized`: a font zoom or a window resize moves every
--- placeholder cell, and some hosts drop the placements that were drawn on the old
--- grid. It waits for the resizing to quiet down, because a resize arrives as a burst.
---@param delay? number ms after the last new placement
function M.replay_new_placements(delay)
    local placement = require("snacks.image.placement")
    if placement._sea_replay then
        return
    end
    placement._sea_replay = true
    local program = (vim.env.TERM_PROGRAM or ""):lower()
    local relay = program ~= "" and program ~= "kitty" and program ~= "ghostty" and program ~= "wezterm"
    local herdr = M.relayed()

    local again
    again = function(item, attempt)
        if item.closed then
            return
        end
        if not item._state or not item:ready() then
            -- the picture is still being prepared; dropping the replay here is one of the
            -- ways a placement stayed blank, so try again shortly, a bounded number of times
            attempt = attempt or 0
            if attempt < 5 then
                vim.defer_fn(function()
                    again(item, attempt + 1)
                end, 300)
            end
            return
        end
        if relay and not herdr then
            -- the relay only notices a picture that disappears
            pcall(item.hide, item)
            vim.defer_fn(function()
                if not item.closed and item.hidden then
                    pcall(item.show, item)
                end
            end, 80)
        else
            item._state = nil -- forget the state, or update() sees nothing changed
            pcall(item.update, item)
        end
    end

    local all, fresh, timer, resize = {}, {}, nil, nil
    local new = placement.new
    placement.new = function(...)
        local p = new(...)
        fresh[#fresh + 1] = p
        all[#all + 1] = p
        timer = timer or (vim.uv or vim.loop).new_timer()
        timer:stop()
        timer:start(
            delay or 500,
            0,
            vim.schedule_wrap(function()
                local list = fresh
                fresh = {}
                for _, item in ipairs(list) do
                    again(item)
                end
            end)
        )
        return p
    end

    vim.api.nvim_create_autocmd("VimResized", {
        group = vim.api.nvim_create_augroup("sea.image.resize", { clear = true }),
        callback = function()
            resize = resize or (vim.uv or vim.loop).new_timer()
            resize:stop()
            resize:start(
                300,
                0,
                vim.schedule_wrap(function()
                    local live = {}
                    for _, item in ipairs(all) do
                        if not item.closed then
                            live[#live + 1] = item
                        end
                    end
                    all = live
                    for _, item in ipairs(live) do
                        -- a picture in a buffer that is no longer displayed is placed again
                        -- when the buffer is shown (BufWinEnter); leave it alone here
                        if #vim.fn.win_findbuf(item.buf) > 0 then
                            again(item)
                        end
                    end
                end)
            )
        end,
    })
end

--- Pictures for an nvim server whose UI is a separate `nvim --remote-ui` client.
---
--- snacks writes its Kitty graphics commands with `nvim_ui_send` (Neovim 0.12+) or to
--- its own stdout, and reads the cell size from an ioctl on stdout. A server started
--- as `nvim --headless --listen …` (the herdr-nvim sidebar daemon) has /dev/null as
--- stdout: before 0.12 every picture was written nowhere, and on any version the cell
--- size falls back to snacks' 9×18 guess, so pictures come out at the wrong size.
--- Here the cell size is read from the tty of the UI client (found from the client pid
--- of the UI channel), before 0.12 the commands are written to that tty too, and when
--- a different UI attaches (the sidebar was closed and opened again, in another pane
--- whose terminal has none of the earlier uploads) every picture is uploaded and
--- placed again. An nvim that owns its terminal keeps its own stdout answer.
function M.route_to_ui_tty()
    local terminal = require("snacks.image.terminal")
    if terminal._sea_ui_tty or vim.fn.has("ttyout") == 1 then
        return
    end
    terminal._sea_ui_tty = true
    local uv = vim.uv or vim.loop
    local state = { fd = nil, path = nil }

    local function ui_tty()
        for _, ui in ipairs(vim.api.nvim_list_uis()) do
            local info = ui.chan and vim.api.nvim_get_chan_info(ui.chan) or {}
            local pid = info.client and info.client.attributes and info.client.attributes.pid
            if pid then
                local tty = vim.trim(vim.fn.system({ "ps", "-o", "tty=", "-p", tostring(pid) }))
                if vim.v.shell_error == 0 and tty ~= "" and tty ~= "??" and tty ~= "?" then
                    return tty:sub(1, 1) == "/" and tty or ("/dev/" .. tty)
                end
            end
        end
    end

    local function reopen()
        state.tried = true -- `ps` is a process start: once per UI, not once per write
        local path = ui_tty()
        if path == state.path and state.fd then
            return false
        end
        if state.fd then
            uv.fs_close(state.fd)
        end
        state.fd, state.path = nil, path
        if path then
            local flags = uv.constants.O_WRONLY + (uv.constants.O_NOCTTY or 0)
            state.fd = uv.fs_open(path, flags, 0)
        end
        return true
    end

    -- 0.12+: a UI with a terminal of its own (stdout_tty) writes what
    -- nvim_ui_send gives it, in order with the screen updates; the tty is only
    -- written directly when no attached UI takes it.
    local function ui_takes_send()
        if not vim.api.nvim_ui_send then
            return false
        end
        for _, ui in ipairs(vim.api.nvim_list_uis()) do
            if ui.stdout_tty then
                return true
            end
        end
        return false
    end

    terminal.write = function(data)
        data = terminal.transform and terminal.transform(data) or data
        if ui_takes_send() then
            vim.api.nvim_ui_send(data)
            return
        end
        if not state.fd and not state.tried then
            reopen()
        end
        if state.fd then
            uv.fs_write(state.fd, data)
        end
    end

    local ffi = require("ffi")
    pcall(ffi.cdef, [[
        typedef struct { unsigned short row, col, xpixel, ypixel; } sea_winsize;
        int ioctl(int, unsigned long, ...);
    ]])
    local TIOCGWINSZ = vim.fn.has("linux") == 1 and 0x5413 or 0x40087468
    local size = terminal.size
    local known -- the answer until the next resize: snacks asks for every placement
    terminal.size = function()
        if known then
            return known
        end
        if not state.fd and not state.tried then
            reopen()
        end
        if state.fd then
            local sz = ffi.new("sea_winsize")
            if ffi.C.ioctl(state.fd, TIOCGWINSZ, sz) == 0 and sz.col > 0 and sz.row > 0 and sz.xpixel > 0 then
                known = {
                    width = sz.xpixel,
                    height = sz.ypixel,
                    columns = sz.col,
                    rows = sz.row,
                    cell_width = sz.xpixel / sz.col,
                    cell_height = sz.ypixel / sz.row,
                    scale = math.max(1, sz.xpixel / sz.col / 8),
                }
                return known
            end
        end
        return size()
    end

    vim.api.nvim_create_autocmd({ "UIEnter", "VimResized" }, {
        group = vim.api.nvim_create_augroup("sea.image.ui_tty", { clear = true }),
        callback = function(ev)
            known = nil
            -- Only a new UI can bring a new terminal (and `ps` is a process start):
            -- none of the earlier uploads are there, so all are uploaded again.
            if ev.event ~= "UIEnter" then
                return
            end
            reopen()
            vim.schedule(function()
                M.free_all() -- forgets `sent`; the old terminal's copies go with its UI
                M.place_all()
            end)
        end,
    })
end

return M
