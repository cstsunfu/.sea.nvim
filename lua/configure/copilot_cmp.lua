local plugin = {}

-- Copilot is manual-only. Loading copilot.lua runs its setup(), which starts
-- the language server and attaches the current buffer, so it must never be
-- loaded by an event or pulled in as a dependency (it used to load on
-- InsertEnter and through avante). :CopilotToggle (<leader>lC) loads both
-- plugins on the first press and flips the language server on/off afterwards.
vim.api.nvim_create_user_command("CopilotToggle", function()
    if package.loaded["copilot"] == nil then
        local ok, err = pcall(function()
            require("lazy").load({ plugins = { "copilot-cmp" } })
        end)
        -- lazy.load() reports a plugin that is not in the specs (e.g. the lsp
        -- group is "coc") only as a notification and does not throw.
        if not ok or package.loaded["copilot"] == nil then
            vim.notify(
                "Copilot is not available: " .. tostring(err or "copilot-cmp is not loaded (lsp group = coc?)"),
                vim.log.levels.ERROR
            )
            return
        end
        -- setup() disables itself when copilot-language-server or node is
        -- missing instead of raising, so check before claiming it started.
        if require("copilot.client").is_disabled() then
            vim.notify("Copilot could not start: copilot-language-server or node is missing", vim.log.levels.ERROR)
            return
        end
        vim.notify("Copilot started", vim.log.levels.INFO)
        return
    end

    local client = require("copilot.client")
    local active = not client.is_disabled()
        and #vim.lsp.get_clients({ name = "copilot" }) > 0
    if active then
        require("copilot.command").disable()
        vim.notify("Copilot stopped", vim.log.levels.INFO)
    else
        require("copilot.command").enable()
        if client.is_disabled() then
            vim.notify("Copilot could not start: copilot-language-server or node is missing", vim.log.levels.ERROR)
            return
        end
        vim.notify("Copilot started", vim.log.levels.INFO)
    end
end, { desc = "Toggle GitHub Copilot (loads it on first use)" })

plugin.core = {
    "zbirenbaum/copilot-cmp",
    -- No event/ft/cmd trigger: only :CopilotToggle loads it.
    lazy = true,
    dependencies = {
        {
            "zbirenbaum/copilot.lua",
            lazy = true,
            config = function()
                require("copilot").setup({
                    suggestion = { enabled = false },
                    panel = { enabled = false },
                    filetypes = {
                        yaml = true,
                        markdown = true,
                        help = false,
                        gitcommit = false,
                        gitrebase = false,
                        hgcommit = false,
                        svn = false,
                        cvs = false,
                        ["."] = false,
                    },
                })
            end,
        },
    },
    init = function() -- Specifies code to run before this plugin is loaded.
    end,

    config = function()
        require("copilot_cmp").setup({
            formatters = {
                label = require("copilot_cmp.format").format_label_text,
                --insert_text = require("copilot_cmp.format").format_insert_text,
                insert_text = require("copilot_cmp.format").remove_existing,
                preview = require("copilot_cmp.format").deindent,
            },
        })
    end,
}

plugin.mapping = function()
    local mappings = require("core.mapping")
    mappings.register({
        mode = "n",
        key = { "<leader>", "l", "C" },
        action = "<cmd>CopilotToggle<cr>",
        short_desc = "Copilot Toggle (manual)",
    })
end

return plugin
