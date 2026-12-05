# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

Personal Neovim configuration built on lazy.nvim. Core goals: fast startup with lazy-loading, controllable memory usage across multiple Neovim instances, and builtin LSP with explicit lifecycle control.

## Useful Commands

### Neovim runtime checks
- `:checkhealth` — Neovim health diagnostics (`:LspInfo` is only an alias for `:checkhealth vim.lsp` now)
- `:Lazy sync` / `:Lazy profile` — Plugin management and startup profiling
- `:Mason` — LSP/formatter binary management

### LSP lifecycle commands
- `:LspStartCurrent` — Start the LSP clients configured for the current filetype
- `:CopilotToggle` / `;lC` — Load GitHub Copilot on the first press, then toggle it on/off
- `:LspStopAll` — Stop all active LSP clients (including a manually started Copilot)
- `:LspStopInactive` — Stop LSP clients not attached to any loaded buffer

### Formatting
- `:FormatDisable[!]` / `:FormatEnable` — toggle autoformat-on-save (`!` = buffer-local)
- `<leader>=` — format the buffer/selection on demand (conform.nvim)

## Architecture

### Boot sequence (`init.lua` -> `core/init.lua`)

```
init.lua                          -- Sets HOME_PATH, CONFIG globals; bootstraps lazy.nvim
  -> core/default.lua             -- Vim options, leader keys, autocmds (large file handling, autochdir, cursorline)
  -> core/user.lua.setup()        -- User config; calls local.lua if present (machine-specific, not tracked by git)
  -> core/plugins.lua.setup()     -- Builds plugin list from feature groups, calls lazy.setup()
  -> hack/init.lua.setup()        -- Pomodoro timer setup
  -> core/plugins.create_mapping()-- Calls .mapping() on every loaded plugin config
  -> hack/init.lua.create_mapping()
  -> core/mapping.lua.setup()     -- Registers prefix groups with which-key
  -> configure.<colorscheme>.setup(vim.g.style)  -- Loads the theme picked by core/themes.lua
  -> core/gui.lua                 -- Neovide-specific settings (only when running in Neovide)
  -> core/after.lua               -- Post-load highlight adjustments (delayed via timer)
  -> core/user.lua.after()        -- User after-hook
```

### Plugin configuration pattern

Every plugin config in `lua/configure/` follows the same contract:

```lua
local plugin = {}
plugin.core = {
    "author/plugin-name",
    event = "...",               -- lazy-loading trigger
    config = function() end,     -- setup code
}
plugin.mapping = function()      -- keymaps via core.mapping.register()
end
return plugin
```

`core/plugins.lua` iterates `vim.g.feature_groups` (defined in `core/init.lua`), requires each config module, merges group-level overrides (like `enabled`, `lazy`), and passes the collected list to `lazy.setup()`. The `loaded_plugins` table tracks which plugins are active at runtime. **A group entry overrides the `enabled` flag inside the plugin file**, and `create_mapping()` calls `.mapping()` on every plugin whose group entry is `enabled = true`, so every config file must define `plugin.mapping` (even as an empty function).

### Feature group system (`core/init.lua`)

Plugins are organized into groups controlled by `vim.g.feature_groups`:
`default`, `lsp` ("builtin"/"coc"/nil), `colorschemes`, `beauty_vim`, `file_and_view`, `special_for_language`, `debug_adapter`, `org_my_life`, `enhance`, `git`.

Setting a group to `false`/`nil` disables all its plugins. The `lsp` group uses a string value to switch between "builtin" and "coc" implementations.

### Keymap system (`core/mapping.lua`)

`mapping.register()` is the central keymap registration function. It:
- Tracks all registered mappings per mode to **detect conflicts at load time**
- Auto-registers 2+ key sequences with which-key for prefix hints
- Supports multi-mode registration via table (`mode = {"n", "v"}`)

Leader: `;` / LocalLeader: `space`. The `'` key is remapped to `;` in normal/visual mode.

### LSP setup (`configure/lsp_config/init.lua`)

- Servers are registered via `vim.lsp.config()` (Neovim 0.11+ native API); capabilities are `cmp_nvim_lsp.default_capabilities()` computed in `configure/lsp_config/init.lua`, and hover/signature/diagnostic handlers live in `configure/lsp_config/default_setting.lua`
- Mason installs the binaries; `mason-lspconfig` runs with `automatic_enable = true`
- **The per-server `autostart` field is documentation only**: it is stored in the config table, but Neovim 0.11 does not read it, and `automatic_enable = true` enables every installed server for its filetypes. Treat `;ls` / `:LspStartCurrent` as "start if not already running", not as the only way servers start
- `filetype_servers` in the mapping section maps filetypes to server names for manual start
- **Copilot is manual-start only**: `require("copilot").setup()` starts its language server, so `configure/copilot_cmp.lua` is `lazy = true` with no event/ft trigger, avante does not depend on it, and `LspStartCurrent` / the idle resume never start it. `:CopilotToggle` (`;lC`) loads copilot.lua + copilot-cmp on the first press and toggles it afterwards
- Clients stop after 30 min idle; they resume on `FocusGained`/`BufEnter`/`InsertEnter`, and only the current buffer is resumed (other loaded buffers stay stopped until reopened or `;ls`)
- Neovim's own deprecation warnings are muted by `vim.deprecate = function() end` in `init.lua`

### Markdown rendering

| Buffer | Renderer | Notes |
|--------|----------|-------|
| markdown files | `render-markdown.nvim` (`configure/render_markdown.lua`) | headings/bullets are left literal; code blocks/tables still render; skips `vim.b.large_buf` and `nofile` buffers; `render_modes` is normal/command/terminal only, so insert and visual modes fall back to the raw source (rendering them made tables draw borders over the still visible `\|` and padding) |
| markdown formulas/diagrams | `snacks.image` (`configure/snacks.lua`) | formulas by `util/latex_math.lua`, ```` ```mermaid ```` blocks by `util/mermaid.lua`, both drawn as images, only in terminals that advertise Kitty graphics (the `cond` checks `KITTY_*`, `WEZTERM_PANE`, `GHOSTTY_RESOURCES_DIR`, `TERM_PROGRAM`, `TERM`; no multiplexer-specific switch); details in the next section |
| Avante sidebar (`ft=Avante`) | `markview.nvim` + `markview-smart-tables.nvim` (`configure/avante.lua`) | tables wider than the sidebar are squeezed; render is skipped while the answer streams and re-run once idle |

### Formulas and diagrams (`util/latex_math.lua`, `util/mermaid.lua`)

**Math does not use snacks' own latex pipeline.** `util/latex_math.lua` ports the renderer of the claude-latex-math Claude Code plugin: `latex` + `dvipng --depth --height` + ImageMagick, cells of 20×40 px at 262 dpi (11pt = one row), inline formulas typeset with `\(..\)` and baseline-aligned, display formulas padded to whole cells, never rescaled. `util/latex_math_commands.lua` is the plugin's allowlist (760 commands / 57 environments); any other formula (`\input`, macros) and `$5 and $10` stay source text. `attach()` (called from `configure/snacks.lua`) wraps `Snacks.image.doc.find` (a math match is replaced by the cached PNG as `src`, or dropped until the async render finishes and then `inline:update()` rescans) and `placement.state` (grid size read from the file name `lm-<hash>.<i|d>c<cols>r<rows>.png`, clamped to the text area `width - textoff - start column`). snacks' `image.math.enabled` is only true when `latex_math.available()` holds (latex, dvipng, magick/convert, the TeX packages; checked once per session).

- **Light on the machine**: formulas are **batched** (one `latex`/`dvipng`/ImageMagick process per up to `limits.batch` = 200 formulas), **one batch at a time**, every child at background priority (`taskpolicy -b` on macOS, `ionice -c3 nice -n19` elsewhere). On-screen formulas go first and alone; the rest of the shown buffer is prefetched nearest-first after 400 ms of quiet. A buffer with more than `limits.max_formulas` = 500 formulas (counted from the text) is **not rendered at all** (one info message); both limits can be set from `lua/core/local.lua` via `require("util.latex_math").limits`. A formula whose line changed or that is being typed is skipped (an `InsertLeave` rescan picks it up). A batch that breaks TeX keeps the pages before the broken formula and requeues the rest (bisect retry); only a missing LaTeX package turns rendering off.
- **Content-addressed cache** `stdpath("cache")/latex-math` (LRU-trimmed to 100 MB): the key hashes `VERSION`, mode, colour, cell size, weight, source and CJK runs, so the same formula is typeset once across buffers, files and sessions. Bump `VERSION` in `latex_math.lua` after any change to how pictures look; old ones are then never read again.
- **One look per page**: `M.look.weight = "bold"` (default; the bold math fonts match the stroke weight of the Claude Code plugin, `"normal"` is plain Computer Modern) and `M.look.color` (`nil` = follow the editor). The ink is the `Normal` foreground when its contrast against the `Normal` background is at least 4.5 (WCAG), otherwise `e0e0e0` / `1f1f1f`, whichever reads better; a transparent theme uses a stand-in from `'background'`. `ColorScheme` and `OptionSet background` rescan every open buffer (200 ms delayed) and queued jobs of an old look are dropped, so after a theme change the page switches as a whole. `M.is_dark()` (judged from the real colours) also picks the mermaid theme. **Do not load `xcolor` in the preamble**: it makes TeX reset the text colour to black at the start of each page, overriding dvipng's `-fg`; colour is pushed with raw `\special{color push rgb ..}` instead (this was the "some formulas are black" bug).
- **CJK in `\text{}`**: latex has no CJK font here, so each CJK run becomes an invisible coloured `\rule` gap of its exact em width (marker colour `rgb(255,0,8k)`), the gaps' boxes are read back with ImageMagick after dvipng, and the glyphs are drawn into them with a system CJK font (PingFang / Hiragino Sans GB / STHeiti / Arial Unicode / Noto CJK / WenQuanYi / `fc-match :lang=zh-cn`; bold approximated with a stroke). Up to `MAX_RUNS` = 30 runs per formula; without a font the formula stays source.
- **Mermaid** (`util/mermaid.lua`, only with `mmdc`; `attach()` runs after latex_math's because it reuses its inline managers): mermaid's `base` theme is built from the editor's own colours (`lm.ink()`, `lm.background()` and mixes of the two for fills, borders and lines; rounded nodes, no drop shadow, a CJK font stack), so a diagram reads like the page and follows a colour scheme change; nodes the author styled keep their colours. `mmdc -c <config> -b transparent -s <scale>`, one at a time at background priority through `util/render_queue.lua`; the browser scale follows the pixel width the diagram is shown with (2 to 5, one extra run at a higher scale when the first picture is narrower than that). Cache `stdpath('cache')/mermaid/mm-<stem>.<w>x<h>s<scale>.png` (hash of version, look, scale and source; LRU 100 MB). A buffer with more than `MAX_BLOCKS` = 40 diagrams is left as source; an invalid diagram shows its reason as an end-of-line note after the opening fence. By default a diagram is drawn the **full width of the text area** but at most 70% of the window height (a tall vertical flowchart is made narrower); the info string of the fence overrides that, and then no height cap applies: `width=60%`, `width=80` (cells), `{width=50%}`, `fit` (natural size, capped to the area). `mmdc` needs a browser: when Chromium was not downloaded, `PUPPETEER_EXECUTABLE_PATH` must be in the environment of the nvim process (processes started before the export, e.g. long-lived multiplexer panes, do not have it; the note then says no browser for mmdc). `configure/snacks.lua` also clamps other images to the text area, which upstream ignores.
- **HTML blocks** (`util/html_block.lua`, needs a Chrome and ImageMagick; `attach()` runs after the other two): a line that starts with `<div`, `<svg` or `<table`, up to the line that closes it (fenced code is skipped; scanned from the text and cached per changedtick), is screenshotted by a headless Chrome (`--headless=new`, device scale 2, transparent background; found through `PUPPETEER_EXECUTABLE_PATH`, `CHROME_PATH` or PATH; `--no-sandbox` only when running as root), laid out at the text width (at most `limits.max_width` = 900 CSS px, in whole cells), trimmed and padded to whole cells. Pictures live in `stdpath('cache')/html-block/hb-<stem>.hc<cols>r<rows>.png`. Text without a colour of its own takes the editor ink; a block written for a white page keeps the colours of its author. The page runs under a content security policy that forbids script and network, and blocks containing script, iframe, form, event handlers or `@import` are never rendered. The `<svg>` match that snacks finds inside a block is dropped (snacks converts it with the ImageMagick renderer: no CJK text, no CSS, low resolution). `limits.max_blocks` = 40.
- **Shared helpers**: `util/image_util.lua` has `room()` (cells of the text area, measured in display cells and aware of wrapping; a byte column was once counted as cells and shrank inline formulas after CJK text), `cell_size()`, `blend()`, LRU `trim()` and `touch()`, `conceal_block_lines()` (hides the source rows left under a block picture with `conceal_lines`, Neovim 0.11.4+ only) and `replay_new_placements()`. `util/render_queue.lua` is the serial queue used by mermaid and html_block (400 ms settle, nearest wanted job first, jobs of an old look dropped).
- **Blank space after opening a file**: pictures were sometimes not drawn until the text was selected (selecting hides and shows the picture, which places it again). `replay_new_placements()` places every new picture a second time 500 ms after the last one appeared. The cause is not proven (seen under a multiplexer that relays graphics) and the workaround had not been checked in a real terminal when this was written.

obsidian.nvim runs with `ui.enable = false`: its in-buffer decorations are
extmark conceals (bullets replaced by `•`, checkboxes by glyphs), and
render-markdown sets `'conceallevel'` to 3 while rendering, which hides even a
conceal's replacement character — the `-`/`*` list markers disappeared in
normal mode. Checkboxes are still drawn, by render-markdown's own component.

The obsidian plugins (`obsidian`, `obsidian_bridge`) are enabled only when the
vault exists: `lua/core/plugins.lua` asks `util.vault_search.exists()`
(`~/MyKB`, the single source of truth for the path). Machines without it skip
them entirely — obsidian.nvim's `setup()` raises `FileNotFoundError` otherwise —
and `util.vault_search.pick()` warns instead of failing.

`headlines.nvim` is disabled (feature-frozen upstream). The custom markdown treesitter query lives in `lua/util/markdown_query.lua` and is installed by `configure/tree_sitter.lua`; markview rewrites the global markdown query when it attaches, so `configure/avante.lua` puts it back afterwards. Never inline that query again in two places.

### Avante (`configure/avante.lua`)

Heavily customised, all via monkeypatches inside the plugin config:

- **Prompt**: `Path.prompts.render_mode("agentic")` is replaced by a compact editor-agent prompt (plus avante's rendered environment block). Project/global `*.avanterules` still win when present.
- **Tools**: `disabled_tools` removes the bash duplicates (git/mv/mkdir/python/undo/think/…); `add_file_to_context` and `remove_file_from_context` cannot be disabled (avante appends them after the filter).
- **Model**: provider `ds41f` (OpenAI-compatible) with `context_window = 1048576`, streaming via `--no-buffer`, `/effort` slash command for the reasoning knob. The endpoint, model and key-variable name come from `AVANTE_ENDPOINT` / `AVANTE_MODEL` / `AVANTE_API_KEY_NAME`; the repository holds no company-specific defaults.
- **History**: message uuids are regenerated with a seeded RNG (upstream `Utils.uuid` reuses Lua's unseeded `math.random`, which overwrote messages in resumed chats); an empty in-memory history is reloaded from disk on `BufEnter`; `get_latest_filename` picks the newest numbered chat file.
- **Browser preview**: `util.avante_preview` (bound to `;ap` / `:AvantePreview`) extracts the conversation into `stdpath('cache')/avante-preview/answer.md` and serves it through markdown-preview.nvim, refreshing while the answer streams. Each turn is an anchored section with a TOC, and the page is opened with the `#turn-N` fragment of the newest turn (markdown-preview's browser function is overridden for that)
- **Rendering**: only the changed tail of the answer buffer is written (`Utils.update_buffer_lines` prefix diff), the forced `:redraw` is skipped, viewport updates are throttled to 120 ms, and the status indicator is drawn in the result window's winbar instead of a `virt_lines` extmark.

### Recent files (`util/recent.lua`, `util/project.lua`)

telescope-frecency keeps its database in `stdpath("state")` (`file_frecency_v2.bin`, v2 backend), so all Neovim instances on the machine share it across tmux sessions and projects; instances watch the file and reload on change.

| Key | Action | Scope |
|-----|--------|-------|
| `;fr` | frecency picker | global |
| `;fh` | grep inside recently used files | global |
| `;fR` | recent files picker | current project root |
| `;fH` | grep inside recently used files | current project root |

### Formatter (`configure/formatter.lua`)

conform.nvim runs on `BufWritePre`; **markdown is excluded** (prettier rewraps prose on every save) and is only formatted on demand with `<leader>=`. Python is formatted automatically with isort + black.

## Multi-instance Memory Strategy

1. LSP clients stop on idle (30 min) and the current buffer resumes them on focus/buffer change.
2. Server registration does not stop `mason-lspconfig` from enabling installed servers for their filetypes — check `:checkhealth vim.lsp` / `lua/configure/lsp_config/init.lua` before assuming a server is dormant.
3. AI plugins (avante, codecompanion) are lazy-loaded and command/event-triggered; Copilot is manual-only (`:CopilotToggle`).
4. Markdown previewing (markview/render-markdown) is skipped for large buffers and only runs when a preview buffer is visible.

## herdr plugin context

When nvim is started by a herdr plugin (`HERDR_PLUGIN_ROOT` or `HERDR_PLUGIN_CONTEXT_JSON` set, e.g. the herdr-nvim sidebar or a herdr-gitview editor), `core/init.lua` sets `vim.g.herdr_plugin`. In that case `configure/herdr_nvim.lua` loads herdr-nvim (reusing the herdr plugin checkout when it can find one), while `avante` and `dashboard` stay unloaded. `configure/nvim_tree.lua` guards avante's global for that case. A plain nvim, including one in a normal herdr pane, is unaffected.

## Configuration Conventions

1. Use lazy-loading for plugins whenever possible.
2. Keep LSP server registration centralized in `lua/configure/lsp_config/init.lua` — do not duplicate across files.
3. Use English comments in code.
4. Prefer targeted edits (small scoped changes) over broad rewrites.
5. Do not introduce always-on background services without clear need.
6. `user.lua` is tracked by git (general user config); `local.lua` is machine-specific and git-ignored.

## Key Paths

| Path | Purpose |
|------|---------|
| `lua/core/` | Initialization, vim settings, plugin loader, keymap system |
| `lua/configure/` | One file per plugin (120+ configs) |
| `lua/configure/lsp_config/` | LSP server definitions and default LSP settings |
| `lua/util/` | Helpers: `global` (large buffers, misc), `highlight`, `project`, `recent`, `markdown_query`, path/json utils |
| `lua/hack/` | Custom features (Pomodoro timer) |
| `ftplugin/` | Filetype-specific settings (lua, python, vimwiki) |
| `readme.md` | User-facing documentation (tracked; keep it in sync with keymaps) |
| `lazy-lock.json` | Plugin version lockfile (git-ignored in this repository) |

## Notes

- `ensure_installed` in Mason controls binary installation, not runtime process spawning.
- macOS Alt key mappings use Unicode characters (`¬`, `˚`, `˙`, `∆`) plus standard `<A-x>` fallbacks for terminals configured to send Meta.
- Large files (>2MB or lines >2000 chars) auto-disable syntax/treesitter/etc via `enable_large_buf()`, which sets the buffer-local `vim.b.large_buf` flag that `tree_sitter.lua` and `render_markdown.lua` read.
- Inactive windows get a `DarkNormal` highlight; side filetypes (NvimTree, Avante, etc.) keep their own background.
- `cmds` in the repo root is an empty stray file, unrelated to the config.
- `nvim-hlslens`'s `CmdlineChanged` handler is wrapped with `vim.schedule` in
  `configure/hlslens.lua`: emcl.nvim's `<expr>` cmdline mappings (Backspace,
  C-a/C-e/C-k, ...) call `setcmdline` inside a textlock, where hlslens opening
  its nearest-match float raised `E565: Not allowed to change text or change
  window`. Keep the wrapper when updating the plugin.
- The save keys (`;ss`, insert `<C-S>`) go through `_G.save_buffer_or_confirm`
  (`core/mapping.lua`): in a dressing.nvim `vim.ui.input` prompt
  (`filetype=DressingInput`, a `'nofile'` float, e.g. herdr-nvim's `;ac`
  comment box) they confirm the input instead of running `:w`, which raises
  E382 on that buffer.
- Personal paths and tools are existence-gated so the same config runs on
  machines that do not have them: `vim.g.HOME_PATH` comes from `$HOME` (not
  `$USER`), obsidian plugins follow `util.vault_search.exists()`, the telescope
  project base dirs and `;fw` check `~/org`/`~/workspace`, the pomodoro creates
  its data dir on first use, `python3_host_prog` is only set when an interpreter
  exists, conform skips format-on-save when no formatter (and no LSP formatter)
  is available, and vimtex disables its compiler when `latexmk` is missing.
  Keep new personal-path code on this pattern: check first, or degrade without
  an error.
- The config targets both Neovim 0.11 and 0.12: diagnostic signs come from
  `vim.diagnostic.config({ signs = { text = …, texthl = … } })` (0.12 dropped
  `sign_define` for them), libuv is accessed as `vim.uv`, and none of 0.12's
  other removals (`vim.diff`, `vim.diagnostic.disable`, `vim.lsp.semantic_tokens.start/stop`,
  `nvim_buf_set_option`/`nvim_win_set_option`) are used. Keep new code to APIs
  available in both versions until the binary is upgraded to 0.12.
