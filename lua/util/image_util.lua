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
        if
            (kind == "chart" or kind == "html")
            and not self.hidden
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

--- Place every new picture a second time, shortly after it appeared.
---
--- A placement is a Kitty graphics command (`a=p`) plus a grid of placeholder cells in
--- the text. Terminals that relay the graphics of a pane (multiplexers) learn about
--- the picture's data and its placement separately, and a frame drawn in between shows
--- the concealed source as blank space that nothing repaints later; selecting the
--- text (which hides and shows the picture) was the only way to bring it back. Placing
--- again once things have settled costs one small command per picture and does
--- nothing visible where the first placement worked.
---@param delay? number ms after the last new placement
function M.replay_new_placements(delay)
    local placement = require("snacks.image.placement")
    if placement._sea_replay then
        return
    end
    placement._sea_replay = true
    local fresh, timer = {}, nil
    local new = placement.new
    placement.new = function(...)
        local p = new(...)
        fresh[#fresh + 1] = p
        timer = timer or (vim.uv or vim.loop).new_timer()
        timer:stop()
        timer:start(
            delay or 500,
            0,
            vim.schedule_wrap(function()
                local list = fresh
                fresh = {}
                for _, item in ipairs(list) do
                    if not item.closed and item._state and item:ready() then
                        item._state = nil -- forget the state, or update() sees nothing changed
                        pcall(item.update, item)
                    end
                end
            end)
        )
        return p
    end
end

return M
