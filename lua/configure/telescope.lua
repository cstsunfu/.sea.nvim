local plugin = {}

plugin.core = {
    "nvim-telescope/telescope.nvim",
    dependencies = {
        { "nvim-lua/popup.nvim" },
        { "nvim-lua/plenary.nvim" },
        { "tami5/sqlite.lua" },
        { "tami5/sql.nvim" },
        { "nvim-telescope/telescope-file-browser.nvim" },
        {
            "nvim-telescope/telescope-frecency.nvim",
            after = "telescope.nvim",
        },
        {
            "nvim-telescope/telescope-project.nvim",
            after = "telescope.nvim",
        },
        {
            "nvim-telescope/telescope-fzf-native.nvim",
            build = "make",
        },
    },

    init = function() -- Specifies code to run before this plugin is loaded.
    end,

    config = function() -- Specifies code to run after this plugin is loaded
        local actions = require("telescope.actions")
        require("telescope").load_extension("project")
        local action_state = require("telescope.actions.state")

        local custom_actions = {}

        function custom_actions.fzf_multi_select(prompt_bufnr)
            local picker = action_state.get_current_picker(prompt_bufnr)
            local num_selections = table.getn(picker:get_multi_selection())

            if num_selections > 1 then
                -- actions.file_edit throws - context of picker seems to change
                --actions.file_edit(prompt_bufnr)
                actions.send_selected_to_qflist(prompt_bufnr)
                actions.open_qflist()
            else
                actions.file_edit(prompt_bufnr)
            end
        end

        -- disalbe large file preview, https://github.com/nvim-telescope/telescope.nvim/issues/623#:~:text=Ignore%20files%20bigger%20than%20a%20threshold.%20Make%20sure%20you%20are%20on%20current%20master%2C%20i%20pushed%20a%20fix%20to%20make%20this%20work%3A
        local previewers = require("telescope.previewers")

        local previewers_utils = require("telescope.previewers.utils")
        local trunc_large_file_previewer_maker = function(filepath, bufnr, opts)
            opts = opts or {}

            local max_size = 100000
            filepath = vim.fn.expand(filepath)
            vim.uv.fs_stat(filepath, function(_, stat)
                if not stat then
                    return
                end
                if stat.size > max_size then
                    local cmd = { "head", "-c", max_size, filepath }
                    previewers_utils.job_maker(cmd, bufnr, opts)
                else
                    previewers.buffer_previewer_maker(filepath, bufnr, opts)
                end
            end)
        end

        require("telescope").setup({
            defaults = {
                vimgrep_arguments = {
                    "rg",
                    "--color=never",
                    "--no-heading",
                    "--with-filename",
                    "--line-number",
                    "--column",
                    "--smart-case",
                },
                prompt_prefix = " ",
                selection_caret = "➤ ",
                entry_prefix = "  ",
                initial_mode = "insert",
                selection_strategy = "reset",
                sorting_strategy = "descending",
                layout_strategy = "horizontal",
                history = {
                    path = "~/.local/share/nvim/telescope_history.sqlite3",
                },
                layout_config = {
                    horizontal = {
                        mirror = false,
                    },
                    vertical = {
                        mirror = false,
                    },
                },
                file_sorter = require("telescope.sorters").get_fuzzy_file,
                file_ignore_patterns = {},
                generic_sorter = require("telescope.sorters").get_generic_fuzzy_sorter,
                winblend = 0,
                border = {},
                borderchars = { "─", "│", "─", "│", "╭", "╮", "╯", "╰" },
                color_devicons = true,
                use_less = true,
                path_display = {},
                set_env = { ["COLORTERM"] = "truecolor" }, -- default = nil,
                file_previewer = require("telescope.previewers").vim_buffer_cat.new,
                grep_previewer = require("telescope.previewers").vim_buffer_vimgrep.new,
                qflist_previewer = require("telescope.previewers").vim_buffer_qflist.new,

                -- Developer configurations: Not meant for general override
                -- buffer_previewer_maker = require 'telescope.previewers'.buffer_previewer_maker,
                -- disable preview for large file
                -- trunc preview for large file
                buffer_previewer_maker = trunc_large_file_previewer_maker,
                mappings = {
                    i = {
                        ["<esc>"] = actions.close,
                        ["<C-o>"] = custom_actions.fzf_multi_select,
                        ["<C-j>"] = actions.cycle_history_next,
                        ["<C-k>"] = actions.cycle_history_prev,
                    },
                    n = {
                        ["<esc>"] = actions.close,
                        ["<C-o>"] = custom_actions.fzf_multi_select,
                    },
                },
            },
            extensions = {
                frecency = {
                    show_scores = false,
                    show_unindexed = true,
                    -- The start-up DB check asks "remove N entries?" through vim.ui.select;
                    -- dressing opens a nested telescope picker for it and leaves insert
                    -- mode behind, so telescope's initial "A" key gets typed into the
                    -- prompt on the first <leader>fr of a session. Skip the check.
                    auto_validate = false,
                    -- "v2" is the newer algorithm (exponential decay, 3 day
                    -- half-life) and the one upstream keeps; v1 is deprecated
                    -- since 1.2 and removed in 2.0. Starting from v1 data it
                    -- migrates automatically on first use.
                    db_version = "v2",
                    -- The plugin's defaults plus the project-local git dirs; the
                    -- list replaces the defaults rather than extending them.
                    ignore_patterns = { "*.git/*", "*/tmp/*", "term://*" },
                    workspaces = {},
                },
                project = {
                    -- Only directories that exist here: a base dir missing on
                    -- this machine (e.g. ~/org on a server) makes the project
                    -- picker list nothing useful there.
                    base_dirs = (function()
                        local dirs = {}
                        for _, dir in ipairs({
                            "~/.sea.nvim",
                            "~/org",
                            "~/.dotfiles",
                            { "~/workspace", max_depth = 4 },
                        }) do
                            local path = type(dir) == "table" and dir[1] or dir
                            if vim.fn.isdirectory(vim.fn.expand(path)) == 1 then
                                table.insert(dirs, dir)
                            end
                        end
                        return dirs
                    end)(),
                    hidden_files = true, -- default: false
                },
                -- TODO: switch fuzzy and exact, currently use the telescope-fzf-native
                -- https://github.com/nvim-telescope/telescope.nvim/issues/930
                fzf = {
                    fuzzy = true, -- false will only do exact matching
                    override_generic_sorter = true, -- override the generic sorter
                    override_file_sorter = true, -- override the file sorter
                    case_mode = "smart_case", -- or "ignore_case" or "respect_case"
                    -- the default case_mode is "smart_case"
                },
            },
        })
        require("telescope").load_extension("fzf")
        require("telescope").load_extension("frecency")
        require("telescope").load_extension("file_browser")
    end,
}

plugin.mapping = function()
    local mappings = require("core.mapping")

    -- ~/org/wiki is a personal wiki that does not exist on every machine; a
    -- missing cwd would only open an empty picker.
    _G.telescope_find_wiki = function()
        local wiki = vim.fn.expand("~/org/wiki")
        if vim.fn.isdirectory(wiki) == 0 then
            vim.notify("Wiki directory not found: " .. wiki, vim.log.levels.WARN)
            return
        end
        require("telescope.builtin").find_files({ cwd = wiki })
    end
    mappings.register({
        mode = "n",
        key = { "<leader>", "f", "f" },
        action = "<cmd>lua require('telescope.builtin').find_files()<cr>",
        short_desc = "Find Files",
        silent = true,
    })
    mappings.register({
        mode = "n",
        key = { "<leader>", "f", "B" },
        action = "<cmd>Telescope file_browser<cr>",
        short_desc = "File Browser",
        silent = true,
    })

    mappings.register({
        mode = "n",
        key = { "<leader>", "f", "r" },
        action = "<Cmd>lua require('telescope').extensions.frecency.frecency{ sorter = require('telescope.config').values.file_sorter()}<CR>",
        short_desc = "Find Recent/History",
        silent = true,
    })

    mappings.register({
        mode = "n",
        key = { "<leader>", "f", "q" },
        action = "<cmd>lua require('telescope.builtin').live_grep()<cr>",
        short_desc = "Find Query",
        silent = true,
    })

    mappings.register({
        mode = "n",
        key = { "<leader>", "f", "l" },
        action = "<cmd>lua require('telescope.builtin').current_buffer_fuzzy_find({skip_empty_lines=true})<cr>",
        short_desc = "Find Lines",
        silent = true,
    })

    mappings.register({
        mode = "n",
        key = { "<leader>", "f", "b" },
        action = "<cmd>lua require('telescope.builtin').buffers()<cr>",
        short_desc = "Find Buffers",
        silent = true,
    })

    mappings.register({
        mode = "n",
        key = { "<leader>", "f", "c" },
        action = "<cmd>lua require('telescope.builtin').command_history()<cr>",
        short_desc = "Find Command History",
        silent = true,
        noremap = true,
    })

    mappings.register({
        mode = "n",
        key = { "<leader>", "f", "d" },
        action = "<cmd>lua require 'telescope.builtin'.find_files{ cwd = vim.g.HOME_PATH .. '/.sea.nvim'}<cr>",
        short_desc = "Open Dotfiles                  ",
        silent = true,
        noremap = true,
    })

    mappings.register({
        mode = "n",
        key = { "<leader>", "f", "w" },
        action = "<cmd>lua _G.telescope_find_wiki()<cr>",
        short_desc = "Find Wiki",
        silent = true,
    })

    mappings.register({
        mode = "n",
        key = { "<leader>", "f", "j" },
        -- autochdir keeps cwd at the current file's directory, so search from the
        -- project root instead (git / package manager / build files), cwd as fallback.
        action = "<cmd>lua require 'telescope.builtin'.find_files{ cwd = vim.fs.root(0, { '.git', '.hg', 'pyproject.toml', 'setup.py', 'package.json', 'go.mod', 'Cargo.toml', 'Makefile' }) or vim.fn.getcwd()}<cr>",
        short_desc = "Find Project Files",
        silent = true,
    })
    mappings.register({
        mode = "n",
        key = { "<leader>", "f", "h" },
        -- Grep inside the most recently used files only (shared frecency db),
        -- instead of the whole project.
        action = "<Cmd>lua require('util.recent').grep()<CR>",
        short_desc = "Grep Recent Files",
        silent = true,
        noremap = true,
    })

    mappings.register({
        mode = "n",
        key = { "<leader>", "f", "R" },
        -- Same as ;fr, but only files under the current project root.
        action = "<Cmd>lua require('util.recent').pick({ root = require('util.project').root() })<CR>",
        short_desc = "Recent Files (Project)",
        silent = true,
    })

    mappings.register({
        mode = "n",
        key = { "<leader>", "f", "H" },
        -- Same as ;fh, but only files under the current project root.
        action = "<Cmd>lua require('util.recent').grep({ root = require('util.project').root() })<CR>",
        short_desc = "Grep Recent (Project)",
        silent = true,
    })
    mappings.register({
        mode = "n",
        key = { "<leader>", "f", "p" },
        action = "<Cmd>lua require'telescope'.extensions.project.project{}<CR>",
        short_desc = "Find Project",
        silent = true,
        noremap = true,
    })
    mappings.register({
        mode = "n",
        key = { "<leader>", "s", "p" },
        action = '<Cmd>lua require("telescope._extensions.project.actions").add_project_cwd()<CR>',
        short_desc = "Save Project",
        silent = true,
        noremap = true,
    })

    mappings.register({
        mode = "n",
        key = { "<leader>", "f", "m" },
        action = "<cmd>lua require('telescope.builtin').keymaps()<cr>",
        short_desc = "Find All Mappings",
        silent = true,
        noremap = true,
    })
    mappings.register({
        mode = "n",
        key = { "<leader>", "f", ";" },
        action = nil,
        short_desc = "Find More",
        silent = true,
        noremap = true,
    })
    mappings.register({
        mode = "n",
        key = { "<leader>", "f", ";", "r" },
        action = "<cmd>lua require('telescope.builtin').registers()<cr>",
        short_desc = "Find Registers",
        silent = true,
        noremap = true,
    })
    mappings.register({
        mode = "n",
        key = { "<leader>", "f", ";", "h" },
        action = "<cmd>lua require('telescope.builtin').highlights()<cr>",
        short_desc = "Find Highlights",
        silent = true,
        noremap = true,
    })
    mappings.register({
        mode = "n",
        key = { "<leader>", "f", ";", "t" },
        action = "<cmd>lua require('telescope.builtin').colorscheme()<cr>",
        short_desc = "Find Themes",
        silent = true,
        noremap = true,
    })

    mappings.register({
        mode = "n",
        key = { "<leader>", "f", ";", "p" },
        action = "<cmd>lua require('telescope.builtin').planets()<cr>",
        short_desc = "Find Planets",
        silent = true,
        noremap = true,
    })

    mappings.register({
        mode = "n",
        key = { "<leader>", "f", ";", "g" },
        action = "<cmd>lua require('telescope.builtin').git_commits()<cr>",
        short_desc = "Find Git Commits",
        silent = true,
        noremap = true,
    })

    mappings.register({
        mode = "n",
        key = { "<leader>", "f", ";", "G" },
        action = "<cmd>lua require('telescope.builtin').git_bcommits()<cr>",
        short_desc = "Find Git Commits(buffer)",
        silent = true,
        noremap = true,
    })

    mappings.register({
        mode = "n",
        key = { "<leader>", "f", ";", "j" },
        action = "<cmd>lua require('telescope.builtin').jumplist()<cr>",
        short_desc = "Find Jump List",
        silent = true,
        noremap = true,
    })
    mappings.register({
        mode = "n",
        key = { "<leader>", "f", ";", "m" },
        action = "<cmd>lua require('telescope.builtin').marks()<cr>",
        short_desc = "Find Marks",
        silent = true,
        noremap = true,
    })
end
return plugin
