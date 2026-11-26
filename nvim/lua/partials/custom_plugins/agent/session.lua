-- A single agent session: the agent process (ACP client), its state and its chat UI.

local Client = require('partials.custom_plugins.agent.acp')
local Chat = require('partials.custom_plugins.agent.chat')
local Log = require('partials.custom_plugins.agent.log')
local config = require('partials.custom_plugins.agent.config')
local envgrant = require('partials.custom_plugins.agent.envgrant')
local format = require('partials.custom_plugins.agent.format')
local history = require('partials.custom_plugins.agent.history')
local permission = require('partials.custom_plugins.agent.permission')
local question = require('partials.custom_plugins.agent.question')
local usage_store = require('partials.custom_plugins.agent.usage')

local M = {}

---@type table<integer, agent.Session>
local sessions = {}
local next_key = 1
local last_key = nil

---@class agent.Session
local Session = {}
Session.__index = Session

-- ---------------------------------------------------------------------------
-- Registry
-- ---------------------------------------------------------------------------

--- Session of the current buffer (transcript or prompt), else the one shown
--- in the current tab, else the last one used. While a statusline is drawn,
--- the "current" buffer is the one of the window being drawn.
function M.current()
  return sessions[vim.b.agent_session or 0] or sessions[vim.t.agent_session or 0] or sessions[last_key or 0]
end

--- All sessions, the last used first, then newest first.
---@return agent.Session[]
function M.list()
  local list = vim.tbl_values(sessions)
  table.sort(list, function(a, b)
    if (a.key == last_key) ~= (b.key == last_key) then
      return a.key == last_key
    end
    return a.key > b.key
  end)
  return list
end

--- Make `session` the last used one and show its chat.
function M.focus(session)
  last_key = session.key
  session.chat:open()
end

function M.get(key)
  return sessions[key]
end

function M.find_by_file(file)
  for _, session in pairs(sessions) do
    if vim.api.nvim_buf_get_name(session.chat.buf) == file then
      return session
    end
  end
end

--- Stop all agent processes (on Neovim exit).
function M.stop_all()
  usage_store.flush()
  for _, session in pairs(sessions) do
    envgrant.clear(session)
    if session.client then
      session.client:stop()
    end
  end
end

---@param opts { profile: string, cwd: string, file?: string, id?: string, title?: string }
function M.start(opts)
  local self = setmetatable({
    key = next_key,
    profile_name = opts.profile,
    profile = config.profile(opts.profile),
    cwd = opts.cwd,
    id = opts.id,
    status = 'starting', -- starting | idle | running | error
    waiting = false, -- a question is waiting for the user
    queue = {},
    tool_calls = {},
    config_options = {},
    commands = {},
    -- The agent's text since the prompt or the last plan approval: the plan
    -- when the agent writes it as a reply instead of passing it (see permission.lua).
    reply_text = {},
    -- The latest plan (markdown), shown again when an approval comes without one.
    last_plan = nil,
  }, Session)
  next_key = next_key + 1
  sessions[self.key] = self

  -- A resumed session shows its last known context usage right away.
  self.usage = usage_store.session(opts.id)

  -- An existing file keeps its format; new sessions use the profile's.
  self.format = format.for_file(opts.file) or format.for_profile(opts.profile)
  self.chat = Chat.new(self, opts.file)
  if not opts.file and opts.title then
    -- The session's name, given when it started: used for the file on the first prompt.
    self.chat:rename(opts.title)
  end
  self.log = Log.new(self)
  self.turns = self.chat:count_turns()
  M.focus(self)
  self:connect()
  return self
end

-- ---------------------------------------------------------------------------
-- Connection
-- ---------------------------------------------------------------------------

function Session:mcp_servers(capabilities)
  local http = capabilities.mcpCapabilities and capabilities.mcpCapabilities.http
  if not http then
    return {}
  end
  local server = require('partials.custom_plugins.agent.mcp.server')
  return {
    {
      type = 'http',
      name = 'nvim',
      url = server.url(self.key),
      headers = { { name = 'Authorization', value = 'Bearer ' .. server.token(self.key) } },
    },
  }
end

--- Spawn the agent and create (or reattach to) the ACP session.
function Session:connect()
  self.status = 'starting'
  self:redraw()

  local client, err = Client.new({
    cmd = self.profile.cmd,
    cwd = self.cwd,
    env = config.agent_env(self.profile),
    on_notification = function(method, params)
      if method == 'session/update' then
        self:handle_update(params.update or {})
      end
    end,
    on_request = function(method, params, respond)
      self:handle_request(method, params, respond)
    end,
    on_stderr = function(data)
      -- Debug output; problems worth showing come as notices in the transcript.
      self.log:stderr(data)
    end,
    on_exit = function(code)
      self:fail(('agent exited with code %s, see :Agent log'):format(code))
    end,
  })
  if not client then
    return self:fail(err)
  end
  self.client = client

  client:request('initialize', {
    protocolVersion = 1,
    clientCapabilities = { fs = { readTextFile = false, writeTextFile = false }, terminal = false },
    clientInfo = { name = 'neovim', version = tostring(vim.version()) },
  }, function(init_err, init)
    if init_err then
      return self:fail('initialize failed: ' .. (init_err.message or vim.inspect(init_err)))
    end
    local capabilities = init.agentCapabilities or {}
    local params = {
      cwd = self.cwd,
      mcpServers = self:mcp_servers(capabilities),
      _meta = self.profile.session_meta,
    }

    local method = 'session/new'
    if self.id then
      -- Reattach. session/load replays history, which lets us pick up turns
      -- made outside of Neovim (e.g. in the native CLI).
      params.sessionId = self.id
      method = capabilities.loadSession and 'session/load' or 'session/resume'
      self.replay = method == 'session/load' and {} or nil
      if self.replay then
        -- The replay brings the whole history again; the log is rebuilt from it.
        self.log:reset()
      end
    end

    client:request(method, params, function(session_err, result)
      if session_err then
        return self:fail(('%s failed: %s'):format(method, session_err.message or vim.inspect(session_err)))
      end
      result = result or {}
      self.id = self.id or result.sessionId
      self:set_config_options(result)
      if self.replay then
        self:apply_replay(self.replay)
        self.replay = nil
      end
      self.status = 'idle'
      self:redraw()
      self:next_in_queue()
    end)
  end)
end

function Session:fail(message)
  self.status = 'error'
  self.waiting = false
  envgrant.clear(self)
  question.cancel(self.key)
  self.chat:stop_spinner()
  self.log:error(message)
  vim.notify('Agent: ' .. message, vim.log.levels.ERROR)
  self:redraw()
end

--- Stop the agent process (the session itself stays on disk and can be resumed).
function Session:disconnect()
  self:cancel()
  envgrant.clear(self)
  if self.client then
    self.client:stop()
    self.client = nil
  end
  self.status = 'error'
  self.chat:stop_spinner()
end

function Session:close()
  self:disconnect()
  self.chat:save()
  self.chat:close()
  sessions[self.key] = nil
  -- Its MCP token stops working (only when the server was ever started).
  if package.loaded['partials.custom_plugins.agent.mcp.server'] then
    require('partials.custom_plugins.agent.mcp.server').revoke(self.key)
  end
  if last_key == self.key then
    last_key = nil
  end
  self:redraw()
end

-- ---------------------------------------------------------------------------
-- Prompts
-- ---------------------------------------------------------------------------

function Session:send(text)
  if text == '' then
    return
  end
  history.add(text)
  if self.status ~= 'idle' then
    table.insert(self.queue, text)
    vim.notify(('Agent: prompt queued (%d waiting)'):format(#self.queue))
    self:queue_changed()
  else
    self:run_turn(text)
  end
  -- Scroll to the end, where the new prompt is (or will be, once a queued one
  -- runs), and follow it from now on, also if the user had scrolled away.
  self.chat:show_end()
end

function Session:next_in_queue()
  local text = table.remove(self.queue, 1)
  if text then
    self:queue_changed()
    self:run_turn(text)
  end
end

--- Call after any change to `self.queue`: updates the queue float and the statusline.
function Session:queue_changed()
  require('partials.custom_plugins.agent.queue').refresh(self)
  self:redraw()
end

--- `@path` mentions of existing files are sent as resource links too.
local function prompt_blocks(text, cwd)
  local blocks = { { type = 'text', text = text } }
  for mention in text:gmatch('@([^%s]+)') do
    local path = vim.fs.normalize(vim.fs.joinpath(cwd, (mention:gsub('#.*$', ''))))
    if vim.fn.filereadable(path) == 1 then
      table.insert(blocks, { type = 'resource_link', name = mention, uri = vim.uri_from_fname(path) })
    end
  end
  return blocks
end

function Session:run_turn(text)
  if not self.chat:has_file() then
    self.chat:create_file(text, {
      { 'agent', self.profile_name },
      { 'session_id', self.id },
      { 'cwd', self.cwd },
      { 'created', os.date('%Y-%m-%dT%H:%M:%S') },
    })
  end

  self.reply_text = {}
  local time = self.format.now()
  self.chat:append_block(('%s\n\n%s'):format(self.format.heading('You', time), text))
  self.log:user(text)
  self.chat:append_block(self.format.heading(self.profile.title or self.profile_name, time))
  self.turns = self.turns + 1
  self.status = 'running'
  self.chat:start_spinner()
  self:redraw()

  self.client:request('session/prompt', {
    sessionId = self.id,
    prompt = prompt_blocks(text, self.cwd),
  }, function(err, result)
    if self.status == 'error' then
      return
    end
    self.status = 'idle'
    self.current_tool = nil
    -- Environment granted for this turn (request_env) is taken back.
    envgrant.end_turn(self)
    self.chat:stop_spinner()
    -- Close what the streamed text left open (an org code block or quote).
    self.chat:finish_stream()
    if err then
      self.chat:append_block(self.format.aside(('error: %s'):format(err.message or vim.inspect(err))))
      self.log:note(('**Error:** %s'):format(err.message or vim.inspect(err)))
    elseif result and result.stopReason ~= 'end_turn' then
      self.chat:append_block(self.format.aside(result.stopReason))
      self.log:note(('_(%s)_'):format(result.stopReason))
    end
    self.chat:save()
    usage_store.flush()
    self:redraw()
    if #self.queue == 0 and not (result and result.stopReason == 'cancelled') then
      require('partials.custom_plugins.agent.notify').send(
        'turn_end',
        ('%s finished'):format(require('partials.custom_plugins.agent.notify').profile_title(self.profile_name)),
        err and ('Error: %s'):format(err.message or 'unknown') or vim.fs.basename(self.cwd)
      )
    end
    self:next_in_queue()
  end)
end

function Session:cancel()
  self.queue = {}
  self:queue_changed()
  question.cancel(self.key)
  if self.client and self.status == 'running' then
    self.client:notify('session/cancel', { sessionId = self.id })
  end
end

-- ---------------------------------------------------------------------------
-- Messages from the agent
-- ---------------------------------------------------------------------------

--- Feed an update to the log (live or replayed).
function Session:log_update(update, call)
  local kind = update.sessionUpdate
  local text = update.content and update.content.type == 'text' and update.content.text or nil
  if kind == 'user_message_chunk' then
    self.log:user(text)
  elseif kind == 'agent_message_chunk' then
    self.log:agent(text)
  elseif kind == 'agent_thought_chunk' then
    self.log:thought(text)
  elseif kind == 'tool_call' or kind == 'tool_call_update' then
    -- The first event often has only a generic title ("Terminal") and no input;
    -- the real title and input follow in an update. Log the call once its input
    -- is known, or at the latest when it finishes.
    local done = update.status == 'completed' or update.status == 'failed'
    local has_input = type(call.rawInput) == 'table' and next(call.rawInput) ~= nil
    if not call.logged and (has_input or done) then
      call.logged = true
      self.log:tool_call(call)
    end
    if done then
      self.log:tool_update(call, update)
    end
  elseif kind == 'plan' then
    local entries = vim.tbl_map(function(entry)
      local mark = entry.status == 'completed' and 'x' or entry.status == 'in_progress' and '~' or ' '
      return ('- [%s] %s'):format(mark, entry.content)
    end, update.entries or {})
    table.insert(entries, 1, '**Plan**')
    self.log:note(table.concat(entries, '\n'))
  end
end

function Session:handle_update(update)
  local kind = update.sessionUpdate

  -- Tool calls arrive as a call plus updates; keep the merged state (also on replay).
  local call = nil
  if kind == 'tool_call' then
    call = update
    self.tool_calls[update.toolCallId] = call
  elseif kind == 'tool_call_update' then
    call = vim.tbl_extend('force', self.tool_calls[update.toolCallId] or {}, update)
    self.tool_calls[update.toolCallId] = call
  end
  self:log_update(update, call)
  -- A finished call is in the log: keep only what a late duplicate update
  -- needs, not its input and content (an edit holds the whole old and new file).
  if call and (update.status == 'completed' or update.status == 'failed') then
    self.tool_calls[update.toolCallId] = { logged = call.logged, title = call.title, kind = call.kind }
  end

  if self.replay then
    -- Collect the replayed conversation, see Session:apply_replay()
    if kind == 'user_message_chunk' or kind == 'agent_message_chunk' then
      table.insert(self.replay, { role = kind == 'user_message_chunk' and 'user' or 'agent', content = update.content })
    end
    return
  end

  if kind == 'agent_message_chunk' then
    if self.new_paragraph then
      self.chat:append_block()
      self.new_paragraph = false
    end
    if update.content and update.content.type == 'text' then
      self.chat:append_text(update.content.text)
      table.insert(self.reply_text, update.content.text)
    end
  elseif kind == 'tool_call' then
    self.current_tool = update.title
    -- Text after a tool call starts a new paragraph instead of gluing to the previous sentence.
    self.new_paragraph = true
  elseif kind == 'tool_call_update' then
    self.current_tool = call.title
    if update.status == 'completed' or update.status == 'failed' then
      self.current_tool = nil
      if call.kind == 'edit' or call.kind == 'delete' or call.kind == 'move' then
        vim.cmd.checktime()
      end
    end
  elseif kind == 'plan' then
    self.plan = update.entries
  elseif kind == 'current_mode_update' then
    self:set_current_value('mode', update.currentModeId)
  elseif kind == 'config_option_update' then
    self.config_options = update.configOptions or self.config_options
  elseif kind == 'available_commands_update' then
    self.commands = update.availableCommands or {}
  elseif kind == 'usage_update' then
    self.usage = update
    usage_store.set_session(self.id, update.used, update.size)
    local rate_limit = update._meta and update._meta['_claude/rateLimit']
    if rate_limit then
      local windows = rate_limit.unifiedWindows
      if not windows and rate_limit.rateLimitType then
        windows = { [rate_limit.rateLimitType] = rate_limit }
      end
      -- Limits belong to the account, so they are shared by sessions of the profile.
      usage_store.set_rate_limits(self.profile_name, windows or {})
    end
  end

  self:request_redraw()
end

-- Updates come per streamed chunk, often hundreds a second; the spinner and
-- statusline only need to catch up with them this often.
local redraw_ms = 50

--- Refresh the spinner and the statusline soon, at most once per `redraw_ms`.
function Session:request_redraw()
  if self.redraw_scheduled then
    return
  end
  self.redraw_scheduled = true
  vim.defer_fn(function()
    self.redraw_scheduled = false
    if vim.api.nvim_buf_is_valid(self.chat.buf) then
      self.chat:update_spinner()
    end
    self:redraw()
  end, redraw_ms)
end

function Session:handle_request(method, params, respond)
  if method == 'session/request_permission' then
    permission.ask(self, params, respond)
  else
    respond(nil, { code = -32601, message = 'Method not supported by Neovim client: ' .. method })
  end
end

--- Append turns from the replayed history that the transcript doesn't have yet.
function Session:apply_replay(messages)
  -- Merge consecutive chunks of the same role into one message.
  local merged = {}
  for _, message in ipairs(messages) do
    local text = message.content and message.content.type == 'text' and message.content.text or ''
    local last = merged[#merged]
    if last and last.role == message.role then
      last.text = last.text .. text
    else
      table.insert(merged, { role = message.role, text = text })
    end
  end

  local user_turns = 0
  for _, message in ipairs(merged) do
    if message.role == 'user' then
      user_turns = user_turns + 1
    end
    if user_turns > self.turns and vim.trim(message.text) ~= '' then
      if message.role == 'user' then
        self.chat:append_block(self.format.heading('You (native)') .. '\n\n' .. vim.trim(message.text))
      else
        local reply = table.concat(format.convert(self.format, vim.trim(message.text)), '\n')
        self.chat:append_block(self.format.heading(self.profile.title .. ' (native)') .. '\n\n' .. reply)
      end
    end
  end
  self.turns = math.max(self.turns, user_turns)
  self.chat:save()
end

function Session:set_waiting(waiting)
  self.waiting = waiting
  self.chat:update_spinner()
  self:redraw()
end

--- Short description of what the agent is doing, nil when idle.
--- Short status word for the spinner and the statusline. Never any tool
--- details (those are in `:Agent log`), so nothing after it jumps around.
function Session:activity()
  if self.waiting then
    return 'Waiting for you'
  elseif self.status == 'starting' then
    return 'Starting'
  elseif self.status == 'running' then
    return 'Working'
  end
end

function Session:redraw()
  vim.api.nvim__redraw({ statusline = true })
end

-- ---------------------------------------------------------------------------
-- Config options (mode, model, effort...)
-- ---------------------------------------------------------------------------

--- Agents expose either `configOptions` or the older `modes`/`models` fields.
--- Older fields are converted to config options so the rest of the code only
--- deals with one shape.
function Session:set_config_options(result)
  if result.configOptions then
    self.config_options = result.configOptions
    return
  end
  local options = {}
  if result.modes then
    table.insert(options, {
      id = 'mode',
      category = 'mode',
      name = 'Mode',
      currentValue = result.modes.currentModeId,
      set_method = 'session/set_mode',
      options = vim.tbl_map(function(mode)
        return { value = mode.id, name = mode.name, description = mode.description }
      end, result.modes.availableModes or {}),
    })
  end
  if result.models then
    table.insert(options, {
      id = 'model',
      category = 'model',
      name = 'Model',
      currentValue = result.models.currentModelId,
      set_method = 'session/set_model',
      options = vim.tbl_map(function(model)
        return { value = model.modelId, name = model.name, description = model.description }
      end, result.models.availableModels or {}),
    })
  end
  self.config_options = options
end

--- Find an option by category ('mode', 'model', 'thought_level') or id ('effort').
function Session:config_option(name)
  for _, option in ipairs(self.config_options) do
    if option.category == name or option.id == name then
      return option
    end
  end
end

function Session:set_current_value(name, value)
  local option = self:config_option(name)
  if option then
    option.currentValue = value
  end
end

function Session:set_config(option, value)
  local params = { sessionId = self.id }
  local method = option.set_method or 'session/set_config_option'
  if method == 'session/set_mode' then
    params.modeId = value
  elseif method == 'session/set_model' then
    params.modelId = value
  else
    params.configId = option.id
    params.value = value
  end

  self.client:request(method, params, function(err, result)
    if err then
      return vim.notify('Agent: ' .. (err.message or vim.inspect(err)), vim.log.levels.ERROR)
    end
    if result and result.configOptions then
      self.config_options = result.configOptions
    else
      option.currentValue = value
    end
    self:redraw()
  end)
end

-- ---------------------------------------------------------------------------
-- Statusline
-- ---------------------------------------------------------------------------

--- Name of the model in use. Claude's "Default (recommended)" model says
--- which model it is only in its description, e.g. "Opus 5.5".
function Session:model_name()
  local option = self:config_option('model')
  if not option then
    return nil
  end
  for _, item in ipairs(option.options or {}) do
    if item.value == option.currentValue then
      local description = item.description or ''
      if item.value == 'default' and description ~= '' then
        return description:match('^(.-)%s+·') or description
      end
      return item.name or item.value
    end
  end
  return option.currentValue
end

--- `2h13m`, `45m`
local function duration(seconds)
  local minutes = math.max(0, math.ceil(seconds / 60))
  if minutes < 60 then
    return ('%dm'):format(minutes)
  end
  return ('%dh%02dm'):format(math.floor(minutes / 60), minutes % 60)
end

--- `ctx 20k (2%) · 5h 57% (2h13m) · wk 12%`, like the Claude CLI statusline. Parts without data are left out.
function Session:usage_text()
  local parts = {}
  local usage = self.usage
  if usage and usage.used and usage.used > 0 then
    local ctx = ('ctx %dk'):format(math.floor(usage.used / 1000))
    if usage.size and usage.size > 0 then
      ctx = ctx .. (' (%d%%)'):format(math.floor(usage.used / usage.size * 100))
    end
    table.insert(parts, ctx)
  end
  local windows = usage_store.rate_limits(self.profile_name)
  for _, window in ipairs({ { 'five_hour', '5h' }, { 'seven_day', 'wk' } }) do
    local info = windows[window[1]]
    -- A window past its reset time is stale until the next update.
    local fresh = info and info.utilization and (not info.resetsAt or info.resetsAt > os.time())
    if fresh then
      local part = ('%s %d%%'):format(window[2], math.floor(info.utilization * 100 + 0.5))
      -- Time until the 5h window resets, like `5h 57% (2h13m)`.
      if window[1] == 'five_hour' and info.resetsAt then
        part = part .. (' (%s)'):format(duration(info.resetsAt - os.time()))
      end
      table.insert(parts, part)
    end
  end
  return table.concat(parts, ' · ')
end

--- Display name of the current value of a select option (`Manual` for mode `default`).
function Session:option_label(name)
  local option = self:config_option(name)
  if not option or not option.currentValue then
    return nil
  end
  for _, item in ipairs(option.options or {}) do
    for _, value in ipairs(item.options or { item }) do
      if value.value == option.currentValue then
        return value.name or value.value
      end
    end
  end
  return option.currentValue
end

--- The statusline in three parts, each shown in its own section:
---   info:     profile · model · effort · mode · queued prompts
---   usage:    context, 5h and weekly limits
---   progress: activity (Working, ...) and plan progress
--- Empty parts are ''.
---@return { info: string, usage: string, progress: string }
function Session:statusline_parts()
  local info = { '󰚩 ' .. self.profile_name }
  local model = self:model_name()
  if model then
    table.insert(info, model)
  end
  local effort = self:config_option('thought_level')
  if effort and effort.currentValue then
    table.insert(info, effort.currentValue)
  end
  local mode = self:option_label('mode')
  if mode then
    table.insert(info, mode)
  end
  if #self.queue > 0 then
    table.insert(info, ('󰒲 %d queued'):format(#self.queue))
  end

  local progress = {}
  local activity = self.status == 'error' and 'disconnected' or self:activity()
  if activity then
    table.insert(progress, self.chat:spinner_icon() .. ' ' .. activity)
  end
  if self.plan and #self.plan > 0 then
    local done = #vim.tbl_filter(function(entry)
      return entry.status == 'completed'
    end, self.plan)
    table.insert(progress, ('%d/%d'):format(done, #self.plan))
  end

  return {
    info = table.concat(info, ' · '),
    usage = self:usage_text(),
    progress = table.concat(progress, ' · '),
  }
end

return M
