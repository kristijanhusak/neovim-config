-- Unified diff of a tool call's `diff` content item (`oldText`, `newText`).
-- One edit is diffed up to three times: for the permission float, and in the
-- log for the call's input and for its result. Each is a separately decoded
-- copy of the same texts, so the last few results are kept. Lua strings are
-- interned: comparing them with `==` costs nothing, whatever their length.

local M = {}

local cache_size = 4
---@type { old: string, new: string, diff: string }[]
local cache = {}

---@param item { oldText?: string, newText?: string }
---@return string
function M.of(item)
  local old, new = item.oldText or '', item.newText or ''
  for _, entry in ipairs(cache) do
    if entry.old == old and entry.new == new then
      return entry.diff
    end
  end
  local diff = vim.text.diff(old .. '\n', new .. '\n') --[[@as string]]
  table.insert(cache, 1, { old = old, new = new, diff = diff })
  cache[cache_size + 1] = nil
  return diff
end

return M
