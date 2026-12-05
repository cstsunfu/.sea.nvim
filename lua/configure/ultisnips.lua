local plugin = {}
plugin.core = {
    "SirVer/ultisnips",
    event = "VeryLazy",
    init = function() -- Specifies code to run before this plugin is loaded.
        -- Expand and jump share one key, spelled identically and set here, before
        -- the plugin maps its keys. UltiSnips then maps it to "expand, else jump"
        -- and, while a snippet is active, leaves it alone. With the jump trigger
        -- set later (in `config`) or spelled `<c-l>`, the two compared different and
        -- inside an active snippet (`mo`, `pmat`, ...) the key was remapped to
        -- jump-only: a trigger typed inside it (`=>`) never expanded and the key
        -- left the snippet instead.
        vim.g.UltiSnipsExpandTrigger = "<C-l>"
        vim.g.UltiSnipsJumpForwardTrigger = "<C-l>"
        vim.g.UltiSnipsJumpBackwardTrigger = "<C-h>"
        vim.g.UltiSnipsEditSplit = "vertical"
        vim.g.UltiSnipsListSnippets = "<c-x><c-s>"
        vim.g.UltiSnipsRemoveSelectModeMappings = 0
        -- End-of-line hints for the math snippets of the vim-snippets fork,
        -- and the :MathHelp buffer; no dependency on UltiSnips being loaded.
        require("util.math_hint").setup()
    end,

}

plugin.mapping = function()
    local mappings = require("core.mapping")
    mappings.register({
        mode = "n",
        key = { "<leader>", "s", "e" },
        action = ":UltiSnipsEdit<cr>",
        short_desc = "Test ot",
        silent = true,
    })
    mappings.register({
        mode = "n",
        key = { "<leader>", "s", "m" },
        action = ":MathHelp<cr>",
        short_desc = "Math snippet help",
        silent = true,
    })
end
return plugin
