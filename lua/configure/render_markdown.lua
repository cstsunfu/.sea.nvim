local plugin = {}

-- The buffer render-markdown is drawing right now. `pipe_table.cell_offset`
-- receives only the cell node, and a render can be for a window that is not
-- current (a formula picture finishing while focus is elsewhere re-renders the
-- markdown through api.render); measuring the current buffer then found no
-- placement and drew that one pass with short borders.
local render_buf

-- Renders markdown files (headings, code blocks, tables, lists) in place.
-- Replaces headlines.nvim, which has been feature-frozen since 2024 and only
-- decorates headings.
plugin.core = {
    "MeanderingProgrammer/render-markdown.nvim",
    ft = { "markdown" },
    dependencies = {
        "nvim-treesitter/nvim-treesitter",
        "nvim-tree/nvim-web-devicons",
    },

    config = function(_, opts)
        require("render-markdown").setup(opts)
        local api = require("render-markdown.api")
        local render = api.render
        api.render = function(ctx)
            local prev = render_buf
            render_buf = ctx and ctx.buf or nil
            local ok, err = pcall(render, ctx)
            render_buf = prev
            if not ok then
                error(err, 0)
            end
        end

        -- Every pipe table is drawn as a picture by util.html_block (util.md_table
        -- names them): a table drawn as text drifted out of alignment in herdr and
        -- tmux, where the terminal and the multiplexer disagree about cell widths
        -- and the formula pictures inside cells change them again. render-markdown
        -- therefore skips those tables and the source shows until the picture
        -- exists, and in insert/visual mode, like every other block picture. Until
        -- util.html_block is attached (no Chrome, no ImageMagick, no graphics
        -- terminal) md_table.pictures() is empty and tables are drawn as before.
        -- The patch is a pcall on that module path, so an upstream rename degrades
        -- to drawing every table instead of an error.
        local ok, table_render = pcall(require, "render-markdown.render.markdown.table")
        if ok and type(table_render) == "table" and table_render.setup then
            local setup = table_render.setup
            table_render.setup = function(self)
                local node = self.node
                local buf = self.context and self.context.buf
                if node and buf and node.start_row then
                    local picked, md = pcall(require, "util.md_table")
                    if picked and md.picture_at(buf, node.start_row + 1) then
                        return false
                    end
                end
                -- A table being edited can be momentarily inconsistent with the
                -- pictures placed for it (render-markdown asserts "invalid table
                -- layout" then): leave that table as source for this pass instead
                -- of raising from a scheduled callback.
                local done, enabled = pcall(setup, self)
                return done and enabled or false
            end
        end
    end,

    opts = {
        file_types = { "markdown" },

        -- core/default.lua flags huge buffers through enable_large_buf() and
        -- disables treesitter for them; rendering those (or a preview buffer)
        -- would undo that and stall the editor.
        max_file_size = 2.0, -- MB
        ignore = function(buf)
            return vim.b[buf].large_buf == true or vim.bo[buf].buftype ~= ""
        end,

        -- Only the modes where 'concealcursor' equals "n" belong here. In
        -- insert/visual mode the source is revealed but the extmarks are not,
        -- so a table would draw its borders on top of the still visible '|'
        -- and padding, i.e. look different every time the cursor enters it or a
        -- region gets selected. Rendering only in normal/command/terminal mode
        -- shows the raw source (pipe tables included) in those modes instead,
        -- and the rendered view comes back when they are left.
        render_modes = { "n", "c", "t" },

        -- Keep the literal '#' prefixes: no icons, backgrounds, borders or sign
        -- column. The heading text keeps its syntax highlighting.
        heading = {
            enabled = false,
        },

        code = {
            width = "block",
            border = "thin",
            left_pad = 1,
            right_pad = 1,
        },

        -- Keep the literal '-' / '*' / '+' markers as well.
        bullet = {
            enabled = false,
        },

        -- While editing, show the raw markdown on the line the cursor is on so
        -- the source stays editable instead of being replaced by decorations.
        anti_conceal = {
            enabled = true,
            above = 1,
            below = 1,
        },

        win_options = {
            conceallevel = { default = 2, rendered = 3 },
            concealcursor = { default = "", rendered = "nc" },
        },

        -- A formula's picture replaces its concealed source inside a table cell, so the
        -- cell is narrower on screen than its text; render-markdown only knows the
        -- conceals of treesitter. Tell it how many cells the pictures save (see
        -- util.latex_math.cells_saved); the table is drawn again once they are placed.
        pipe_table = {
            cell_offset = function(ctx)
                local ok, lm = pcall(require, "util.latex_math")
                if not ok or not lm.cells_saved then
                    return 0
                end
                local first_row, first_col, last_row, last_col = ctx.node:range()
                if first_row ~= last_row then
                    return 0
                end
                local buf = render_buf or vim.api.nvim_get_current_buf()
                if not vim.api.nvim_buf_is_valid(buf) then
                    return 0
                end
                local saved = lm.cells_saved(buf, first_row, first_col, last_col)
                -- A picture is placed from the last scan, so while a cell is being
                -- edited its range can still describe text that is gone. Never save
                -- more cells than the cell has: render-markdown asserts that a
                -- cell's width is not negative and raised "invalid table layout".
                local line = vim.api.nvim_buf_get_lines(buf, first_row, first_row + 1, false)[1] or ""
                local own = vim.fn.strdisplaywidth(line:sub(first_col + 1, last_col))
                return -math.min(saved, own)
            end,
        },

        debounce = 100,
    },
}

plugin.mapping = function() end

return plugin
