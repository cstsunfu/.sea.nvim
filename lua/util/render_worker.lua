-- The Lua side of the shared render worker (util/render_worker.js).
--
-- Every Neovim on the machine talks to the same worker over a Unix socket in
-- Neovim's cache directory. The first request starts it; it draws one picture
-- at a time in one Chrome and stops after a short idle, so opening several
-- Neovims never keeps several browsers around. Requests are asynchronous and
-- may run at the same time from several buffers or several Neovims: the worker
-- orders them itself.
--
-- The caller keeps everything that is not drawing: the content-addressed
-- cache, the padding to whole cells, the blank-picture check. When the worker
-- cannot be used (no Node, no puppeteer, no Chrome) the call falls back to the
-- caller's own command, so nothing is lost on a machine without it.
local M = {}

local uv = vim.uv or vim.loop
local lm = require("util.latex_math")

local IDLE_MS = 20000 -- the worker stops this long after its last request
local START_WAIT_MS = 15000 -- how long a request waits for a worker to come up
local RETRY_MS = 60 -- between connection attempts while it starts
local DEAD_AFTER = 2 -- failures of one kind before it is not asked again
-- The worker draws one picture at a time for every Neovim on the machine, and a
-- request is queued behind the others before its own limit starts, so the wait of
-- the client is the limit of the job plus the time of the jobs ahead of it. Room for
-- two of them; beyond that the caller draws the picture itself.
local QUEUE_WAIT_MS = 60000
local TIMED_OUT = "the render worker timed out"
-- Same defaults as the worker (render_worker.js): a request without `timeout` is
-- limited there to this long, so the client must not give up on it earlier.
local DEFAULT_LIMIT_MS = { mermaid = 60000 }

local script = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h") .. "/render_worker.js"

-- One place for every client of the worker, whatever NVIM_APPNAME says: the
-- claude-latex-math plugin computes the same one. A unix socket path holds about
-- 100 bytes, so a long home directory falls back to /tmp.
local root
local function dir()
    if not root then
        local base = vim.env.XDG_CACHE_HOME
        if not base or base == "" then
            base = (vim.env.HOME or vim.fn.expand("~")) .. "/.cache"
        end
        root = base .. "/sea-render"
        if #root + 17 > 100 then
            local ok, pw = pcall(uv.os_get_passwd)
            root = "/tmp/sea-render-" .. tostring(ok and pw and pw.uid or "u")
        end
        vim.fn.mkdir(root, "p", 448) -- 0700
    end
    return root
end

-- The socket is named after the script's content: an edited worker never sends
-- a request to an older one that is still idling.
local socket
local function sock()
    if not socket then
        local body = ""
        local fd = io.open(script, "rb")
        if fd then
            body = fd:read("*a") or ""
            fd:close()
        end
        socket = ("%s/w%s.sock"):format(dir(), vim.fn.sha256(body):sub(1, 10))
    end
    return socket
end

local state = { dead = false, spawning = false, seq = 0, failures = {}, skip = {} }

--- Whether Node and the worker script exist. It does not say whether puppeteer,
--- Chrome or mermaid do: the worker finds those itself, and reports a failure.
function M.available()
    return not state.dead and vim.fn.executable("node") == 1 and vim.fn.filereadable(script) == 1
end

--- The puppeteer and mermaid that mmdc itself uses. mmdc is a symlink into the
--- global npm tree, so the packages can be named without running `npm root -g`
--- (about a second) in the worker. The vendored Excalidraw renderer needs no
--- npm package, only the directory next to this file.
---@return table<string,string>?
local function toolchain()
    local env = {}
    local assets = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h") .. "/excalidraw"
    if vim.fn.filereadable(assets .. "/renderer.js") == 1 then
        env.SEA_EXCALIDRAW = assets
    end
    local exe = vim.fn.exepath("mmdc")
    if exe == "" then
        return next(env) and env or nil
    end
    local pkg = vim.fn.resolve(exe):match("^(.*)/@mermaid%-js/mermaid%-cli/")
    if not pkg then
        return next(env) and env or nil
    end
    local base = pkg .. "/@mermaid-js/mermaid-cli/node_modules"
    if vim.fn.isdirectory(base .. "/puppeteer") == 1 then
        env.SEA_PUPPETEER = base .. "/puppeteer"
    end
    if vim.fn.filereadable(base .. "/mermaid/dist/mermaid.min.js") == 1 then
        env.SEA_MERMAID_BUNDLE = base .. "/mermaid/dist/mermaid.min.js"
    end
    return next(env) and env or nil
end

local function spawn()
    if state.spawning then
        return
    end
    state.spawning = true
    local cmd = lm.lowprio()
    vim.list_extend(cmd, {
        "node",
        script,
        "--socket",
        sock(),
        "--idle",
        tostring(IDLE_MS),
        "--log",
        dir() .. "/worker.log",
    })
    -- Detached: it serves the other Neovims after this one exits. Its output is
    -- discarded (the worker writes to its log instead).
    local ok = pcall(vim.system, cmd, { detach = true, stdout = false, stderr = false, env = toolchain() })
    if not ok then
        state.dead = true
    end
    vim.defer_fn(function()
        state.spawning = false
    end, 1000)
end

--- Connect once; calls back with the pipe, or with nil and the error.
local function connect_once(path, cb)
    local pipe = uv.new_pipe(false)
    local done = false
    local ok, err = pcall(pipe.connect, pipe, path, function(e)
        if done then
            return
        end
        done = true
        if e then
            pcall(pipe.close, pipe)
            return cb(nil, e)
        end
        cb(pipe)
    end)
    if not ok then
        done = true
        pcall(pipe.close, pipe)
        cb(nil, err)
    end
end

--- Write one request and wait for its answer line.
local function exchange(pipe, task, cb)
    state.seq = state.seq + 1
    task.id = state.seq
    local payload = vim.json.encode(task) .. "\n"
    local buffer = ""
    local settled = false
    local timer = uv.new_timer()

    local function finish(ok, err, delivered)
        if settled then
            return
        end
        settled = true
        pcall(function()
            timer:stop()
            timer:close()
        end)
        pcall(pipe.close, pipe)
        cb(ok, err, delivered)
    end

    local limit = task.timeout or DEFAULT_LIMIT_MS[task.kind] or 30000
    timer:start(
        limit + 15000 + QUEUE_WAIT_MS,
        0,
        vim.schedule_wrap(function()
            finish(false, TIMED_OUT, false)
        end)
    )

    pipe:read_start(function(err, data)
        if err then
            return finish(false, tostring(err), false)
        end
        if not data then
            return finish(false, "the render worker closed the connection", false)
        end
        buffer = buffer .. data
        local newline = buffer:find("\n", 1, true)
        if not newline then
            return
        end
        local decoded, res = pcall(vim.json.decode, buffer:sub(1, newline - 1))
        if not decoded or type(res) ~= "table" then
            return finish(false, "the render worker sent no answer", false)
        end
        if res.fatal then
            -- this machine cannot draw this kind of picture: stop asking for it
            state.skip[task.kind] = true
        end
        finish(res.ok == true, res.error, res.ok == true or res.fatal ~= true)
    end)

    local ok, err = pcall(pipe.write, pipe, payload)
    if not ok then
        finish(false, tostring(err), false)
    end
end

--- Ask the worker for one picture. `task` is
---   { kind = "html", html = string, width = css px, scale = number, out = path, timeout? }
---   { kind = "mermaid", source = string, config = table, scale = number, out = path, timeout? }
---   { kind = "excalidraw", scene = string, scale = number, target_px? = number,
---     max_pixels? = number, theme? = string, out = path, timeout? }
--- It calls back with (ok, error, delivered): `ok` means the file was drawn;
--- `delivered` false means the worker could not be reached or cannot draw this
--- kind at all, so the caller should use its own command instead.
---@param task table
---@param cb fun(ok: boolean, err: string?, delivered: boolean)
function M.request(task, cb)
    local kind = task.kind or "?"
    if not M.available() or state.skip[kind] then
        return cb(false, "the render worker is not available", false)
    end
    local deadline = uv.now() + START_WAIT_MS
    local tries = 0

    local function failed(why)
        local n = (state.failures[kind] or 0) + 1
        state.failures[kind] = n
        if n >= DEAD_AFTER then
            state.skip[kind] = true
        end
        cb(false, why, false)
    end

    local function attempt()
        if state.dead then
            return failed("the render worker is not available")
        end
        connect_once(sock(), function(pipe, err)
            if pipe then
                -- The worker writes to a file of this request alone. A request that
                -- was given up on (the caller then draws the picture itself, into
                -- `task.out`) can still be drawn later by the worker, and must not
                -- write over the file the fallback is making; a finished one is
                -- moved into place.
                local wanted = task.out
                local copy = vim.deepcopy(task)
                if wanted then
                    state.parts = (state.parts or 0) + 1
                    -- keep the extension: puppeteer picks the image type from it
                    local stem, ext = wanted:match("^(.*)(%.[%w]+)$")
                    copy.out = ("%s.%d.%d%s"):format(stem or wanted, uv.os_getpid(), state.parts, ext or "")
                end
                return exchange(pipe, copy, function(ok, why, delivered)
                    if ok and wanted then
                        if not uv.fs_rename(copy.out, wanted) then
                            ok, why, delivered = false, "cannot store the picture", true
                        end
                    end
                    if wanted and not ok then
                        pcall(uv.fs_unlink, copy.out)
                    end
                    if ok or delivered then
                        state.failures[kind] = 0
                    elseif why ~= TIMED_OUT and not state.skip[kind] then
                        -- Waiting too long in the queue says nothing about the worker
                        -- (it limits every picture itself); only a worker that cannot
                        -- be reached or that closed the connection counts as failing.
                        state.failures[kind] = (state.failures[kind] or 0) + 1
                        if state.failures[kind] >= DEAD_AFTER then
                            state.skip[kind] = true
                        end
                    end
                    cb(ok, why, delivered)
                end)
            end
            if uv.now() >= deadline then
                return failed("could not start the render worker (" .. tostring(err) .. ")")
            end
            spawn()
            tries = tries + 1
            vim.defer_fn(attempt, tries < 10 and RETRY_MS or RETRY_MS * 4)
        end)
    end

    attempt()
end

return M
