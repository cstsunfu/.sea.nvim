-- Moving the cursor over block pictures (tables, mermaid diagrams, HTML cards,
-- Excalidraw scenes, multi-line display formulas) by what is on screen.
--
-- A block picture hides several source lines behind one picture. `j` and `k`
-- count buffer lines, so crossing a 7-line table took seven key presses in which
-- the cursor sat on rows the picture covers and nothing seemed to move, and then
-- the view jumped by the picture's height. Here a block is one step:
--
--   * `j` from the line above lands on the block's first line (the picture is
--     shown whole when it fits the window), the next `j` lands on the line after
--     the block; `k` is the mirror image;
--   * a picture taller than the window is scrolled through one screen row per
--     `j` (or `k`) until its end (its start) is in view, then the cursor leaves it;
--   * counts (`5j`) take whole blocks as one step each.
--
-- Inline formulas and one-line pictures are not blocks: the cursor moves over
-- them as over text. A block that is held as source (insert/visual mode, see
-- util.block_hold) has no picture, so its lines are walked one by one. Visual and
-- operator-pending `j`/`k` keep their text meaning (`dj` deletes two lines).
local M = {}

local lm = require("util.latex_math")

local CTRL_E, CTRL_Y = "\5", "\25"

---@class sea.nav.Block
---@field first number 1-based first line
---@field last number 1-based last line
---@field placement table the snacks placement

--- Block pictures that are on the page now, sorted by position.
---@param buf number
---@return sea.nav.Block[]
function M.blocks(buf)
    local manager = lm.managers and lm.managers[buf]
    local list = {}
    for _, p in pairs(manager and manager.imgs or {}) do
        local r = p.opts and p.opts.range
        if r and r[3] > r[1] and p.opts.conceal and not p.hidden and not p.closed and p._state then
            list[#list + 1] = { first = r[1], last = r[3], placement = p }
        end
    end
    table.sort(list, function(a, b)
        return a.first < b.first
    end)
    return list
end

---@param list sea.nav.Block[]
---@param row number
---@return sea.nav.Block?
local function containing(list, row)
    for _, b in ipairs(list) do
        if row >= b.first and row <= b.last then
            return b
        end
    end
end

--- Screen rows a block takes, counted from its first line to the row above the
--- line after it. Measured from the screen when both ends are shown, otherwise
--- from the text height of its lines plus the virtual lines the picture adds
--- below them.
---@param buf number
---@param blk sea.nav.Block
---@param first_row number screen row of the first line (0 = not shown)
---@param next_row number screen row of the line after the block (0 = not shown)
local function extent(buf, blk, first_row, next_row)
    if first_row > 0 and next_row > first_row then
        return next_row - first_row
    end
    local rows = vim.api.nvim_win_text_height(0, { start_row = blk.first - 1, end_row = blk.last - 1 }).all
    if blk.last < vim.api.nvim_buf_line_count(buf) then
        rows = rows + vim.api.nvim_win_text_height(0, { start_row = blk.last, end_row = blk.last }).fill
    end
    return rows
end

--- Where the block is on screen: rows relative to the window top (1-based).
---@return number? rel_first row of the first line, nil when not shown
---@return number? rel_next row of the line after the block, nil when not shown
---@return number rows height of the block
local function geometry(buf, blk)
    local top = vim.fn.win_screenpos(0)[1]
    local first = vim.fn.screenpos(0, blk.first, 1).row
    local next_row = 0
    if blk.last < vim.api.nvim_buf_line_count(buf) then
        next_row = vim.fn.screenpos(0, blk.last + 1, 1).row
    end
    local rows = extent(buf, blk, first, next_row)
    return first > 0 and (first - top + 1) or nil, next_row > 0 and (next_row - top + 1) or nil, rows
end

local function view_key()
    local v = vim.fn.winsaveview()
    return v.topline .. ":" .. (v.topfill or 0) .. ":" .. (v.skipcol or 0)
end

--- Scroll the window one screen row when the end of the picture the cursor is on
--- (`dir` 1) or its start (`dir` -1) is not in view. Returns whether it scrolled.
---@param buf number
---@param blk sea.nav.Block
---@param dir number
local function scroll_through(buf, blk, dir)
    vim.cmd("redraw")
    local rel_first, rel_next, rows = geometry(buf, blk)
    if dir > 0 then
        if rel_next then
            return false -- the line after the block is in view: its end is too
        end
        local height = vim.api.nvim_win_get_height(0)
        if rel_first and rel_first + rows - 1 <= height then
            return false
        end
    elseif rel_first then
        return false
    end
    local before = view_key()
    vim.cmd("noautocmd normal! " .. (dir > 0 and CTRL_E or CTRL_Y))
    return view_key() ~= before
end

--- After the cursor entered a block from above: bring the whole picture into the
--- window when it fits (scrolling no further than the first line), otherwise put
--- its first line at the top.
---@param buf number
---@param blk sea.nav.Block
local function reveal(buf, blk)
    vim.cmd("redraw")
    local rel_first, _, rows = geometry(buf, blk)
    if not rel_first then
        return
    end
    local height = vim.api.nvim_win_get_height(0)
    local over = rel_first + rows - 1 - height
    if over <= 0 then
        return
    end
    local n = rows > height and (rel_first - 1) or math.min(over, rel_first - 1)
    if n > 0 then
        vim.cmd(("noautocmd normal! %d%s"):format(n, CTRL_E))
    end
end

--- Put the cursor on a buffer line and keep the wanted column, the way `j`/`k` do.
--- A relative `Nj` cannot be used: it counts screen lines, a closed fold being one.
---@param row number
---@param curswant number
local function goto_line(row, curswant)
    row = math.max(1, math.min(row, vim.api.nvim_buf_line_count(0)))
    vim.api.nvim_win_set_cursor(0, { row, 0 })
    if curswant >= 1000000 then
        vim.cmd("normal! $") -- the cursor was at the end of a line (`$`)
    else
        vim.cmd(("normal! %d|"):format(curswant + 1))
    end
    vim.fn.winrestview({ curswant = curswant })
end

--- The movement unit that contains `row`: the lines the cursor crosses in one step.
--- A closed fold and a block picture each cover a range; ranges that overlap are one
--- unit (a picture of lines 4-6 and a fold of 6-9 make 4-9), otherwise stepping off
--- the picture would land inside the fold, whose first line is inside the picture
--- again, and `j` would never get anywhere. Overlap is symmetric, so the unit of the
--- line past one unit never reaches back into it: every step makes progress.
---@param list sea.nav.Block[]
---@param row number
---@return number first
---@return number last
local function unit(list, row)
    local first, last = row, row
    local grew = true
    while grew do
        grew = false
        -- every picture that touches the range joins it (the list is short)
        for _, blk in ipairs(list) do
            if blk.first <= last and blk.last >= first then
                if blk.first < first then
                    first, grew = blk.first, true
                end
                if blk.last > last then
                    last, grew = blk.last, true
                end
            end
        end
        -- every closed fold that touches the range joins it; a fold is crossed in
        -- one jump, a line outside any fold is looked at on its own
        local r = first
        while r <= last do
            local f = vim.fn.foldclosed(r)
            if f == -1 then
                r = r + 1
            else
                local e = vim.fn.foldclosedend(r)
                if f < first then
                    first, grew = f, true
                end
                if e > last then
                    last, grew = e, true
                end
                r = e + 1
            end
        end
    end
    return first, last
end

--- The line one step away from `row`: the first line of the unit past the one the
--- cursor is in. Folds and blocks follow one rule, so a count can mix them.
---@param list sea.nav.Block[]
---@param row number
---@param dir number
---@param last_line number
---@return number? target nil when there is nowhere to go
---@return sea.nav.Block? entered the block picture the step lands on, if any
local function step(list, row, dir, last_line)
    local first, last = unit(list, row)
    local target = dir > 0 and last + 1 or first - 1
    if target < 1 or target > last_line then
        return nil
    end
    local lo, hi = unit(list, target)
    if vim.fn.foldclosed(lo) ~= -1 then
        return lo -- a closed fold takes the cursor on its first line
    end
    for _, blk in ipairs(list) do
        if blk.first <= hi and blk.last >= lo then
            return lo, blk -- a picture is entered at its first line, from either side
        end
    end
    return lo
end

--- Move `count` steps down (`dir` 1) or up (-1): a block picture and a closed fold
--- are one step each, any other line is one step.
---@param dir number
---@param count number
function M.move(dir, count)
    local buf = vim.api.nvim_get_current_buf()
    local list = M.blocks(buf)
    if #list == 0 then
        return vim.cmd(("normal! %d%s"):format(count, dir > 0 and "j" or "k"))
    end
    local last_line = vim.api.nvim_buf_line_count(buf)
    local curswant = vim.fn.winsaveview().curswant
    local row = vim.api.nvim_win_get_cursor(0)[1]
    local entered
    for _ = 1, count do
        local blk = vim.fn.foldclosed(row) == -1 and containing(list, row)
        -- a picture taller than the window: bring its far end into view first (a
        -- count takes the whole block as one step, with no redraw per block)
        if blk and count == 1 and scroll_through(buf, blk, dir) then
            row = vim.api.nvim_win_get_cursor(0)[1]
        else
            local target, into = step(list, row, dir, last_line)
            if not target then
                break
            end
            row, entered = target, into
        end
    end
    goto_line(row, curswant)
    if entered and dir > 0 then
        reveal(buf, entered)
    end
end

local function map(buf)
    for key, dir in pairs({ j = 1, k = -1, ["<Down>"] = 1, ["<Up>"] = -1 }) do
        vim.keymap.set("n", key, function()
            M.move(dir, vim.v.count1)
        end, { buffer = buf, silent = true, desc = "move by screen rows over block pictures" })
    end
end

--- Map j/k/<Down>/<Up> in Markdown buffers. Once per session.
---
--- Also installs util.edit_hold, because this is called after every renderer has
--- wrapped `doc.find` (configure/snacks.lua), which is the place edit_hold has to
--- wrap it from: it filters the final matches of all of them.
function M.attach()
    if M._attached then
        return
    end
    M._attached = true
    require("util.edit_hold").attach()
    local group = vim.api.nvim_create_augroup("sea.block_nav", { clear = true })
    vim.api.nvim_create_autocmd("FileType", {
        group = group,
        pattern = "markdown",
        callback = function(ev)
            map(ev.buf)
        end,
    })
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].filetype == "markdown" then
            map(buf)
        end
    end
end

return M
