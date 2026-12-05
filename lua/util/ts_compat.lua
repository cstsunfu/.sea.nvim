-- Neovim 0.12 dropped the `all = false` option of vim.treesitter.query.add_predicate /
-- add_directive: a handler now always gets a list of nodes per capture
-- (match[id] = TSNode[]). nvim-treesitter's frozen `master` branch, which this config
-- still pins, registers its predicates and directives (`set-lang-from-info-string!`,
-- `downcase!`, `nth?`, ...) with `all = false` and calls node methods on match[id],
-- so every Markdown code-fence injection raised "attempt to call method 'range'"
-- and the buffer was left without highlights or render-markdown decorations.
-- A handler registered with `all = false` is wrapped so it sees one node per capture
-- again, the last one, as the old option did. Nothing changes on 0.11.
local M = {}

function M.setup()
    if vim.fn.has("nvim-0.12") ~= 1 then
        return
    end
    local query = require("vim.treesitter.query")
    if query._sea_all_false then
        return
    end
    query._sea_all_false = true

    local function single(handler)
        return function(match, ...)
            local one = {}
            for id, nodes in pairs(match) do
                one[id] = type(nodes) == "table" and nodes[#nodes] or nodes
            end
            return handler(one, ...)
        end
    end

    for _, name in ipairs({ "add_predicate", "add_directive" }) do
        local add = query[name]
        query[name] = function(pred, handler, opts)
            if type(opts) == "table" and opts.all == false then
                handler = single(handler)
            end
            return add(pred, handler, opts)
        end
    end
end

return M
