local M = {}

--- Neovim MCP tools allowed without a permission prompt (see mcp/tools.lua).
M.safe_nvim_tools = {
  'mcp__nvim__ask_user',
  'mcp__nvim__get_open_buffers',
  'mcp__nvim__get_editor_context',
  'mcp__nvim__get_selection',
  'mcp__nvim__get_diagnostics',
  -- Asks the user itself, in every mode (see mcp/tools.lua).
  'mcp__nvim__request_env',
}

local SYSTEM_HINT = 'When you need the user to choose between options or answer a clarifying question, '
  .. 'use the mcp__nvim__ask_user tool. The user is working inside Neovim. '
  .. 'Your environment only has the basic variables: no SSH agent (so no git or ssh over ssh), no display, '
  .. 'no D-Bus, no API keys or tokens. When a command needs one of them, ask for it with the '
  .. 'mcp__nvim__request_env tool instead of looking for it elsewhere.'

--- Profile for a Claude account. Each account is a separate CLAUDE_CONFIG_DIR.
local function claude(label, config_dir)
  config_dir = vim.fs.normalize(config_dir)
  return {
    label = label,
    title = 'Claude',
    cmd = { 'claude-agent-acp' },
    env = {
      CLAUDE_CONFIG_DIR = config_dir,
      -- ask_user waits for a human, so don't let the MCP call time out.
      MCP_TOOL_TIMEOUT = tostring(24 * 60 * 60 * 1000),
    },
    -- Passed as `_meta` on session/new. Forwarded to the Claude Agent SDK by the adapter.
    session_meta = {
      systemPrompt = { append = SYSTEM_HINT },
      -- Only tools that ask the user or read what the user opened run without
      -- asking. open_file, show_diff and set_quickfix ask like any MCP tool in
      -- the CLI (yes / don't ask again / no), through session/request_permission.
      claudeCode = { options = { allowedTools = M.safe_nvim_tools } },
    },
    -- Command used by `:Agent native` to open the same session in the real CLI.
    native = function(session)
      return { 'claude', '--resume', session.id }
    end,
  }
end

M.defaults = {
  -- Where session transcripts are stored. Each profile gets its own folder in
  -- it, `<dir>/<profile name>`, unless the profile sets `dir`.
  dir = vim.fs.joinpath(vim.fn.stdpath('data'), 'agent-sessions'),
  -- Format of new session files: 'markdown' (.md) or 'org' (.org). A profile
  -- can set its own `format`. Existing files keep theirs (by extension).
  format = 'markdown',
  -- Whether Org hides emphasis markers (`*b*` shown as `b`), like Org's
  -- `org-hide-emphasis-markers`. Tables in org transcripts are aligned to what
  -- is shown. nil = nvim-orgmode's setting when it is loaded, else false.
  org_hide_emphasis_markers = nil,
  -- Profile used by `:Agent new` without arguments. nil = always ask.
  default_agent = nil,
  prompt_height = 8,
  history_max = 500,
  -- LSP configs (names from vim.lsp.config) to start in every prompt buffer
  -- whose filetype they serve (a config without `filetypes` serves all).
  -- vim.lsp.enable() never attaches to it on its own: the prompt has a 'buftype'.
  -- Useful for LSP-based completion (buffer words, paths). The plugin's own
  -- agent_lsp (@files, /commands) is always started, it isn't listed here.
  prompt_lsp = {},
  -- :Agent log, the full read-only view of a session.
  log = {
    -- Tool output longer than this is cut (nil = never).
    max_output_lines = 200,
    -- Include the agent's stderr (debug output of the adapter).
    stderr = false,
  },
  -- Where the chat opens:
  --   'tab'    the current window, or a new tab when it shows a file
  --   'float'  one big float over the editor, shared by all sessions (one shown at a time)
  layout = 'tab',
  -- Largest size of a question float, as a fraction of the editor width and height.
  float = {
    -- Smallest size of a question float, so short questions get a readable float too.
    min_size = 0.5,
    max_size = 0.5,
    -- Plan approval floats hold a whole plan, so they may grow larger.
    plan_max_size = 0.8,
    -- Size of the chat float (layout = 'float'), border included.
    chat = { width = 0.95, height = 0.95 },
  },
  -- Custom pickers. Each one is `function(items, opts, on_choice)`, like vim.ui.select.
  -- nil = use vim.ui.select.
  pickers = {
    -- items: agent.ResumeItem[] (see init.lua), opts: { prompt }.
    resume = nil,
    -- items: agent.SessionItem[] (see init.lua), opts: { prompt }.
    sessions = nil,
  },
  -- Environment variables the agent process gets from Neovim's environment
  -- (an allow-list of what it can't work without): Lua patterns, each matched
  -- against the whole name. Anything else the agent asks for with the MCP tool
  -- request_env, which always asks the user, also in auto and bypass mode
  -- (see envgrant.lua). Left out that way: API keys and tokens, SSH_AUTH_SOCK
  -- (your ssh key: any repo, any server), DBUS_SESSION_BUS_ADDRESS (keyring,
  -- systemd --user), WAYLAND_DISPLAY/DISPLAY (clipboard, screenshots). NVIM,
  -- this Neovim's socket, is never handed out. A profile's own `env` is added
  -- afterwards. A list given in setup() replaces this one. Claude's Bash tool
  -- also applies what ~/.zshrc exports, so don't export secrets there.
  env_keep = {
    'PATH',
    'HOME',
    'USER',
    'LOGNAME',
    'SHELL',
    'TMPDIR',
    'TZ',
    'LANG',
    'LANGUAGE',
    'LC_.*',
    'TERM',
    'TERMINFO',
    'COLORTERM',
    'XDG_RUNTIME_DIR',
    'XDG_CONFIG_HOME',
    'XDG_DATA_HOME',
    'XDG_STATE_HOME',
    'XDG_CACHE_HOME',
    'XDG_CONFIG_DIRS',
    'XDG_DATA_DIRS',
  },
  -- Desktop notifications (notify-send). Set to false to disable them all.
  notify = {
    cmd = { 'notify-send', '--app-name=Neovim' },
    -- Only notify while Neovim doesn't have focus.
    only_unfocused = true,
    -- A permission, plan approval, ask_user or trust question is waiting.
    question = true,
    -- The agent finished a turn and waits for the next prompt.
    turn_end = true,
  },
  agents = {
    claude = claude('personal', '~/.claude'),
    ['claude-work'] = claude('work', '~/.claude-work'),
    -- Any other ACP agent works as a profile too, e.g.
    -- gemini = { label = 'gemini', title = 'Gemini', cmd = { 'gemini', '--acp' } },
  },
  -- Buffer-local keymaps. Each action takes:
  --   'x'                        a key in normal mode
  --   { 'x', 'y' }               several keys in normal mode
  --   { n = 'x', i = { 'y' } }   keys per mode
  --   false                      no mapping
  -- The hint bars (float footers) are built from these.
  buffer_keymaps = {
    prompt = {
      send = { n = { '<CR>', '<C-s>' }, i = '<C-s>' },
      cancel = { n = '<C-c>', i = '<C-c>' },
      -- In insert mode, history keys fall through to the completion menu when it is open.
      history_prev = { n = '<Up>' },
      history_next = { n = '<Down>' },
      -- The prompt is a float over the transcript, out of reach of window
      -- moves; this jumps up to the transcript.
      focus_transcript = { n = '<C-k>' },
    },
    transcript = {
      cancel = '<C-c>',
      close = 'q',
      focus_prompt = 'i',
      -- Down to the prompt float, staying in normal mode (the way back is the
      -- prompt's `focus_transcript`).
      goto_prompt = '<C-j>',
    },
    -- Question float (permissions, ask_user, trust). Options can always be picked with 1-9.
    question = {
      confirm = '<CR>',
      cancel = { '<Esc>', 'q' },
      toggle = '<Space>',
      other = 'o',
    },
    queue = {
      remove = 'd',
      edit = '<CR>',
      close = { 'q', '<Esc>' },
    },
  },
  -- Global keymaps. Set any of them to false to disable it.
  keymaps = {
    toggle = '<leader>aa',
    new = '<leader>an',
    cancel = '<leader>ac',
    model = '<leader>am',
    effort = '<leader>ae',
    mode = '<leader>ap',
    config = '<leader>ao',
    history = '<leader>ah',
    log = '<leader>al',
    native = '<leader>aN',
    resume = '<leader>ar',
    sessions = '<leader>af',
    close = '<leader>az',
    plan = '<leader>as',
    add = '<leader>ad',
    queue = '<leader>aq',
    rename = '<leader>aR',
  },
}

M.options = vim.deepcopy(M.defaults)

function M.setup(opts)
  opts = opts or {}
  M.options = vim.tbl_deep_extend('force', M.defaults, opts)
  -- A list, so tbl_deep_extend would merge it with the default by index.
  if opts.env_keep then
    M.options.env_keep = opts.env_keep
  end
  -- A buffer keymap given by the user replaces the default keys of that action
  -- (tbl_deep_extend would merge key lists by index).
  for group, actions in pairs(opts.buffer_keymaps or {}) do
    for action, spec in pairs(actions) do
      M.options.buffer_keymaps[group][action] = spec
    end
  end
end

--- Normalize a buffer keymap spec to `{ mode = { lhs, ... } }`.
local function key_modes(spec)
  if not spec then
    return {}
  end
  if type(spec) == 'string' then
    return { n = { spec } }
  end
  if vim.islist(spec) then
    return { n = spec }
  end
  local result = {}
  for mode, keys in pairs(spec) do
    result[mode] = type(keys) == 'string' and { keys } or keys
  end
  return result
end

--- Call `fn(mode, lhs)` for every key of `buffer_keymaps[group][action]`.
function M.each_key(group, action, fn)
  local spec = (M.options.buffer_keymaps[group] or {})[action]
  for mode, keys in pairs(key_modes(spec)) do
    for _, lhs in ipairs(keys) do
      fn(mode, lhs)
    end
  end
end

--- Key to show in a hint for an action: the first insert-mode key, else the
--- first normal-mode key, else nil (not mapped).
function M.hint_key(group, action)
  local modes = key_modes((M.options.buffer_keymaps[group] or {})[action])
  return (modes.i and modes.i[1]) or (modes.n and modes.n[1]) or nil
end

--- ` a send · b cancel ` from `{ { action, label }, ... }`, skipping unmapped actions.
function M.hint(group, items)
  local parts = {}
  for _, item in ipairs(items) do
    local key = M.hint_key(group, item[1])
    if key then
      table.insert(parts, key .. ' ' .. item[2])
    end
  end
  return table.concat(parts, ' · ')
end

function M.profile(name)
  local profile = M.options.agents[name]
  if profile then
    profile.name = name
  end
  return profile
end

--- Folder for the session files of a profile: the profile's own `dir`, or
--- `<dir>/<profile name>`.
function M.session_dir(name)
  local profile = M.profile(name)
  if profile and profile.dir then
    return vim.fs.normalize(profile.dir)
  end
  return vim.fs.joinpath(vim.fs.normalize(M.options.dir), name)
end

--- Environment for an agent process of `profile`: the `env_keep` names from
--- Neovim's own, plus the profile's `env`. Pass it with
--- `clear_env = true`; `env` alone only adds to Neovim's environment.
---@return table<string, string>
function M.agent_env(profile)
  local env = {}
  for name, value in pairs(vim.fn.environ()) do
    for _, pattern in ipairs(M.options.env_keep or {}) do
      if name:match('^' .. pattern .. '$') then
        env[name] = value
        break
      end
    end
  end
  for name, value in pairs(profile.env or {}) do
    env[name] = value
  end
  return env
end

function M.profile_names()
  local names = vim.tbl_keys(M.options.agents)
  table.sort(names)
  return names
end

return M
