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
local M = {}
M.__index = M

local SETTLE_MS = 400 -- let a burst of edits settle before a browser starts
local GAP_MS = 150 -- breathing room between two renders

---@class sea.RenderQueue
---@field ready table<string, any>
---@field failed table<string, string>
---@field pending table<string, boolean>
---@field opts { run: fun(job: table, done: fun(hit: any?, reason: string?)), wanted: fun(job: table): boolean }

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

function M:_finish(job, hit, reason)
    self.running = false
    self.pending[job.stem] = nil
    if hit then
        self.ready[job.stem] = hit
    else
        self.failed[job.stem] = reason or "failed"
    end
    for _, listener in ipairs(self.listeners) do
        pcall(listener)
    end
    vim.defer_fn(function()
        self:_flush()
    end, GAP_MS)
end

--- Start the first queued job that is still wanted; drop the ones that are not (the
--- next scan asks for them again if they come back).
function M:_flush()
    if self.running then
        return
    end
    local best, kept = nil, {}
    for _, job in ipairs(self.queue) do
        if self.opts.wanted(job) then
            if best then
                kept[#kept + 1] = job
            else
                best = job
            end
        else
            self.pending[job.stem] = nil
        end
    end
    self.queue = kept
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
