-- Environment variables the user granted to an agent on request (the MCP tool
-- request_env). The agent starts with only the basics (config.env_keep) and
-- asks for anything else. Granted values are written to a file only the user
-- can read, which the agent sources in the commands that need them
-- (`. <file> && git push`), so the values never enter the AI's context, its
-- logs or the transcript. A grant lasts until the end of the turn, or until
-- the session stops.

local M = {}

---@type table<integer, table<string, 'turn'|'session'>> `[session key][name] = scope`
local grants = {}

local function dir()
  return vim.fs.joinpath(vim.fn.stdpath('run'), 'nvim-agent-env')
end

--- The file with the granted variables of `session` (it may not exist).
function M.file(session)
  return vim.fs.joinpath(dir(), ('%d-%d.sh'):format(vim.fn.getpid(), session.key))
end

local function quote(value)
  return "'" .. value:gsub("'", [['\'']]) .. "'"
end

--- Write the file of `session` from its grants, or remove it when there are none.
local function write(session)
  local granted = grants[session.key] or {}
  local file = M.file(session)
  if next(granted) == nil then
    vim.uv.fs_unlink(file)
    return
  end
  local names = vim.tbl_keys(granted)
  table.sort(names)
  local lines = {}
  for _, name in ipairs(names) do
    -- From Neovim's own environment, which the agent doesn't get.
    local value = vim.env[name]
    if value then
      table.insert(lines, ('export %s=%s'):format(name, quote(value)))
    end
  end
  vim.fn.mkdir(dir(), 'p', tonumber('700', 8))
  -- Only the user may read it, also if it existed with other permissions.
  local fd = assert(vim.uv.fs_open(file, 'w', tonumber('600', 8)))
  vim.uv.fs_fchmod(fd, tonumber('600', 8))
  vim.uv.fs_write(fd, table.concat(lines, '\n') .. '\n')
  vim.uv.fs_close(fd)
end

--- Grant `names` to `session` for `scope` ('turn' or 'session'). A session
--- grant isn't shortened by a later turn grant. Returns the file.
---@param scope 'turn'|'session'
function M.grant(session, names, scope)
  grants[session.key] = grants[session.key] or {}
  for _, name in ipairs(names) do
    if grants[session.key][name] ~= 'session' then
      grants[session.key][name] = scope
    end
  end
  write(session)
  return M.file(session)
end

--- The turn ended: drop the grants made for it.
function M.end_turn(session)
  local granted = grants[session.key]
  if not granted then
    return
  end
  for name, scope in pairs(granted) do
    if scope == 'turn' then
      granted[name] = nil
    end
  end
  write(session)
end

--- The session stopped (or failed): drop all its grants.
function M.clear(session)
  grants[session.key] = nil
  vim.uv.fs_unlink(M.file(session))
end

return M
