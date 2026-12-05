-- True when this nvim was started by a herdr plugin (the herdr-nvim sidebar
-- daemon, or herdr-gitview's editor). Plugin panes export HERDR_PLUGIN_ROOT and
-- HERDR_PLUGIN_CONTEXT_JSON; a plain nvim in a normal herdr pane only gets
-- HERDR_ENV/HERDR_PANE_ID. Such editors want no dashboard/avante and do want the
-- herdr-nvim integration, so the plugin groups below switch on this flag.
vim.g.herdr_plugin = (vim.env.HERDR_PLUGIN_ROOT or "") ~= ""
    or (vim.env.HERDR_PLUGIN_CONTEXT_JSON or "") ~= ""

vim.g.feature_groups = {
    default = true,
    lsp = "builtin", --"builtin" or "coc" or set to nil/false to disable lsp
    --lsp = "coc", --"builtin" or "coc" or set to nil/false to disable lsp
    colorschemes = true,
    beauty_vim = true,
    file_and_view = true,
    special_for_language = true,
    debug_adapter = true,
    org_my_life = true,
    enhance = true,
    git = true,
}

-- Before any plugin registers treesitter predicates (see the module).
require("util.ts_compat").setup()

require("core.default")

require("core.user").setup()
require("core.plugins").setup()
require("hack").setup({ pomodoro = { dir_path = vim.g.HOME_PATH .. "/org/pomodoro/" }, buf_gc = {} })

require("core.plugins").create_mapping()
require("hack").create_mapping()
require("core.mapping").setup()
require("configure." .. vim.g.colorscheme).setup(vim.g.style)
if vim.g.neovide then
    require("core.gui").setup()
end

require("core.after")
require("core.user").after()
