-- agent_lsp: a small in-process language server for the prompt buffers. It
-- completes `@path` (anywhere, fuzzy over the session folder's files) and
-- `/command` (at the start of a line, from the agent's available commands). Every prompt
-- starts it (Chat:start_prompt_lsp), so any LSP-based completion picks it up
-- next to the other servers; `<C-x><C-o>` works through vim.lsp.omnifunc.

local M = {}

local methods = vim.lsp.protocol.Methods
local kinds = vim.lsp.protocol.CompletionItemKind

-- At most this many items per answer; typing more narrows them (the answer is
-- always incomplete, so every key asks again).
local max_items = 50

-- ---------------------------------------------------------------------------
-- File index: every file of a session folder (and the folders above them),
-- for fuzzy `@path` matching. Kept per folder and refreshed in the background.
-- ---------------------------------------------------------------------------

-- An index older than this is refreshed on the next completion, which still
-- gets the old one.
local index_ttl_ms = 10000
-- The first listing of a folder waits at most this long (a huge folder, like ~,
-- gets what was found by then); later ones never block.
local first_list_timeout_ms = 1500
local max_files = 50000

---@type table<string, { paths: string[], dirs: table<string, true>, time: integer, loading: boolean }>
local indexes = {}

--- The command that lists a folder's files, relative to it, honoring
--- .gitignore: rg, else fd, else nil (then vim.fs.dir is walked).
local function list_cmd()
  if vim.fn.executable('rg') == 1 then
    return { 'rg', '--files', '--hidden', '--glob', '!.git' }
  elseif vim.fn.executable('fd') == 1 then
    return { 'fd', '--type', 'f', '--hidden', '--exclude', '.git', '--strip-cwd-prefix' }
  end
end

local function walk(cwd)
  local files = {}
  for name, type in
    vim.fs.dir(cwd, {
      depth = 8,
      skip = function(dir)
        return dir ~= '.git' and not dir:match('/%.git$') and dir ~= 'node_modules'
      end,
    })
  do
    if type == 'file' then
      table.insert(files, name)
      if #files >= max_files then
        break
      end
    end
  end
  return files
end

--- Files plus every folder above them (as `dir/`), files first.
local function build(cwd, files)
  local dirs, paths = {}, {}
  for index = 1, math.min(#files, max_files) do
    local file = files[index]
    if file ~= '' then
      table.insert(paths, file)
      local dir = vim.fs.dirname(file)
      while dir ~= '.' and dir ~= '' and not dirs[dir .. '/'] do
        dirs[dir .. '/'] = true
        dir = vim.fs.dirname(dir)
      end
    end
  end
  for dir in pairs(dirs) do
    table.insert(paths, dir)
  end
  indexes[cwd] = { paths = paths, dirs = dirs, time = vim.uv.now(), loading = false }
end

local function refresh(cwd, wait)
  local index = indexes[cwd]
  if index and index.loading then
    return
  end
  local command = list_cmd()
  if not command then
    return build(cwd, walk(cwd))
  end
  if index then
    index.loading = true
  end
  local ok, process = pcall(vim.system, command, { cwd = cwd, text = true }, not wait and function(result)
    vim.schedule(function()
      build(cwd, vim.split(result.stdout or '', '\n', { trimempty = true }))
    end)
  end or nil)
  if not ok then
    return build(cwd, walk(cwd))
  end
  if wait then
    local result = process:wait(first_list_timeout_ms)
    build(cwd, vim.split(result.stdout or '', '\n', { trimempty = true }))
  end
end

local function index_of(cwd)
  local index = indexes[cwd]
  if not index then
    refresh(cwd, true)
  elseif vim.uv.now() - index.time > index_ttl_ms then
    refresh(cwd, false)
  end
  return indexes[cwd]
end

-- ---------------------------------------------------------------------------
-- Completion
-- ---------------------------------------------------------------------------

--- The token before the cursor: `@path` anywhere or `/command` at the start of
--- the line, with its start column (0-based byte). nil when there is none.
---@return string? token, integer? start
local function token_at(line)
  local start = line:find('@[^%s]*$') or line:match('^%s*()/[^%s]*$')
  if not start then
    return nil
  end
  return line:sub(start), start - 1
end

--- Commands whose name starts with the query, then the fuzzy matches.
local function command_items(session, query)
  local by_name, names, items = {}, {}, {}
  for _, command in ipairs(session and session.commands or {}) do
    by_name[command.name] = command
    table.insert(names, command.name)
  end
  local seen = {}
  local function add(name)
    if not seen[name] then
      seen[name] = true
      local description = by_name[name].description
      table.insert(items, {
        label = '/' .. name,
        kind = kinds.Function,
        labelDetails = description and { description = description } or nil,
        documentation = description,
      })
    end
  end
  for _, name in ipairs(names) do
    if vim.startswith(name, query) then
      add(name)
    end
  end
  if query ~= '' then
    for _, name in ipairs(vim.fn.matchfuzzy(names, query)) do
      add(name)
    end
  end
  return items
end

-- 'wildignore' compiled to regexes, kept until the option changes.
local wildignore = { value = nil, regexes = {} }

--- Whether 'wildignore' hides the entry `name` (full path `path`), the way
--- glob() would: a pattern may match the name or the full path.
local function wildignored(name, path)
  if wildignore.value ~= vim.o.wildignore then
    wildignore.value = vim.o.wildignore
    wildignore.regexes = {}
    for _, pattern in ipairs(vim.opt.wildignore:get()) do
      local ok, regex = pcall(vim.regex, vim.fn.glob2regpat(pattern))
      if ok then
        table.insert(wildignore.regexes, regex)
      end
    end
  end
  for _, regex in ipairs(wildignore.regexes) do
    if regex:match_str(name) or regex:match_str(path) then
      return true
    end
  end
  return false
end

--- Full paths of the entries in the folder of `pattern` whose names start
--- with its last part (`/a/b/c` lists `/a/b/c*`), sorted. Like glob('…*'):
--- hidden entries only when the typed part starts with `.`, and 'wildignore'
--- applies. Listed directly, never with glob(): glob() hands a pattern with a
--- backtick or quote to the shell, so a typed or completed file name like
--- a`cmd`b would run `cmd`, and `[`, `*` or `?` in a name would be wildcards.
local function list_prefix(pattern)
  local dir, prefix = pattern:match('^(.*)/([^/]*)$')
  if not dir then
    return {}
  end
  dir = dir == '' and '/' or dir
  local show_hidden = prefix:sub(1, 1) == '.'
  local paths = {}
  local handle = vim.uv.fs_scandir(dir)
  while handle do
    local name = vim.uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if vim.startswith(name, prefix) and (show_hidden or name:sub(1, 1) ~= '.') then
      local path = vim.fs.joinpath(dir, name)
      if not wildignored(name, path) then
        table.insert(paths, path)
      end
    end
  end
  table.sort(paths)
  return paths
end

--- Paths for `@query`: what exists right under the typed path (so ignored
--- files, `../` and absolute paths still work), then fuzzy matches from the
--- session folder's index (`@custom_plugins` finds the folder at any depth).
local function path_items(cwd, query)
  local items, seen = {}, {}
  local function add(path, directory)
    if #items < max_items and not seen[path] then
      seen[path] = true
      table.insert(items, { label = '@' .. path, kind = directory and kinds.Folder or kinds.File })
    end
  end
  local pattern = query:match('^[/~]') and (query:gsub('^~', vim.env.HOME)) or cwd .. '/' .. query
  -- Shown with the folder part as typed (`../x`, `~/x` stay that way).
  local typed_dir = query:match('^.*/') or ''
  for _, path in ipairs(list_prefix(pattern)) do
    local directory = vim.fn.isdirectory(path) == 1
    add(typed_dir .. vim.fs.basename(path) .. (directory and '/' or ''), directory)
  end
  -- Fuzzy only inside the folder: not for `/abs`, `~/…` or `../…`.
  if query ~= '' and not query:match('^[/~]') and not query:match('^%.%.') then
    local index = index_of(cwd)
    if index then
      for _, path in ipairs(vim.fn.matchfuzzy(index.paths, query, { limit = max_items })) do
        add(path, index.dirs[path] ~= nil)
      end
    end
  end
  return items
end

local function completion(params)
  local bufnr = vim.uri_to_bufnr(params.textDocument.uri)
  local row = params.position.line
  local line = (vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1] or ''):sub(1, params.position.character)
  local token, start = token_at(line)
  if not token then
    return { isIncomplete = false, items = {} }
  end
  local session = require('partials.custom_plugins.agent.session').get(vim.b[bufnr].agent_session)
  local items
  if vim.startswith(token, '/') then
    items = command_items(session, token:sub(2))
  else
    items = path_items(session and session.cwd or vim.fn.getcwd(), token:sub(2))
  end
  local range = {
    start = { line = row, character = start },
    ['end'] = { line = row, character = params.position.character },
  }
  local fuzzy = vim.list_contains(vim.opt.completeopt:get(), 'fuzzy')
  for rank, item in ipairs(items) do
    -- Replace the whole token, so `@custom_pl` becomes `@lua/…/custom_plugins/`.
    item.textEdit = { range = range, newText = item.label }
    -- The server already matched. With 'completeopt' fuzzy, filterText is what
    -- was typed: every item gets the same client score, so sortText keeps the
    -- server's order. Without fuzzy the client only takes items that start with
    -- the typed text (else it would insert filterText), so it's left out there
    -- and only the prefix matches stay.
    if fuzzy then
      item.filterText = token
    end
    item.sortText = ('%04d'):format(rank)
  end
  return { isIncomplete = true, items = items }
end

local function cmd(dispatchers)
  local closing = false
  local request_id = 0
  local server = {}

  function server.request(method, params, callback)
    request_id = request_id + 1
    if method == methods.initialize then
      callback(nil, {
        capabilities = {
          -- Columns are bytes, as Neovim counts them.
          positionEncoding = 'utf-8',
          completionProvider = { triggerCharacters = { '@', '/' } },
        },
        serverInfo = { name = 'agent_lsp' },
      })
    elseif method == methods.textDocument_completion then
      local ok, result = pcall(completion, params)
      callback(not ok and { code = -32603, message = tostring(result) } or nil, ok and result or nil)
    elseif method == methods.shutdown then
      callback(nil, nil)
    else
      callback({ code = -32601, message = 'method not found: ' .. method }, nil)
    end
    return true, request_id
  end

  function server.notify(method)
    if method == 'exit' then
      closing = true
      dispatchers.on_exit(0, 15)
    end
  end

  function server.is_closing()
    return closing
  end

  function server.terminate()
    closing = true
  end

  return server
end

--- Attach agent_lsp to a prompt buffer. One client serves every prompt of a
--- folder (vim.lsp.start reuses it by name and root_dir).
function M.start(bufnr, root_dir)
  return vim.lsp.start({ name = 'agent_lsp', cmd = cmd, root_dir = root_dir }, { bufnr = bufnr })
end

return M
