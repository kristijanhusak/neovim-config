-- AI agent sessions inside Neovim, over the Agent Client Protocol (ACP).
--
--   :Agent              toggle the chat of the current tab (starts a session if needed)
--   :Agent new [name]   start a session (asks which agent profile when no name given)
--   :Agent send         send the prompt
--   :Agent cancel       cancel the current turn
--   :Agent mode|model|effort [value]   switch mode / model / effort
--   :Agent config       pick any option the agent exposes
--   :Agent history      pick a previous prompt
--   :Agent log          full event log (tool calls, outputs, thoughts)
--   :Agent native       continue the session in the agent's own CLI
--   :Agent resume       reopen a session from its transcript file
--   :Agent sessions     pick one of the running sessions and show its chat
--   :Agent plan         jump to the latest plan in the transcript (again: the one before)
--   :Agent queue        show queued prompts in a float (d remove, <CR> edit)
--   :Agent rename [name]   rename the session (title in the header; the file name follows, date prefix stays)
--   :Agent add          add a reference to the current file (or selection) to the prompt
--   :Agent trust|untrust   manage trusted folders
--   :Agent close        stop the agent and close the chat

local config = require('partials.custom_plugins.agent.config')
local format = require('partials.custom_plugins.agent.format')
local session = require('partials.custom_plugins.agent.session')
local history = require('partials.custom_plugins.agent.history')
local trust = require('partials.custom_plugins.agent.trust')

local M = {}
local actions = {}

local function notify(message, level)
  vim.notify('Agent: ' .. message, level or vim.log.levels.WARN)
end

local function with_session(fn)
  return function(...)
    local current = session.current()
    if not current then
      return notify('no session in this tab, start one with :Agent new')
    end
    return fn(current, ...)
  end
end

-- ---------------------------------------------------------------------------
-- Starting and resuming
-- ---------------------------------------------------------------------------

local function start(profile_name, opts)
  opts = opts or {}
  local profile = config.profile(profile_name)
  if not profile then
    return notify('unknown agent profile ' .. tostring(profile_name), vim.log.levels.ERROR)
  end
  -- Normalized (`..` resolved) and with symlinks resolved: trust is per
  -- folder, by name, so `trusted/../other` or a link to another folder must
  -- not count as `trusted`. The session runs in that same resolved folder.
  local cwd = vim.fs.normalize(opts.cwd or vim.fn.getcwd())
  if vim.fn.isdirectory(cwd) == 0 then
    return notify('folder does not exist: ' .. cwd, vim.log.levels.ERROR)
  end
  cwd = trust.key(cwd)
  trust.check(profile, cwd, function()
    session.start({ profile = profile_name, cwd = cwd, file = opts.file, id = opts.id, title = opts.title })
  end)
end

local function profile_label(name)
  local label = config.profile(name).label
  return (label and label ~= name) and ('%s (%s)'):format(name, label) or name
end

function actions.new(name)
  name = name or config.options.default_agent
  if name then
    return start(name)
  end
  -- Picking the profile also asks for the session's name. Empty: made from
  -- the first prompt; <Esc>: don't start.
  vim.ui.select(config.profile_names(), { prompt = 'Start agent', format_item = profile_label }, function(choice)
    if not choice then
      return
    end
    vim.ui.input({ prompt = 'Session name (empty: from the first prompt): ' }, function(title)
      if title == nil then
        return
      end
      start(choice, { title = vim.trim(title) ~= '' and title or nil })
    end)
  end)
end

--- Header fields of a session file (frontmatter or `#+keyword:` lines), nil
--- for anything that isn't one.
local function read_frontmatter(file)
  local fmt = format.for_file(file)
  local ok, lines = pcall(vim.fn.readfile, file, '', 12)
  if not (fmt and ok) then
    return nil
  end
  return fmt.metadata_read(lines)
end

local function resume_file(file)
  local existing = session.find_by_file(file)
  if existing then
    session.focus(existing)
    if existing.status == 'error' then
      existing:connect()
    end
    return
  end
  local fields = read_frontmatter(file)
  if not fields then
    return notify('not a session file: ' .. file, vim.log.levels.ERROR)
  end
  -- The header is text in a file anyone could have written. The id is passed
  -- to the agent and to its CLI (`claude --resume <id>`), where a value like
  -- `--dangerously-skip-permissions` would be read as a flag.
  if not fields.session_id:match('^%w[%w_.:-]*$') then
    return notify('invalid session_id in ' .. file, vim.log.levels.ERROR)
  end
  if not (fields.cwd and vim.startswith(fields.cwd, '/')) then
    return notify('invalid cwd in ' .. file, vim.log.levels.ERROR)
  end
  start(fields.agent, { cwd = fields.cwd, file = file, id = fields.session_id })
end

--- The name part of a session file name, readable: `2026-11-30-1425-fix-it.org`
--- → `fix it`. The title of older files that have no `title` field.
local function title_from_file(file)
  return (vim.fs.basename(file):gsub('^%d+%-%d+%-%d+%-%d+%-', ''):gsub('%.%w+$', ''):gsub('%-', ' '))
end

-- Titles longer than this are cut in the pickers, so the next column stays close.
local picker_title_width = 50

local function picker_title(title)
  if vim.fn.strchars(title) > picker_title_width then
    return vim.fn.strcharpart(title, 0, picker_title_width - 1) .. '…'
  end
  return title
end

--- Picker lines from rows of columns, every column but the last padded to its
--- widest cell, separated by two spaces.
local function align(rows)
  local widths = {}
  for _, row in ipairs(rows) do
    for i = 1, #row - 1 do
      widths[i] = math.max(widths[i] or 0, vim.fn.strdisplaywidth(row[i]))
    end
  end
  local lines = {}
  for index, row in ipairs(rows) do
    local cells = {}
    for i, cell in ipairs(row) do
      cells[i] = i < #row and (cell .. string.rep(' ', widths[i] - vim.fn.strdisplaywidth(cell))) or cell
    end
    -- No trailing spaces when the last cells are empty (no file yet).
    lines[index] = (table.concat(cells, '  '):gsub('%s+$', ''))
  end
  return lines
end

---@class agent.ResumeItem
---@field file string Full path of the transcript
---@field name string File name
---@field agent string Profile name from the frontmatter
---@field label string Profile label (personal, work, ...)
---@field workdir? string Project folder of the session (not `cwd`: Snacks would prefix `file` with it)
---@field created? string
---@field title string Session title (from the file name for older files)
---@field text string Display text: `<label>  <title>  <file name>`

--- Session files of every profile, newest first.
local function resume_items()
  local dirs = {}
  for _, name in ipairs(config.profile_names()) do
    table.insert(dirs, config.session_dir(name))
  end
  local files, seen = {}, {}
  for _, dir in ipairs(dirs) do
    for _, ext in ipairs(format.extensions) do
      for _, file in ipairs(vim.fn.globpath(dir, '*.' .. ext, false, true)) do
        if not seen[file] then
          seen[file] = true
          table.insert(files, file)
        end
      end
    end
  end
  -- Newest first: file names start with the date, folders differ per profile.
  table.sort(files, function(a, b)
    return vim.fs.basename(a) > vim.fs.basename(b)
  end)
  local items = {}
  for _, file in ipairs(files) do
    local fields = read_frontmatter(file)
    if fields then
      local agent_profile = config.profile(fields.agent)
      local item = {
        file = file,
        name = vim.fs.basename(file),
        agent = fields.agent,
        label = agent_profile and agent_profile.label or fields.agent or '?',
        workdir = fields.cwd,
        created = fields.created,
        title = (fields.title and fields.title ~= '') and fields.title or title_from_file(file),
      }
      table.insert(items, item)
    end
  end
  local rows = {}
  for index, item in ipairs(items) do
    rows[index] = { item.label, picker_title(item.title), item.name }
  end
  for index, line in ipairs(align(rows)) do
    items[index].text = line
  end
  return items
end

function actions.resume()
  -- Resume the session file in the current buffer, if it is one.
  local current_file = vim.api.nvim_buf_get_name(0)
  if current_file ~= '' and read_frontmatter(current_file) then
    return resume_file(current_file)
  end

  local items = resume_items()
  if #items == 0 then
    return notify('no sessions to resume')
  end

  local opts = { prompt = 'Resume session' }
  local function on_choice(item)
    if item then
      resume_file(item.file)
    end
  end
  local picker = config.options.pickers and config.options.pickers.resume
  if picker then
    return picker(items, opts, on_choice)
  end
  vim.ui.select(items, {
    prompt = opts.prompt,
    kind = 'agent_resume',
    format_item = function(item)
      return item.text
    end,
  }, on_choice)
end

---@class agent.SessionItem
---@field key integer Session key (not the session: Snacks deep-copies items)
---@field buf integer Transcript buffer (Snacks previews it)
---@field file? string Session file, nil before the first prompt
---@field text string Display text: `<label>  <title>  <status>  <file name>`

--- Pick one of the running sessions and show its chat.
function actions.sessions()
  local list = session.list()
  if #list == 0 then
    return notify('no sessions, start one with :Agent new', vim.log.levels.INFO)
  end
  local current = session.current()
  -- Columns: profile label, title (● marks the current session), status, file name.
  local items, rows = {}, {}
  for index, s in ipairs(list) do
    local file = s.chat:has_file() and vim.api.nvim_buf_get_name(s.chat.buf) or nil
    local title = s.chat:title() or (file and title_from_file(file)) or 'new session'
    rows[index] = {
      s.profile and s.profile.label or s.profile_name,
      (s == current and '● ' or '') .. picker_title(title),
      s:activity() or (s.status == 'error' and 'Stopped' or 'Idle'),
      file and vim.fs.basename(file) or '',
    }
    items[index] = { key = s.key, buf = s.chat.buf, file = file }
  end
  for index, line in ipairs(align(rows)) do
    items[index].text = line
  end

  local function on_choice(item)
    local chosen = item and session.get(item.key)
    if chosen then
      session.focus(chosen)
    end
  end
  local opts = { prompt = 'Agent sessions' }
  local picker = config.options.pickers and config.options.pickers.sessions
  if picker then
    return picker(items, opts, on_choice)
  end
  vim.ui.select(items, {
    prompt = opts.prompt,
    kind = 'agent_sessions',
    format_item = function(item)
      return item.text
    end,
  }, on_choice)
end

actions.plan = with_session(function(s)
  if not s.chat:jump_to_plan() then
    notify('no plan in this session yet', vim.log.levels.INFO)
  end
end)

function actions.toggle()
  local current = session.current()
  if current then
    current.chat:toggle()
  else
    actions.new()
  end
end

-- ---------------------------------------------------------------------------
-- Session actions
-- ---------------------------------------------------------------------------

actions.send = with_session(function(s)
  s:send(s.chat:take_prompt())
end)

actions.cancel = with_session(function(s)
  s:cancel()
end)

actions.queue = with_session(function(s)
  require('partials.custom_plugins.agent.queue').open(s)
end)

actions.rename = with_session(function(s, name)
  local function apply(text)
    if not text or vim.trim(text) == '' then
      return
    end
    local ok, message = s.chat:rename(text)
    if message then
      notify(message, ok and vim.log.levels.INFO or vim.log.levels.ERROR)
    end
  end
  if name then
    return apply(name)
  end
  -- The current title; older files without one offer the name from the file.
  local current = s.chat:title() or (s.chat:has_file() and title_from_file(vim.api.nvim_buf_get_name(s.chat.buf))) or ''
  vim.ui.input({ prompt = 'Rename session: ', default = current }, apply)
end)

actions.log = with_session(function(s)
  s.log:open()
end)

actions.native = with_session(function(s)
  require('partials.custom_plugins.agent.native').open(s)
end)

actions.close = with_session(function(s)
  s:close()
end)

actions.history = with_session(function(s)
  vim.ui.select(history.list(), {
    prompt = 'Prompt history',
    format_item = function(text)
      return (text:gsub('\n', ' ⏎ '))
    end,
  }, function(text)
    if text then
      s.chat:open()
      s.chat:set_prompt(text)
    end
  end)
end)

--- Add `@file` (or `@file#L10-20` for a range) to the prompt.
actions.add = with_session(function(s, _, range)
  local path = vim.api.nvim_buf_get_name(0)
  if path == '' or vim.b.agent_session then
    return notify('current buffer is not a file')
  end
  local ref = '@' .. (vim.fs.relpath(s.cwd, path) or path)
  if range then
    ref = ref .. ('#L%d-%d'):format(range[1], range[2])
  end
  local prompt = s.chat:get_prompt()
  s.chat:open()
  s.chat:set_prompt((vim.trim(prompt) == '' and '' or prompt .. ' ') .. ref .. ' ')
  vim.cmd.startinsert({ bang = true })
end)

--- Trust the current folder: the same question as before a session, with
--- the project's Claude config to read, so it is never trusted unseen.
function actions.trust()
  local dir = trust.key(vim.fn.getcwd())
  trust.check({}, dir, function()
    vim.notify('Agent: trusted ' .. dir)
  end)
end

function actions.untrust()
  local dir = trust.key(vim.fn.getcwd())
  trust.remove(dir)
  vim.notify('Agent: removed ' .. dir .. ' from trusted folders')
end

-- ---------------------------------------------------------------------------
-- Config options (mode, model, effort, ...)
-- ---------------------------------------------------------------------------

--- Option values, with grouped values flattened.
local function option_values(option)
  local values = {}
  for _, item in ipairs(option.options or {}) do
    if item.options then
      vim.list_extend(values, item.options)
    else
      table.insert(values, item)
    end
  end
  return values
end

local function choose_option(s, name, value)
  local option = s:config_option(name)
  if not option then
    return notify(('%s does not support %s'):format(s.profile_name, name))
  end
  if value then
    return s:set_config(option, value)
  end
  vim.ui.select(option_values(option), {
    prompt = option.name,
    format_item = function(item)
      local current = item.value == option.currentValue and '● ' or '  '
      return current .. (item.name or item.value) .. (item.description and (' — ' .. item.description) or '')
    end,
  }, function(item)
    if item then
      s:set_config(option, item.value)
    end
  end)
end

actions.mode = with_session(function(s, value)
  choose_option(s, 'mode', value)
end)

actions.model = with_session(function(s, value)
  choose_option(s, 'model', value)
end)

actions.effort = with_session(function(s, value)
  choose_option(s, 'thought_level', value)
end)

actions.config = with_session(function(s)
  vim.ui.select(s.config_options, {
    prompt = 'Agent option',
    format_item = function(option)
      return ('%s: %s'):format(option.name, option.currentValue)
    end,
  }, function(option)
    if option then
      choose_option(s, option.id)
    end
  end)
end)

-- ---------------------------------------------------------------------------
-- Command, keymaps, statusline, completion
-- ---------------------------------------------------------------------------

local option_for_action = { mode = 'mode', model = 'model', effort = 'thought_level' }

local function complete(arglead, cmdline)
  local args = vim.split(cmdline, '%s+', { trimempty = true })
  local completing_action = #args == 1 or (#args == 2 and arglead ~= '')
  local candidates = {}
  if completing_action then
    candidates = vim.tbl_keys(actions)
  elseif args[2] == 'new' then
    candidates = config.profile_names()
  elseif option_for_action[args[2]] and session.current() then
    local option = session.current():config_option(option_for_action[args[2]])
    candidates = option and vim.tbl_map(function(item)
      return item.value
    end, option_values(option)) or {}
  end
  table.sort(candidates)
  return vim.tbl_filter(function(candidate)
    return vim.startswith(candidate, arglead)
  end, candidates)
end

local function create_command()
  vim.api.nvim_create_user_command('Agent', function(cmd)
    local name = cmd.fargs[1] or 'toggle'
    local action = actions[name]
    if not action then
      return notify('unknown action ' .. name, vim.log.levels.ERROR)
    end
    -- Everything after the action is one argument, so `:Agent rename two words` works.
    local arg = #cmd.fargs > 1 and table.concat(cmd.fargs, ' ', 2) or nil
    action(arg, cmd.range > 0 and { cmd.line1, cmd.line2 } or nil)
  end, { nargs = '*', range = true, complete = complete, force = true, desc = 'AI agent sessions' })
end

local function create_keymaps()
  for name, lhs in pairs(config.options.keymaps) do
    if lhs then
      vim.keymap.set('n', lhs, '<cmd>Agent ' .. name .. '<CR>', { desc = 'Agent: ' .. name })
    end
  end
  if config.options.keymaps.add then
    vim.keymap.set('x', config.options.keymaps.add, ':Agent add<CR>', { desc = 'Agent: add selection' })
  end
end

--- The statusline in three parts for separate sections (`%` escaped):
--- `{ info, usage, progress }`, each '' when empty. All '' without a session.
function M.statusline_parts()
  local current = session.current()
  if not current then
    return { info = '', usage = '', progress = '' }
  end
  local parts = current:statusline_parts()
  for key, text in pairs(parts) do
    parts[key] = text:gsub('%%', '%%%%')
  end
  return parts
end

--- Statusline of the chat float when the user has no global 'statusline':
--- the three parts joined.
function M.statusline()
  local parts = M.statusline_parts()
  local shown = vim.tbl_filter(function(text)
    return text ~= ''
  end, { parts.info, parts.usage, parts.progress })
  return ' ' .. table.concat(shown, ' · ')
end

--- Winbar of a transcript window: the session file name.
function M.winbar()
  local name = vim.fn.expand('%:t')
  if name == '' then
    name = 'new session'
  end
  return ' ' .. name:gsub('%%', '%%%%')
end

--- Folder the current session works in, or nil without a session.
function M.session_cwd()
  local current = session.current()
  return current and current.cwd
end

function M.setup(opts)
  config.setup(opts)
  require('partials.custom_plugins.agent.notify').setup()
  create_command()
  create_keymaps()
  vim.api.nvim_create_autocmd('VimLeavePre', {
    group = vim.api.nvim_create_augroup('kris_agent', { clear = true }),
    callback = session.stop_all,
  })
end

return M
