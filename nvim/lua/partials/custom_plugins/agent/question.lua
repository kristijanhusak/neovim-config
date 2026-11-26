-- Floating window that asks the user to pick an option.
-- Used for permission requests, the MCP ask_user tool and the trust prompt.
-- Questions are shown one at a time; new ones wait in a queue.

local config = require('partials.custom_plugins.agent.config')

local M = {}

local queue = {}
local active = nil

local show_next

---@class agent.QuestionSpec
---@field title string
---@field context? string|string[] Text shown above the options (plan, diff, command...)
---@field filetype? string Filetype used to highlight the context
---@field options { label: string, icon?: string }[]
---@field multi? boolean Allow selecting several options with <Space>
---@field allow_other? boolean Allow a free text answer with `o`
---@field cancel_index? integer Option picked on <Esc>; without it <Esc> cancels
---@field owner? integer Session key, used to cancel all questions of a session
---@field profile? string Profile name for the notification, when there is no session (trust prompt)
---@field max_size? number Largest size as a fraction of the editor (default `float.max_size`)
---@field must_read? boolean Answer keys (not reject) only work once the whole float was in view (permissions)

--- `callback(result)` gets `{ index = n }`, `{ indices = {...} }`, `{ other = text }` or nil when cancelled.
---@param spec agent.QuestionSpec
function M.ask(spec, callback)
  local context = type(spec.context) == 'table' and spec.context[1] or spec.context
  context = context and vim.split(context, '\n', { plain = true })[1]
  local notify = require('partials.custom_plugins.agent.notify')
  local profile = spec.profile
  if not profile and spec.owner then
    local session = require('partials.custom_plugins.agent.session').get(spec.owner)
    profile = session and session.profile_name
  end
  notify.send('question', ('%s: %s'):format(notify.profile_title(profile), spec.title), context)
  table.insert(queue, { spec = spec, callback = callback })
  if not active then
    show_next()
  end
end

--- Cancel every pending question that belongs to `owner`.
function M.cancel(owner)
  for i = #queue, 1, -1 do
    if queue[i].spec.owner == owner then
      table.remove(queue, i).callback(nil)
    end
  end
  if active and active.spec.owner == owner then
    M.finish(nil)
  end
end

function M.finish(result)
  local item = active
  if not item then
    return
  end
  active = nil
  if item.timer and not item.timer:is_closing() then
    item.timer:stop()
    item.timer:close()
  end
  pcall(vim.api.nvim_win_close, item.win, true)
  pcall(vim.api.nvim_buf_delete, item.buf, { force = true })
  item.callback(result)
  vim.schedule(show_next)
end

local function option_line(item, index)
  local option = item.spec.options[index]
  local mark = ''
  if item.spec.multi then
    mark = item.selected[index] and '[x] ' or '[ ] '
  elseif option.icon then
    mark = option.icon .. ' '
  end
  return ('  %d. %s%s'):format(index, mark, option.label)
end

--- The context as shown. Padding can't push part of a request out of view:
--- a run of blank lines becomes one marker line (not in diffs, where a blank
--- context line is a single space), and in a shell command a long run of
--- spaces inside a line becomes a marker too (indentation stays).
local function display_context(context, filetype)
  local lines, blanks = {}, 0
  local function flush()
    if blanks >= 2 then
      table.insert(lines, ('⋮ (%d blank lines)'):format(blanks))
    elseif blanks == 1 then
      table.insert(lines, '')
    end
    blanks = 0
  end
  for _, line in ipairs(context) do
    if filetype ~= 'diff' and not line:find('%S') then
      blanks = blanks + 1
    else
      flush()
      if filetype == 'sh' then
        line = (
          line:gsub('(%S)(%s%s%s%s%s%s%s%s%s%s%s%s%s%s%s%s+)', function(before, run)
            return before .. (' ⟨%d spaces⟩ '):format(#run)
          end)
        )
      end
      table.insert(lines, line)
    end
  end
  flush()
  return lines
end

local function build_lines(item)
  local lines = {}
  local context = item.spec.context
  if type(context) == 'string' then
    context = vim.split(context, '\n', { plain = true })
  end
  if context and #context > 0 then
    vim.list_extend(lines, display_context(context, item.spec.filetype))
    table.insert(lines, '')
  end
  item.first_option_line = #lines + 1
  for index = 1, #item.spec.options do
    table.insert(lines, option_line(item, index))
  end
  return lines
end

--- Index of the option under the cursor, or nil if the cursor is in the context.
local function option_under_cursor(item)
  local line = vim.api.nvim_win_get_cursor(item.win)[1]
  local index = line - item.first_option_line + 1
  return item.spec.options[index] and index or nil
end

local function toggle(item)
  local index = option_under_cursor(item)
  if not index then
    return
  end
  item.selected[index] = not item.selected[index]
  local line = item.first_option_line + index - 1
  vim.bo[item.buf].modifiable = true
  vim.api.nvim_buf_set_lines(item.buf, line - 1, line, false, { option_line(item, index) })
  vim.bo[item.buf].modifiable = false
end

local function confirm(item)
  if item.spec.multi then
    local indices = vim.tbl_filter(function(i)
      return item.selected[i]
    end, vim.tbl_keys(item.selected))
    table.sort(indices)
    if #indices == 0 then
      indices = { option_under_cursor(item) }
    end
    if #indices > 0 then
      M.finish({ indices = indices })
    end
    return
  end
  local index = option_under_cursor(item)
  if index then
    M.finish({ index = index })
  end
end

local function cancel(item)
  M.finish(item.spec.cancel_index and { index = item.spec.cancel_index } or nil)
end

--- The float takes focus as soon as it opens, also while the user is typing
--- elsewhere, so it ignores keys until it is "armed": at least
--- `input_delay_ms` after it opened, and once no key was pressed for
--- `quiet_ms`. A digit or <CR> typed mid-sentence can't answer a question
--- (e.g. allow a command) the user hasn't seen; a dropped key restarts the wait.
local input_delay_ms = 300
local quiet_ms = 400

--- Time of the last key pressed anywhere, for the arming above.
local last_key = 0
vim.on_key(function()
  last_key = vim.uv.hrtime()
end, vim.api.nvim_create_namespace('kris_agent_question_keys'))

local function footer(item)
  local spec = item.spec
  if spec.must_read and not item.seen_all then
    return (' Read to the end first (G) · %s reject '):format(config.hint_key('question', 'cancel') or '<Esc>')
  end
  local items = { { 'confirm', 'confirm' }, { 'cancel', spec.cancel_index and 'reject' or 'cancel' } }
  if spec.multi then
    table.insert(items, 2, { 'toggle', 'toggle' })
  end
  if spec.allow_other then
    table.insert(items, { 'other', 'other' })
  end
  return ' 1-9 pick · ' .. config.hint('question', items) .. ' '
end

--- Whether the end of the float (its last option) was in view; for `must_read`.
local function update_seen(item)
  if item.seen_all or not vim.api.nvim_win_is_valid(item.win) then
    return
  end
  if vim.fn.line('w$', item.win) >= vim.api.nvim_buf_line_count(item.buf) then
    item.seen_all = true
    vim.api.nvim_win_set_config(item.win, { footer = footer(item), footer_pos = 'center' })
  end
end

local function set_keymaps(item)
  --- `answer`: picks or confirms an option, so with `must_read` it waits until
  --- the whole request was in view. Cancel (reject) never waits for that.
  local function map(lhs, fn, answer)
    vim.keymap.set('n', lhs, function()
      if not item.armed then
        return
      end
      if answer and item.spec.must_read then
        update_seen(item)
        if not item.seen_all then
          vim.notify('Agent: read the whole request first (G jumps to the end)', vim.log.levels.WARN)
          return
        end
      end
      fn()
    end, { buffer = item.buf, nowait = true })
  end

  for index = 1, math.min(#item.spec.options, 9) do
    map(tostring(index), function()
      if item.spec.multi then
        vim.api.nvim_win_set_cursor(item.win, { item.first_option_line + index - 1, 0 })
        toggle(item)
      else
        M.finish({ index = index })
      end
    end, true)
  end
  local function bind(action, fn, answer)
    config.each_key('question', action, function(_, lhs)
      map(lhs, fn, answer)
    end)
  end
  bind('confirm', function()
    confirm(item)
  end, true)
  bind('cancel', function()
    cancel(item)
  end)
  if item.spec.multi then
    bind('toggle', function()
      toggle(item)
    end, true)
  end
  if item.spec.allow_other then
    bind('other', function()
      vim.ui.input({ prompt = 'Answer: ' }, function(text)
        if text and vim.trim(text) ~= '' and active == item then
          M.finish({ other = text })
        end
      end)
    end, true)
  end
  -- Before it is armed, a typed `:` would start a command line that the rest
  -- of the typing (and its <CR>) runs.
  map(':', function()
    vim.api.nvim_feedkeys(':', 'n', false)
  end)
end

--- Size and position of the float for the current editor size: at least
--- `min_size` of the editor in each direction, growing with the content up to
--- `max_size`, centered. Called again on VimResized.
local function float_config(item)
  local max_size = item.spec.max_size or config.options.float.max_size
  local min_size = math.min(config.options.float.min_size or 0, max_size)
  local max_width = math.floor(vim.o.columns * max_size)
  local max_height = math.floor(vim.o.lines * max_size)
  local min_width = math.floor(vim.o.columns * min_size)
  local min_height = math.floor(vim.o.lines * min_size)
  local longest = 0
  for _, line_width in ipairs(item.widths) do
    longest = math.max(longest, line_width)
  end
  local width = math.min(math.max(longest + 2, 60, min_width), max_width)
  -- Height in screen rows: a long line wraps over several. Only needed up to
  -- the largest height.
  local rows = 0
  for _, line_width in ipairs(item.widths) do
    rows = rows + math.max(1, math.ceil(line_width / width))
    if rows >= max_height then
      break
    end
  end
  local height = math.max(1, min_height, math.min(rows, max_height))
  return {
    relative = 'editor',
    width = width,
    height = height,
    row = math.floor((vim.o.lines - height) / 2) - 1,
    col = math.floor((vim.o.columns - width) / 2),
    border = 'rounded',
    title = ' ' .. item.spec.title .. ' ',
    title_pos = 'center',
    footer = footer(item),
    footer_pos = 'center',
  }
end

-- Resizing the editor (e.g. maximizing the terminal): fit the open question again.
vim.api.nvim_create_autocmd('VimResized', {
  group = vim.api.nvim_create_augroup('kris_agent_question', { clear = true }),
  callback = function()
    if active and active.win and vim.api.nvim_win_is_valid(active.win) then
      vim.api.nvim_win_set_config(active.win, float_config(active))
    end
  end,
})

function show_next()
  if active or #queue == 0 then
    return
  end
  local item = table.remove(queue, 1)
  item.selected = {}
  active = item

  local lines = build_lines(item)
  item.buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(item.buf, 0, -1, false, lines)
  vim.bo[item.buf].modifiable = false
  vim.bo[item.buf].bufhidden = 'wipe'
  vim.bo[item.buf].filetype = item.spec.filetype or 'markdown'

  -- Measured once: a big diff or plan has thousands of lines.
  item.widths = {}
  for i, line in ipairs(lines) do
    item.widths[i] = vim.fn.strdisplaywidth(line)
  end

  vim.cmd.stopinsert()
  item.win = vim.api.nvim_open_win(item.buf, true, float_config(item))
  vim.wo[item.win].cursorline = true
  vim.wo[item.win].wrap = true
  -- With context (plan, diff, command) start at the top to read it; 1-9 pick
  -- from anywhere. Without it, on the reject option if there is one, so <CR>
  -- never allows by accident.
  local start = 1
  if item.first_option_line == 1 then
    start = item.first_option_line + (item.spec.cancel_index or 1) - 1
  end
  vim.api.nvim_win_set_cursor(item.win, { start, 0 })
  item.opened_at = vim.uv.hrtime()
  item.armed = false
  item.timer = vim.uv.new_timer()
  item.timer:start(50, 50, function()
    local now = vim.uv.hrtime()
    if now - item.opened_at >= input_delay_ms * 1e6 and now - last_key >= quiet_ms * 1e6 then
      item.armed = true
      item.timer:stop()
    end
  end)
  set_keymaps(item)
  if item.spec.must_read then
    -- Scrolling or moving to the end shows the rest; a float that fits is
    -- seen as soon as it is drawn.
    vim.api.nvim_create_autocmd('CursorMoved', {
      buffer = item.buf,
      callback = function()
        update_seen(item)
      end,
    })
    vim.api.nvim_create_autocmd('WinScrolled', {
      pattern = tostring(item.win),
      callback = function()
        update_seen(item)
        return not vim.api.nvim_win_is_valid(item.win)
      end,
    })
    vim.schedule(function()
      update_seen(item)
    end)
  end

  -- Closing the window some other way (e.g. :q) counts as <Esc>.
  vim.api.nvim_create_autocmd('WinClosed', {
    pattern = tostring(item.win),
    once = true,
    callback = function()
      if active == item then
        vim.schedule(function()
          cancel(item)
        end)
      end
    end,
  })
end

return M
