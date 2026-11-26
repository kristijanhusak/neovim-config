-- Last known usage, persisted in `stdpath('data')/agent/usage.json`:
--   sessions[session_id] = { used, size, time }   context usage of a session
--   rate_limits[profile] = { five_hour = {...}, seven_day = {...} }
-- The agent only sends usage during a turn, so without this a resumed session
-- would show no context or limits until its first prompt.

local M = {}

--- Path of the state file (a field so tests can point it elsewhere).
M.file = vim.fs.joinpath(vim.fn.stdpath('data'), 'agent', 'usage.json')
local max_sessions = 300
local data = nil
local dirty = false

local function load()
  if data then
    return data
  end
  data = { sessions = {}, rate_limits = {} }
  local ok, lines = pcall(vim.fn.readfile, M.file)
  if ok then
    local decoded_ok, decoded = pcall(vim.json.decode, table.concat(lines, '\n'))
    if decoded_ok and type(decoded) == 'table' then
      data.sessions = type(decoded.sessions) == 'table' and decoded.sessions or {}
      data.rate_limits = type(decoded.rate_limits) == 'table' and decoded.rate_limits or {}
    end
  end
  return data
end

--- `{ used, size }` last seen for the session, or nil.
function M.session(id)
  return id and load().sessions[id] or nil
end

--- Rate limit windows last seen for the profile (a live table; may be empty).
function M.rate_limits(profile)
  local limits = load().rate_limits
  limits[profile] = limits[profile] or {}
  return limits[profile]
end

function M.set_session(id, used, size)
  if not id or not used then
    return
  end
  load().sessions[id] = { used = used, size = size, time = os.time() }
  dirty = true
end

function M.set_rate_limits(profile, windows)
  local current = M.rate_limits(profile)
  for name, window in pairs(windows) do
    current[name] = { utilization = window.utilization, resetsAt = window.resetsAt }
  end
  dirty = true
end

--- Write to disk if anything changed. Called at the end of a turn.
function M.flush()
  if not dirty then
    return
  end
  dirty = false
  local sessions = load().sessions
  local ids = vim.tbl_keys(sessions)
  if #ids > max_sessions then
    table.sort(ids, function(a, b)
      return (sessions[a].time or 0) > (sessions[b].time or 0)
    end)
    for i = max_sessions + 1, #ids do
      sessions[ids[i]] = nil
    end
  end
  vim.fn.mkdir(vim.fs.dirname(M.file), 'p')
  -- Encode empty tables as JSON objects.
  local out = {
    sessions = next(sessions) and sessions or vim.empty_dict(),
    rate_limits = next(data.rate_limits) and data.rate_limits or vim.empty_dict(),
  }
  vim.fn.writefile({ vim.json.encode(out) }, M.file)
end

return M
