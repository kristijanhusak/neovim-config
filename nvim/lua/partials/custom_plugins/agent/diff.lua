-- Unified diff of a tool call's `diff` content item (`oldText`, `newText`),
-- for the permission float.

local M = {}

---@param item { oldText?: string, newText?: string }
---@return string
function M.of(item)
  local old, new = item.oldText or '', item.newText or ''
  return vim.text.diff(old .. '\n', new .. '\n') --[[@as string]]
end

return M
