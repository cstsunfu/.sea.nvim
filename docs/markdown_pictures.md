# Markdown pictures

How `.sea.nvim` draws formulas, Mermaid diagrams, HTML cards, pipe tables and
Excalidraw scenes inside a Markdown buffer, what each kind needs, and the
limits that can be changed. The short version is in the [readme](../readme.md#markdown-pictures).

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
