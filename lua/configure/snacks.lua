-- snacks.nvim: only the image module, for LaTeX math in Markdown.
-- Enabled from the "enhance" group in core/plugins.lua. Keep picker off: it
-- would compete with telescope. The plugin loads on Markdown buffers and only
-- in terminals that actually provide Kitty graphics.
local plugin = {}

plugin.core = {
    "folke/snacks.nvim",
    ft = { "markdown" },
    cond = function()
        -- Terminal capability, not a multiplexer-specific switch: the kitty
        -- variables and TERM values below are how the outer terminal describes
        -- itself, and multiplexers pass that environment through to their panes.
        local term = vim.env.TERM or ""
        local program = vim.env.TERM_PROGRAM or ""
        return vim.env.KITTY_PID ~= nil
            or vim.env.KITTY_LISTEN_ON ~= nil
            or vim.env.KITTY_WINDOW_ID ~= nil
            or vim.env.KITTY_INSTALLATION_DIR ~= nil
            or vim.env.WEZTERM_PANE ~= nil
            or vim.env.GHOSTTY_RESOURCES_DIR ~= nil
            or program == "kitty"
            or program == "ghostty"
            or program == "wezterm"
            or term:find("kitty", 1, true) ~= nil
            or term:find("ghostty", 1, true) ~= nil
            or term:find("wezterm", 1, true) ~= nil
    end,
    init = function() -- Specifies code to run before this plugin is loaded.
    end,
    config = function() -- Specifies code to run after this plugin is loaded
        -- Formulas are typeset by util.latex_math (latex + dvipng + ImageMagick,
        -- all found through PATH, nothing hard-coded). Without that toolchain
        -- math rendering is switched off and formulas stay source text, while
        -- ordinary images and mermaid keep working.
        local lm = require("util.latex_math")
        local has_lm = lm.available()
        -- An nvim server without a terminal of its own (the herdr-nvim sidebar
        -- daemon, shown through `nvim --remote-ui`) would write its pictures to
        -- /dev/null: send them to the UI client's terminal instead. Before setup,
        -- which already writes the terminal query.
        require("util.image_util").route_to_ui_tty()
        require("snacks").setup({
            picker = { enabled = false },
            image = {
                enabled = true,
                -- Must stay on while latex_math is active: snacks only reports
                -- a math match when this is true. latex_math swaps the match's
                -- source for its own picture before snacks converts anything,
                -- so snacks' latex/pdf pipeline never runs.
                math = { enabled = has_lm },
                doc = {
                    enabled = true,
                    inline = true,
                    float = true,
                },
            },
        })
        if has_lm then
            lm.attach()
        end
        -- Diagrams are rendered by util.mermaid (one mmdc at a time, background
        -- priority, cached by content, full text-area width by default). It needs the
        -- inline managers that lm.attach() tracks, so without the TeX toolchain
        -- snacks keeps its own mermaid conversion.
        if has_lm and vim.fn.executable("mmdc") == 1 then
            require("util.mermaid").attach()
        end
        -- HTML blocks (<div>, <svg>, <table>) are shot by a headless Chrome (util.html_block)
        -- when one is found; otherwise snacks keeps converting <svg> elements itself.
        if has_lm then
            require("util.html_block").attach()
        end

        -- A picture is either drawn whole or its source shows: fix the two places
        -- where snacks can leave a conceal over pixels that are gone (see the
        -- function). Before any buffer is attached.
        require("util.image_util").fix_lifecycle()

        -- A picture shown for the first time is placed once more after a moment; terminals
        -- that relay graphics (multiplexers) can otherwise leave blank space until a repaint.
        require("util.image_util").replay_new_placements()

        -- snacks fits an image to the window width, but the text area is
        -- narrower when a number/sign/fold column is visible (textoff), and an
        -- image can start at a positive column. Without this clamp a wide image
        -- (a mermaid chart, a display formula) is drawn past the text area and
        -- its tail is cut off. Pictures made by util.latex_math, util.mermaid and
        -- util.html_block do their own clamp.
        local placement = require("snacks.image.placement")
        if not placement._sea_clamped then
            local state = placement.state
            placement.state = function(self)
                local ret = state(self)
                local src = type(self.img and self.img.src) == "string" and self.img.src or ""
                -- pictures of the renderers below size themselves
                local own = src:find("/latex-math/", 1, true)
                    or src:find("/mermaid/", 1, true)
                    or src:find("/html-block/", 1, true)
                if ret and ret.loc and not own then
                    local pos = self.opts.pos or { 1, 0 }
                    local avail = require("util.image_util").room(self.buf, ret.wins, pos[1], pos[2])
                    if avail and avail > 0 and ret.loc.width > avail then
                        local size = require("snacks.image.util").fit(self.img.file, {
                            width = avail,
                            height = ret.loc.height,
                        }, { info = self.img.info })
                        ret.loc.width, ret.loc.height = size.width, size.height
                    end
                end
                return ret
            end
            placement._sea_clamped = true
        end
    end,
}

plugin.mapping = function()
    -- No mappings: snacks.image attaches to Markdown buffers by itself.
end

return plugin
