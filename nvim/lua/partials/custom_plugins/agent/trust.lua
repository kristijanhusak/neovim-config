-- Workspace trust.
-- Agents started over ACP never show Claude's "Do you trust this folder?"
-- dialog, but they still load the project's Claude settings, hooks and MCP
-- servers, which run outside the sandbox. So before a session starts, the
-- user trusts the folder, after seeing that configuration:
--   * Exactly this folder (symlinks resolved): trusting a folder doesn't trust
--     the folders below or above it, and Claude's own trust list (which
--     covers subfolders) doesn't count.
--   * The trust is for the configuration the user saw: its fingerprint is
--     stored, and when it changes (a `git pull` adds a hook) the user is asked
--     again.

local M = {}

local trust_file = vim.fs.joinpath(vim.fn.stdpath('data'), 'agent', 'trusted.json')

--- Project files that make Claude run code or change its rules: hooks,
--- permissions, sandbox settings, environment (settings files), MCP servers.
local config_files = { '.claude/settings.json', '.claude/settings.local.json', '.mcp.json' }
--- Hook scripts, any depth: what the hooks in the settings run.
local hooks_dir = '.claude/hooks'
--- Larger files are shown cut and fingerprinted whole.
local max_shown_lines = 200

local function read_file(path)
  local file = io.open(path, 'rb')
  if not file then
    return nil
  end
  local content = file:read('*a')
  file:close()
  return content
end

local function read_json(path)
  local content = read_file(path)
  local ok, data = pcall(vim.json.decode, content or '')
  return ok and data or nil
end

--- The folder as trust knows it: normalized and with symlinks resolved, so a
--- link can't borrow a trusted folder's name.
function M.key(dir)
  dir = vim.fs.normalize(dir)
  return vim.uv.fs_realpath(dir) or dir
end

--- Folders whose Claude config applies to a session in `dir`: the folder,
--- and the root of its git repository when that is another folder.
local function config_roots(dir)
  local roots = { dir }
  local git_root = vim.fs.root(dir, '.git')
  if git_root and M.key(git_root) ~= dir then
    table.insert(roots, M.key(git_root))
  end
  return roots
end

--- The project's Claude config: `{ path, content }` per existing file, sorted.
---@return { path: string, content: string }[]
function M.project_config(dir)
  local files = {}
  for _, root in ipairs(config_roots(dir)) do
    for _, name in ipairs(config_files) do
      local path = vim.fs.joinpath(root, name)
      local content = vim.fn.filereadable(path) == 1 and read_file(path)
      if content then
        table.insert(files, { path = path, content = content })
      end
    end
    local hooks = vim.fs.joinpath(root, hooks_dir)
    if vim.fn.isdirectory(hooks) == 1 then
      for name, type in vim.fs.dir(hooks, { depth = 5 }) do
        local path = vim.fs.joinpath(hooks, name)
        if type == 'file' or type == 'link' then
          table.insert(files, { path = path, content = read_file(path) or '(unreadable)' })
        end
      end
    end
  end
  table.sort(files, function(a, b)
    return a.path < b.path
  end)
  return files
end

--- Fingerprint of the config: changes when any file is added, removed or edited.
function M.fingerprint(files)
  local parts = {}
  for _, file in ipairs(files) do
    table.insert(parts, file.path .. '\0' .. file.content)
  end
  return vim.fn.sha256(table.concat(parts, '\0'))
end

--- `[folder] = { config = fingerprint, trusted_at = date }`. Entries of an
--- older format (`true`) don't count: they were made without seeing the config.
local function load_list()
  local list = read_json(trust_file)
  return type(list) == 'table' and list or {}
end

local function save_list(list)
  vim.fn.mkdir(vim.fs.dirname(trust_file), 'p')
  vim.fn.writefile({ vim.json.encode(vim.tbl_isempty(list) and vim.empty_dict() or list) }, trust_file)
end

--- 'trusted', 'changed' (trusted with another config) or 'unknown'.
function M.status(dir, fingerprint)
  local entry = load_list()[M.key(dir)]
  if type(entry) ~= 'table' then
    return 'unknown'
  end
  return entry.config == fingerprint and 'trusted' or 'changed'
end

--- Trust `dir` with its current config (or the given fingerprint: the one the
--- user saw).
function M.add(dir, fingerprint)
  dir = M.key(dir)
  local list = load_list()
  list[dir] =
    { config = fingerprint or M.fingerprint(M.project_config(dir)), trusted_at = os.date('%Y-%m-%dT%H:%M:%S') }
  save_list(list)
end

function M.remove(dir)
  local list = load_list()
  list[M.key(dir)] = nil
  save_list(list)
end

--- The question's text: the folder, what trusting means, and the config.
local function context(dir, files, changed)
  local lines = { dir, '' }
  if changed then
    table.insert(lines, "**This folder's Claude configuration changed since you trusted it.**")
    table.insert(lines, '')
  end
  table.insert(lines, "The agent will load this project's Claude settings, hooks and MCP servers,")
  table.insert(lines, 'which run outside the sandbox, and will be able to read and change files here.')
  table.insert(lines, '')
  if #files == 0 then
    table.insert(lines, 'This project has no Claude configuration.')
    return lines
  end
  table.insert(lines, 'Its Claude configuration (read it to the end):')
  for _, file in ipairs(files) do
    local content = vim.split(file.content, '\n', { plain = true, trimempty = true })
    local language = file.path:match('%.json$') and 'json' or ''
    table.insert(lines, '')
    table.insert(lines, ('`%s` (%d lines)'):format(file.path, #content))
    -- A fence longer than any backtick run inside, so the file can't end it.
    local longest = 0
    for run in file.content:gmatch('`+') do
      longest = math.max(longest, #run)
    end
    local fence = string.rep('`', math.max(3, longest + 1))
    table.insert(lines, fence .. language)
    for index = 1, math.min(#content, max_shown_lines) do
      table.insert(lines, content[index])
    end
    if #content > max_shown_lines then
      table.insert(lines, ('… (%d more lines, open the file to read them)'):format(#content - max_shown_lines))
    end
    table.insert(lines, fence)
  end
  return lines
end

--- Calls `on_trusted()` if the folder is trusted with its current config,
--- asking the user first if needed.
function M.check(profile, cwd, on_trusted)
  local dir = M.key(cwd)
  local files = M.project_config(dir)
  local fingerprint = M.fingerprint(files)
  local status = M.status(dir, fingerprint)
  if status == 'trusted' then
    return on_trusted()
  end

  require('partials.custom_plugins.agent.question').ask({
    title = status == 'changed' and 'Claude config changed: trust it?' or 'Trust this folder?',
    profile = profile.name,
    context = context(dir, files, status == 'changed'),
    filetype = 'markdown',
    must_read = true,
    options = {
      { label = 'Yes, trust this folder', icon = '✓' },
      { label = 'No', icon = '✗' },
    },
    cancel_index = 2,
  }, function(result)
    if not (result and result.index == 1) then
      vim.notify('Agent: folder not trusted, session not started', vim.log.levels.WARN)
      return
    end
    -- The config the user saw, not whatever is there by now.
    M.add(dir, fingerprint)
    on_trusted()
  end)
end

return M
