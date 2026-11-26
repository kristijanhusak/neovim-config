-- Full, read-only view of a session, like the agent's own CLI: prompts, replies,
-- thinking, every tool call with its input and output, decisions and errors,
-- in order. Opened with `:Agent log`. Rebuilt from the replayed history when a
-- session is resumed, so it is complete after a restart too.
--
-- The text is markdown: `## You` / `## Claude` headers, thinking as quotes, and
-- tool input and output in fenced code blocks.

local config = require('partials.custom_plugins.agent.config')
local diffs = require('partials.custom_plugins.agent.diff')
local markdown = require('partials.custom_plugins.agent.format.markdown')

local Log = {}
Log.__index = Log

function Log.new(session)
  return setmetatable({
    session = session,
    lines = {},
    buf = nil,
    block = nil, -- kind of the block being streamed into: user | agent | thought
    in_turn = false, -- an agent header was written after the last prompt
    dirty_from = nil, -- first line not yet copied to the buffer
  }, Log)
end

local function to_lines(value)
  if value == nil then
    return {}
  end
  if type(value) ~= 'string' then
    value = vim.inspect(value)
  end
  return vim.split(value, '\n', { plain = true })
end

local function mark_dirty(self, line)
  self.dirty_from = math.min(self.dirty_from or line, line)
end

-- Streamed text comes per chunk, often hundreds a second, and every buffer
-- change costs a treesitter reparse of the (markdown) log. Changes are copied
-- to the buffer at most this often; `self.lines` is always up to date.
local flush_ms = 50

--- Copy changes to the buffer soon (nothing to do while the log isn't open:
--- Log:open() fills a new buffer from `self.lines`).
function Log:schedule_flush()
  if not (self.buf and vim.api.nvim_buf_is_valid(self.buf)) then
    self.dirty_from = nil
    return
  end
  if self.flush_scheduled then
    return
  end
  self.flush_scheduled = true
  vim.defer_fn(function()
    self.flush_scheduled = false
    self:flush()
  end, flush_ms)
end

--- Copy changed lines to the buffer, following the end in windows that were there.
function Log:flush()
  local from = self.dirty_from
  self.dirty_from = nil
  if not from or not (self.buf and vim.api.nvim_buf_is_valid(self.buf)) then
    return
  end
  local old_count = vim.api.nvim_buf_line_count(self.buf)
  local following = vim.tbl_filter(function(win)
    return vim.api.nvim_win_get_cursor(win)[1] >= old_count
  end, vim.fn.win_findbuf(self.buf))
  vim.bo[self.buf].modifiable = true
  vim.api.nvim_buf_set_lines(self.buf, from - 1, -1, false, vim.list_slice(self.lines, from))
  vim.bo[self.buf].modifiable = false
  for _, win in ipairs(following) do
    vim.api.nvim_win_set_cursor(win, { vim.api.nvim_buf_line_count(self.buf), 0 })
  end
end

--- Append whole lines (ends any streamed block), separated by a blank line.
function Log:push(lines)
  self.block = nil
  -- Marked before the separator, so the separator reaches the buffer too.
  mark_dirty(self, #self.lines + 1)
  if #self.lines > 0 and self.lines[#self.lines] ~= '' then
    table.insert(self.lines, '')
  end
  -- A buffer line can't hold a newline; split any that slipped into an entry.
  for _, line in ipairs(lines) do
    vim.list_extend(self.lines, vim.split(line, '\n', { plain = true }))
  end
  self:schedule_flush()
end

--- The agent header, once per turn, before the first thing the agent does.
function Log:start_turn()
  if not self.in_turn then
    self.in_turn = true
    local title = self.session.profile.title or self.session.profile_name
    self:push({ ('## %s · %s'):format(title, os.date('%H:%M')) })
  end
end

--- Stream `text` into a block of `kind`, every line starting with `prefix`.
--- A new block starts when the kind changes.
local function stream(self, kind, text, prefix, header)
  if text == nil or text == '' then
    return
  end
  if self.block ~= kind then
    self:push(header or {})
    self.block = kind
    mark_dirty(self, #self.lines + 1)
    if #(header or {}) > 0 then
      table.insert(self.lines, prefix == '' and '' or vim.trim(prefix))
    end
    table.insert(self.lines, prefix)
  end
  local parts = vim.split(text, '\n', { plain = true })
  mark_dirty(self, #self.lines)
  self.lines[#self.lines] = self.lines[#self.lines] .. parts[1]
  for i = 2, #parts do
    table.insert(self.lines, prefix .. parts[i])
  end
  self:schedule_flush()
end

--- A prompt from the user (sent here, or replayed in chunks).
function Log:user(text)
  if self.block ~= 'user' then
    self.in_turn = false
  end
  stream(self, 'user', text, '', { ('## You · %s'):format(os.date('%H:%M')) })
end

function Log:agent(text)
  self:start_turn()
  stream(self, 'agent', text, '')
end

function Log:thought(text)
  self:start_turn()
  stream(self, 'thought', text, '> ', { '> **Thinking**' })
end

--- A fence longer than any backtick run in the lines, so content can't close it.
local function fenced(lines, lang)
  local longest = 2
  for _, line in ipairs(lines) do
    for run in line:gmatch('`+') do
      longest = math.max(longest, #run)
    end
  end
  local fence = string.rep('`', longest + 1)
  local result = { fence .. (lang or '') }
  vim.list_extend(result, lines)
  table.insert(result, fence)
  return result
end

--- At most `log.max_output_lines` lines, with a note about the rest.
local function cut(lines)
  local max = config.options.log.max_output_lines
  if not max or #lines <= max then
    return lines
  end
  local result = vim.list_slice(lines, 1, max)
  table.insert(result, ('… %d more lines'):format(#lines - max))
  return result
end

--- Tool input: the command, the diff, or the raw input.
local function input_block(call)
  local input = call.rawInput or {}
  if type(input.plan) == 'string' then
    -- A plan is markdown: show it as such, quoted.
    local lines = {}
    for _, line in ipairs(to_lines(input.plan)) do
      table.insert(lines, line == '' and '>' or ('> ' .. line))
    end
    return lines
  end
  if type(input.command) == 'string' then
    return fenced(to_lines('$ ' .. input.command), 'sh')
  end
  for _, item in ipairs(call.content or {}) do
    if item.type == 'diff' then
      local diff = diffs.of(item)
      return fenced(cut(to_lines(('--- %s\n+++ %s\n%s'):format(item.path, item.path, diff))), 'diff')
    end
  end
  if next(input) == nil then
    return {}
  end
  -- Only plain values: `key: value` lines, sorted. Otherwise the whole table.
  local simple = {}
  for key, value in pairs(input) do
    if type(value) == 'table' then
      return fenced(cut(to_lines(vim.inspect(input))), 'lua')
    end
    local text = tostring(value)
    if text:find('\n') then
      -- Multi-line value: a YAML block, indented under its key.
      text = '|\n  ' .. text:gsub('\n', '\n  ')
    end
    table.insert(simple, ('%s: %s'):format(key, text))
  end
  table.sort(simple)
  return fenced(cut(simple), 'yaml')
end

function Log:tool_call(call)
  self:start_turn()
  -- Titles can be whole multi-line commands; the full command is in the input below.
  local title = vim.split(call.title or 'tool', '\n', { plain = true })
  local lines = { ('**● %s%s**'):format(title[1], #title > 1 and ' …' or '') }
  vim.list_extend(lines, input_block(call))
  self:push(lines)
end

--- Output of a finished tool call: text, diffs, or the raw output.
function Log:tool_update(call, update)
  local body = {}
  local lang = 'text'
  for _, item in ipairs(update.content or call.content or {}) do
    if item.type == 'content' and item.content and item.content.text then
      vim.list_extend(body, to_lines(item.content.text))
    elseif item.type == 'diff' then
      lang = 'diff'
      local diff = diffs.of(item)
      vim.list_extend(body, to_lines(diff))
    end
  end
  if #body == 0 and update.rawOutput then
    body = to_lines(update.rawOutput)
  end
  while #body > 0 and vim.trim(body[#body]) == '' do
    table.remove(body)
  end
  -- Output that is already one fenced block (the adapter wraps terminal output
  -- in ```console): unwrap it and keep its language.
  local fence, inner_lang = (body[1] or ''):match('^(```+)(%S*)%s*$')
  if fence and #body >= 2 and vim.trim(body[#body]) == fence then
    body = vim.list_slice(body, 2, #body - 1)
    lang = inner_lang ~= '' and inner_lang or lang
  end
  local lines = { ('⎿ %s'):format(update.status or 'done') }
  if #body > 0 then
    vim.list_extend(lines, fenced(cut(body), lang))
  end
  self:push(lines)
end

--- A short line of its own: a decision, a plan, an error.
function Log:note(text)
  self:push(to_lines(text))
end

--- Agent stderr. Debug output only, so it is left out unless `log.stderr` is
--- on. The last lines are kept anyway, for when the session fails.
function Log:stderr(text)
  self.stderr_tail = self.stderr_tail or {}
  for _, line in ipairs(to_lines(vim.trim(text))) do
    table.insert(self.stderr_tail, line)
  end
  while #self.stderr_tail > 30 do
    table.remove(self.stderr_tail, 1)
  end
  if config.options.log.stderr then
    self:push(fenced(to_lines(vim.trim(text)), 'text'))
  end
end

--- An error, with the last stderr lines when they aren't in the log already.
function Log:error(message)
  local lines = { '**Error:** ' .. message }
  if not config.options.log.stderr and self.stderr_tail and #self.stderr_tail > 0 then
    table.insert(lines, '')
    table.insert(lines, 'Last stderr lines:')
    vim.list_extend(lines, fenced(self.stderr_tail, 'text'))
  end
  self:push(lines)
end

--- Forget everything (before the history is replayed again).
function Log:reset()
  self.lines, self.block, self.in_turn = {}, nil, false
  mark_dirty(self, 1)
  self:schedule_flush()
end

function Log:open()
  if not (self.buf and vim.api.nvim_buf_is_valid(self.buf)) then
    self.buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(self.buf, ('agent://log/%d'):format(self.session.key))
    vim.api.nvim_buf_set_lines(self.buf, 0, -1, false, self.lines)
    self.dirty_from = nil
    vim.bo[self.buf].modifiable = false
    vim.bo[self.buf].bufhidden = 'hide'
    vim.bo[self.buf].filetype = 'markdown'
    -- Without hiding fence lines, which is what made a long log slow to draw.
    markdown.highlight(self.buf)
    vim.keymap.set('n', 'q', '<cmd>close<CR>', { buffer = self.buf })
  end
  -- Show what is waiting for the next scheduled flush right away.
  self:flush()
  vim.cmd('tab sbuffer ' .. self.buf)
  vim.wo[0][0].wrap = true
  vim.wo[0][0].linebreak = true
  vim.api.nvim_win_set_cursor(0, { vim.api.nvim_buf_line_count(self.buf), 0 })
end

return Log
