local plugin = {}

plugin.core = {
    "lervag/vimtex",
    ft = { "tex", "bib", "markdown", "vimwiki" },
    init = function() -- Specifies code to run before this plugin is loaded.
    end,

    config = function() -- Specifies code to run after this plugin is loaded
        vim.g.vimtex_syntax_conceal_disable = 1
        -- Without a TeX toolchain vimtex warns "latexmk is not executable" for
        -- every tex buffer. Disable only the compiler; syntax, folding, toc and
        -- motions keep working.
        if vim.fn.executable("latexmk") == 0 then
            vim.g.vimtex_compiler_enabled = 0
        end
    end,
}

plugin.mapping = function()
    local mappings = require("core.mapping")
end

return plugin
