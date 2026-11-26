-- Tiny MCP server (Streamable HTTP transport, JSON responses only) running inside Neovim.
-- Agents connect to http://127.0.0.1:<port>/mcp/<session key> with that
-- session's own bearer token, so one session can't act as another.
-- Each POST carries one JSON-RPC message; the response is sent when the tool finishes,
-- so tools like ask_user can wait for the user.

local bit = require('bit')
local tools = require('partials.custom_plugins.agent.mcp.tools')

local M = {}

local server = nil
local port = nil
--- `[session key] = token`: 32 random bytes per session, made by M.token().
---@type table<integer, string>
local tokens = {}

-- Limits on what a client may send. The token is checked as soon as the
-- headers are in, before any body is read, so a client without it can make
-- Neovim hold at most `max_header_bytes`, for at most `idle_timeout_ms`.
local max_header_bytes = 16 * 1024
-- show_diff carries a whole file.
local max_body_bytes = 16 * 1024 * 1024
-- A connection with no request in progress is closed after this. One waiting
-- for its answer (ask_user waits for the user) stays open.
local idle_timeout_ms = 60 * 1000
local max_connections = 64
local connections = 0

--- `a == b` for strings, in time that doesn't depend on where they differ.
local function equal(a, b)
  if type(a) ~= 'string' or #a ~= #b then
    return false
  end
  local diff = 0
  for i = 1, #a do
    diff = bit.bor(diff, bit.bxor(a:byte(i), b:byte(i)))
  end
  return diff == 0
end

local function http_response(status, body)
  body = body or ''
  local content_type = body ~= '' and 'Content-Type: application/json\r\n' or ''
  return ('HTTP/1.1 %s\r\n%sContent-Length: %d\r\n\r\n%s'):format(status, content_type, #body, body)
end

--- Parse the head (request line and headers) of the request at the start of
--- `buffer` and check it: token, sizes, a plain `Content-Length`.
---@return table? head `{ method, path, headers, body_start, length }`, nil while incomplete or refused
---@return string? status When refused: the HTTP status to answer with before closing
local function parse_head(buffer)
  local header_end = buffer:find('\r\n\r\n', 1, true)
  if (header_end or #buffer) > max_header_bytes then
    return nil, '431 Request Header Fields Too Large'
  end
  if not header_end then
    return nil
  end
  local head = buffer:sub(1, header_end - 1)
  local method, path = head:match('^(%u+) (/%S*) HTTP/1%.%d')
  if not method then
    return nil, '400 Bad Request'
  end
  local headers = {}
  for name, value in head:gmatch('\r\n([^:\r\n]+):%s*([^\r\n]*)') do
    headers[name:lower()] = vim.trim(value)
  end
  -- The token must be the one of the session in the path. An unknown
  -- session (or another path) gets the same answer as a wrong token.
  local session_key = tonumber(path:match('^/mcp/(%d+)$'))
  local token = session_key and tokens[session_key]
  if not (token and equal(headers['authorization'], 'Bearer ' .. token)) then
    return nil, '401 Unauthorized'
  end
  -- Bodies are only sent with a Content-Length; anything else could be read
  -- differently by the client and by us.
  if headers['transfer-encoding'] then
    return nil, '501 Not Implemented'
  end
  local length = headers['content-length'] or '0'
  if not length:match('^%d+$') or #length > 9 then
    return nil, '400 Bad Request'
  end
  length = tonumber(length)
  if length > max_body_bytes then
    return nil, '413 Content Too Large'
  end
  return {
    method = method,
    session_key = session_key,
    headers = headers,
    body_start = header_end + 4,
    length = length,
  }
end

--- Handle one JSON-RPC message. `reply(result, error)` sends the response.
local function handle_rpc(msg, session_key, reply)
  local params = msg.params or {}
  if msg.method == 'initialize' then
    reply({
      protocolVersion = params.protocolVersion or '2025-06-18',
      capabilities = { tools = vim.empty_dict() },
      serverInfo = { name = 'nvim', version = '0.1.0' },
    })
  elseif msg.method == 'ping' then
    reply(vim.empty_dict())
  elseif msg.method == 'tools/list' then
    reply({ tools = tools.list() })
  elseif msg.method == 'tools/call' then
    tools.call(params.name, params.arguments or {}, session_key, function(text, is_error)
      reply({ content = { { type = 'text', text = text } }, isError = is_error == true })
    end)
  else
    reply(nil, { code = -32601, message = 'Method not found: ' .. tostring(msg.method) })
  end
end

--- One request with a valid token for its session (checked by parse_head).
--- Calls `respond` once.
local function handle_request(request, respond)
  local session_key = request.session_key
  -- No server-initiated streams (GET) and no session termination (DELETE).
  if request.method ~= 'POST' then
    return respond(http_response('405 Method Not Allowed'))
  end

  local ok, msg = pcall(vim.json.decode, request.body, { luanil = { object = true, array = true } })
  if not ok or type(msg) ~= 'table' then
    return respond(http_response('400 Bad Request'))
  end
  -- Notifications and responses don't get a JSON-RPC reply.
  if msg.id == nil then
    return respond(http_response('202 Accepted'))
  end

  handle_rpc(msg, session_key, function(result, err)
    local body = vim.json.encode({ jsonrpc = '2.0', id = msg.id, result = result, error = err })
    respond(http_response('200 OK', body))
  end)
end

local function on_connection()
  local client = vim.uv.new_tcp()
  if server:accept(client) ~= 0 or connections >= max_connections then
    client:close()
    return
  end
  connections = connections + 1

  -- Received data not handled yet, as chunks: joined only when a whole
  -- request may be in, so a large body isn't copied once per chunk.
  local chunks, size = {}, 0
  -- Bytes the request being received needs, once its head is known.
  local need = nil
  -- Requests handed to handle_request() and not answered yet.
  local busy = 0
  local timer = vim.uv.new_timer()

  local function close()
    if client:is_closing() then
      return
    end
    connections = connections - 1
    timer:stop()
    timer:close()
    client:close()
  end

  --- (Re)start the idle timeout. It only closes a connection that waits for nothing.
  local function touch()
    if client:is_closing() then
      return
    end
    timer:stop()
    timer:start(idle_timeout_ms, 0, function()
      if busy == 0 then
        close()
      end
    end)
  end

  local function respond(data)
    busy = busy - 1
    if not client:is_closing() then
      client:write(data)
      touch()
    end
  end

  --- Refuse the request: answer `status`, then close.
  local function refuse(status)
    client:read_stop()
    client:write(http_response(status), close)
  end

  touch()
  client:read_start(function(err, chunk)
    if err or not chunk then
      return close()
    end
    touch()
    table.insert(chunks, chunk)
    size = size + #chunk
    if need and size < need then
      return
    end
    local buffer = table.concat(chunks)
    while true do
      local head, status = parse_head(buffer)
      if status then
        return refuse(status)
      end
      if not head then
        break
      end
      need = head.body_start + head.length - 1
      if #buffer < need then
        break
      end
      local request = {
        method = head.method,
        session_key = head.session_key,
        headers = head.headers,
        body = buffer:sub(head.body_start, need),
      }
      buffer = buffer:sub(need + 1)
      need = nil
      busy = busy + 1
      vim.schedule(function()
        handle_request(request, respond)
      end)
    end
    chunks, size = { buffer }, #buffer
  end)
end

function M.start()
  if server then
    return
  end
  server = vim.uv.new_tcp()
  server:bind('127.0.0.1', 0)
  server:listen(32, function(err)
    if not err then
      on_connection()
    end
  end)
  port = server:getsockname().port
  tools.setup()
end

function M.url(session_key)
  M.start()
  return ('http://127.0.0.1:%d/mcp/%d'):format(port, session_key)
end

--- The bearer token of a session, made on first use.
function M.token(session_key)
  M.start()
  tokens[session_key] = tokens[session_key] or vim.text.hexencode(vim.uv.random(32))
  return tokens[session_key]
end

--- The session is closed: its token stops working.
function M.revoke(session_key)
  tokens[session_key] = nil
end

return M
