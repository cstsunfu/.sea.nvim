-- A queue that renders block pictures (mermaid diagrams, HTML cards) one at a
-- time. Every job starts a browser, so the queue stays serial and the owner's
-- `run` is expected to launch it at background priority.
--
--   local queue = require("util.render_queue").new({
--       run = function(job, done) ... done(hit) or done(nil, "reason") end,
--       wanted = function(job) return still_on_the_page_and_near end,
--   })
--   queue:want(jobs)   -- ask for pictures; nothing starts for 400 ms
--   queue.ready[stem]  -- finished pictures, whatever `run` passed to done()
--   queue.failed[stem] -- one-line reasons
--
-- With `cache = { dir = fn, prefix = "mm", lookup = fn }` a job is first looked up
-- in the cache again (another nvim may have made it) and claimed for this nvim
-- (util.image_util.claim): while another nvim renders the same picture the job
-- waits for it instead of rendering it twice.
local M = {}
M.__index = M

local SETTLE_MS = 400 -- let a burst of edits settle before a browser starts
local GAP_MS = 150 -- breathing room between two renders

---@class sea.RenderQueue
---@field ready table<string, any>
---@field failed table<string, string>
---@field pending table<string, boolean>
---@field opts { run: fun(job: table, done: fun(hit: any?, reason: string?)), wanted: fun(job: table): boolean, cache?: table }

---@param opts { run: fun(job: table, done: fun(hit: any?, reason: string?)), wanted: fun(job: table): boolean }
---@return sea.RenderQueue
function M.new(opts)
    return setmetatable({
        opts = opts,
        ready = {},
        failed = {},
        pending = {},
        queue = {},
        running = false,
        listeners = {},
    }, M)
end

--- Call `fn` after every render, to rescan for pictures that now exist.
function M:on_ready(fn)
    table.insert(self.listeners, fn)
end

local WAIT_MS = 2000 -- how soon to look again for a picture another nvim is making
local MAX_WAITS = 150 -- five minutes

function M:_notify()
    for _, listener in ipairs(self.listeners) do
        pcall(listener)
    end
end

function M:_finish(job, hit, reason)
    local cache = self.opts.cache
    if cache then
        require("util.image_util").release(cache.dir(), cache.prefix, job.stem)
    end
    self.running = false
    self.pending[job.stem] = nil
    if hit then
        self.ready[job.stem] = hit
    else
        self.failed[job.stem] = reason or "failed"
    end
    self:_notify()
    vim.defer_fn(function()
        self:_flush()
    end, GAP_MS)
end

--- Look again once the earliest waiting job is due (one timer for all of them).
function M:_wake()
    local due
    for _, job in ipairs(self.queue) do
        if job._sea_after and (not due or job._sea_after < due) then
            due = job._sea_after
        end
    end
    if not due then
        return
    end
    local uv = vim.uv or vim.loop
    self._timer = self._timer or uv.new_timer()
    self._timer:stop()
    self._timer:start(
        math.max(0, due - uv.now()),
        0,
        vim.schedule_wrap(function()
            self:_flush()
        end)
    )
end

--- The next queued job that is still wanted and not waiting; drops the ones that are
--- not wanted (the next scan asks for them again if they come back).
function M:_next(now)
    local best, kept = nil, {}
    for _, job in ipairs(self.queue) do
        if not self.opts.wanted(job) then
            self.pending[job.stem] = nil
        elseif best or (job._sea_after or 0) > now then
            kept[#kept + 1] = job -- or waiting for another nvim's picture
        else
            best = job
        end
    end
    self.queue = kept
    return best
end

--- Start the first queued job that is still wanted. With a cache, a job another
--- nvim has made meanwhile is taken from it, and one another nvim is making waits.
function M:_flush()
    if self.running then
        return
    end
    local cache = self.opts.cache
    local util = cache and require("util.image_util")
    local dir = cache and cache.dir()
    local now = (vim.uv or vim.loop).now()
    local scanned, found = false, false
    local best
    while true do
        best = self:_next(now)
        if not best or not cache then
            break
        end
        self.pending[best.stem] = nil -- or lookup answers from memory
        if not scanned then
            util.cached(dir, cache.prefix, best.stem, true) -- once per flush, not per job
            scanned = true
        end
        if cache.lookup(best.stem) then
            found = true
        elseif util.claim(dir, cache.prefix, best.stem) then
            self.pending[best.stem] = true
            break
        else
            -- Another nvim renders it. Keep the job (a picture asked for by name, such
            -- as :ExcalidrawRender, is not asked for again by a scan) and look again:
            -- its picture is then in the cache, or its claim ended with that nvim and
            -- this one takes it. Given up after MAX_WAITS, like a failure.
            best._sea_waits = (best._sea_waits or 0) + 1
            if best._sea_waits > MAX_WAITS then
                self.failed[best.stem] = "another nvim is still rendering it"
                found = true
            else
                best._sea_after = now + WAIT_MS
                self.pending[best.stem] = true
                table.insert(self.queue, best)
            end
        end
    end
    if found then
        self:_notify()
    end
    self:_wake()
    if not best then
        return
    end
    self.running = true
    local called = false
    local function done(hit, reason)
        if called then
            return
        end
        called = true
        self:_finish(best, hit, reason)
    end
    local ok, err = pcall(self.opts.run, best, done)
    if not ok then
        done(nil, tostring(err):sub(1, 110))
    end
end

--- Ask for pictures. Jobs already ready, failed or queued are ignored.
---@param jobs table[] each with a unique `stem`
function M:want(jobs)
    local added = false
    for _, job in ipairs(jobs) do
        if not (self.ready[job.stem] or self.failed[job.stem] or self.pending[job.stem]) then
            self.pending[job.stem] = true
            table.insert(self.queue, job)
            added = true
        end
    end
    if added and not self.running then
        vim.defer_fn(function()
            self:_flush()
        end, SETTLE_MS)
    end
end

return M
