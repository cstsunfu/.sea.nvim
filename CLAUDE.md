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
| markdown formulas/diagrams | `snacks.image` (`configure/snacks.lua`) | formulas by `util/latex_math.lua`, ```` ```mermaid ```` blocks by `util/mermaid.lua`, `<div>`/`<svg>`/`<table>` cards by `util/html_block.lua`, Excalidraw scenes by `util/excalidraw.lua` (drawn only by `:ExcalidrawRender`), all drawn as images, only in terminals that advertise Kitty graphics (the `cond` checks `KITTY_*`, `WEZTERM_PANE`, `GHOSTTY_RESOURCES_DIR`, `TERM_PROGRAM`, `TERM`; no multiplexer-specific switch); details in the next section |
| Avante sidebar (`ft=Avante`) | `markview.nvim` + `markview-smart-tables.nvim` (`configure/avante.lua`) | tables wider than the sidebar are squeezed; render is skipped while the answer streams and re-run once idle |

### Formulas and diagrams (`util/latex_math.lua`, `util/mermaid.lua`)

**Math does not use snacks' own latex pipeline.** `util/latex_math.lua` ports the renderer of the claude-latex-math Claude Code plugin: `latex` + `dvipng --depth --height` + ImageMagick, cells of 20×40 px at 262 dpi (11pt = one row), inline formulas typeset with `\(..\)` and baseline-aligned, display formulas padded to whole cells, never rescaled. `util/latex_math_commands.lua` is the plugin's allowlist (760 commands / 57 environments); any other formula (`\input`, macros) and `$5 and $10` stay source text. Exception: `\N` `\Z` `\R` and `\bra` `\ket` `\braket` (what the math snippets write and the browser preview's KaTeX knows) are allowed because `document()` defines them itself with `\providecommand` (`OWN_MACROS`/`OWN_PREAMBLE`); a formula can never define a macro of its own. `attach()` (called from `configure/snacks.lua`) wraps `Snacks.image.doc.find` (a math match is replaced by the cached PNG as `src`, or dropped until the async render finishes and then `inline:update()` rescans) and `placement.state` (grid size read from the file name `lm-<hash>.<i|d>c<cols>r<rows>.png`, clamped to the text area `width - textoff - start column`). snacks' `image.math.enabled` is only true when `latex_math.available()` holds (latex, dvipng, magick/convert, the TeX packages; checked once per session).

- **Light on the machine**: formulas are **batched** (one `latex`/`dvipng`/ImageMagick process per up to `limits.batch` = 200 formulas), **one batch at a time**, every child at background priority (`taskpolicy -b` on macOS, `ionice -c3 nice -n19` elsewhere). On-screen formulas go first and alone; the rest of the shown buffer is prefetched nearest-first after 400 ms of quiet. A buffer with more than `limits.max_formulas` = 500 formulas (counted from the text) is **not rendered at all** (one info message); both limits can be set from `lua/core/local.lua` via `require("util.latex_math").limits`. A formula whose line changed or that is being typed is skipped (an `InsertLeave` rescan picks it up). A batch that breaks TeX keeps the pages before the broken formula and requeues the rest (bisect retry); only a missing LaTeX package turns rendering off.
- **Editing is never covered by a picture** (`held` in `latex_math.lua`): while the cursor is inside a formula in insert, replace or visual mode, the scan drops its match — a picture already placed is closed, and the formula is neither queued nor prefetched — and it stays held after the mode ends until the cursor leaves that range; leaving insert mode alone does not bring it back, because a hand edit often starts right there. The check is per match range (`contains`, the end column counts as inside, i.e. where the cursor sits right after typing the closing `$`), refreshed from each parse; moving the cursor is handled without a parse through the ranges of the last scan, so typing costs no extra treesitter work, and `zone` still keeps the held formula (matched by its full range, not by row) out of a batch. `find_visible()` scans every window separately: a scan that does not cover the cursor's line never releases the hold, and a formula is released only when the cursor is outside the stored range (a window scan can start below the first line of a tall formula and not report it). Entering insert mode with changed text records the position and changedtick, so a scan that runs after the cursor has already moved cannot hold the wrong formula. A `WinEnter`/`BufEnter`/`CursorMoved` burst schedules one rescan per buffer, and the hold is per buffer: two split windows on the same buffer show the formula as source in both while it is edited in one. Late scan callbacks after the buffer is gone are dropped (`nvim_buf_is_valid`), and `BufWipeout`/`BufDelete`/`BufUnload` clear the state. A held formula never appears through `replay_new_placements` either, because no placement exists.
- **Mermaid diagrams and HTML cards follow the same rule** (`util/block_hold.lua`, called by both `util/mermaid.lua` and `util/html_block.lua`): while the cursor is on the block's source lines in insert, replace, visual or select mode, the wrapper drops the match in `doc.find`, so snacks closes the picture and its `conceal_lines` extmark and the fence/HTML shows; after the mode ends it stays source until the cursor leaves those lines, and moving inside the block does not draw it again. Entry is taken on `InsertEnter` and on `ModeChanged` into visual/select (a text change rescans through snacks' own `on_lines`); release only from `CursorMoved`/`WinEnter`/`BufEnter` once the cursor is outside the stored range. **A visual or select selection hides every block it touches**, wherever the cursor is: `M.hidden` also asks the current selection (`line("v")`..`line(".")`, any of `v`, `V`, CTRL-V, `s`, `S`, CTRL-S), `sync_selection` rescans when the set of covered blocks changes (on `CursorMoved`, and on `ModeChanged` into or out of a selection), so a block turns into source when the selection grows over it and comes back when the selection shrinks away from it or ends. The blocks come from `seen[buf]`, every block that any window's scan reported since the last text change (not only the window that holds the cursor: with two windows on one buffer the selection can reach a block that only the other window scanned, which used to leave its picture up until some other event rescanned). Before this only the block under the cursor was held, so a selection started in a table and extended upward drew the table again. The range is line-based (`M.editing`, `contains`, `M.hidden` — no column). `ranges[buf]` is kept per renderer (`"chart"` / `"html"`): both wrap the same `doc.find` for one buffer and would otherwise overwrite each other's list. A scan of a window that does not cover the cursor's line neither replaces the stored ranges nor decides about the hold (two split windows are scanned separately). Rescans go through `util.latex_math.managers[buf]:update()`, the path formulas already use; `InsertLeave` rescans while a hold is active even if no picture is drawn (a held block has no placement, so `imgs` is empty). The hold is per buffer — two split windows show the block as source in both — and a held diagram's end-of-line error note is cleared. `BufWipeout`/`BufDelete`/`BufUnload` clear the state.
- **Content-addressed cache** `stdpath("cache")/latex-math` (LRU-trimmed to 100 MB): the key hashes `VERSION`, mode, colour, cell size, weight, source and CJK runs, so the same formula is typeset once across buffers, files and sessions. Bump `VERSION` in `latex_math.lua` after any change to how pictures look; old ones are then never read again. The cell size is in the key on purpose: a picture is drawn at exactly the pixels of one terminal cell, so after a font zoom the next rescan typesets the visible formulas again at the new size (a batch of 60 is two processes, about 0.25 s of CPU) instead of letting the terminal resample them.
- **One look per page**: `M.look.weight = "bold"` (default; the bold math fonts match the stroke weight of the Claude Code plugin, `"normal"` is plain Computer Modern) and `M.look.color` (`nil` = follow the editor). The ink is the `Normal` foreground when its contrast against the `Normal` background is at least 4.5 (WCAG), otherwise `e0e0e0` / `1f1f1f`, whichever reads better; a transparent theme uses a stand-in from `'background'`. `ColorScheme` and `OptionSet background` rescan every open buffer (200 ms delayed) and queued jobs of an old look are dropped, so after a theme change the page switches as a whole. `M.is_dark()` (judged from the real colours) also picks the mermaid theme. **Do not load `xcolor` in the preamble**: it makes TeX reset the text colour to black at the start of each page, overriding dvipng's `-fg`; colour is pushed with raw `\special{color push rgb ..}` instead (this was the "some formulas are black" bug).
- **CJK in `\text{}`**: latex has no CJK font here, so each CJK run becomes an invisible coloured `\rule` gap of its exact em width (marker colour `rgb(255,0,8k)`), the gaps' boxes are read back with ImageMagick after dvipng, and the glyphs are drawn into them with a system CJK font (PingFang / Hiragino Sans GB / STHeiti / Arial Unicode / Noto CJK / WenQuanYi / `fc-match :lang=zh-cn`; bold approximated with a stroke). Up to `MAX_RUNS` = 30 runs per formula; without a font the formula stays source.
- **Mermaid** (`util/mermaid.lua`, only with `mmdc`; `attach()` runs after latex_math's because it reuses its inline managers; it needs no TeX — `latex_math.attach()` runs even without the toolchain to capture those managers, and only the formula work is skipped): mermaid's `base` theme is built from the editor's own colours (`lm.ink()`, `lm.background()` and mixes of the two for fills, borders and lines; rounded nodes, no drop shadow, a CJK font stack), so a diagram reads like the page and follows a colour scheme change; nodes the author styled keep their colours. `mmdc -c <config> -b transparent -s <scale>`, one at a time at background priority through `util/render_queue.lua`; the browser scale follows the pixel width the diagram is shown with (2 to 5, one extra run at a higher scale when the first picture is narrower than that; a diagram with a height cap, i.e. one without a width in its fence, is first drawn at scale 2 and enlarged only for the width it really gets after the cap, and no picture exceeds `MAX_PIXELS` = 12 M pixels: before, a tall flowchart was rendered for the full text width at 5x, 40 to 108 MB decoded, and then shown 30 cells wide). Cache `stdpath('cache')/mermaid/mm-<stem>.<w>x<h>s<scale>n<natural>.png` (hash of version, look, scale and source; LRU 100 MB). The file's pixels stay apart from `n<natural>`, the diagram's width at scale 1 taken before any resampling: a picture shrunk under `pixel_cap()` no longer carries its natural width, and `fit` (and only `fit`) sizes by the diagram, not by the shrunken file. A buffer with more than `MAX_BLOCKS` = 40 diagrams is left as source; an invalid diagram shows its reason as an end-of-line note after the opening fence. By default a diagram is drawn the **full width of the text area** but a diagram taller than `limits.height` (70%) of the window is made narrower to fit it, never narrower than `limits.min_cols` (100 cells, where its text is as tall as the editor's own; narrower is too small to read), so a tall vertical flowchart runs past the window and is scrolled through (both limits can be set from `lua/core/local.lua` via `require('util.mermaid').limits`; `min_cols` is part of the cache key); the info string of the fence overrides that, and then no height cap applies: `width=60%`, `width=80` (cells), `{width=50%}`, `fit` (natural size, capped to the area). `mmdc` needs a browser: when Chromium was not downloaded, `PUPPETEER_EXECUTABLE_PATH` must be in the environment of the nvim process (processes started before the export, e.g. long-lived multiplexer panes, do not have it; the note then says no browser for mmdc). `configure/snacks.lua` also clamps other images to the text area, which upstream ignores.
- **HTML blocks** (`util/html_block.lua`, needs a Chrome and ImageMagick — not TeX; `attach()` runs after the other two): a line that starts with `<div`, `<svg` or `<table`, up to the line that closes it (fenced code is skipped; scanned from the text and cached per changedtick), is screenshotted by a headless Chrome (`--headless=new`, device scale 2, transparent background; found in the same order as the shared worker: `SEA_CHROME`, `PUPPETEER_EXECUTABLE_PATH`, `CHROME_PATH`, the usual names on PATH, then the places this system installs a browser that is not on PATH — the macOS app bundles, the Program Files directories on Windows; `--no-sandbox` only when running as root), laid out at the text width (at most `limits.max_width` = 900 CSS px, in whole cells), trimmed and padded to whole cells. Pictures live in `stdpath('cache')/html-block/hb-<stem>.hc<cols>r<rows>.png`. The cropped page is also kept on its own (`shot-<hash>.png`, keyed by the layout width rounded to 8 px, the scale, the ink and the text), so a font zoom pads the same page into the new cells instead of starting Chrome again; only the CSS width is in that key, because the page itself does not depend on the terminal's pixel geometry. Text without a colour of its own takes the editor ink; a block written for a white page keeps the colours of its author. The page runs under a content security policy that forbids script and network, and blocks containing script, iframe, form, event handlers or `@import` are never rendered. The `<svg>` match that snacks finds inside a block is dropped (snacks converts it with the ImageMagick renderer: no CJK text, no CSS, low resolution). `limits.max_blocks` = 40. A block with blank lines inside breaks in **markdown-preview.nvim** (`;mp`), not here: its page parses with markdown-it, which follows CommonMark and ends a raw HTML block at the first blank line, so the rest of a diagram becomes Markdown (`<text>` lines turn into paragraphs and the card disappears); the same copies also get `md_table.escape_code_pipes(buf)`: GFM, which markdown-it follows, splits a table row at every pipe that is not escaped, even inside a code span (`` `lr|` `` became two cells in the browser while the editor, whose `md_table.split_row` protects code spans, drew it right), so the pipes inside code spans of table rows are written as `\|` in the copy only. `M.compact(buf)` drops those blank lines (whitespace only) from the scratch copy `util.obsidian_preview` hands to markdown-preview, so both views agree while the file itself keeps its layout; the Avante browser preview (`util.avante_preview`) applies the same compaction to its copy (an answer with a `<div>`/`<svg>` card draws the same in both). Whitespace-significant content is respected: a blank line inside `<pre>` becomes `<!-- -->` (renders as the same blank line, but markdown-it does not end the block there), and blank lines inside `<textarea>` are kept as they are (a textarea shows a comment as text).
- **Excalidraw** (`util/excalidraw.lua`, renderer vendored — no package to install): `lua/util/excalidraw/renderer.js` (524 KB) and `fonts/*.woff2` (432 KB) are the export bundle `@excalidraw/cli` publishes (MIT, the upstream 0.18 export code), so the hand-drawn look, arrows, containers, embedded images and fonts are exactly what excalidraw.com exports; CJK and emoji fall back to the system fonts (PingFang, Apple Color Emoji) because a missing bundled face is requested and aborted. `attach()` runs after html_block's. Scenes are scanned from the text (cached per changedtick): a fenced `excalidraw` block, and a `json` fence whose body is a scene (`"elements"` and `"type": "excalidraw"`, which is how the Obsidian Excalidraw plugin writes `## Drawing` in an `.excalidraw.md`). The picture is drawn by the shared worker's `excalidraw` kind: it serves the bundle from the fake origin `http://excalidraw-renderer.local` (the origin the bundle imports its fonts from) and aborts every other request, then calls the bundle's `exportToCanvas` — the worker writes the returned canvas, not an element screenshot. Transparent background, in the editor's theme (`lm.is_dark()` → `theme: "dark"`, which lightens unstyled strokes). Cache `stdpath('cache')/excalidraw/ex-<stem>.hc<cols>r<rows>.png` (stem: `VERSION`, theme, target width, pixel cap, scene; LRU 100 MB). The scene is drawn at the text area's device width capped at `limits.max_width` CSS px; a picture taller than `limits.height` of the window is drawn again at a narrower width (a vector re-render, not a raster resize; never below `limits.min_cols`), then padded to whole cells with ImageMagick. **A scene is never rendered by itself** — that starts a Chrome and the export code, too much for a file that merely passes by: `:ExcalidrawRender` draws the scene under the cursor and `:ExcalidrawRender!` every scene of the buffer (`M.start(buf, all)`), with the job marked `explicit` so `wanted()` does not drop it for being far from the window. The scan only ever *shows* a picture that is already in the cache or the queue's ready set, so scrolling back to a drawn scene costs nothing; there is no `max_blocks` limit left (the cost is the explicit command). A scene the user asked for and that failed keeps its reason as an end-of-line note. The source rows conceal like an HTML block's (the injected match is type `html`, and the module installs the same `conceal` override in case `util.html_block` is not attached), and `util/block_hold.lua` holds it while the cursor is inside it in insert/visual mode. Whole `.excalidraw` files are not rendered — snacks has no document manager for their filetype; the Obsidian `.excalidraw.md` is.
- **`<C-l>` is one key for expand and jump** (`configure/ultisnips.lua`): the expand and forward-jump triggers are both set to `<C-l>` in `init`, before UltiSnips maps its keys. They used to be set in two places (`init` and `config`, the latter spelled `<c-l>`), so UltiSnips saw two different triggers and, while a snippet was active (`mo`, `mat`, ...), remapped the key to jump-only: a trigger typed inside it (`a =>`) never expanded and `<C-l>` left the snippet. Verified headless with `mo` + `a =>` + `<C-l>` -> `a \implies` and `mat(22; fill=0; diag=d)` inside `mo`.
- **`j`/`k` cross a block picture as one step** (`util/block_nav.lua`, attached from `configure/snacks.lua`; normal-mode `j`, `k`, `<Down>`, `<Up>` mapped buffer-locally in Markdown buffers): a block picture (mermaid, HTML card, table, Excalidraw, multi-line display formula: a snacks placement whose range spans more than one line, conceals its text and is not hidden) hides several source lines behind one picture, so `j` used to need one press per hidden line with nothing moving, and then the view jumped by the picture's height. `M.blocks(buf)` reads the placements of the inline manager (`lm.managers[buf].imgs`); `M.move(dir, count)` lands on a block's first line when entering it from either side and on the line after (before) it when leaving, so `j` into a table and `j` out of it are two presses, and `5j` counts a block as one step. A closed fold is one step by the same rule, and a fold and a picture that overlap (a picture of lines 4-6 and a fold of 6-9) are one movement unit (`unit()` grows the range until nothing more overlaps, walking a picture line by line so a fold starting inside it is seen), so `j` off the picture cannot land back inside it and always makes progress (`step()` is the one place that decides, from the cursor line, so `3j` over a fold, a block and a plain line lands where three single presses would; the wanted column is restored with `winrestview({curswant})`, since a relative `Nj` would count a fold as one screen line and `G` would reset the column). After entering from above, `reveal()` scrolls just enough to show the whole picture when it fits. A picture taller than the window gets one `<C-e>`/`<C-y>` per single `j`/`k` before the cursor leaves it (a count never scrolls); neovim answers that one scroll by showing the picture's last rows, which is why it reads as two views. A block held as source (insert/visual, see `block_hold`) has no placement, so its lines are walked one by one; visual and operator-pending `j`/`k` are untouched (`dj` still deletes two text lines). `<C-d>`/`<C-u>` and the wheel are still the native ones. Known limit: the picture hangs below the block's first line as virtual lines, and neovim shows at most one window height of such filler once that line scrolls off, so a picture taller than the window is seen in two views (its first rows, then its last rows) rather than row by row; measured with a 99-line, 37-row diagram in a 27-row window: `j` enters at line 196, the second `j` shows the last 27 rows, the third leaves to line 295.
- **A normal-mode change holds the picture it lands in** (`util/edit_hold.lua`, installed by `block_nav.attach()` because it has to wrap `doc.find` after every renderer has; no change in the renderers or in `configure/snacks.lua`): `u`, `<C-r>`, `x`, `dd`, `p`, `.` and `cw` put the cursor on the text they changed, and the picture there was drawn again on the next scan, over text that was just edited. `TextChanged` records the tick and the cursor position; the next scan of that tick that has a match under the cursor (a formula whose new text is not typeset yet has none, so the request waits) stores the match range as held, and every match that intersects it is dropped from the scan, whatever kind it is (formula, table, diagram, card, scene). Any later cursor move clears an unresolved request (walking into a formula after editing plain text does not hold it), and the hold is released from `CursorMoved` as soon as the cursor is outside the range, without a parse. Scans that started on an older tick, and scans of a window that does not show the cursor, decide nothing. Insert and visual mode are still held by `block_hold` and `latex_math`; this covers the same rule for the changes made without a mode.
- **Shared helpers**: `util/image_util.lua` has `room()` (cells of the text area, measured in display cells and aware of wrapping; a byte column was once counted as cells and shrank inline formulas after CJK text), `cell_size()`, `blend()`, LRU `trim()` and `touch()`, `conceal_block_lines()` (hides the source rows left under a block picture with `conceal_lines`, Neovim 0.11.4+ only) and `replay_new_placements()`. `util/block_hold.lua` is the shared hold state of mermaid, html_block and excalidraw (see the bullet above). `util/render_queue.lua` is the serial queue used by mermaid, html_block and excalidraw (400 ms settle, nearest wanted job first, jobs of an old look dropped).
- **One renderer per machine** (`util/render_worker.js` + `util/render_worker.lua`): mermaid and HTML pictures are drawn by a single Node process holding one Chrome, not one browser per Neovim. The first picture starts it; it listens on `$XDG_CACHE_HOME/sea-render/w<hash>.sock` (`~/.cache/sea-render` by default, `/tmp/sea-render-<uid>` when that path is too long for a socket; deliberately not `stdpath('cache')`, so `NVIM_APPNAME` and clients that are not Neovim meet the same worker; the hash is the script's content, so an edited worker never talks to an old one), draws one picture at a time in arrival order, and exits 20 s after the last request — nothing stays resident. A request is one JSON line (`{kind, source|html, scale, out, timeout}`); the Lua side keeps the cache, padding and blank-picture check (a `delivered = false` answer means the worker is unusable, and the caller falls back to `mmdc` / a Chrome of its own, so a machine without Node, puppeteer or Chrome behaves as before). puppeteer and the mermaid bundle are named through `mmdc`'s symlink into the global npm tree, which avoids an `npm root -g` at every start. Pages fetch nothing: every request but `data:` is aborted, and HTML keeps its CSP. A first picture pays for Node, Chromium and the mermaid bundle (a few seconds at background priority); later pictures reuse them. Both pages are open in the one Chrome at the same time, and only one of them is the front tab: `element.screenshot({captureBeyondViewport = true})` **never returns in a background tab** (a page whose turn has passed stays behind the other one), so both renderers call `page.bringToFront()` before drawing — without it a second picture of the other kind hangs until the request times out. The claude-latex-math fork (`~/.local/src/claude-latex-math`, branch `blocks`) ships this file byte for byte as `bin/render_worker.js` and computes the same socket path from the same hash, so a Claude Code session and Neovim share one Chrome; keep the two copies identical (`cmp`), a copy that differs only starts a worker of its own. The worker finds puppeteer and mermaid itself (the `mmdc` symlink first, `npm root -g` as a fallback), so a client without Neovim has to pass nothing; the vendored Excalidraw bundle is named by `SEA_EXCALIDRAW`, which `util/render_worker.lua` sets from the directory next to itself when it starts the worker (a client that does not set it gets `fatal: the excalidraw renderer is not installed` for that kind and falls back). A bug to remember: `local w, h = ok and png_size(...)` keeps only `w` — `and` truncates multiple returns.
- **Formulas inside pipe tables**: render-markdown measures a cell from its text, but the source of an inline formula is concealed and its picture is narrower (a 45-cell source became 22), so the rows with formulas drew their borders 10 to 23 cells short of the others. `configure/render_markdown.lua` gives `pipe_table.cell_offset` the cells the pictures save (`latex_math.cells_saved(buf, row, first, last)`: source cells minus picture cells of the placements inside the cell, read from the snacks inline manager), and `latex_math.attach()` wraps `inline.update` so that 400 ms after the set of table pictures changes the buffer is rendered again through `render-markdown.api.render`. Measured in a headless nvim (`SNACKS_KITTY=1` forces snacks' terminal detection, otherwise `supports_terminal` is false there): every row is 187 cells. `cell_offset` reads the buffer being rendered: `configure/render_markdown.lua` wraps `render-markdown.api.render` and records `ctx.buf`, because the callback gets only a TSNode and a render can be for a window that is not current (a formula finishing while focus is elsewhere).
- **Every pipe table is drawn as a picture** (`util/md_table.lua` + the table section of `util/html_block.lua`): a table drawn as text by render-markdown drifted out of alignment in herdr and in tmux (a plain kitty was fine), because the terminal, the multiplexer and the formula pictures inside cells do not agree on cell widths, and a wider-than-window table soft-wraps anyway. `md_table.scan(buf)` parses GFM pipe tables from the text (cached per changedtick; fences and quote/list prefixes skipped; a table inside an HTML block is left to that block; a table ends at a blank line or at the line that starts another block — a fence, quote, bullet or ordered list item (`1.` / `1)`), or heading — so a fence line such as "```sh | x" is not read as a row; a row with fewer cells than the header is padded and one with more is truncated, as GFM does, and a pipe inside a code span or after a backslash is not a separator), `md_table.pictures(buf)` returns them all while the buffer is shown (`limits.max_tables` = 20; nothing is a picture until `html_block.attach()` sets `md_table.active`, and it is cleared again when no browser can be found, so such a machine keeps render-markdown's text tables). `configure/render_markdown.lua` makes `render.markdown.table.setup` return false for those tables (and `pcall`s the original, so a half-edited table is left as source instead of raising `invalid table layout` from a scheduled callback); `pipe_table.cell_offset` never saves more cells than the cell has. `html_block.table_job` builds an HTML `<table>` (every cell escaped, then code, bold, italic, strike, `<br>` and link text; `table-layout:auto` + `overflow-wrap:anywhere`, so the browser wraps inside the cells and the columns stay aligned) laid out at the text width (at most `limits.max_table_width` = 1100 CSS px) and goes through the same queue, worker, cache (`hb-<stem>` with the grid in the name, so `placement.state` and `conceal_block_lines` apply unchanged) and end-of-line note (`table: <reason>`) as an HTML block. `$..$` in a cell is the picture `util.latex_math` typeset, embedded as a base64 `<img>` one row tall, baseline-aligned; the table waits as source until those formulas are ready (`lm.want`, then the existing `lm.on_ready` rescan), and the formulas inside it are dropped from the scan so they are not drawn twice. The hold is the HTML-block one (`block_hold` source `"html"`): insert, replace, visual or select mode inside the table shows the source, and it stays source after the mode ends until the cursor leaves the table. `WinResized`/`VimResized` rescan a buffer when its text width or its set of tables changed (debounced 150 ms), so the picture is laid out again for the new width. `TABLE_VERSION` in `html_block.lua` invalidates table pictures alone. A table whose picture failed (Chrome starts but the render fails, or it is over the size limit) stays source text with the `table: <reason>` note: render-markdown keeps skipping it on purpose, because drawing it as text again would bring back the misalignment; only "no browser anywhere" switches the text tables back on.
- **A picture is either drawn whole or its source shows** (`util/image_util.fix_lifecycle()`, applied once from `configure/snacks.lua` before any buffer is attached). Three invariants, each closing a way snacks could leave a conceal over pixels the terminal no longer had (the formula that went blank after scrolling):
  1. **Data follows placements.** The terminal holds an image's data iff a placement of it exists. `Image:del` deletes the data with the last placement but kept `sent`, so the next placement made from the cached `Image` object only sent `a=p` and nothing was drawn (the conceal stayed). `fix_lifecycle` replaces `del`: each placement is deleted by its own id (upstream passed the `ipairs` index as `p`, so a placement closed while others remained was never removed from the screen), and losing the last placement clears `sent` so the data is uploaded again. A held block (see `block_hold`) closes its pictures by design; on release the picture is re-uploaded once instead of staying blank.
  2. **A scan is compared with its own viewport.** `inline:update` asked `doc.find_visible` for the matches of the windows as they were before its asynchronous parse, then judged what is on screen from the windows as they are in the callback. A scroll in between (several `WinScrolled` bursts are debounced into one update) closed placements a scroll had brought on screen — the source flashed and the picture was rebuilt (the flicker while scrolling) — and closing the last placement of an image deleted its data (with 1, the reason it stayed blank). `fix_lifecycle` captures the windows before the scan and `inline.visible` uses them; verified headless by deferring the parse callback and scrolling: 15 placements and 15 image data deletes without the capture, 0 with it.
  3. **Hidden means source.** `_render` cleared `virt_text`/`conceal` of a hidden placement but not `conceal_lines`, the mark that hides the rows a block picture shorter than its source leaves under it — those rows stayed blank. `conceal_block_lines` now strips it in the hidden branch.
- **Nothing is hidden behind a blank picture**: after ImageMagick composes a formula (and mmdc a diagram, Chrome a block) the strongest alpha of the PNG is measured in the same batch; a picture with no visible pixel is refused (`the picture came out blank`), so its TeX/fence/HTML keeps its place instead of a silent gap. The probe is `magick <png…> -format '%[fx:maxima.a]\n' info:`, one process per batch.
- **Pictures under a relay** (`util/image_util.pixel_cap()`): a herdr pane is not the graphics terminal. herdr holds the pane and draws its pictures with the outer terminal itself, carrying one picture in a file of at most 16 MiB of RGBA (4 M pixels) or inline in a frame of at most 32 MiB of base64 (`MAX_GRAPHICS_FRAME_SIZE`); a picture that fits neither is dropped silently and the page shows a blank gap instead — a 1536×5336 mermaid is 31 MiB of RGBA and simply never appeared, while the small formula pictures did. So `pixel_cap()` returns 4 M pixels when `HERDR_ENV` or `TERM_PROGRAM=herdr` is set and nil elsewhere; `util.mermaid` shrinks a bigger picture with ImageMagick (`-resize`, in `store()`) rather than drawing the page again at a smaller browser scale, which loses up to half the width; the cap is part of every picture cache key (mermaid `VERSION` 5, html_block 2, and the latex_math stem, so a picture typeset for a plain terminal is not reused under herdr), and `util.html_block` keeps a padded block that would exceed it as source with a note (`the block is too large to show here`). A formula is never shrunk — the glyphs would not survive it — so `util.latex_math` refuses one whose **padded** grid (`cols*cw × rows*ch`, the display padding included) is over the cap and leaves it source text (`the formula is too large to show here`). A plain kitty has no such cap and takes the picture as drawn. `MAX_PIXELS` (12 M) is still the ceiling for how far mermaid may enlarge a picture.

HTML blocks are attached whenever ImageMagick exists and **either** a local Chrome is found **or** `node` is on PATH: a Chromium that puppeteer downloaded is not on PATH, and only the shared worker can start it (`util.render_worker`). With no browser anywhere, `shoot()` reports `no Chrome on this machine` and the block gets the usual end-of-line note.
- **Terminal detection through a relay** (`configure/snacks.lua`): snacks learns the terminal from the reply to an XTVERSION query. A relay that forwards Kitty graphics but not that reply (herdr panes: `KITTY_PID`/`KITTY_LISTEN_ON` are inherited, the reply is lost) leaves `supported`/`placeholders` nil after the 1 s timeout, so every picture falls back to the **hover float** and nothing is drawn in the buffer — formulas and diagrams look blank. The config trusts the variables the terminals set themselves (`KITTY_PID`/`KITTY_LISTEN_ON`, `GHOSTTY_RESOURCES_DIR`, `WEZTERM_PANE`) by setting the matching `SNACKS_*` override before `setup()`, unless the user set it. A placement without `opts.range` is that hover float: it is not anchored to text, so the `state` wrappers (`util/mermaid.lua`, `util/html_block.lua`) must leave it alone — indexing `opts.range` there raised `attempt to index field 'range'` on every `CursorMoved`.
- **Blank space after opening a file**: pictures were sometimes not drawn until the text was selected (selecting hides and shows the picture, which renders it again). `replay_new_placements()` places every new picture a second time 500 ms after the last one appeared, and retries a few times when the placement is not ready yet (dropping the replay there was one of the ways a picture stayed blank). herdr 0.9.5 replays every placement on each graphics encode (`request_placement_replay()` in `src/client/shell/graphics.rs`, called from the scene encoder), so re-sending the placement is enough under it: the old hide/80 ms/show dance was a frame with *no* picture on screen (snacks' `hide()` empties the placeholder grid) and healed nothing — that was the flicker while scrolling. A relay whose replay behaviour is unknown still gets the hide/show, because for it seeing the picture disappear is the only way to rebuild the placement; in a graphics terminal and under herdr the placement is only re-sent, with no change on screen. What herdr does *not* re-send is image data: an upload is deduped by the image signature (`HostGraphicsCache.images` in `src/kitty_graphics.rs`), so when a picture scrolled out (its last placement deleted, `sent` cleared) and the terminal reclaimed the now-unplaced data (kitty's quota is 320 MB per buffer and evicts unplaced images first), the client's re-upload of the same pixels is dropped and the picture stays blank — the placement is re-sent by herdr but there are no pixels behind it. That side is herdr's: a client re-upload for an image with no live placement has to be forwarded instead of deduped (tracked with herdr-dev; nvim cannot force it, since a different signature would mean different bytes). The same replay runs 300 ms after `VimResized` (debounced: a resize arrives as a burst): a font zoom or a window resize moves every placeholder cell, and some hosts drop the placements drawn on the old grid.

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

### Math snippets (vim-snippets fork: `UltiSnips/added_texmath.snippets`, `pythonx/sea_matrix.py`)

The math quick-input layer lives in the vim-snippets fork at
`~/.local/share/nvim/lazy/vim-snippets` (remote `cstsunfu/vim-snippets`), not in
this repository: `UltiSnips/added_texmath.snippets` is the shared math layer
that tex, markdown and vimwiki reach through `extends`, `pythonx/sea_matrix.py`
is the matrix engine, `pythonx/test_sea_matrix.py` its tests, and `docs/math.md`
the full catalog (environments, fractions, vectors, operators, Greek letters,
autotriggers, matrices) plus the list of fork fixes. Do not recreate
`UltiSnips/`, `pythonx/` or `docs/matrix.md` here.

Matrices expand in two steps, in a math zone (tex, markdown, vimwiki). `mat` plus the
letter of the environment picks the environment (`mat`/`matp` pmatrix, `matb` bmatrix,
`matv` vmatrix, `matV` Vmatrix, `matB` Bmatrix, `mats` smallmatrix); there is no `delim=`.

1. **Template**: `mat<C-l>` (any of the seven triggers) expands to the call
   `mat(44nn; fill=none; diag=none; tri=none; seq=none; row=none; col=none; zero=none)`
   with a placeholder for the shape and for every option. `none` (or an emptied value)
   means "option not written" (`sea_matrix.OPTION_KEYS`, `parse_spec`), so leaving every
   placeholder alone gives the seed matrix of the default shape `44nn` (4x4, last row and column named n); `zero=blank` is the way to ask for empty
   cells. `util/math_hint.lua` shows what the option under the cursor means (select mode:
   UltiSnips selects the placeholder it jumps to), on the cursor line when it fits and as
   a virtual line under it when the 80-cell call leaves no room. The template's
   `post_jump` runs `sea_matrix.generate_from_call` on the last tabstop (behind the `)`),
   so jumping through every placeholder expands the matrix.
2. **Call**: the regex snippet
   `(?<![A-Za-z0-9_.\\])mat([pbvVBs]?)\(([^()]*(?:\([^()]*\)[^()]*)*)\)` (group 1 the letter,
   group 2 the spec; one level of nested parentheses, never the tail of a word, an
   identifier or a member call such as `format(22)`, `make_mat(44)`, `obj.mat(44)`)
   expands a hand-typed call, and the template's call with the cursor
   moved behind its `)` by any means (`<C-e>`, `<End>`, a normal-mode motion), so not
   every placeholder has to be visited. **Its body is empty**: `pre_expand`
   `end_templates()` pops the template that is still on UltiSnips' stack, `post_jump`
   `generate_from_trigger(match, snip)` takes the spec from the regex match and writes the
   matrix. Do not give it a body with a `!p` block again. Reported once: a fast second `<C-l>`
   after `matp(33)` filled the line with `\begin{pmatri33\begin{pmatri33...` and raised
   "The snippets content did not converge". It was not reproduced here (neither with the old
   `!p` body nor with queued keys in a real pty), so the cause is a reading of UltiSnips' code,
   not a measurement: the `!p` text object keeps covering the line the matrix replaces, and a
   second expansion queued behind the first can make UltiSnips re-run it over the new text.
   The empty body has no text object to re-run, and it survives 1 to 3 presses at 0 to 150 ms.
   `end_templates` only pops the stack (`_current_snippet_is_done` would tear down the
   autocmds and mappings the snippet being expanded needs). Verified in a real pty
   (tmux) with 1 to 3 presses at 0 to 150 ms gaps, with and without `mo`.

**No `math()` gate on the templates, and a gate that also admits a shaped call on the call.**
`mat`/`matb`/... never had `context "math()"` (the old `pmat`/`bmat` did not either), and the
call snippet's context is `looks_like_call(match.group(2)) or math()`: a spec whose first field is a
shape (`44`, `44nn`, `3x5`) expands anywhere, `mat(a, b)` in prose or code only in math. The math zone comes from
the latex treesitter parser over a whole Markdown buffer, and it misses (`word < text <
source_file`, or an `ERROR` node) in about 2 of 188 checked placements of real vault notes,
mid-file; with the gate the hint and the expansion both silently stopped there.

**`sea_matrix.API`**: UltiSnips reloads a snippet file when it changes, a running Neovim keeps
the `sea_matrix` module it imported first. A snippet file importing a name that module lacks
fails on every key press in every buffer and opens UltiSnips' error buffer, which looks like
"all hints are gone". The snippet file therefore compares `sea_matrix.API` and reloads the
module; **bump `API` in `sea_matrix.py` and the number in `added_texmath.snippets` together
whenever the file imports a new name** (a unit test checks both).

There are two kinds of matrix:

- **Seed mode** (`mat(44)`, `mat(44mn)`, `mat(3x5)`): clears the line and
  `expand_anon`s a snippet whose first row/column are seeds and whose interior
  cells are `!p` blocks running `generate_matrix_element` (dots and their
  `\dots`/`\ldots` synonyms, virtual names given in the trigger or inferred
  from the far labels, whole-number extrapolation with carry and zero padding,
  the `X_{11}` family). Shapes above 9×9 need fill mode.
- **Named shapes are symbolic for every fill option**: a virtual name after the
  shape (`44m`, `44mn`) names the last row/column and puts `\vdots`/`\cdots`/`\ddots`
  before it (3 or more positions), and `i`/`j` in `fill`/`diag`/`row`/`col` stand for
  the labels of the cell (numbers, but the name at the last position). So
  `mat(44; fill=0; diag=\lambda)`, `44m` (square, the diagonal reaches the corner)
  and `44mn` (m×n, the corner is not diagonal) give three different matrices;
  `fill=a` is shorthand for `fill=a_{ij}` with names, and `seq=` ignores them.
- **Fill mode** (`fill=`, `diag=`, `tri=`, `seq=`, `row=`, `col=`, `zero=`):
  the whole matrix is computed up front and written as plain text —
  no tabstops, no snippet state, no jump cost. Up to 99×99. `i`/`j` in
  expressions are placeholders (`ij` → `12`, `\imath`/`\jmath` for literals).
  Precedence: row/col overrides (later option wins, single index or inclusive
  range `row=2..3:`), then `diag`, then the body (`fill` and `seq` are
  mutually exclusive); `tri` and an explicitly written `zero=` shape the
  rest. `seq=START[,STEP]` has no end value (the shape gives the count; step 1 by
  default, never 0). An invalid spec is reported and the `mat(...)` text (with its
  environment letter) is restored, not lost.

The old manual matrices (empty `\\begin{pmatrix}\\end{pmatrix}`, a visual selection wrapped
into rows) are gone: `mat` is the template above. The fork also deduplicated the upstream snippets (one `mat`,
one `frac`, one `eqnn`/`eqa`/`eqann`), added `context "math()"` to the
math-only triggers and fixed the undefined Greek capitals and dot macros; the
list is section 11 of `docs/math.md`.

Other triggers of the fork that need care when changed: **`x|` / `|x`** (bra, ket; `<x|` and `|x>` still work) are regex snippets with a symbol pattern (letters and digits, `\command`, one subscript) so `|x|` and `lr|` are left alone; `q`/`f` inside become `\psi`/`\phi` and commands are kept. **`lr(` `lr[` `lr{`** carry a `post_expand` (`drop_pair_closer`, defined in the file's `global !p`) that removes the closer an auto-pair plugin typed (`lr(` is typed as `lr()`), only when the line has more closers than openers; it must call `snip.cursor.preserve()` because it edits the cursor line (UltiSnips raises otherwise, and the expansion is lost). **`pi` / `Pi`** share the function-name snippet (`sin`, `cos`, ...); **`Atp`**, `(A+B)tp`, `\alpha tp` give `^{\top}` (a bare symbol, a `\command` with an optional argument, or a bracket group, never the tail of a word).

`util/math_hint.lua` (wired from `configure/ultisnips.lua`) reads the fork's
snippet files from the runtimepath, resolves `extends` for the current
filetype and draws the end-of-line hint (trigger, description, body preview,
matrix shape/mode, or the parse error) while the trigger is typed, and inside a
generated matrix; `:MathHelp` / `;sm` opens `docs/math.md` in a vertical split (the real file, read-only, reused when already shown, `q` closes it)
(`:MatrixHelp` is an alias). The matrix engine is a pure module:
`cd ~/.local/share/nvim/lazy/vim-snippets && python3 pythonx/test_sea_matrix.py`
runs its unit and differential tests without Neovim (the differential part
compares with the old `snippet_helpers.generate_matrix_element`).

Performance is inherent to seed mode: every cell is a tabstop and UltiSnips
re-runs **all** `!p` blocks on every jump (measured 24 calls per jump for a
5×5; 9×9 takes ~4.2 s across 81 jumps at ~52 ms each). Keep generated
matrices at 6×6 or smaller when filling them interactively; prefer fill mode
when the content is expressible, and do not copy this tabstop-per-cell design
into new snippets.

**Never undo an expansion while still in that snippet.** Undoing leaves
UltiSnips believing it is still in the snippet; the next `<C-l>`/`<C-h>`
raises `Index out of bounds` and dumps a 40-line traceback into the buffer,
and a re-expansion silently fails (verified headless: only the bare spec
text remains because `post_jump` never runs). Undo and then reload (`:e!`)
or switch buffers; do not press the snippet keys. Fill-mode output is plain
text and is safe to undo after leaving insert mode.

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
| `lua/util/` | Helpers: `global` (large buffers, misc), `highlight`, `project`, `recent`, `markdown_query`, `math_hint` (math snippet hints), path/json utils |
| `lua/hack/` | Custom features (Pomodoro timer) |
| `ftplugin/` | Filetype-specific settings (lua, python, vimwiki) |
| `readme.md` | User-facing documentation (tracked; keep it in sync with keymaps) |
| `docs/markdown_pictures.md` | User-facing details of the Markdown pictures (formulas, diagrams, cards, tables, Excalidraw); `readme.md` keeps only a short summary and links here |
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
