-- herdr-nvim: nvim as a per-tab sidebar inside herdr. The nvim half (lua/,
-- plugin/) ships inside the herdr plugin checkout, so reuse that copy rather than
-- installing a second one: HERDR_PLUGIN_ROOT when the caller is herdr-nvim, the
-- linked build at ~/.local/src/herdr-nvim, or herdr's own plugin install dir.
-- Only the fallback (no checkout on this machine) lets lazy.nvim fetch the repo.
-- Loaded only when nvim was started by a herdr plugin (vim.g.herdr_plugin, see
-- lua/core/init.lua); avante and dashboard are off there so the <leader>a
-- keymaps do not collide.
local function herdr_nvim_root()
    local function usable(d)
        return type(d) == "string" and d ~= ""
            and vim.fn.isdirectory(d) == 1
            and vim.fn.filereadable(d .. "/herdr-plugin.toml") == 1
            and vim.fn.filereadable(d .. "/lua/herdr-nvim/init.lua") == 1
    end

    if usable(vim.env.HERDR_PLUGIN_ROOT) then
        return vim.env.HERDR_PLUGIN_ROOT
    end
    local linked = vim.fn.expand("~/.local/src/herdr-nvim")
    if usable(linked) then
        return linked
    end
    local installs = vim.fn.glob(
        vim.fn.expand("~/.config/herdr/plugins/github-installations/chmarax.herdr-nvim-*"),
        false,
        true
    )
    for _, install in ipairs(installs) do
        for _, checkout in ipairs(vim.fn.glob(install .. "/*/checkout", false, true)) do
            if usable(checkout) then
                return checkout
            end
        end
    end
    return nil
end

local plugin = {}
plugin.core = {
    "ChmaraX/herdr-nvim",
    dir = herdr_nvim_root(),
    lazy = false,
    config = function()
        require("herdr-nvim").setup({})
    end,
}
plugin.mapping = function() end
return plugin
