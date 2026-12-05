-- Markdown pipe tables, as far as the renderers need to know them: where they
-- are and how their rows split into cells.
--
-- Every pipe table is drawn as a picture (util.html_block renders it in a
-- browser, which wraps the text inside the cells and keeps the columns aligned),
-- and render-markdown leaves it alone. Drawing a table as text means measuring
-- every cell in display cells, and the terminal, a multiplexer in between and
-- the pictures of the formulas inside the cells do not always agree on that
-- width: borders drifted in herdr and in tmux while a plain kitty was fine.
--
-- Both sides ask this module, so they cannot disagree about which tables those
-- are. This module only reads text: no rendering, no window edits.
local M = {}

--- Tunable from lua/core/local.lua: require("util.md_table").limits.max_tables = 30
M.limits = {
    max_tables = 20, -- a buffer with more picture tables is left as text
}

---@class sea.md.Cell
---@field text string the raw text between the pipes
---@field start number 0-based byte column of the cell in its line

---@class sea.md.Table
---@field first number 1-based line of the header
---@field last number 1-based last line
---@field ncols number
---@field aligns string[] "left" | "center" | "right" | "default"
---@field rows sea.md.Cell[][] header, then every body row

local function display(s)
    return vim.fn.strdisplaywidth(s)
end

--- Cells of a table row with their byte offsets, or nil when the line has no
--- pipe (and so cannot be a row). A backslash protects the next byte, so `\|` is
--- text, and a pipe inside a code span (`` `lr|` ``) is text too: a code span is a
--- backtick run up to the next run of the same length on the line, and a run
--- without a partner is only backticks. The empty ends produced by the outer
--- pipes are dropped, not cells.
---@param line string
---@return sea.md.Cell[]?
local function split_row(line)
    local cells, start, i, found = {}, 1, 1, false
    while i <= #line do
        local b = line:byte(i)
        if b == 92 then -- backslash
            i = i + 2
        elseif b == 96 then -- backtick: skip a whole code span
            local ticks = line:match("^`+", i)
            local close = line:find(ticks, i + #ticks, true)
            while close and line:sub(close + #ticks, close + #ticks) == "`" do
                -- a longer run is not the partner: look past it
                close = line:find(ticks, close + #line:match("^`+", close), true)
            end
            i = close and (close + #ticks) or (i + #ticks)
        elseif b == 124 then -- |
            found = true
            cells[#cells + 1] = { text = line:sub(start, i - 1), start = start - 1 }
            start = i + 1
            i = i + 1
        else
            i = i + 1
        end
    end
    if not found then
        return nil
    end
    cells[#cells + 1] = { text = line:sub(start), start = start - 1 }
    if #cells > 1 and line:find("^%s*|") and cells[1].text:find("^%s*$") then
        table.remove(cells, 1)
    end
    if #cells > 1 and line:find("|%s*$") and cells[#cells].text:find("^%s*$") then
        table.remove(cells)
    end
    return cells
end

--- The row with every unescaped pipe inside a code span written as `\|`.
--- GFM splits a table row at each pipe that is not escaped, code span or not
--- (markdown-it in the browser preview follows it; `split_row` above is more
--- lenient), and turns `\|` back into `|` inside the code. So `` `lr|` `` in a
--- cell is two cells in the browser and the text `lr|` once escaped.
---@param line string
---@return string
local function escape_row(line)
    local out, i, last = {}, 1, 1
    while i <= #line do
        local b = line:byte(i)
        if b == 92 then
            i = i + 2
        elseif b == 96 then
            local ticks = line:match("^`+", i)
            local close = line:find(ticks, i + #ticks, true)
            while close and line:sub(close + #ticks, close + #ticks) == "`" do
                close = line:find(ticks, close + #line:match("^`+", close), true)
            end
            if close then
                local from, to = i + #ticks, close - 1
                out[#out + 1] = line:sub(last, from - 1)
                out[#out + 1] = line:sub(from, to):gsub("\\?|", "\\|")
                last = to + 1
                i = close + #ticks
            else
                i = i + #ticks
            end
        else
            i = i + 1
        end
    end
    out[#out + 1] = line:sub(last)
    return table.concat(out)
end

--- Alignment of every column, from a delimiter row, or nil when the line is not
--- one (`---`, `:--`, `--:`, `:-:`).
---@param cells sea.md.Cell[]?
---@return string[]?
local function delimiter(cells)
    if not cells or #cells == 0 then
        return nil
    end
    local aligns = {}
    for _, cell in ipairs(cells) do
        local text = vim.trim(cell.text)
        local left = text:sub(1, 1) == ":"
        local right = #text > 1 and text:sub(-1) == ":"
        local dashes = text
        if left then
            dashes = dashes:sub(2)
        end
        if right then
            dashes = dashes:sub(1, -2)
        end
        if not dashes:find("^%-+$") then
            return nil
        end
        aligns[#aligns + 1] = left and right and "center" or right and "right" or left and "left" or "default"
    end
    return aligns
end

--- A line that starts a block of its own (a quote, a bullet or an ordered list
--- item: `1.` or `1)`) is not a table here: its prefix would be counted as part of the first cell.
local function prefixed(line)
    return line:find("^%s*[>%-%*%+]%s") ~= nil or line:find("^%s*%d+[%.%)]%s") ~= nil
end

--- A line that starts another block ends a table: a fence, a quote or list item,
--- a heading. (A fence line such as "```sh | x" has a pipe and would otherwise be
--- read as a row, taking the code block's opening line into the picture.)
local function ends_table(line)
    return line:find("^%s*```") ~= nil or line:find("^%s*~~~") ~= nil or prefixed(line) or line:find("^%s*#+%s") ~= nil
end

--- A row with fewer cells than the header gets empty ones, one with more loses the
--- extra ones (GFM). It stays part of the table either way: ending the table there
--- would leave every later row as source text.
---@param row sea.md.Cell[]
---@param n number
local function fit(row, n)
    local out = {}
    for c = 1, n do
        out[c] = row[c] or { text = "", start = 0 }
    end
    return out
end

local scans = {} -- buf -> { tick, tables }

--- Every pipe table of a buffer, cached per change.
---@param buf number
---@return sea.md.Table[]
function M.scan(buf)
    local tick = vim.api.nvim_buf_get_changedtick(buf)
    local hit = scans[buf]
    if hit and hit.tick == tick then
        return hit.tables
    end
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local tables, fence, i = {}, nil, 1
    while i <= #lines do
        local line = lines[i]
        local mark = line:match("^%s*(```+)") or line:match("^%s*(~~~+)")
        if mark then
            if not fence then
                fence = mark
            elseif mark:sub(1, 1) == fence:sub(1, 1) and #mark >= #fence then
                fence = nil
            end
            i = i + 1
        elseif fence or prefixed(line) then
            i = i + 1
        else
            local header = split_row(line)
            local aligns = header and i < #lines and delimiter(split_row(lines[i + 1]))
            if header and aligns and #header == #aligns then
                local rows, j = { header }, i + 2
                while j <= #lines do
                    local text = lines[j]
                    -- a body row has a pipe; blank lines and other blocks end the table
                    local row = text:find("%S") and not ends_table(text) and split_row(text)
                    if not row then
                        break
                    end
                    rows[#rows + 1] = fit(row, #header)
                    j = j + 1
                end
                tables[#tables + 1] = {
                    first = i,
                    last = j - 1,
                    ncols = #header,
                    aligns = aligns,
                    rows = rows,
                }
                i = j
            else
                i = i + 1
            end
        end
    end
    scans[buf] = { tick = tick, tables = tables }
    return tables
end

--- Escape the pipes inside code spans of every table row of `buf`, so a Markdown
--- parser that follows GFM reads the same cells as `scan`. For the scratch copies
--- handed to markdown-preview (util.obsidian_preview, util.avante_preview); never
--- for a buffer the user edits.
---@param buf number
function M.escape_code_pipes(buf)
    for _, t in ipairs(M.scan(buf)) do
        local lines = vim.api.nvim_buf_get_lines(buf, t.first - 1, t.last, false)
        local changed = false
        for n, line in ipairs(lines) do
            if n ~= 2 then -- the delimiter row has no code
                local fixed = escape_row(line)
                if fixed ~= line then
                    lines[n], changed = fixed, true
                end
            end
        end
        if changed then
            vim.api.nvim_buf_set_lines(buf, t.first - 1, t.last, false, lines)
        end
    end
    scans[buf] = nil -- the rows changed; the cached cells describe the old text
end

--- Set by util.html_block.attach() once it can draw tables. Until then no table
--- is a picture, and render-markdown keeps drawing them as text.
M.active = false

--- The tables of a buffer that are drawn as pictures: all of them while the
--- buffer is shown, at most `limits.max_tables` (the rest stay text). Both the
--- picture renderer and render-markdown use this list, so a table is always
--- exactly one of the two.
---@param buf number
---@return sea.md.Table[]
function M.pictures(buf)
    if not M.active or not vim.api.nvim_buf_is_valid(buf) or #vim.fn.win_findbuf(buf) == 0 then
        return {}
    end
    local tables = M.scan(buf)
    if #tables <= M.limits.max_tables then
        return tables
    end
    return vim.list_slice(tables, 1, M.limits.max_tables)
end

--- Whether the line belongs to a table drawn as a picture.
---@param buf number
---@param line number 1-based
---@return boolean
function M.picture_at(buf, line)
    for _, t in ipairs(M.pictures(buf)) do
        if line >= t.first and line <= t.last then
            return true
        end
    end
    return false
end

return M
