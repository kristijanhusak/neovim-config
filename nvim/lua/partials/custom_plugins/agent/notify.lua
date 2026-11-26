-- Desktop notifications (notify-send) for when the agent needs the user:
-- a question is asked, or a turn is finished.
-- By default only sent while Neovim doesn't have focus (FocusLost / FocusGained).

local config = require('partials.custom_plugins.agent.config')

local M = {}

local focused = true

function M.setup()
  local group = vim.api.nvim_create_augroup('kris_agent_notify', { clear = true })
  vim.api.nvim_create_autocmd('FocusLost', {
    group = group,
    callback = function()
      focused = false
    end,
  })
  vim.api.nvim_create_autocmd('FocusGained', {
    group = group,
    callback = function()
      focused = true
    end,
  })
end

--- Profile name in Title Case for notifications: `claude-work` -> `Claude Work`.
function M.profile_title(name)
  name = (name or 'agent'):gsub('[-_]+', ' ')
  return (name:gsub('(%w)(%w*)', function(first, rest)
    return first:upper() .. rest
  end))
end

--- Send a desktop notification if notifications are enabled for `kind`.
---@param kind 'question'|'turn_end'
---@param title string
---@param body? string
function M.send(kind, title, body)
  local opts = config.options.notify
  if not opts or not opts[kind] then
    return
  end
  if opts.only_unfocused and focused then
    return
  end
  if vim.fn.executable(opts.cmd[1]) == 0 then
    return
  end
  -- `--` ends the options: the body is the agent's text and could start
  -- with `-` (`--icon=…`, `--action=…`).
  local cmd = vim.list_extend(vim.deepcopy(opts.cmd), {
    '--urgency=' .. (kind == 'question' and 'critical' or 'normal'),
    '--',
    title,
  })
  if body and body ~= '' then
    table.insert(cmd, body)
  end
  pcall(vim.system, cmd, { detach = true })
end

return M
