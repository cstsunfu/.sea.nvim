-- Pictures stay source after a change that puts the cursor inside them.
--
-- util.block_hold (blocks) and util.latex_math (formulas) keep a picture as source
-- while the cursor is in it in insert or visual mode. A change made in normal mode
-- does the same thing to the cursor without the mode: `u` and `<C-r>` put it on the
-- text they restored, and so do `x`, `dd`, `p`, `.` and `cw`. The picture was drawn
-- again on the next scan, over the text that had just been changed.
--
-- Rule: after a normal-mode text change, the picture the cursor is in is source
-- until the cursor leaves it. Same as the other two modes, one place for every kind
-- of picture (formula, table, diagram, card, scene), so it wraps `doc.find` last and
-- works on the final matches. It needs no change in the renderers, and a renderer
-- that is added later is covered by it too.
--
-- Only scans that started on the current text are used: a scan that was already
-- running reports the old text, and its ranges say nothing about the new one.
local M = {}

local held = {} -- buf -> { row1, col1, row2, col2 } of the picture being edited
local pending = {} -- buf -> { tick, row, col } recorded by TextChanged, resolved by a scan
local attached = false

--- Whether a position is inside a match range (1-based rows, 0-based byte columns).
--- The end column counts as inside: it is where the cursor sits after typing.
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

--- Whether two match ranges share a position.
local function intersects(a, b)
    local function before(r1, c1, r2, c2)
        return r1 < r2 or (r1 == r2 and c1 <= c2)
    end
    return before(a[1], a[2], b[3], b[4]) and before(b[1], b[2], a[3], a[4])
end

local function refresh(buf)
    vim.schedule(function()
        if not vim.api.nvim_buf_is_valid(buf) then
            return
        end
        local lm = package.loaded["util.latex_math"]
        local manager = lm and lm.managers and lm.managers[buf]
        if manager then
            manager:update()
        end
    end)
end

--- Filter the matches of one scan. `tick` is the buffer version the scan started on.
---
--- Every scan of the buffer is filtered the same way, whichever window it was made
--- for: with two windows on one buffer the callbacks of one update are merged by
--- the caller, and a block that spans both ranges comes back from the merge if any
--- one of them lets it through, in whatever order they finish. What is decided from
--- the cursor alone (is a request still valid, has the cursor left the held range)
--- needs no scan; what needs a match (which picture is under the cursor) is taken
--- from any scan that has one, because a match that contains the cursor is the
--- picture under it wherever the scan's window starts.
local function apply(buf, matches, tick)
    if not vim.api.nvim_buf_is_valid(buf) or vim.api.nvim_get_current_buf() ~= buf then
        return matches
    end
    if tick ~= vim.api.nvim_buf_get_changedtick(buf) then
        return matches -- the text moved on while the scan ran
    end
    local pos = vim.api.nvim_win_get_cursor(0)
    local row, col = pos[1], pos[2]

    local function at()
        for _, m in ipairs(matches or {}) do
            if m.range and contains(m.range, row, col) then
                return m.range
            end
        end
    end

    local p = pending[buf]
    if p then
        if p.row ~= row or p.col ~= col or p.tick ~= tick then
            -- The cursor has moved since the change, or the text has changed again
            -- since (the request is about text that is gone; the change that
            -- replaced it records its own request when its TextChanged arrives).
            pending[buf] = nil
        else
            -- The change left the cursor here. If a picture covers the cursor it is
            -- the thing that was edited. A formula whose new text is not typeset
            -- yet has no match in this scan; the request stays until a scan has one
            -- (the picture appears when the typesetting is done, with the cursor
            -- still in it) or the cursor moves.
            local range = at()
            if range then
                held[buf] = { range[1], range[2], range[3], range[4] }
                pending[buf] = nil
            end
        end
    end

    local hold = held[buf]
    if not hold then
        return matches
    end
    if not contains(hold, row, col) then
        held[buf] = nil -- the cursor has left the picture: draw it again
        return matches
    end
    local range = at()
    if range then
        held[buf] = { range[1], range[2], range[3], range[4] } -- follow the parse
        hold = held[buf]
    end
    local kept = {}
    for _, m in ipairs(matches or {}) do
        if not (m.range and intersects(m.range, hold)) then
            kept[#kept + 1] = m
        end
    end
    return kept
end

--- The picture being held in a buffer (tests and debugging).
---@param buf integer
---@return integer[]?
function M.range(buf)
    return held[buf]
end

--- Wrap `doc.find` and install the autocmds. Call once, after every renderer has
--- wrapped `doc.find` (the wrapper has to see their final matches).
function M.attach()
    if attached then
        return
    end
    attached = true

    local doc = require("snacks.image.doc")
    local find = doc.find
    doc.find = function(buf, cb, opts)
        local tick = vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_get_changedtick(buf) or -1
        return find(buf, function(matches)
            if vim.bo[buf].filetype ~= "markdown" then
                return cb(matches)
            end
            return cb(apply(buf, matches, tick))
        end, opts)
    end

    local group = vim.api.nvim_create_augroup("sea_edit_hold", { clear = true })
    -- TextChanged is the change made in normal mode (undo, redo, x, dd, p, .); the
    -- ones made in insert mode are held by the other two modules while they last.
    vim.api.nvim_create_autocmd("TextChanged", {
        group = group,
        callback = function(ev)
            if vim.bo[ev.buf].filetype ~= "markdown" or vim.api.nvim_get_current_buf() ~= ev.buf then
                return
            end
            local pos = vim.api.nvim_win_get_cursor(0)
            pending[ev.buf] = {
                tick = vim.api.nvim_buf_get_changedtick(ev.buf),
                row = pos[1],
                col = pos[2],
            }
            refresh(ev.buf) -- do not wait for the debounce: the old picture covers the new text
        end,
    })
    -- released as soon as the cursor is out, without a parse: the stored range is enough
    vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI", "WinEnter", "BufEnter" }, {
        group = group,
        callback = function(ev)
            if vim.api.nvim_get_current_buf() ~= ev.buf then
                return
            end
            local pos = vim.api.nvim_win_get_cursor(0)
            -- The change put the cursor where it is now (CursorMoved comes before
            -- TextChanged for the same command). Any later move is the user walking
            -- on, and walking into a picture is not editing it.
            local p = pending[ev.buf]
            if p and (p.row ~= pos[1] or p.col ~= pos[2]) then
                pending[ev.buf] = nil
            end
            local hold = held[ev.buf]
            if not hold then
                return
            end
            if not contains(hold, pos[1], pos[2]) then
                held[ev.buf] = nil
                refresh(ev.buf)
            end
        end,
    })
    vim.api.nvim_create_autocmd({ "BufWipeout", "BufDelete", "BufUnload" }, {
        group = group,
        callback = function(ev)
            held[ev.buf] = nil
            pending[ev.buf] = nil
        end,
    })
end

return M
