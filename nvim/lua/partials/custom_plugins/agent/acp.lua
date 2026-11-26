-- Minimal Agent Client Protocol (ACP) client.
-- JSON-RPC 2.0 over the agent's stdin/stdout, one JSON message per line.
-- https://agentclientprotocol.com

local Client = {}
Client.__index = Client

local function decode(line)
  local ok, msg = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
  return ok and msg or nil
end

---@param opts { cmd: string[], cwd: string, env?: table, on_notification: fun(method, params), on_request: fun(method, params, respond), on_stderr: fun(data), on_exit: fun(code) }
function Client.new(opts)
  local self = setmetatable({ opts = opts, next_id = 1, pending = {}, stdout_chunks = {}, stopped = false }, Client)

  local ok, process = pcall(vim.system, opts.cmd, {
    cwd = opts.cwd,
    -- The whole environment (config.agent_env), not additions to Neovim's.
    env = opts.env,
    clear_env = true,
    stdin = true,
    stdout = function(_, data)
      if data then
        vim.schedule(function()
          self:on_stdout(data)
        end)
      end
    end,
    stderr = function(_, data)
      if data then
        vim.schedule(function()
          opts.on_stderr(data)
        end)
      end
    end,
  }, function(result)
    vim.schedule(function()
      self:on_exit(result.code)
    end)
  end)

  if not ok then
    return nil, process
  end
  self.process = process
  return self
end

function Client:send(msg)
  if self.stopped then
    return
  end
  msg.jsonrpc = '2.0'
  self.process:write(vim.json.encode(msg) .. '\n')
end

--- Send a request. `callback(err, result)` runs when the agent responds.
function Client:request(method, params, callback)
  local id = self.next_id
  self.next_id = id + 1
  self.pending[id] = callback or function() end
  self:send({ id = id, method = method, params = params })
end

function Client:notify(method, params)
  self:send({ method = method, params = params })
end

function Client:stop()
  if self.stopped then
    return
  end
  self.stopped = true
  pcall(function()
    self.process:kill('sigterm')
  end)
end

--- Split stdout into lines (one JSON message each). A message can be megabytes
--- (a whole file in a diff, a long session replayed by session/load) and
--- arrive in many chunks, so the unfinished line is kept as a list of chunks
--- and joined once, and each chunk is only searched from where it was left.
function Client:on_stdout(data)
  local start = 1
  while true do
    local newline = data:find('\n', start, true)
    if not newline then
      break
    end
    local pending = self.stdout_chunks
    table.insert(pending, data:sub(start, newline - 1))
    self.stdout_chunks = {}
    local line = #pending == 1 and pending[1] or table.concat(pending)
    start = newline + 1
    if line:find('%S') then
      self:dispatch(line)
    end
  end
  if start <= #data then
    table.insert(self.stdout_chunks, data:sub(start))
  end
end

function Client:dispatch(line)
  local msg = decode(line)
  if not msg then
    self.opts.on_stderr('Invalid JSON from agent: ' .. line)
    return
  end

  -- Response to one of our requests
  if msg.id and not msg.method then
    local callback = self.pending[msg.id]
    self.pending[msg.id] = nil
    if callback then
      callback(msg.error, msg.result)
    end
    return
  end

  -- Request from the agent (e.g. session/request_permission). Must be answered.
  if msg.id then
    local function respond(result, err)
      self:send({ id = msg.id, result = result, error = err })
    end
    self.opts.on_request(msg.method, msg.params or {}, respond)
    return
  end

  self.opts.on_notification(msg.method, msg.params or {})
end

function Client:on_exit(code)
  local was_stopped = self.stopped
  self.stopped = true
  for _, callback in pairs(self.pending) do
    callback({ message = 'Agent process exited' })
  end
  self.pending = {}
  if not was_stopped then
    self.opts.on_exit(code)
  end
end

return Client
