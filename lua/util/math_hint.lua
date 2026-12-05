-- In-editor hints for the math snippets shipped with the vim-snippets fork.
--
-- The catalog is read from the snippet files that actually apply to the
-- current filetype (UltiSnips/<ft>.snippets plus everything it `extends`, found
-- on the runtimepath), so this module never drifts from the snippets: a new
-- trigger is hinted the next time a buffer of that filetype is opened.
--
-- While a trigger is being typed the hint shows the trigger, its description
-- and a preview of its body at the end of the line.  mat( / matb( / ... get the
-- matrix hint instead: the shape, the mode (seed or fill) and, once the shape
-- is malformed, the reason.  Inside a generated matrix the filling rule is
-- repeated.  :MathHelp (mapped to ;sm) opens the reference in a split buffer.
local M = {}

local uv = vim.uv or vim.loop
local ns = vim.api.nvim_create_namespace("sea_math_hint")
local drawn = {} -- bufnr -> { lnum, col, text, below }

local filetypes = { tex = true, plaintex = true, markdown = true, vimwiki = true }

local OPTIONS = { fill = true, diag = true, tri = true, seq = true, zero = true, row = true, col = true }
local FILL_OPTIONS = { fill = true, diag = true, tri = true, seq = true, row = true, col = true }

-- ---------------------------------------------------------------------------
-- Snippet catalog
-- ---------------------------------------------------------------------------

-- Trigger dictionaries, one per filetype. Each remembers the snippet files it was read
-- from and their mtimes: a session that outlives a change of the snippet files (a new
-- trigger such as `matp`) must not keep hinting the old list.
local catalogs = {}
local sources = {} -- ft -> { [path] = mtime_sec }
local checked = {} -- ft -> uv.now() of the last mtime check

--- Find the directory holding UltiSnips/*.snippets on the runtimepath.
---@return string?
local function snippet_dirs()
    local dirs = {}
    for _, root in ipairs(vim.api.nvim_list_runtime_paths()) do
        local dir = root .. "/UltiSnips"
        if uv.fs_stat(dir .. "/added_texmath.snippets") or uv.fs_stat(dir .. "/tex.snippets") then
            dirs[#dirs + 1] = dir
        end
    end
    return dirs
end

--- Index of the closing quote of the string that starts at `from`.
---@param s string
---@param from integer byte index of the opening quote
---@return integer?
local function quote_end(s, from)
    local i = from + 1
    while i <= #s do
        local c = s:sub(i, i)
        if c == "\\" then
            i = i + 2
        elseif c == '"' then
            return i
        else
            i = i + 1
        end
    end
    return nil
end

--- Split `snippet <trigger> "<desc>" <flags>` into its three parts.
---@param line string
---@return string? trigger, string desc, string flags
local function parse_header(line)
    local rest = line:match("^snippet%s+(.*)$")
    if not rest then
        return nil
    end

    local trigger, tail
    if rest:sub(1, 1) == '"' then
        local close = quote_end(rest, 1)
        if not close then
            return nil
        end
        trigger = rest:sub(2, close - 1)
        tail = rest:sub(close + 1)
    else
        trigger, tail = rest:match("^(%S+)%s*(.*)$")
        if not trigger then
            return nil
        end
    end

    tail = tail:match("^%s*(.*)$")
    local desc = ""
    if tail:sub(1, 1) == '"' then
        local close = quote_end(tail, 1)
        if close then
            desc = tail:sub(2, close - 1)
            tail = tail:sub(close + 1)
        end
    end
    return trigger, desc, (tail:match("^%s*(%S+)") or "")
end

--- The literal text a regex trigger starts with, up to its first metacharacter.
--- `mat\(` gives `mat(`; `,([aA...])` gives `,`; `([A-Za-z])\d` gives "".
---@param trigger string
---@return string
local function literal_prefix(trigger)
    local out = {}
    local i = 1
    while i <= #trigger do
        local c = trigger:sub(i, i)
        if c == "\\" then
            local n = trigger:sub(i + 1, i + 1)
            if n:match("%a") then
                break
            end
            out[#out + 1] = n
            i = i + 2
        elseif c:find("[%[%]%(%){}*+?|^$%.]") then
            break
        else
            out[#out + 1] = c
            i = i + 1
        end
    end
    return table.concat(out)
end

--- Read one snippet file and append its headers to `out`.
---@param dir string
---@param ft string
---@param seen table<string, boolean>
---@param out table[]
local function load_file(dir, ft, seen, out)
    if seen[ft] then
        return
    end
    seen[ft] = true

    local path = dir .. "/" .. ft .. ".snippets"
    local stat = uv.fs_stat(path)
    out.files = out.files or {}
    out.files[path] = stat and stat.mtime.sec or 0
    local ok, lines = pcall(vim.fn.readfile, path)
    if not ok or type(lines) ~= "table" then
        return
    end

    local priority = 0
    local context = nil
    local in_global = false
    local entry = nil

    for _, line in ipairs(lines) do
        if line:match("^global%s") then
            in_global = true
        elseif line == "endglobal" then
            in_global = false
        elseif not in_global then
            if line == "endsnippet" then
                entry = nil
                context = nil
            elseif entry then
                if #entry.body < 3 then
                    entry.body[#entry.body + 1] = line
                end
            else
                local extends = line:match("^extends%s+(.+)$")
                if extends then
                    for name in extends:gmatch("[^,]+") do
                        load_file(dir, vim.trim(name), seen, out)
                    end
                elseif line:match("^priority%s") then
                    priority = tonumber(line:match("^priority%s+(%-?%d+)")) or priority
                elseif line:match("^context%s") then
                    context = line:match('^context%s+"(.*)"$')
                elseif line:match("^snippet%s") then
                    local trigger, desc, flags = parse_header(line)
                    if trigger then
                        entry = {
                            trigger = trigger,
                            desc = desc,
                            flags = flags,
                            context = context,
                            priority = priority,
                            file = ft,
                            regex = flags:find("r", 1, true) ~= nil,
                            body = {},
                        }
                        out[#out + 1] = entry
                    end
                    context = nil
                end
            end
        end
    end
end

--- Build (or fetch) the catalog for a filetype.
---@param ft string
---@return table[]
function M.catalog(ft)
    if catalogs[ft] then
        -- at most one look at the files per second: this runs on every keystroke
        local now = uv.now()
        if now - (checked[ft] or 0) < 1000 then
            return catalogs[ft]
        end
        checked[ft] = now
        local fresh = true
        for path, mtime in pairs(sources[ft] or {}) do
            local stat = uv.fs_stat(path)
            if (stat and stat.mtime.sec or 0) ~= mtime then
                fresh = false
                break
            end
        end
        if fresh then
            return catalogs[ft]
        end
        catalogs[ft] = nil
    end

    local out = {}
    local dirs = snippet_dirs()
    -- Lower-precedence runtimepath entries first: the later load is the
    -- earlier (higher-precedence) entry, so it wins the duplicate check below.
    for i = #dirs, 1, -1 do
        load_file(dirs[i], ft, {}, out)
    end

    -- A trigger defined twice (an upstream file and the fork's own, or two
    -- runtimepath entries): the last one loaded wins, as in UltiSnips, where
    -- the later definition replaces the earlier at the same priority.
    local index = {}
    local unique = {}
    for _, entry in ipairs(out) do
        local key = entry.trigger .. "\0" .. entry.flags
        if index[key] then
            unique[index[key]] = entry
        else
            index[key] = #unique + 1
            unique[#unique + 1] = entry
        end
    end

    -- Highest priority first; file order breaks a tie (Lua's sort is not
    -- stable, so the original position is the second key).
    for order, entry in ipairs(unique) do
        entry.prefix = entry.regex and literal_prefix(entry.trigger) or nil
        entry.order = order
    end
    table.sort(unique, function(a, b)
        if a.priority ~= b.priority then
            return a.priority > b.priority
        end
        return a.order < b.order
    end)

    catalogs[ft] = unique
    sources[ft] = out.files or {}
    checked[ft] = uv.now()
    return unique
end

-- ---------------------------------------------------------------------------
-- Matching
-- ---------------------------------------------------------------------------

--- True when the cursor sits in math; nil (no treesitter) counts as yes.
---@return boolean
local function in_math()
    local ok, value = pcall(function()
        return require("util.global").in_mathzone()
    end)
    if not ok or value == nil then
        return true
    end
    return value == true
end

local function at_boundary(pre)
    return pre == "" or not pre:match("[%w_]$")
end

--- Does `before` (the line up to the cursor) end with this entry's trigger?
--- Word triggers follow the b/i/w flags; a regex trigger is approximated by
--- its literal prefix (a regex without one never matches here).
---@param entry table
---@param before string
---@return boolean
local function matches(entry, before)
    if entry.regex then
        local prefix = entry.prefix or ""
        if #prefix == 0 or before:sub(-#prefix) ~= prefix then
            return false
        end
        local pre = before:sub(1, #before - #prefix)
        if entry.flags:find("b", 1, true) then
            return pre:match("^%s*$") ~= nil
        end
        if entry.flags:find("w", 1, true) then
            return at_boundary(pre)
        end
        return true
    end

    local trigger = entry.trigger
    if #trigger == 0 or before:sub(-#trigger) ~= trigger then
        return false
    end
    local pre = before:sub(1, #before - #trigger)
    if entry.flags:find("b", 1, true) then
        return pre:match("^%s*$") ~= nil
    end
    if entry.flags:find("w", 1, true) then
        return at_boundary(pre)
    end
    if entry.flags:find("i", 1, true) then
        return true
    end
    return at_boundary(pre)
end

--- Snippets the current tail could expand to, best first.
--- A regex trigger only matches while its literal prefix is the tail, so an
--- open `mat(...)` spec is not found here: `hint_chunks` handles those two
--- triggers itself, before asking this function.
--- `opts.math` overrides the math-zone check (tests).
---@param ft string
---@param before string
---@param opts? table
---@return table[]
function M.matching(ft, before, opts)
    opts = opts or {}
    local entries = M.catalog(ft)
    local hits = {}
    local is_math = nil

    for _, entry in ipairs(entries) do
        if matches(entry, before) then
            local gate = entry.context
            local open = true
            if gate then
                if gate:find("math()", 1, true) then
                    if is_math == nil then
                        if opts.math ~= nil then
                            is_math = opts.math
                        else
                            is_math = in_math()
                        end
                    end
                    open = is_math
                else
                    -- a context this module cannot evaluate: say nothing
                    open = false
                end
            end
            if open then
                hits[#hits + 1] = entry
            end
        end
    end
    return hits
end

-- ---------------------------------------------------------------------------
-- Rendering
-- ---------------------------------------------------------------------------

--- Strip tabstops from a snippet body line so it can be shown as a preview.
---@param line string
---@return string
local function preview(line)
    local out = {}
    local i = 1
    while i <= #line do
        local c = line:sub(i, i)
        if c == "$" then
            local number = line:match("^%${(%d+):", i)
            if number then
                local depth, j = 1, i + 2 + #number + 1
                while j <= #line and depth > 0 do
                    local d = line:sub(j, j)
                    if d == "{" then
                        depth = depth + 1
                    elseif d == "}" then
                        depth = depth - 1
                    end
                    j = j + 1
                end
                out[#out + 1] = "▢"
                i = j
            else
                local digits = line:match("^%$(%d+)", i)
                if digits then
                    out[#out + 1] = "▢"
                    i = i + 1 + #digits
                else
                    out[#out + 1] = c
                    i = i + 1
                end
            end
        elseif c == "`" then
            break -- python/transformation block: the rest is not worth showing
        else
            out[#out + 1] = c
            i = i + 1
        end
    end
    return table.concat(out)
end

--- Parse the mat(...) trigger the way sea_matrix.parse_spec() does, without
--- validating every value: the hint only needs the shape and the options.
---@param text string
---@return table? spec, string? error
function M.parse(text)
    local shape = vim.trim(vim.split(text, ";", { plain = true })[1] or "")
    if shape == "" then
        return nil
    end

    local rows, cols, row_name, col_name
    local a, b = shape:match("^(%d+)%s*[xX]%s*(%d+)$")
    if not a then
        a, b = shape:match("^(%d+)%s*×%s*(%d+)$")
    end
    if a then
        rows, cols, row_name, col_name = tonumber(a), tonumber(b), "", ""
    else
        local r, c, virtual = shape:match("^([1-9])([1-9]?)([A-Za-z]*)$")
        if not r then
            -- `mat(3x` while the column count is still being typed; the `x`
            -- may be the multibyte multiplication sign, so it needs its own
            -- pattern (Lua character classes work on bytes).
            local partial = shape:match("^(%d+)%s*[xX]%s*$") or shape:match("^(%d+)%s*×%s*$")
            if partial then
                return { rows = tonumber(partial), cols = nil, partial = true, options = {}, fill = false }
            end
            return nil, "shape like 44 or 3x5"
        end
        rows = tonumber(r)
        cols = tonumber(c ~= "" and c or r)
        virtual = virtual or ""
        row_name = virtual:sub(1, 1)
        col_name = virtual:sub(2, 2)
        if col_name == "" then
            col_name = row_name
        end
    end

    local options, fill = {}, false
    for chunk in text:gmatch(";([^;]+)") do
        local key = vim.trim(chunk:match("^([^=]+)=") or chunk)
        key = key:lower()
        if not OPTIONS[key] then
            local prefix = false
            for known in pairs(OPTIONS) do
                if known:sub(1, #key) == key then
                    prefix = true
                end
            end
            if not prefix then
                return nil, "unknown option " .. key
            end
        end
        local value = vim.trim(chunk:match("=(.*)$") or "")
        -- `none` (what the template writes) and an emptied placeholder: option off
        if value ~= "" and value:lower() ~= "none" then
            options[key] = true
            if FILL_OPTIONS[key] then
                fill = true
            end
        end
    end

    return { rows = rows, cols = cols, row_name = row_name, col_name = col_name, fill = fill, options = options }
end

local function option_names(options)
    local names = {}
    for key in pairs(options) do
        names[#names + 1] = key
    end
    table.sort(names)
    return table.concat(names, " ")
end

-- What each field of `mat(shape; fill=..; ..)` means and how to fill it. `none`
-- (the template's default) switches the option off: it is the same as not writing it.
local OPTION_HELP = {
    shape = "rows x cols: 44 or 3x5 · 44nn names the last row/col n · max 9x9 (99x99 with an option)",
    fill = "same expression in every cell · i, j = row, column · a_{ij} · none = off",
    diag = "expression on the diagonal, the other cells get zero · \\lambda_i · none = off",
    tri = "u or l: keep the upper or lower triangle, the rest is zero · needs fill · none = off",
    seq = "numbers in row order, START[,STEP]: 1 · 1,2 · 16,-1 · 01 pads zeros · none = off",
    row = "one row, K:EXPR · K is 2, last, first or 2..3 · last:\\cdots · none = off",
    col = "one column, K:EXPR · K is 2, last, first or 2..3 · first:\\vdots · none = off",
    zero = "what the empty cells show, 0 by default · blank = empty cells · none = default",
}

--- The field of the call the cursor is in: "shape" for the first chunk, else the key
--- of its `key=value` chunk; nil when that key is not an option yet (still being typed).
---@param args string what is inside the call, up to the cursor
---@return string?
local function current_field(args)
    local depth, last = 0, 1
    for i = 1, #args do
        local c = args:sub(i, i)
        if c == "(" then
            depth = depth + 1
        elseif c == ")" then
            depth = depth - 1
        elseif c == ";" and depth == 0 then
            last = i + 1
        end
    end
    if last == 1 then
        return "shape"
    end
    local key = args:sub(last):match("^%s*(%a+)%s*=")
    return key and key:lower() or nil
end

--- The matrix hint as styled chunks.
---@param name string "mat", "matb", ... (see matrix_trigger)
---@param args string
---@param closed boolean
---@param in_call boolean the call is written out: a `;` follows the cursor
---@return table[]
local function matrix_hint(name, args, closed, in_call)
    -- Which field the cursor is in, and what it takes. The shape is also a field of the
    -- `mat` template, whose call is written out (`;` after the cursor); a call that is
    -- being typed (`mat(4`) has the summary below instead, with its errors.
    local field = not closed and current_field(args)
    if field and OPTION_HELP[field] and (field ~= "shape" or in_call) then
        return {
            { "▸ " .. field .. "  ", "Special" },
            { OPTION_HELP[field], "Comment" },
        }
    end

    if args == "" then
        return {
            { "▸ ", "DiagnosticHint" },
            { name .. "(", "Special" },
            { "shape; options", "Comment" },
            { ")  44  ·  3x5; fill=a_{ij}", "DiagnosticHint" },
            { "  :MathHelp", "DiagnosticHint" },
        }
    end

    local spec, err = M.parse(args)
    if not spec then
        return {
            { "▸ " .. name .. ": ", "Special" },
            { err or "bad shape", "DiagnosticError" },
            { "  :MathHelp", "DiagnosticHint" },
        }
    end

    local chunks = { { "▸ ", "DiagnosticHint" }, { name, "Special" } }
    if spec.partial then
        chunks[#chunks + 1] = { string.format("  %d×?", spec.rows), "Comment" }
        chunks[#chunks + 1] = { "  type the column count", "DiagnosticHint" }
        return chunks
    end
    chunks[#chunks + 1] = { string.format("  %d×%d", spec.rows, spec.cols), "Comment" }
    -- `mat(3x` parses as the legacy 3×3 named `x`, but the user is most
    -- likely still typing the column count.
    local shape = vim.trim(vim.split(args, ";", { plain = true })[1] or "")
    if shape:match("^%d+[xX]$") or shape:match("^%d+×$") then
        chunks[#chunks + 1] = { "  type the column count", "DiagnosticHint" }
    end
    if spec.row_name ~= "" then
        if spec.row_name == spec.col_name then
            chunks[#chunks + 1] = { "  name " .. spec.row_name, "Comment" }
        else
            chunks[#chunks + 1] = { "  rows " .. spec.row_name .. " cols " .. spec.col_name, "Comment" }
        end
    end

    if spec.rows < 1 or spec.cols < 1 then
        chunks[#chunks + 1] = { "  at least 1×1", "DiagnosticError" }
        return chunks
    end
    if spec.rows > 99 or spec.cols > 99 then
        chunks[#chunks + 1] = { "  max 99×99", "DiagnosticError" }
        return chunks
    end

    if spec.fill then
        chunks[#chunks + 1] = { "  fill mode: " .. option_names(spec.options), "Comment" }
        if spec.row_name ~= "" and spec.col_name ~= "" then
            chunks[#chunks + 1] = { "  symbolic: last row/col named, dots between", "Comment" }
        end
    elseif spec.rows > 9 or spec.cols > 9 then
        chunks[#chunks + 1] = { "  >9 needs ; fill=…", "DiagnosticError" }
    else
        chunks[#chunks + 1] = { "  seed: first row and column", "Comment" }
    end

    if closed then
        chunks[#chunks + 1] = { "  <C-l>", "DiagnosticHint" }
    end
    return chunks
end

local MATRIX_REMINDER = {
    { "▸ matrix ", "DiagnosticHint" },
    { "corner a_{11} extrapolates · seeds = first row + column", "Comment" },
    { "  no undo", "DiagnosticWarning" },
}

--- True when the cursor sits inside a matrix environment: scan upwards for an
--- opening tag before a closing one. The range is small on purpose; the hint
--- runs on every insert-mode keystroke.
---@param buf integer
---@param lnum integer 0-based row of the cursor
---@return boolean
local function inside_matrix(buf, lnum)
    local first = math.max(0, lnum - 80)
    local lines = vim.api.nvim_buf_get_lines(buf, first, lnum + 1, false)
    for i = #lines, 1, -1 do
        local line = lines[i]
        if line:find("\\end{[%w]*matrix}", 1) then
            return false
        end
        if line:find("\\begin{[%w]*matrix}", 1) then
            return true
        end
    end
    return false
end

--- The matrix call the text ends in: `mat(`, `matb(`, ... (`mat` plus the letter of
--- the environment, p when left out). Returns the name, what is inside, and whether
--- the call is closed by the last character. A call that is open at the end is the
--- one being typed, or the template with the cursor in one of its placeholders; a word
--- before it (`format(`, `make_mat(`, `obj.mat(`) is not a trigger.
---@param before string
---@return string? name, string? args, boolean closed
local function matrix_trigger(before)
    local found_name, found_args, found_closed
    local init = 1
    while true do
        local at, stop, name = before:find("(mat[pbvVBs]?)%(", init)
        if not at then
            break
        end
        init = stop + 1
        local prev = before:sub(at - 1, at - 1)
        if at == 1 or not prev:match("[%w_%.\\]") then
            local depth, i = 1, stop + 1
            while i <= #before and depth > 0 do
                local c = before:sub(i, i)
                if c == "(" then
                    depth = depth + 1
                elseif c == ")" then
                    depth = depth - 1
                end
                i = i + 1
            end
            if depth > 0 then
                found_name, found_args, found_closed = name, before:sub(stop + 1), false
            elseif i - 1 == #before then
                found_name, found_args, found_closed = name, before:sub(stop + 1, #before - 1), true
            end
        end
    end
    return found_name, found_args, found_closed or false
end

--- Chunks for the current tail, or nil.
---@param buf integer
---@param before string
---@param lnum integer
---@param after? string the rest of the line, from the cursor (or the selection) on
---@param only_matrix? boolean visual mode: nothing but the matrix call is hinted
---@return table[]?
local function hint_chunks(buf, before, lnum, after, only_matrix)
    local name, args, closed = matrix_trigger(before)
    if name then
        return matrix_hint(name, args, closed, (after or ""):find(";", 1, true) ~= nil)
    end
    if only_matrix then
        return nil
    end

    local hits = M.matching(vim.bo[buf].filetype, before)
    if #hits > 0 then
        -- A word trigger is what the expand key would fire right now; a regex
        -- trigger usually needs one more character, so it is only shown when
        -- nothing else matches.
        local entry = hits[1]
        for _, hit in ipairs(hits) do
            if not hit.regex then
                entry = hit
                break
            end
        end
        local shown = entry.trigger
        if entry.regex and #(entry.prefix or "") <= 1 then
            shown = (entry.prefix or "") .. "…"
        end
        local chunks = { { "▸ ", "DiagnosticHint" }, { shown, "Special" } }
        if entry.desc ~= "" then
            chunks[#chunks + 1] = { "  " .. entry.desc, "Comment" }
        end
        local body = (entry.body[1] or ""):match("^%s*(.-)%s*$")
        if body ~= "" and body:sub(1, 1) ~= "`" then
            local shown = preview(body)
            if shown ~= "" then
                chunks[#chunks + 1] = { "  → " .. shown, "DiagnosticHint" }
            end
        end
        return chunks
    end

    if inside_matrix(buf, lnum) then
        return MATRIX_REMINDER
    end
end

--- Clip chunks to `width` display cells, ending with an ellipsis.
---@param chunks table[]
---@param width integer
---@return table[], string
local function clip(chunks, width)
    local out, text, used = {}, {}, 0
    for _, chunk in ipairs(chunks) do
        local piece = chunk[1]
        local cells = vim.fn.strdisplaywidth(piece)
        if used + cells > width then
            local room = width - used - 1
            local cut = ""
            for n = 1, vim.fn.strchars(piece) do
                local candidate = vim.fn.strcharpart(piece, 0, n)
                if vim.fn.strdisplaywidth(candidate) > room then
                    break
                end
                cut = candidate
            end
            if cut ~= "" then
                out[#out + 1] = { cut .. "…", chunk[2] }
                text[#text + 1] = cut .. "…"
            end
            break
        end
        out[#out + 1] = chunk
        text[#text + 1] = piece
        used = used + cells
    end
    return out, table.concat(text)
end

--- Draw (or remove) the hint for the current cursor position.
function M.update()
    local buf = vim.api.nvim_get_current_buf()
    if not filetypes[vim.bo[buf].filetype] or vim.b[buf].large_buf then
        return
    end
    local mode = vim.api.nvim_get_mode().mode:sub(1, 1)
    if mode ~= "i" and mode ~= "s" and mode ~= "v" then
        return
    end

    local pos = vim.api.nvim_win_get_cursor(0)
    local lnum, col = pos[1] - 1, pos[2]
    local line = vim.api.nvim_buf_get_lines(buf, lnum, lnum + 1, false)[1] or ""
    -- A placeholder of the `mat` template is selected (UltiSnips selects it, select
    -- mode; the same goes for a visual selection): the text before the selection says
    -- which field it is, whichever end the cursor is on and whatever 'selection' is.
    local upto = col
    if mode ~= "i" then
        local other = vim.fn.getpos("v")
        if other[2] - 1 ~= lnum then
            M.clear(buf)
            return
        end
        upto = math.min(col, other[3] - 1)
    end
    local chunks = hint_chunks(buf, line:sub(1, upto), lnum, line:sub(upto + 1), mode == "v")

    local current = drawn[buf]
    if not chunks then
        if current then
            vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
            drawn[buf] = nil
        end
        return
    end

    -- The hint goes to the end of the line when it fits there. A long line (the `mat`
    -- template is 80 cells) leaves no room, and a clipped option help is no help: then
    -- it is drawn on a line of its own under the cursor line.
    local info = vim.fn.getwininfo(vim.api.nvim_get_current_win())[1]
    local total = math.max(20, vim.api.nvim_win_get_width(0) - (info and info.textoff or 0) - 2)
    local room = total - vim.fn.strdisplaywidth(line)
    local wanted = 0
    for _, chunk in ipairs(chunks) do
        wanted = wanted + vim.fn.strdisplaywidth(chunk[1])
    end
    local below = wanted > math.min(math.max(room, 20), 100) and wanted > room
    local shown, text = clip(chunks, math.min(below and total or math.max(room, 20), 100))
    if text == "" then
        if current then
            vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
            drawn[buf] = nil
        end
        return
    end
    -- The layout is part of the comparison: after a resize the same text may have to
    -- move between the end of the line and the line under it.
    if current and current.lnum == lnum and current.col == col and current.text == text and current.below == below then
        return
    end

    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    if below then
        vim.api.nvim_buf_set_extmark(buf, ns, lnum, 0, { virt_lines = { shown }, priority = 10 })
    else
        vim.api.nvim_buf_set_extmark(buf, ns, lnum, #line, {
            virt_text = shown,
            virt_text_pos = "eol",
            hl_mode = "combine",
            priority = 10,
        })
    end
    drawn[buf] = { lnum = lnum, col = col, text = text, below = below }
end

--- Remove the hint from one buffer (used when leaving insert mode).
---@param buf integer?
function M.clear(buf)
    buf = buf or vim.api.nvim_get_current_buf()
    if drawn[buf] then
        vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
        drawn[buf] = nil
    end
end

-- ---------------------------------------------------------------------------
-- :MathHelp
-- ---------------------------------------------------------------------------

--- Path of the reference page shipped by the vim-snippets fork.
---@return string?
local function help_path()
    for _, root in ipairs(vim.api.nvim_list_runtime_paths()) do
        local path = root .. "/docs/math.md"
        if uv.fs_stat(path) then
            return path
        end
    end
    local config = vim.g.CONFIG
    if config then
        local path = config .. "/docs/math.md"
        if uv.fs_stat(path) then
            return path
        end
    end
end

--- Open the math reference in a buffer of its own: a vertical split showing the
--- real file (docs/math.md), so it can be searched, scrolled and compared with the
--- text being written, and is rendered like any Markdown buffer. A window that
--- already shows it is reused. The file is opened read-only: it belongs to the
--- vim-snippets fork, not to the buffer being edited.
function M.open()
    local path = help_path()
    if not path then
        vim.notify("math help not found (docs/math.md in the vim-snippets plugin)", vim.log.levels.WARN)
        return
    end
    local target = vim.fn.fnamemodify(path, ":p")
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        local name = vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win))
        if vim.fn.fnamemodify(name, ":p") == target then
            vim.api.nvim_set_current_win(win)
            return
        end
    end
    vim.cmd("vsplit " .. vim.fn.fnameescape(target))
    vim.bo.readonly = true
    vim.bo.modifiable = false
    vim.keymap.set("n", "q", "<cmd>close<cr>", { buffer = true, nowait = true, silent = true, desc = "close the math reference" })
end

--- Install the autocmds and the :MathHelp command. Safe to call twice.
function M.setup()
    if vim.g._sea_math_hint_setup then
        return
    end
    vim.g._sea_math_hint_setup = true

    local group = vim.api.nvim_create_augroup("SeaMathHint", { clear = true })
    local timer = nil
    local schedule = function()
        if timer then
            timer:stop()
            timer:close()
        end
        timer = uv.new_timer()
        timer:start(90, 0, function()
            timer:stop()
            timer:close()
            timer = nil
            vim.schedule(M.update)
        end)
    end

    vim.api.nvim_create_autocmd({ "TextChangedI", "TextChangedP", "CursorMovedI" }, {
        group = group,
        callback = schedule,
    })
    -- A jump of the `mat` template selects the placeholder: UltiSnips goes through
    -- visual mode into select mode, so the cursor moves while the mode is still `v`;
    -- the hint is drawn when select mode starts, and again for a move inside it.
    vim.api.nvim_create_autocmd({ "CursorMoved", "ModeChanged" }, {
        group = group,
        callback = function()
            local mode = vim.api.nvim_get_mode().mode:sub(1, 1)
            if mode == "s" or mode == "v" then
                schedule()
            end
        end,
    })
    -- A narrower window can leave no room at the end of the line (and a wider one makes
    -- room again): draw the hint of the active window again for its new width.
    vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
        group = group,
        callback = function()
            local mode = vim.api.nvim_get_mode().mode:sub(1, 1)
            if drawn[vim.api.nvim_get_current_buf()] and (mode == "i" or mode == "s" or mode == "v") then
                schedule()
            end
        end,
    })
    vim.api.nvim_create_autocmd("ModeChanged", {
        group = group,
        pattern = { "s:n*", "v:n*" },
        callback = function()
            M.clear()
        end,
    })
    vim.api.nvim_create_autocmd({ "InsertLeave", "BufLeave", "WinLeave" }, {
        group = group,
        callback = function()
            M.clear()
        end,
    })

    vim.api.nvim_create_user_command("MathHelp", function()
        M.open()
    end, { desc = "Math snippet reference (docs/math.md)" })
    vim.api.nvim_create_user_command("MatrixHelp", function()
        M.open()
    end, { desc = "Alias of :MathHelp" })
end

return M
