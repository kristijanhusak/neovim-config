-- Floating window with the prompts queued while the agent is busy.
-- Keys (config `buffer_keymaps.queue`): remove the prompt under the cursor,
-- edit it (take it out of the queue into the prompt window), close.

local config = require('partials.custom_plugins.agent.config')

local M = {}

---@type { session: table, buf: integer, win: integer, ranges: { first: integer, last: integer }[] }?
local view = nil

local function is_open()
  return view ~= nil and view.win ~= nil and vim.api.nvim_win_is_valid(view.win)
end

local function close()
  if view then
    pcall(vim.api.nvim_win_close, view.win, true)
    view = nil
  end
end

local function render()
  local queue = view.session.queue
  if #queue == 0 then
    close()
    vim.notify('Agent: queue is empty')
    return
  end
  local lines, ranges = {}, {}
  for index, text in ipairs(queue) do
    table.insert(lines, ('── %d ──'):format(index))
    local first = #lines
    vim.list_extend(lines, vim.split(text, '\n', { plain = true }))
    table.insert(ranges, { first = first, last = #lines })
  end
  view.ranges = ranges

  vim.bo[view.buf].modifiable = true
  vim.api.nvim_buf_set_lines(view.buf, 0, -1, false, lines)
  vim.bo[view.buf].modifiable = false

  local width = 50
  for _, line in ipairs(lines) do
    width = math.max(width, vim.fn.strdisplaywidth(line) + 2)
  end
  width = math.min(width, vim.o.columns - 8)
  local height = math.min(#lines, vim.o.lines - 8)
  local config = {
    relative = 'editor',
    width = width,
    height = height,
    row = math.floor((vim.o.lines - height) / 2) - 1,
    col = math.floor((vim.o.columns - width) / 2),
    border = 'rounded',
    title = (' Queued prompts (%d) '):format(#queue),
    title_pos = 'center',
    footer = ' ' .. config.hint('queue', { { 'remove', 'remove' }, { 'edit', 'edit' }, { 'close', 'close' } }) .. ' ',
    footer_pos = 'center',
  }
  if is_open() then
    vim.api.nvim_win_set_config(view.win, config)
    local line = math.min(vim.api.nvim_win_get_cursor(view.win)[1], #lines)
    vim.api.nvim_win_set_cursor(view.win, { line, 0 })
  else
    view.win = vim.api.nvim_open_win(view.buf, true, config)
    vim.wo[view.win].wrap = true
    vim.wo[view.win].cursorline = true
  end
end

-- Resizing the editor: size and center the open float again.
vim.api.nvim_create_autocmd('VimResized', {
  group = vim.api.nvim_create_augroup('kris_agent_queue', { clear = true }),
  callback = function()
    if is_open() then
      render()
    end
  end,
})

--- Index of the queued prompt under the cursor.
local function item_under_cursor()
  local line = vim.api.nvim_win_get_cursor(view.win)[1]
  for index, range in ipairs(view.ranges) do
    if line >= range.first and line <= range.last then
      return index
    end
  end
end

function M.open(session)
  if #session.queue == 0 then
    return vim.notify('Agent: queue is empty')
  end
  close()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].filetype = 'markdown'
  view = { session = session, buf = buf, ranges = {} }

  local function map(lhs, fn)
    vim.keymap.set('n', lhs, fn, { buffer = buf, nowait = true })
  end
  local function bind(action, fn)
    config.each_key('queue', action, function(_, lhs)
      map(lhs, fn)
    end)
  end
  bind('close', close)
  bind('remove', function()
    local index = item_under_cursor()
    if index then
      table.remove(session.queue, index)
      session:queue_changed()
    end
  end)
  bind('edit', function()
    local index = item_under_cursor()
    if not index then
      return
    end
    local text = table.remove(session.queue, index)
    close()
    session:queue_changed()
    session.chat:open()
    -- Keep a draft that is already in the prompt, below the queued text.
    local draft = vim.trim(session.chat:get_prompt())
    session.chat:set_prompt(draft == '' and text or (text .. '\n\n' .. draft))
  end)
  vim.api.nvim_create_autocmd('BufWipeout', {
    buffer = buf,
    once = true,
    callback = function()
      if view and view.buf == buf then
        view = nil
      end
    end,
  })
  render()
end

--- Re-render the float if it shows `session`'s queue (called when the queue changes).
function M.refresh(session)
  if is_open() and view.session == session then
    render()
  end
end

return M
