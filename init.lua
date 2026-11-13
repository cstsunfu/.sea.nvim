vim.deprecate = function() end

-- HOME is the real home even when $USER is unset or disagrees with it (kubectl
-- exec, detached services); the old $USER-based guess pointed the personal
-- paths (~/org, ~/miniconda3, ~/.sea.nvim) at a directory that does not exist.
if vim.env.HOME and vim.env.HOME ~= "" then
    local home = vim.fn.fnamemodify(vim.env.HOME, ":p"):gsub("/$", "")
    vim.g.HOME_PATH = home ~= "" and home or "/"
elseif vim.fn.has("mac") == 1 then
    vim.g.HOME_PATH = "/Users/" .. vim.fn.expand("$USER")
elseif vim.fn.has("unix") == 1 then
    -- if the user is not root
    if vim.fn.expand("$USER") == "root" then
        vim.g.HOME_PATH = "/root"
    else
        vim.g.HOME_PATH = "/home/" .. vim.fn.expand("$USER")
    end
else
    print("configure is only for mac or linux or WSL !")
    vim.g.HOME_PATH = " "
    return
end
vim.g.CONFIG = vim.g.HOME_PATH .. "/.sea.nvim"
vim.o.runtimepath = vim.o.runtimepath .. "," .. vim.g.CONFIG

local lazypath = vim.fn.stdpath("data") .. "/lazy/lazy.nvim"
if not vim.uv.fs_stat(lazypath) then
    vim.fn.system({
        "git",
        "clone",
        "--filter=blob:none",
        "https://github.com/folke/lazy.nvim.git",
        "--branch=stable", -- latest stable release
        lazypath,
    })
end
vim.opt.rtp:prepend(lazypath)
require("core")
