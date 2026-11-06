local plugin = {}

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

        debounce = 100,
    },
}

plugin.mapping = function() end

return plugin
