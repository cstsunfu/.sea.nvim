local plugin = {}

plugin.core = {
    "WhoIsSethDaniel/mason-tool-installer.nvim",
    event = "VeryLazy",
    dependencies = { "williamboman/mason.nvim" },
    init = function() -- Specifies code to run before this plugin is loaded.
    end,

    config = function() -- Specifies code to run after this plugin is loaded
        -- Mason installs pypi tools into a venv. Without `python3 -m venv`
        -- (ensurepip) or with a python older than 3.10 (black, isort) every
        -- attempt fails, so skip them there instead of erroring on each start.
        local python_ok
        local function has_python_venv()
            if python_ok == nil then
                -- vim.fn.system() raises E475 when the command is not
                -- executable, and mason-tool-installer evaluates every
                -- condition on each check, so guard before calling it: an
                -- exception here aborts the whole install round (including the
                -- tools that have nothing to do with python).
                if vim.fn.executable("python3") == 0 then
                    python_ok = false
                else
                    local ok = pcall(vim.fn.system, {
                        "python3",
                        "-c",
                        "import ensurepip, sys; sys.exit(sys.version_info < (3, 10))",
                    })
                    python_ok = ok and vim.v.shell_error == 0
                end
            end
            return python_ok
        end
        -- Utilities for creating configurations
        require("mason-tool-installer").setup({
            -- a list of all tools you want to ensure are installed upon
            -- start; they should be the names Mason uses for each tool
            ensure_installed = {
                -- you can pin a tool to a particular version
                { "golangci-lint", version = "v1.47.0" },
                -- you can turn off/on auto_update per tool
                { "stylua", auto_update = false },
                { "codespell", condition = has_python_venv },
                "sql-formatter",
                { "sqlfmt", condition = has_python_venv },
                "prettierd",
                { "isort", condition = has_python_venv },
                { "black", condition = has_python_venv },
                { "clang-format", condition = has_python_venv },
                "eslint-lsp",
            },

            auto_update = false,

            -- :MasonToolsUpdate to install tools and check for updates.
            -- Default: true
            run_on_start = true,
            -- e.g.: 5000 = 5 second delay, 10000 = 10 second delay, etc...
            -- Default: 0
            start_delay = 3000, -- 3 second delay

            debounce_hours = 5, -- at least 5 hours between attempts to install/update
        })
        vim.api.nvim_create_autocmd("User", {
            pattern = "MasonToolsStartingInstall",
            callback = function()
                vim.schedule(function()
                    print("mason-tool-installer is starting")
                end)
            end,
        })
        vim.api.nvim_create_autocmd("User", {
            pattern = "MasonToolsUpdateCompleted",
            callback = function(e)
                vim.schedule(function()
                    print(vim.inspect(e.data)) -- print the table that lists the programs that were installed
                end)
            end,
        })
    end,
}

plugin.mapping = function() end

return plugin
