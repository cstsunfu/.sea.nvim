-- Keep a rendered block (mermaid diagram, HTML/SVG card) as source text while
-- the cursor is inside it in insert, replace or visual mode, and after the mode
-- ends until the cursor leaves the block again. Same rule as a formula
-- (util/latex_math.lua): the picture covers the source lines, so without this
-- the cursor cannot be placed where the source is.
--
-- A visual or select mode selection is held as a whole: every block the selected
-- lines touch is source while the selection lasts, wherever the cursor is (it
-- may have moved far from the block the selection started in).
--
-- util.mermaid and util.html_block call note() with the blocks of each scan and
-- hidden() before handing a match to snacks; a hidden match is dropped, so the
-- inline manager removes the picture (and with it the conceal_lines extmark)
-- and the source shows. Cursor and mode events rescan through
-- util.latex_math.managers, which both renderers already share.
local M = {}

local held = {} -- buf -> { first, last } of the block being edited (1-based lines)
local ranges = {} -- buf -> { [source] = { { first, last }, ... } } of the last scans
local queued = {} -- buf -> true while a rescan is already scheduled
local covered = {} -- buf -> signature of the blocks the selection hides now
-- Every block any scan of any window has reported since the last text change, not
-- only the ones of the window that holds the cursor: a selection can reach a block
-- that is shown in another window of the same buffer, and its picture must go too.
local seen = {} -- buf -> { tick, blocks = { ["first:last"] = { first, last } } }
local setup_done = false

-- insert, replace, visual, select (all three kinds: char, line, blockwise)
local EDIT_MODES = { i = true, R = true, v = true, V = true, s = true, S = true, ["\22"] = true, ["\19"] = true }
-- the ones with a selection
local SELECT_MODES = { v = true, V = true, s = true, S = true, ["\22"] = true, ["\19"] = true }

--- Modes in which the text is being edited and a picture would be in the way.
---@param mode string vim.api.nvim_get_mode().mode
function M.editing(mode)
    return EDIT_MODES[mode:sub(1, 1)] == true
end

local function contains(range, row)
    return range ~= nil and row >= range.first and row <= range.last
end

local function at(buf, row)
    for _, list in pairs(ranges[buf] or {}) do
        for _, range in ipairs(list) do
            if contains(range, row) then
                return range
            end
        end
    end
end

--- The lines of the current selection, or nil when there is none (or `buf` is not
--- the current buffer, whose selection cannot be read).
---@param buf integer
---@return integer? first, integer? last
local function selection(buf)
    if vim.api.nvim_get_current_buf() ~= buf or not SELECT_MODES[vim.api.nvim_get_mode().mode:sub(1, 1)] then
        return
    end
    local a, b = vim.fn.line("v"), vim.fn.line(".")
    return math.min(a, b), math.max(a, b)
end

--- First lines of the blocks of the last scans that the selection touches, as a
--- string: it changes exactly when the set of blocks to show as source changes.
---@param buf integer
---@return string
local function covering(buf)
    local from, to = selection(buf)
    if not from then
        return ""
    end
    local firsts = {}
    local known = seen[buf]
    if known and known.tick == vim.api.nvim_buf_get_changedtick(buf) then
        for _, range in pairs(known.blocks) do
            if range.first <= to and range.last >= from then
                firsts[#firsts + 1] = range.first
            end
        end
    end
    table.sort(firsts)
    return table.concat(firsts, ",")
end

local function manager(buf)
    local lm = require("util.latex_math")
    return lm.managers and lm.managers[buf]
end

--- Rescan the buffer once per event loop turn: several events can arrive
--- together (InsertLeave and ModeChanged, a burst of CursorMoved) and each
--- update() parses the window again.
local function refresh(buf)
    if queued[buf] then
        return
    end
    queued[buf] = true
    vim.schedule(function()
        queued[buf] = nil
        local inline = manager(buf)
        if inline and vim.api.nvim_buf_is_valid(buf) then
            inline:update()
        end
    end)
end

--- A held block has no picture, so `imgs` can be empty while its source must
--- still be tracked; the hold alone is reason enough to rescan.
local function refresh_if_needed(buf)
    local inline = manager(buf)
    if inline and (held[buf] or next(inline.imgs) or (covered[buf] or "") ~= "") then
        refresh(buf)
    end
end

--- Rescan when the set of blocks the selection covers has changed: a block the
--- selection reaches turns into source, one it no longer reaches (the selection
--- shrank or ended) is drawn again. A block held as source has no picture, so
--- `imgs` can be empty while there is still something to bring back.
---@param buf integer
local function sync_selection(buf)
    local sig = covering(buf)
    if sig ~= (covered[buf] or "") then
        covered[buf] = sig
        refresh(buf)
    end
end

--- Record the blocks of a scan and refresh the hold from the current cursor.
--- `opts` is the window range the scan was made for (nil = whole buffer): a
--- scan that does not cover the cursor's line must neither replace the stored
--- ranges nor decide about the cursor (two windows on one buffer are scanned
--- separately, and the other window can start below a tall block).
--- `source` keeps the ranges of mermaid ("chart") and html_block ("html")
--- apart: both wrap doc.find for the same buffer and would otherwise overwrite
--- each other's list.
---@param buf integer
---@param list table[] { first, last } 1-based lines
---@param opts? table { from = integer, to = integer }
---@param source? string
function M.note(buf, list, opts, source)
    if not vim.api.nvim_buf_is_valid(buf) then
        return
    end
    local fresh = {}
    for _, block in ipairs(list or {}) do
        fresh[#fresh + 1] = { first = block.first, last = block.last }
    end

    local tick = vim.api.nvim_buf_get_changedtick(buf)
    if not seen[buf] or seen[buf].tick ~= tick then
        seen[buf] = { tick = tick, blocks = {} }
    end
    for _, block in ipairs(fresh) do
        seen[buf].blocks[block.first .. ":" .. block.last] = block
    end

    local cur
    if vim.api.nvim_get_current_buf() == buf then
        cur = vim.api.nvim_win_get_cursor(0)[1]
    end
    if not opts or not opts.from or not opts.to or (cur and cur >= opts.from and cur <= opts.to) then
        ranges[buf] = ranges[buf] or {}
        ranges[buf][source or "block"] = fresh
    end
    if not cur then
        return
    end

    local here = at(buf, cur)
    if M.editing(vim.api.nvim_get_mode().mode) then
        if here then
            held[buf] = here -- follow the block while its text changes
        elseif held[buf] and not contains(held[buf], cur) then
            held[buf] = nil
        end
        return
    end
    local hold = held[buf]
    if hold then
        if contains(hold, cur) then
            held[buf] = here or hold -- refresh against the current scan
        else
            held[buf] = nil -- the cursor has left the block: draw it again
        end
    end
end

--- Whether this block must stay source text for now.
---@param buf integer
---@param first integer 1-based first line
---@param last integer 1-based last line
---@return boolean
function M.hidden(buf, first, last)
    local hold = held[buf]
    if hold ~= nil and hold.first <= last and hold.last >= first then
        return true
    end
    local from, to = selection(buf)
    return from ~= nil and from <= last and to >= first
end

--- The held range of a buffer (tests and debugging).
---@param buf integer
---@return table?
function M.range(buf)
    return held[buf]
end

--- Release or take a hold when the cursor moves. The ranges come from the last
--- scan, so this costs no parse per move.
local function cursor_moved(ev)
    if vim.api.nvim_get_current_buf() ~= ev.buf or not ranges[ev.buf] then
        return
    end
    sync_selection(ev.buf)
    local row = vim.api.nvim_win_get_cursor(0)[1]
    local hold = held[ev.buf]
    if hold then
        if not contains(hold, row) then
            held[ev.buf] = nil
            refresh(ev.buf)
        end
    elseif M.editing(vim.api.nvim_get_mode().mode) then
        local range = at(ev.buf, row)
        if range then
            held[ev.buf] = range
            refresh(ev.buf)
        end
    end
end

--- Install the autocmds. Safe to call twice (both renderers call it).
function M.setup()
    if setup_done then
        return
    end
    setup_done = true

    local group = vim.api.nvim_create_augroup("sea_block_hold", { clear = true })
    vim.api.nvim_create_autocmd("InsertEnter", {
        group = group,
        callback = function(ev)
            refresh_if_needed(ev.buf)
        end,
    })
    vim.api.nvim_create_autocmd("InsertLeave", {
        group = group,
        -- the block stays source text after the mode ends (a hand edit often
        -- starts right there); the rescan keeps the hold, the release happens
        -- when the cursor moves out (cursor_moved)
        callback = function(ev)
            refresh_if_needed(ev.buf)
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
            if SELECT_MODES[new:sub(1, 1)] then
                refresh_if_needed(ev.buf) -- entering visual mode over a picture
            end
            if vim.api.nvim_get_current_buf() == ev.buf and (SELECT_MODES[new:sub(1, 1)] or SELECT_MODES[old:sub(1, 1)]) then
                sync_selection(ev.buf) -- the selection starts, ends or turns into another kind
            end
        end,
    })
    vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI", "WinEnter", "BufEnter" }, {
        group = group,
        callback = cursor_moved,
    })
    vim.api.nvim_create_autocmd({ "BufWipeout", "BufDelete", "BufUnload" }, {
        group = group,
        callback = function(ev)
            held[ev.buf] = nil
            ranges[ev.buf] = nil
            queued[ev.buf] = nil
            covered[ev.buf] = nil
            seen[ev.buf] = nil
        end,
    })
end

return M
