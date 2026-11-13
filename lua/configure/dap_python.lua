local plugin = {}

plugin.core = {
    "mfussenegger/nvim-dap-python",
    ft = { "python" },
    init = function() -- Specifies code to run before this plugin is loaded.
    end,

    config = function() -- Specifies code to run after this plugin is loaded
        -- Debugger interpreter: `python` when present, else `python3` (many
        -- servers only ship python3). dap-python falls back to its own lookup
        -- when this is nil.
        local python_path = vim.fn.exepath("python")
        if python_path == "" then
            python_path = vim.fn.exepath("python3")
        end
        require("dap-python").setup(python_path ~= "" and python_path or nil)
        local configurations = require("dap").configurations.python
        for _, configuration in pairs(configurations) do
            configuration.justMyCode = false
        end
    end,
}

plugin.mapping = function() end
return plugin
