local plugin = {}

plugin.core = {
    "kevinhwang91/nvim-hlslens",
    event = "VeryLazy",
    init = function() -- Specifies code to run before this plugin is loaded.
    end,

    config = function() -- Specifies code to run after this plugin is loaded
        require("hlslens").setup()

        -- emcl.nvim edits the command line from <expr> mappings, and hlslens
        -- reacts to CmdlineChanged synchronously inside that mapping, where the
        -- nearest-match float cannot be opened or updated: E565 "Not allowed to
        -- change text or change window". Defer the handler one tick so the
        -- rendering happens outside the mapping's textlock. Keep the guards:
        -- the scheduled callback can run after CmdlineLeave (attached=false,
        -- parser=nil) or after :HlSearchLensDisable (debouncedSearch=nil), and
        -- an upstream rename of onChanged must not turn into a nil call.
        local cmdline = require("hlslens.cmdline")
        if type(cmdline.onChanged) == "function" then
            local on_changed = cmdline.onChanged
            cmdline.onChanged = function(self)
                vim.schedule(function()
                    if
                        self.attached
                        and self.parser
                        and self.debouncedSearch
                        and vim.fn.getcmdtype() ~= ""
                    then
                        on_changed(self)
                    end
                end)
            end
        end

        local timer = vim.uv.new_timer()
        timer:start(
            vim.g.after_schedule_time_start + 100,
            0,
            vim.schedule_wrap(function()
                vim.cmd("hi clear HlSearchLens")
                vim.cmd("hi default link HlSearchLens Search")
                vim.cmd("hi clear HlSearchLensNear")
                vim.cmd("hi default link HlSearchLensNear CurSearch")
            end)
        )
    end,
}

plugin.mapping = function()
    local kopts = { noremap = true, silent = true }
    vim.api.nvim_set_keymap(
        "n",
        "n",
        [[<Cmd>execute('normal! ' . v:count1 . 'n')<CR><Cmd>lua require('hlslens').start()<CR>]],
        kopts
    )
    vim.api.nvim_set_keymap(
        "n",
        "N",
        [[<Cmd>execute('normal! ' . v:count1 . 'N')<CR><Cmd>lua require('hlslens').start()<CR>]],
        kopts
    )
    vim.api.nvim_set_keymap("n", "*", [[*<Cmd>lua require('hlslens').start()<CR>]], kopts)
    vim.api.nvim_set_keymap("n", "#", [[#<Cmd>lua require('hlslens').start()<CR>]], kopts)
    vim.api.nvim_set_keymap("n", "g*", [[g*<Cmd>lua require('hlslens').start()<CR>]], kopts)
    vim.api.nvim_set_keymap("n", "g#", [[g#<Cmd>lua require('hlslens').start()<CR>]], kopts)
end

return plugin
