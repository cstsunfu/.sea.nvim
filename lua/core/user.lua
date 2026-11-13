local M = {}
local local_setup = function()
    require("core.local").setup()
end

M.setup = function()
    pcall(local_setup)

    local themes = require("core.themes")

    if os.getenv("GLOBAL_THEME") == "light" then
        themes.setting(themes.configs.material_light)
    else
        themes.setting(themes.configs.vscode_dark)
    end

    -- miniconda when present, else the pynvim venv dotfiles' nvim-sync.sh
    -- creates on remote machines (it hardcodes $HOME/.local/share, so check
    -- that path too when XDG_DATA_HOME points elsewhere). When none exists
    -- leave 'python3_host_prog' unset so Neovim probes python3 from PATH
    -- instead of pointing the python provider at a missing interpreter.
    local python3_prog
    for _, candidate in ipairs({
        vim.g.HOME_PATH .. "/miniconda3/bin/python3",
        vim.g.HOME_PATH .. "/.local/share/nvim/python3-provider/bin/python3",
        vim.fn.stdpath("data") .. "/python3-provider/bin/python3",
    }) do
        if vim.fn.executable(candidate) == 1 then
            python3_prog = candidate
            break
        end
    end

    local user_setting = {
        snips_author = "Sun Fu",
        snips_email = "cstsunfu@gmail.com",
        snips_github = "https://github.com/cstsunfu",
        snips_wechat = "cstsunfu",
    }
    if python3_prog then
        user_setting.python3_host_prog = python3_prog
    end

    for key, value in pairs(user_setting) do
        vim.g[key] = value
    end
end

M.after = function()
    local local_after = function()
        require("core.local").after()
    end
    pcall(local_after)
end

return M
