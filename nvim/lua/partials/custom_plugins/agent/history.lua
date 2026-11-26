-- Prompt history, shared by all sessions and persisted between Neovim restarts.

local config = require('partials.custom_plugins.agent.config')

local M = {}

local history_file = vim.fs.joinpath(vim.fn.stdpath('data'), 'agent', 'history.json')
local items = nil

local function load()
  local ok, lines = pcall(vim.fn.readfile, history_file)
  if not ok then
    return {}
  end
  local decoded_ok, decoded = pcall(vim.json.decode, table.concat(lines, '\n'))
  return decoded_ok and type(decoded) == 'table' and decoded or {}
end

--- All prompts, newest first.
function M.list()
  items = items or load()
  return items
end

function M.add(text)
  local list = M.list()
  for i = #list, 1, -1 do
    if list[i] == text then
      table.remove(list, i)
    end
  end
  table.insert(list, 1, text)
  while #list > config.options.history_max do
    table.remove(list)
  end
  vim.fn.mkdir(vim.fs.dirname(history_file), 'p')
  vim.fn.writefile({ vim.json.encode(list) }, history_file)
end

return M
