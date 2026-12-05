# .sea.nvim

> Always work in progress.

Personal Neovim configuration built around `lazy.nvim`, native LSP, Treesitter,
Mason, Telescope, and a feature-group based plugin layout.

![Dashboard](./pic/startify.png)

## Highlights

- Neovim 0.11 native LSP configuration with explicit start/stop commands.
- Lazy-loaded plugins organized by feature groups.
- Mason-managed language servers, formatters, and linters (debugpy comes from pip).
- Telescope-based file, project, buffer, history, and mapping search.
- C/C++, Lua, Python, SQL, JSON, Markdown, Vimwiki, and Obsidian workflows.
- Avante and CodeCompanion integration.
- Enhanced Vim help pages through `helpview.nvim`.
- DAP, Git, terminal, session, Pomodoro, and clipboard-image support.

## Requirements

Required:

- Neovim >= 0.11
- Git >= 2.19
- Node.js >= 22
- `rg` (ripgrep)
- `make` for native Telescope extensions
- A Nerd Font is recommended

Node.js is used by TypeScript tooling, ESLint, Markdown preview, and other
Node-based plugins.

### macOS

```bash
brew install neovim git ripgrep make node@22
```

### Ubuntu/Debian

```bash
sudo apt update
sudo apt install neovim git ripgrep build-essential
```

The Neovim version provided by an older distribution may be too old. In that
case, install a current release from the
[official Neovim releases](https://github.com/neovim/neovim/releases).
Install Node.js 22 or newer from your distribution's current packages, the
[official releases](https://nodejs.org/en/download), or a version manager.

## Installation

This configuration expects the repository to live at `~/.sea.nvim`.

```bash
git clone --branch main https://github.com/cstsunfu/.sea.nvim.git ~/.sea.nvim
cd ~/.sea.nvim
./install.sh
```

The install script links the entry point to `~/.config/nvim/init.lua`. Start
Neovim and install/update the plugins with:

```vim
:Lazy sync
```

Useful diagnostics after installation:

```vim
:checkhealth
:checkhealth helpview
```

## Optional dependencies

### Python integration and debugging

```bash
python3 -m pip install pynvim debugpy
```

Update `python3_host_prog` in `lua/core/user.lua` if Python is not installed at
`~/miniconda3/bin/python3`.

### Clipboard images

Install the tool matching the current platform:

- macOS: `brew install pngpaste`
- X11: `xclip`
- Wayland: `wl-clipboard`

### Dashboard logo

The dashboard can render its logo through `lolcat`:

```bash
# macOS
brew install lolcat

# Ubuntu/Debian
sudo apt install lolcat
```

Set `NO_LOLCAT=1` to disable the external command:

```bash
export NO_LOLCAT=1
```

### Telescope frecency database

No extra dependency is needed: the frecency database uses the pure-Lua `v2`
backend stored under `:echo stdpath('state')` (`file_frecency_v2.bin`).

### Markdown images (LaTeX and Mermaid)

In terminals that implement the Kitty graphics protocol (kitty, ghostty,
wezterm, or a multiplexer that forwards the underlying terminal's
capabilities), `lua/configure/snacks.lua` renders `$...$` / `\(...\)` inline
formulas, `$$...$$` / `\[...\]` display formulas, fenced `math` blocks and
fenced `mermaid` blocks as images. Formulas are typeset by
`lua/util/latex_math.lua`, which follows the
[claude-latex-math](https://github.com/atomashevic/claude-latex-math) plugin:
every formula is rendered at one fixed scale (an 11pt line is exactly one
terminal row), inline formulas are set in text style with their baseline on the
text's, and each picture is padded to whole terminal cells, so nothing is
rescaled by the terminal. Only formulas made of known math commands are
typeset (the allowlist is the plugin's, 760 commands and 57 environments);
anything else, such as `\input{...}` or a macro definition, stays source text.
Prices such as `$5 and $10` are not math. For KaTeX output open the browser
preview (`;mp`). Formulas are set in the bold math fonts (crisper on a dark
background; set `require('util.latex_math').look.weight = 'normal'` for the
plain weight) and take the editor's text colour; when that colour is too close
to the background they use a readable light or dark neutral instead, and a
colour scheme or background change redraws the whole page in the new colour.
CJK text inside `\text{...}` is drawn with a system CJK font (PingFang,
Hiragino, Noto CJK, WenQuanYi, ...); without one the formula stays source text.
Rendering is asynchronous and kept light for machines that run other
resident tasks: formulas are typeset in batches (one `latex`/`dvipng`/ImageMagick
process for up to 200 formulas), one batch at a time, at background priority,
visible formulas first and the rest of the buffer in the background; a buffer
with more than 500 formulas is not rendered, and a formula is typeset once and
then read from the cache (`stdpath('cache')/latex-math`). Both limits can be
changed with `require('util.latex_math').limits`. Editing never waits for it, and a formula the cursor is in stays source text: it is not drawn while you are in insert, replace or visual mode there, nor after you leave the mode until the cursor moves out of it, so the text can be corrected without a picture in the way. A mermaid diagram and an HTML card follow the same rule: while the cursor is on their source lines in insert, replace, visual or select mode — and after that mode ends until the cursor leaves them — the block shows its source. A
picture that would come out blank is refused, so a formula never turns into an
empty gap under the cursor. After a terminal font zoom the pictures are placed
again, and formulas are typeset once more at the new cell size (one batch for
the visible page); a mermaid diagram or HTML block whose page did not change is
read from its cache instead of being generated again. Everything is
optional, and the three kinds are independent: without the tools below
formulas stay source text, without `mmdc` only diagrams do, and without a
Chrome only HTML blocks; nothing else changes.

Every pipe table is drawn as a picture, by the same headless Chrome that draws
HTML blocks. A table drawn as text drifted out of alignment in herdr and in
tmux (a plain kitty was fine): the terminal, the multiplexer and the formula
pictures inside cells do not agree on cell widths, and a table wider than the
window wraps anyway. In a picture the browser wraps the text inside each cell,
so the columns and borders always line up at any window width, and a `$..$`
formula in a cell is its typeset picture. The table stays source text until its
formulas and picture are ready, while the cursor is in it in insert or visual
mode, and after that mode ends until the cursor leaves the table. The picture
is laid out again when the window is resized. Without a browser or ImageMagick
nothing changes: render-markdown draws the tables as text. A buffer with more
than 20 tables draws the first 20 as pictures.

A change made in normal mode (`u`, `<C-r>`, `x`, `dd`, `p`, `.`) that puts the
cursor inside a picture (formula, table, diagram, card) shows its source and
keeps it until the cursor leaves, the same as insert and visual mode do.

`j` and `k` move over a block picture (diagram, card, table, multi-line formula)
as one step: one press enters it, the next leaves it, and `5j` counts a block
once, instead of one press per hidden source line. A picture taller than the
window is shown in two views (its first rows, then its last rows) before the
cursor leaves it. In insert and visual mode the source is shown, so every line
is walked as usual.

A picture is either drawn whole or its source shows: the picture's data in the
terminal, its placement on the text and the conceal of its source always move
together, so scrolling cannot leave a formula or a diagram as a blank space, and
a block hidden for editing gives back all its source lines.

- LaTeX: `latex`, `dvipng` and `kpsewhich` from TeX Live / TinyTeX with the
  packages `amsmath`, `amssymb`, `mathtools`, `bm` and `preview`, plus
  ImageMagick (`magick`, or `convert` for version 6). No Ghostscript needed.
- Mermaid: `mmdc` from `@mermaid-js/mermaid-cli`. A diagram is drawn as wide
  as the text area; the fence says otherwise, e.g. ```` ```mermaid width=60% ````,
  ```` ```mermaid width=80 ```` (cells) or ```` ```mermaid fit ```` (natural size).
  A diagram that cannot be rendered keeps its source and shows the reason after
  the opening fence. A buffer with more than 40 diagrams is left as source. By default a diagram taller than 70% of the window is drawn narrower, but never under 100 cells wide (where its text is as large as the editor's own; narrower cannot be read well), so a tall vertical flowchart runs past the window and is scrolled through; an explicit `width=` or `fit` is not limited. Both numbers are `require('util.mermaid').limits` (`height`, `min_cols`). Diagrams use the colours of the editor.
- Excalidraw: no installation. The renderer that `@excalidraw/cli` publishes
  (MIT, the same export code as excalidraw.com) is vendored in
  `lua/util/excalidraw/` and runs in the shared render worker's Chrome, so a
  drawing keeps its hand-drawn look, fonts and embedded images. A fenced
  `excalidraw` block holding a scene, and the `json` fence the Obsidian
  Excalidraw plugin writes under `## Drawing` in an `.excalidraw.md`, are both
  recognised — but **a scene is only drawn when you ask for it**, because one
  render starts a browser: `:ExcalidrawRender` draws the scene under the cursor
  and `:ExcalidrawRender!` every scene of the buffer. A scene already drawn is
  cached and shown again as you scroll, without the command. The scene follows
  the editor theme (light scenes get light ink in a dark theme). Limits:
  `require('util.excalidraw').limits` (`max_width`, `height`, `min_cols`).

```bash
npm install -g @mermaid-js/mermaid-cli
```

  mermaid-cli uses Puppeteer. Either let it download Chromium, or point it at
  an existing browser and skip the download:

```bash
PUPPETEER_SKIP_DOWNLOAD=1 npm install -g @mermaid-js/mermaid-cli
export PUPPETEER_EXECUTABLE_PATH="/path/to/chrome"
```

Put the export in your shell profile or a machine-local file (for example
`~/.local.sh` when using the dotfiles), not in a shared config: the path only
exists on machines where the browser is installed. Processes that were already
running before the export (terminal multiplexers, long-lived sessions) keep
their old environment; restart them or start Neovim from a new shell to pick
the variable up.

HTML blocks (a line that starts with `<div`, `<svg` or `<table`, up to the line that closes it) are drawn as pictures too. A headless Chrome (`SEA_CHROME`, `PUPPETEER_EXECUTABLE_PATH`, `CHROME_PATH`, a `google-chrome` / `chromium` on PATH, or the browser this system installs off PATH, such as the macOS app bundle) lays the block out at the text width (at most 900 CSS px) and the picture is padded to whole cells, so Chinese text, CSS and inline `<svg>` look as in a browser. Blocks with scripts, frames or forms stay source text, and the page is rendered without script or network access. This needs ImageMagick like the formulas, and a browser: one found on this machine, or a Chromium the shared renderer can start (one that puppeteer downloaded is not on PATH); without any browser nothing changes. A buffer with more than 40 blocks is left as source. Blank lines inside a block are fine: the browser preview (`;mp`) parses Markdown with markdown-it, which ends a raw HTML block at the first blank line, so the copy sent to it drops the blank lines inside a block (the same applies to the Avante preview); the file itself keeps its layout.

Inside a herdr pane the pictures are not drawn by the editor at all: herdr holds the pane and hands each picture to the outer terminal itself, in a file of at most 16 MiB of RGBA (4 million pixels), or inline in a frame of at most 32 MiB, and silently drops one that fits neither. A diagram bigger than that is therefore drawn smaller and enlarged by the terminal (it stays as wide as the text area), an HTML block whose padded picture would be too large stays source text with a note, and a formula is never shrunk (its glyphs would not survive it): such a formula stays source text too. Outside herdr nothing is capped.

Diagrams and HTML blocks are drawn by one renderer per machine, not one per Neovim: the first picture starts a small Node process holding one headless Chrome, later pictures reuse it, and it stops 20 seconds after the last request, so several Neovim instances never keep several browsers around. If it cannot run (no Node, puppeteer or Chrome), each picture starts its own `mmdc` or Chrome exactly as before.

The plugin is only loaded when the terminal advertises Kitty graphics support
(`KITTY_*`, `WEZTERM_PANE`, `GHOSTTY_RESOURCES_DIR`, `TERM_PROGRAM` or `TERM`);
there is no editor-specific switch and no hard-coded tool path. snacks normally
recognises the terminal from a reply to an XTVERSION query; a relay that passes
graphics through but not that reply (for example a herdr pane) would make every
picture fall back to a floating preview and leave the page looking empty, so the
configuration trusts the markers the terminals set themselves
(`KITTY_PID`/`KITTY_LISTEN_ON`, `GHOSTTY_RESOURCES_DIR`, `WEZTERM_PANE`) and
sets the matching `SNACKS_*` override; an explicit `SNACKS_KITTY=0` still wins.

### AI assistant (avante / CodeCompanion)

Both use the same OpenAI-compatible provider, configured through the
environment. Nothing is hard-coded in the repository:

```bash
export AVANTE_ENDPOINT="https://api.deepseek.com/v1"  # any OpenAI-compatible endpoint
export AVANTE_MODEL="deepseek-chat"                   # model name used by default
export AVANTE_API_KEY_NAME="DEEPSEEK_API_KEY"         # name of the variable holding the key
export DEEPSEEK_API_KEY="sk-..."
```

The key itself is never read from a config file: avante (and CodeCompanion)
read the environment variable *named* by `AVANTE_API_KEY_NAME`. Put the
exports in your shell profile, or machine-specific `lua/core/local.lua`, e.g.

```lua
-- lua/core/local.lua (ignored by Git)
vim.env.AVANTE_ENDPOINT = "https://api.example.com/v1"
vim.env.AVANTE_API_KEY_NAME = "MY_LLM_KEY"
```

Avante settings live in `lua/configure/avante.lua`: provider `ds41f` uses a 1M
token context window, `;aa` toggles the sidebar, `/effort low|high|max|off`
sets the reasoning effort, and the assistant prompt is replaced by a compact
editor-agent prompt there as well.

## Configuration layout

```text
.
├── compiler/                  Compiler settings
├── ftplugin/                  Filetype-specific settings
├── init.lua                  Neovim entry point and lazy.nvim bootstrap
├── install.sh                Creates links under ~/.config/nvim
├── lua/
│   ├── configure/            One module per plugin
│   │   └── lsp_config/       Native LSP server configuration
│   ├── core/
│   │   ├── default.lua       Options, autocmds, and leader keys
│   │   ├── init.lua          Startup sequence and feature groups
│   │   ├── mapping.lua       Central keymap registration
│   │   ├── plugins.lua       Plugin groups and lazy.nvim setup
│   │   ├── themes.lua        Theme selection
│   │   ├── user.lua          General user settings
│   │   └── local.lua         Machine-local settings, ignored by Git
│   ├── hack/                 Local features such as Pomodoro
│   └── util/                 Shared utilities
└── tasks.ini                 AsyncTasks definitions
```

Every plugin module under `lua/configure/` exposes a Lazy plugin specification
and an optional mapping function. Feature groups are switched on/off in
`lua/core/init.lua`; which plugin belongs to which group, and whether it is
enabled inside that group, is set in `lua/core/plugins.lua`.

## Personal settings

General settings live in `lua/core/user.lua`. Machine-specific settings can be
placed in the ignored `lua/core/local.lua` file:

```lua
local M = {}

M.setup = function()
    vim.g.global_proxy_port = nil
end

M.after = function()
end

return M
```

Both functions are optional at runtime because the local module is loaded with
`pcall`, but defining both keeps the file consistent with the expected module
interface.

The theme can be selected through `GLOBAL_THEME`:

```bash
GLOBAL_THEME=light nvim
```

Without this variable, Material Palenight is used.

## LSP

The default configuration uses Neovim's built-in LSP. Change
`vim.g.feature_groups.lsp` in `lua/core/init.lua` to `"coc"` to use coc.nvim,
or set it to `false` to disable the LSP group.

Language servers are registered through the Neovim 0.11 `vim.lsp.config()` API.
The main lifecycle commands are:

| Command | Mapping | Description |
| --- | --- | --- |
| `:LspStartCurrent` | `;ls` | Start configured LSP clients for the current buffer |
| `:LspStopAll` | `;lS` | Stop all active LSP clients |
| `:LspStopInactive` | — | Stop clients that are not attached to loaded buffers |
| `:CopilotToggle` | `;lC` | Load GitHub Copilot on first use, then toggle it on/off |
| `:Mason` | `;lc` | Open Mason |

## Formatting

Formatting is provided by `conform.nvim`; the formatter binaries are installed
by `mason-tool-installer` (see `lua/configure/mason_install.lua`):

| Filetype | Formatter |
| --- | --- |
| Lua | `stylua` |
| Python | `isort`, then `black` |
| SQL | `sql-formatter` |
| C/C++ | `clang-format` |
| JavaScript/TypeScript/JSX/TSX | `prettierd` |
| JSON/JSONC/CSS/SCSS/HTML/YAML/Markdown | `prettierd` |

Use `;=` to format manually. Automatic formatting can be controlled with:

```vim
:FormatDisable
:FormatDisable!
:FormatEnable
```

## TypeScript

TypeScript and TSX use Treesitter for syntax highlighting, `ts_ls` for LSP
completion and type diagnostics, `prettierd` for formatting, and ESLint LSP
when the project contains an ESLint configuration. Install the runtime tools
in each project so their versions follow the project's `package.json`:

```bash
npm install --save-dev --save-exact typescript@5.9.3 tsx@4.23.12
```

Add ESLint to projects that use it. The installed ESLint version should match
the project's configuration and plugins.

The standard quick-task mappings automatically dispatch TypeScript files to
TypeScript-specific tasks:

| Mapping | Task | Description |
| --- | --- | --- |
| `;qb` | `typescript-check` | Run project type checking with `tsc --noEmit` |
| `;qr` | `typescript-run` | Run the current TypeScript file with `tsx` |

Both tasks prefer project-local executables. For temporary standalone files,
they fall back to the fixed TypeScript and `tsx` versions managed under
Neovim's data directory (`~/.local/share/nvim/typescript-tools` by default).
Project roots are detected from package-manager lockfiles, `tsconfig.json`,
`package.json`, or VCS markers.
Useful LSP commands include `:LspTypescriptSourceAction`,
`:LspTypescriptGoToSourceDefinition`, and `:LspEslintFixAll` (when ESLint is
active). General code actions and symbol rename are mapped to `;la` and `;lr`.

## Helpview

`helpview.nvim` automatically renders Neovim help buffers. Open help normally:

```vim
:help lua
```

Preview control commands include:

```vim
:Helpview Toggle
:Helpview Enable
:Helpview Disable
```

## Main features

Screenshots may use older plugin versions or a different colorscheme.

### Cursor-like AI assistant (avante)

![Avante](./pic/avante.png)

`;aa` toggles the sidebar. The screenshot shows this repository's own
`lua/configure/avante.lua` being edited while avante explains how that
configuration is wired up: answers are rendered with `markview.nvim`, tables
are fitted to the sidebar, and the agent finishes with `attempt_completion`.

The answer does not have to stay in the terminal: `;ap` (`:AvantePreview`,
also available from the prompt's insert mode) exports the conversation to a
markdown file and opens it in the browser through markdown-preview.nvim. The
page follows the answer while it streams, starts at the newest question, has a
question-level table of contents, and keeps older answers and the tool calls
collapsed until you expand them. The exported file lives under
`:echo stdpath('cache') .. '/avante-preview'` if you want to keep or share it.

### Completion, file tree, and code navigation

![Completion, file tree, and code navigation](./pic/completion.png)

Python completion through pyright with the documentation window, the outline
of the current file on the left and the project tree on the right.

### Fuzzy search

![Fuzzy Search](./pic/fuzzy_search.png)

### Markdown, Vimwiki, and Obsidian

![Markdown and Vimwiki](./pic/markdown.png)

### Matrix snippets

Matrices expand in two steps. In a math zone, `mat` + `<C-l>` (or `matb`, `matv`, `matV`,
`matB`, `mats`: `mat` plus the letter of the environment, p = `pmatrix` when left out) writes
the call `mat(44nn; fill=none; diag=none; tri=none; seq=none; row=none; col=none; zero=none)`
with a placeholder for the shape and for every option. `<C-l>` jumps from one to the next and
the end of the line (or a line under it, when the call is too long) says how the option under
the cursor is filled and what it means. `none` is "option not written", so options you do not
need can stay as they are. When the cursor is behind the `)`, whether `<C-l>` got it there or
`<C-e>`, `<End>` or a motion in normal mode did, `<C-l>` turns the call into the matrix. A
hand-typed `mat(34)` + `<C-l>` works the same way. There is no `delim=`: the environment is the
letter in the trigger.

Only the first row and first column of `mat(34)` are seeded, the rest is filled from the
pattern (an `a_{11}` corner yields `a_{ij}`, three numeric seeds are extrapolated with carry
and zero padding, `\cdots`/`\vdots` produce the usual ellipses, and virtual names come from the
shape or the far labels). When the content can be described instead (`fill=a_{ij}`, `diag=1`,
`tri=u`, `seq=1,2`, `row=last:\cdots`) the whole matrix is computed up front as plain text,
with no tabstops to jump through. `;sm` (`:MathHelp`) opens, in a split buffer, the full math
snippet reference shipped by the vim-snippets fork: every math trigger, not only the matrix,
including the measured costs and the "do not undo inside a seed-mode matrix" caveat;
`:MatrixHelp` is kept as an alias.

### Project TODO

![Project TODO](./pic/project_todo.png)

### Debug Adapter Protocol

![Debug Adapter Protocol](./pic/dap.png)

### Pomodoro clock

![Pomodoro Clock](./pic/pomodoro.png)

## Key mappings

The leader key is `;`, the local leader is `Space`, and `'` is mapped to `;` in
normal and visual mode.

Mappings are registered centrally and checked for conflicts during startup.
Press a leader prefix to browse groups with WhichKey, or use `;fm` to search all
active mappings with Telescope.

Frequently used mappings:

| Mapping | Description |
| --- | --- |
| `;ff` | Find files |
| `;fq` | Live grep |
| `;fb` | Find buffers |
| `;fr` | Find recent files/history |
| `;fp` | Find projects |
| `;fm` | Search all mappings |
| `;ft` | Toggle file tree |
| `;f.` | Reveal the current file in the tree |
| `;ss` | Save current buffer |
| `;sa` | Save all buffers |
| `;qw` | Write every modified buffer, then quit all (was a plain `:qa`) |
| `;sm` | Math snippet reference (vim-snippets `docs/math.md`) |
| `;=` | Format current buffer or selection |
| `;aa` | Toggle Avante |
| `;ap` | Preview the Avante conversation in the browser |
| `;qc` / `;qo` | Close/open QuickFix |
| `;bn` / `;bp` | Next/previous buffer |
| `;bd` | Delete current buffer |
| `gd` / `gr` / `gi` | Definition/references/implementation |
| `]e` / `[e` | Next/previous diagnostic |

For best rendering and responsiveness, a GPU-accelerated terminal such as
[Kitty](https://github.com/kovidgoyal/kitty) or
[Alacritty](https://github.com/alacritty/alacritty) is recommended.
