-- Tools exposed to the agent through the Neovim MCP server.

local question = require('partials.custom_plugins.agent.question')

local M = {}

--- Last window the user edited in (not an agent buffer or a float).
local editor_win = nil

function M.setup()
  vim.api.nvim_create_autocmd('WinEnter', {
    group = vim.api.nvim_create_augroup('kris_agent_mcp', { clear = true }),
    callback = function()
      local win = vim.api.nvim_get_current_win()
      local buf = vim.api.nvim_win_get_buf(win)
      local is_float = vim.api.nvim_win_get_config(win).relative ~= ''
      if not is_float and vim.bo[buf].buftype == '' and not vim.b[buf].agent_session then
        editor_win = win
      end
    end,
  })
end

local function get_editor_win()
  if editor_win and vim.api.nvim_win_is_valid(editor_win) then
    return editor_win
  end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local buf = vim.api.nvim_win_get_buf(win)
    if vim.bo[buf].buftype == '' and not vim.b[buf].agent_session then
      return win
    end
  end
  return vim.api.nvim_get_current_win()
end

--- A buffer the read-only tools may show the agent: a named file (no
--- 'buftype') that isn't a session transcript. Terminals (their scrollback),
--- help, the log and other sessions' transcripts (maybe another account's)
--- are never read out.
local function is_file_buffer(buf)
  return vim.api.nvim_buf_is_valid(buf)
    and vim.bo[buf].buftype == ''
    and not vim.b[buf].agent_session
    and vim.api.nvim_buf_get_name(buf) ~= ''
end

--- The editor window for the read-only tools, or nil when it doesn't show a
--- file. Stricter than get_editor_win(): no fallback to the current window
--- (a terminal, another session's chat), and the buffer is checked at the
--- time of the call, since the window may show something else by now.
local function reading_win()
  local win = get_editor_win()
  if win and is_file_buffer(vim.api.nvim_win_get_buf(win)) then
    return win
  end
end

local function json(value)
  return vim.json.encode(value)
end

-- ---------------------------------------------------------------------------
-- File access
-- ---------------------------------------------------------------------------

--- `scheme://...` names aren't files to Neovim: `:edit term://cmd` runs `cmd`.
local function is_url(path)
  return path:match('^%a[%w+.-]*://') ~= nil
end

--- `path` (absolute) with its symlinks resolved, also when it doesn't exist
--- yet: the deepest existing folder above it is resolved and the rest
--- appended, so `project/link/new` with `link -> /etc` gives `/etc/new`.
--- nil for a link that points nowhere (its target can't be checked).
---@return string?
local function realpath(path)
  local rest = {}
  local current = path
  while true do
    local real = vim.uv.fs_realpath(current)
    if real then
      return #rest == 0 and real or vim.fs.joinpath(real, unpack(rest))
    end
    if vim.uv.fs_lstat(current) then
      -- It exists, but can't be resolved: a dangling symlink.
      return nil
    end
    local parent = vim.fs.dirname(current)
    if parent == current then
      return path
    end
    table.insert(rest, 1, vim.fs.basename(current))
    current = parent
  end
end

--- Absolute, normalized path (relative paths are from the session folder),
--- or nil and the reason the tools refuse it.
---@return string? path, string? reason
function M.resolve(path, session)
  if type(path) ~= 'string' or vim.trim(path) == '' then
    return nil, 'no path given'
  end
  if is_url(path) then
    return nil, 'not a file path: ' .. path
  end
  path = vim.fs.normalize(path)
  if path:sub(1, 1) ~= '/' then
    path = vim.fs.joinpath(session and session.cwd or vim.fn.getcwd(), path)
  end
  path = vim.fs.normalize(path)
  -- Follow symlinks, so a link in the project can't point outside it unnoticed.
  local real = realpath(path)
  if not real then
    return nil, 'a symlink that points nowhere: ' .. path
  end
  return real
end

--- Paths the user just allowed in the agent's permission prompt, so the tool
--- doesn't ask a second time: `[session key][path] = true`, used once.
local approved = {}

--- Called by permission.lua when the user allows an nvim tool call.
function M.approve(session, path)
  local resolved = M.resolve(path, session)
  if resolved then
    approved[session.key] = approved[session.key] or {}
    approved[session.key][resolved] = true
  end
end

local function is_inside(path, dir)
  dir = vim.uv.fs_realpath(dir) or vim.fs.normalize(dir)
  return vim.fs.relpath(dir, path) ~= nil
end

--- Like the CLI's Read tool: files in the session folder are fine, any other
--- file needs the user's OK (unless the session bypasses permissions or the
--- user just allowed this very path). Calls `on_allowed()` or reports a refusal.
local function check_access(path, session, verb, on_allowed, done)
  -- After the question the call is no longer under tools.call()'s pcall; an
  -- error must still answer the agent, or its request waits forever.
  local function allow()
    local ok, err = pcall(on_allowed)
    if not ok then
      done('Error: ' .. tostring(err), true)
    end
  end
  local cwd = session and session.cwd or vim.fn.getcwd()
  local mode = session and session:config_option('mode')
  local just_approved = session and approved[session.key] and approved[session.key][path]
  if session then
    approved[session.key] = nil
  end
  if is_inside(path, cwd) or just_approved or (mode and mode.currentValue == 'bypassPermissions') then
    return allow()
  end
  if session then
    session:set_waiting(true)
  end
  question.ask({
    owner = session and session.key,
    title = 'File outside the project',
    must_read = true,
    context = { ('The agent wants to %s a file outside %s:'):format(verb, cwd), '', path },
    options = { { label = 'Yes', icon = '✓' }, { label = 'No', icon = '✗' } },
    cancel_index = 2,
  }, function(result)
    if session then
      session:set_waiting(false)
    end
    if result and result.index == 1 then
      allow()
    else
      done('The user did not allow access to ' .. path, true)
    end
  end)
end

local function object_schema(properties, required)
  return {
    type = 'object',
    properties = properties or vim.empty_dict(),
    required = required,
  }
end

---@type { name: string, description: string, inputSchema: table, handler: fun(args: table, session: agent.Session?, done: fun(text: string, is_error?: boolean)) }[]
local definitions = {}

local function tool(name, description, input_schema, handler)
  table.insert(definitions, { name = name, description = description, inputSchema = input_schema, handler = handler })
end

-- ---------------------------------------------------------------------------
-- ask_user
-- ---------------------------------------------------------------------------

--- Why the `questions` argument of ask_user can't be shown, or nil.
---@return string?
local function check_questions(questions)
  if type(questions) ~= 'table' or #questions == 0 then
    return 'questions must be a non-empty array'
  end
  for i, q in ipairs(questions) do
    if type(q) ~= 'table' or type(q.question) ~= 'string' then
      return ('questions[%d].question must be a string'):format(i)
    end
    if q.header ~= nil and type(q.header) ~= 'string' then
      return ('questions[%d].header must be a string'):format(i)
    end
    if type(q.options) ~= 'table' then
      return ('questions[%d].options must be an array'):format(i)
    end
    for j, option in ipairs(q.options) do
      if
        type(option) ~= 'table'
        or type(option.label) ~= 'string'
        or (option.description ~= nil and type(option.description) ~= 'string')
      then
        return ('questions[%d].options[%d] needs a string label (and description, if any)'):format(i, j)
      end
    end
  end
end

local function answer_text(q, result)
  if result.other then
    return result.other
  end
  local indices = result.indices or { result.index }
  return table.concat(
    vim.tbl_map(function(i)
      return q.options[i].label
    end, indices),
    ', '
  )
end

tool(
  'ask_user',
  'Ask the user one or more multiple-choice questions and wait for the answers. '
    .. 'Use this whenever you need the user to choose between options or clarify requirements. '
    .. 'The user can always answer with free text instead of picking an option.',
  object_schema({
    questions = {
      type = 'array',
      items = object_schema({
        question = { type = 'string', description = 'The full question' },
        header = { type = 'string', description = 'Very short label, max 12 characters' },
        multiSelect = { type = 'boolean', description = 'Allow selecting several options' },
        options = {
          type = 'array',
          items = object_schema({
            label = { type = 'string' },
            description = { type = 'string' },
          }, { 'label' }),
        },
      }, { 'question', 'options' }),
    },
  }, { 'questions' }),
  function(args, session, done)
    -- Checked before anything is shown: an error once a question is answered
    -- is no longer under tools.call()'s pcall, and the agent would wait.
    local invalid = check_questions(args.questions)
    if invalid then
      return done(invalid, true)
    end
    local answers = {}
    local function ask(index)
      local q = (args.questions or {})[index]
      if not q then
        return done(table.concat(answers, '\n'))
      end
      local choices = vim.tbl_map(function(option)
        local label = option.description and (option.label .. ' — ' .. option.description) or option.label
        return { label = label }
      end, q.options or {})

      if session then
        session:set_waiting(true)
      end
      question.ask({
        owner = session and session.key,
        title = q.header or 'Question',
        context = q.question,
        options = choices,
        multi = q.multiSelect,
        allow_other = true,
      }, function(result)
        if session then
          session:set_waiting(false)
        end
        if not result then
          return done('The user dismissed the question without answering.', true)
        end
        local ok, err = pcall(function()
          local answer = answer_text(q, result)
          table.insert(answers, ('%s\nAnswer: %s'):format(q.question, answer))
          if session then
            session.chat:append_block(session.format.answer(q.question, answer))
          end
          ask(index + 1)
        end)
        if not ok then
          done('Error: ' .. tostring(err), true)
        end
      end)
    end
    ask(1)
  end
)

-- ---------------------------------------------------------------------------
-- request_env
-- ---------------------------------------------------------------------------

--- Never handed out: NVIM is this Neovim's socket, with which a process can
--- drive the editor (answer its own permission prompts, run Lua).
local never_env = { NVIM = true }

tool(
  'request_env',
  'Ask the user for environment variables you do not have. Your environment only has the basics: '
    .. 'no SSH agent (SSH_AUTH_SOCK, needed for git or ssh over ssh), no display (WAYLAND_DISPLAY, DISPLAY), '
    .. 'no D-Bus (DBUS_SESSION_BUS_ADDRESS) and no API keys or tokens. The user is always asked. '
    .. 'When allowed, you get the path of a file that sets them: run each command that needs them as '
    .. '`. <file> && <command>`. Never print, copy or read out the file or the values.',
  object_schema({
    names = { type = 'array', items = { type = 'string' }, description = 'Names of the variables' },
    reason = { type = 'string', description = 'What you need them for, shown to the user' },
  }, { 'names', 'reason' }),
  function(args, session, done)
    if not session then
      return done('No session for this request', true)
    end
    local names, unset, refused = {}, {}, {}
    for _, name in ipairs(type(args.names) == 'table' and args.names or {}) do
      if type(name) ~= 'string' or not name:match('^[%a_][%w_]*$') then
        return done('Not a variable name: ' .. tostring(name), true)
      elseif never_env[name] then
        table.insert(refused, name)
      elseif vim.env[name] == nil then
        table.insert(unset, name)
      else
        table.insert(names, name)
      end
    end
    local notes = {}
    if #unset > 0 then
      table.insert(notes, 'Not set in the editor: ' .. table.concat(unset, ', '))
    end
    if #refused > 0 then
      table.insert(notes, 'Never available: ' .. table.concat(refused, ', '))
    end
    if #names == 0 then
      return done(#notes > 0 and table.concat(notes, '\n') or 'No variable names given', true)
    end

    local list = table.concat(names, ', ')
    session:set_waiting(true)
    question.ask({
      owner = session.key,
      title = 'Environment request',
      must_read = true,
      context = ('The agent asks for:\n\n  %s\n\nReason: %s'):format(list, tostring(args.reason or '')),
      options = {
        { label = 'Yes, for this turn', icon = '✓' },
        { label = 'Yes, until the session stops', icon = '✓✓' },
        { label = 'No', icon = '✗' },
      },
      cancel_index = 3,
    }, function(result)
      session:set_waiting(false)
      -- No longer under tools.call()'s pcall: an error must still answer the agent.
      local ok, err = pcall(function()
        local index = result and result.index
        local scope = (index == 1 and 'turn') or (index == 2 and 'session') or nil
        local decision = scope
            and ('Allowed %s %s'):format(list, scope == 'turn' and 'for this turn' or 'for the session')
          or ('Refused %s'):format(list)
        session.chat:append_block(session.format.decision(decision, 'Environment request', ''))
        session.log:note(('> **%s** · Environment request'):format(decision))
        if not scope then
          return done('The user did not allow ' .. list, true)
        end
        local file = require('partials.custom_plugins.agent.envgrant').grant(session, names, scope)
        table.insert(
          notes,
          1,
          ('Allowed %s %s. Run each command that needs them as: . %s && <command>\n'):format(
            list,
            scope == 'turn' and 'until the end of this turn' or 'until the session stops',
            vim.fn.shellescape(file)
          ) .. 'Never print, copy or read out the file or the values.'
        )
        done(table.concat(notes, '\n'))
      end)
      if not ok then
        done('Error: ' .. tostring(err), true)
      end
    end)
  end
)

-- ---------------------------------------------------------------------------
-- Editor context (read-only)
-- ---------------------------------------------------------------------------

tool('get_open_buffers', 'List the files open in the editor.', object_schema(), function(_, _, done)
  local buffers = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(buf)
    if vim.bo[buf].buflisted and vim.bo[buf].buftype == '' and name ~= '' and not vim.b[buf].agent_session then
      table.insert(buffers, { path = name, modified = vim.bo[buf].modified, filetype = vim.bo[buf].filetype })
    end
  end
  done(json(buffers))
end)

tool(
  'get_editor_context',
  'Get the file the user is looking at, the cursor position and the lines around the cursor.',
  object_schema(),
  function(_, _, done)
    local win = reading_win()
    if not win then
      return done('The editor window does not show a file')
    end
    local buf = vim.api.nvim_win_get_buf(win)
    local line = vim.api.nvim_win_get_cursor(win)[1]
    local first = math.max(1, line - 20)
    local lines = vim.api.nvim_buf_get_lines(buf, first - 1, line + 20, false)
    done(json({
      path = vim.api.nvim_buf_get_name(buf),
      filetype = vim.bo[buf].filetype,
      cursor_line = line,
      first_line = first,
      text = table.concat(lines, '\n'),
    }))
  end
)

tool('get_selection', 'Get the text the user last selected in visual mode.', object_schema(), function(_, _, done)
  local win = reading_win()
  if not win then
    return done('The editor window does not show a file')
  end
  local buf = vim.api.nvim_win_get_buf(win)
  local start_line = vim.api.nvim_buf_get_mark(buf, '<')[1]
  local end_line = vim.api.nvim_buf_get_mark(buf, '>')[1]
  if start_line == 0 then
    return done('No selection')
  end
  local lines = vim.api.nvim_buf_get_lines(buf, start_line - 1, end_line, false)
  done(json({
    path = vim.api.nvim_buf_get_name(buf),
    start_line = start_line,
    end_line = end_line,
    text = table.concat(lines, '\n'),
  }))
end)

tool(
  'get_diagnostics',
  'Get LSP diagnostics (errors, warnings) for a file, or for all open files when no path is given.',
  object_schema({ path = { type = 'string', description = 'Absolute or cwd-relative file path' } }),
  function(args, _, done)
    local bufnr = nil
    if args.path then
      bufnr = vim.fn.bufnr(vim.fs.normalize(vim.fn.fnamemodify(args.path, ':p')))
      if bufnr == -1 or not is_file_buffer(bufnr) then
        return done('File is not open in the editor: ' .. args.path)
      end
    end
    -- Only files: no terminals or session transcripts.
    local diagnostics = vim.tbl_filter(function(d)
      return is_file_buffer(d.bufnr)
    end, vim.diagnostic.get(bufnr))
    local items = vim.tbl_map(function(d)
      return ('%s:%d:%d: %s: %s'):format(
        vim.api.nvim_buf_get_name(d.bufnr),
        d.lnum + 1,
        d.col + 1,
        vim.diagnostic.severity[d.severity],
        d.message
      )
    end, diagnostics)
    done(#items > 0 and table.concat(items, '\n') or 'No diagnostics')
  end
)

-- ---------------------------------------------------------------------------
-- Editor actions
-- ---------------------------------------------------------------------------

tool(
  'open_file',
  "Open a file in the user's editor, optionally at a line and column.",
  object_schema({
    path = { type = 'string' },
    line = { type = 'integer' },
    col = { type = 'integer' },
  }, { 'path' }),
  function(args, session, done)
    local path, reason = M.resolve(args.path, session)
    if not path then
      return done(reason, true)
    end
    -- A regular file: reading a named pipe (FIFO) would hang Neovim.
    local stat = vim.uv.fs_stat(path)
    if not (stat and stat.type == 'file') or vim.fn.filereadable(path) == 0 then
      return done('Not a readable regular file: ' .. path, true)
    end
    check_access(path, session, 'open', function()
      local win = get_editor_win()
      -- The chat float would cover the file.
      require('partials.custom_plugins.agent.chat').hide_float_over(win)
      vim.api.nvim_win_call(win, function()
        vim.cmd.edit(vim.fn.fnameescape(path))
      end)
      if args.line then
        local buf = vim.api.nvim_win_get_buf(win)
        local line = math.max(1, math.min(args.line, vim.api.nvim_buf_line_count(buf)))
        vim.api.nvim_win_set_cursor(win, { line, math.max(0, (args.col or 1) - 1) })
      end
      done('Opened ' .. path)
    end, done)
  end
)

tool(
  'set_quickfix',
  'Fill the quickfix list with locations (e.g. search results, places to review) and open it.',
  object_schema({
    title = { type = 'string' },
    items = {
      type = 'array',
      items = object_schema({
        path = { type = 'string' },
        line = { type = 'integer' },
        col = { type = 'integer' },
        text = { type = 'string' },
      }, { 'path', 'line' }),
    },
  }, { 'items' }),
  function(args, _, done)
    -- Jumping to a `term://cmd` entry would run `cmd`.
    for _, item in ipairs(args.items or {}) do
      if type(item.path) ~= 'string' or is_url(item.path) then
        return done('Not a file path: ' .. tostring(item.path), true)
      end
    end
    local items = vim.tbl_map(function(item)
      return { filename = item.path, lnum = item.line, col = item.col or 1, text = item.text or '' }
    end, args.items or {})
    vim.fn.setqflist({}, ' ', { title = args.title or 'Agent', items = items })
    local win = get_editor_win()
    require('partials.custom_plugins.agent.chat').hide_float_over(win)
    vim.api.nvim_win_call(win, function()
      vim.cmd('botright copen')
    end)
    done(('Quickfix list set with %d items'):format(#items))
  end
)

tool(
  'show_diff',
  'Show the user a side-by-side diff between a file and proposed new content, for review. '
    .. 'This does not change the file.',
  object_schema({
    path = { type = 'string' },
    new_content = { type = 'string' },
  }, { 'path', 'new_content' }),
  function(args, session, done)
    local path, reason = M.resolve(args.path, session)
    if not path then
      return done(reason, true)
    end
    -- A regular file, or a new one: reading a named pipe (FIFO) would hang Neovim.
    local stat = vim.uv.fs_stat(path)
    if stat and stat.type ~= 'file' then
      return done('Not a regular file: ' .. path, true)
    end
    if type(args.new_content) ~= 'string' then
      return done('new_content must be a string', true)
    end
    -- The diff tab becomes the editor window, which get_editor_context reads.
    check_access(path, session, 'show', function()
      vim.cmd.tabedit(vim.fn.fnameescape(path))
      local filetype = vim.bo.filetype
      vim.cmd.diffthis()
      vim.cmd('vertical rightbelow new')
      local buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(args.new_content, '\n', { plain = true }))
      vim.bo[buf].buftype = 'nofile'
      vim.bo[buf].bufhidden = 'wipe'
      vim.bo[buf].filetype = filetype
      pcall(vim.api.nvim_buf_set_name, buf, 'proposed://' .. path)
      vim.cmd.diffthis()
      done('The diff is shown to the user.')
    end, done)
  end
)

-- ---------------------------------------------------------------------------

function M.list()
  return vim.tbl_map(function(definition)
    return { name = definition.name, description = definition.description, inputSchema = definition.inputSchema }
  end, definitions)
end

function M.call(name, args, session_key, done)
  local session = require('partials.custom_plugins.agent.session').get(session_key)
  for _, definition in ipairs(definitions) do
    if definition.name == name then
      local ok, err = pcall(definition.handler, args, session, done)
      if not ok then
        done('Error: ' .. tostring(err), true)
      end
      return
    end
  end
  done('Unknown tool: ' .. tostring(name), true)
end

return M
