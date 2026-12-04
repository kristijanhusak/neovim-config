-- Chat UI of a session, in a tab:
--   * transcript: the session file (org, see format/), read-only, agent
--     output is appended to it
--   * prompt: small scratch buffer where the user types, in a split below
--     the transcript
-- A tab that shows a chat uses the global statusline ('laststatus' 3), so the
-- two windows share one statusline; other tabs keep the user's 'laststatus'.

local config = require('partials.custom_plugins.agent.config')
local history = require('partials.custom_plugins.agent.history')

local Chat = {}
Chat.__index = Chat

local ns = vim.api.nvim_create_namespace('agent_chat')
local spinner_frames = { '⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏' }

---@param file? string Existing session file (when resuming)
function Chat.new(session, file)
  local self = setmetatable({ session = session, frame = 1, history_index = 0, draft = nil }, Chat)

  if file then
    self.buf = vim.fn.bufadd(file)
    -- The transcript is mostly the agent's text, which could end in a
    -- `vim: set …:` line: no modelines, neither when loading it nor later.
    local modeline = vim.go.modeline
    vim.go.modeline = false
    local ok, err = pcall(vim.fn.bufload, self.buf)
    vim.go.modeline = modeline
    assert(ok, err)
  else
    -- Named and written on the first prompt, see Chat:create_file()
    self.buf = vim.api.nvim_create_buf(true, false)
  end
  vim.bo[self.buf].modeline = false
  vim.bo[self.buf].modifiable = false
  vim.bo[self.buf].swapfile = false
  vim.bo[self.buf].undolevels = -1
  vim.bo[self.buf].bufhidden = 'hide'
  vim.bo[self.buf].filetype = session.format.filetype
  vim.b[self.buf].agent_session = session.key

  self.prompt_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(self.prompt_buf, ('agent://prompt/%d'):format(session.key))
  vim.bo[self.prompt_buf].bufhidden = 'hide'
  vim.bo[self.prompt_buf].filetype = session.format.filetype
  vim.b[self.prompt_buf].agent_session = session.key
  -- `:w` (and every mapping that runs it) sends the prompt, see BufWriteCmd below.
  vim.bo[self.prompt_buf].buftype = 'acwrite'

  self:set_keymaps()
  self:start_prompt_lsp()
  return self
end

--- Start the plugin's agent_lsp (`@files`, `/commands`, see lsp.lua) and the
--- `prompt_lsp` clients in the prompt buffer. vim.lsp.enable() skips buffers
--- with a 'buftype', so they are started here by hand: those whose `filetypes`
--- include the prompt's (org-lsp only in org prompts, where it highlights and
--- conceals the markup), and those without `filetypes`.
function Chat:start_prompt_lsp()
  require('partials.custom_plugins.agent.lsp').start(self.prompt_buf, self.session.cwd)
  local filetype = vim.bo[self.prompt_buf].filetype
  for _, name in ipairs(config.options.prompt_lsp or {}) do
    local lsp_config = vim.lsp.config[name]
    local serves = lsp_config and (not lsp_config.filetypes or vim.tbl_contains(lsp_config.filetypes, filetype))
    if lsp_config and lsp_config.cmd and serves then
      -- A root_dir function is only resolved by vim.lsp.enable(); use the session folder.
      if type(lsp_config.root_dir) ~= 'string' then
        lsp_config = vim.tbl_extend('force', lsp_config, { root_dir = self.session.cwd })
      end
      local ok, err = pcall(vim.lsp.start, lsp_config, { bufnr = self.prompt_buf })
      if not ok then
        vim.notify(('Agent: starting %s in the prompt failed: %s'):format(name, err), vim.log.levels.WARN)
      end
    end
  end
end

-- ---------------------------------------------------------------------------
-- Global statusline in chat tabs
-- ---------------------------------------------------------------------------

--- The user's 'laststatus', kept while a chat tab has it set to 3.
local saved_laststatus = nil

--- Whether the current tab shows a chat: a normal window with a transcript or prompt.
local function is_chat_tab()
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local buf = vim.api.nvim_win_get_buf(win)
    if vim.api.nvim_win_get_config(win).relative == '' and vim.b[buf].agent_session then
      return true
    end
  end
  return false
end

--- 'laststatus' 3 in a chat tab, the user's own value in any other tab.
local function update_laststatus()
  if is_chat_tab() then
    saved_laststatus = saved_laststatus or vim.o.laststatus
    if vim.o.laststatus ~= 3 then
      vim.o.laststatus = 3
    end
  elseif saved_laststatus then
    vim.o.laststatus = saved_laststatus
    saved_laststatus = nil
  end
end

--- The tab of the last TabEnter.
local entered_tab = vim.api.nvim_get_current_tabpage()

local laststatus_group = vim.api.nvim_create_augroup('kris_agent_chat_laststatus', { clear = true })
-- Entering a tab or window, or showing a buffer: right away, so the tab is
-- drawn with the right value.
vim.api.nvim_create_autocmd('TabEnter', {
  group = laststatus_group,
  callback = function()
    entered_tab = vim.api.nvim_get_current_tabpage()
    update_laststatus()
  end,
})
-- Not while switching tabs: Neovim fires WinEnter before it fits the new
-- tab's layout to 'laststatus'. Changing the option then shifts that tab's
-- windows by the global statusline's row, once per switch, until a statusline
-- falls off the screen and Neovim aborts. TabEnter comes once the layout fits.
vim.api.nvim_create_autocmd({ 'WinEnter', 'BufWinEnter' }, {
  group = laststatus_group,
  callback = function()
    if vim.api.nvim_get_current_tabpage() == entered_tab then
      update_laststatus()
    end
  end,
})
-- A window closes or a buffer leaves one: once it is gone.
vim.api.nvim_create_autocmd({ 'WinClosed', 'BufWinLeave' }, {
  group = laststatus_group,
  callback = function()
    vim.schedule(update_laststatus)
  end,
})

-- ---------------------------------------------------------------------------
-- Windows
-- ---------------------------------------------------------------------------

function Chat:is_open()
  return self.win ~= nil and vim.api.nvim_win_is_valid(self.win) and vim.api.nvim_win_get_buf(self.win) == self.buf
end

local function is_valid_win(win)
  return win ~= nil and vim.api.nvim_win_is_valid(win)
end

--- Whether the prompt split is open (and still shows the prompt).
function Chat:prompt_is_open()
  return is_valid_win(self.prompt_win) and vim.api.nvim_win_get_buf(self.prompt_win) == self.prompt_buf
end

--- A window showing a file or a terminal is kept, the chat opens in a new tab instead.
local function should_keep(win)
  local buf = vim.api.nvim_win_get_buf(win)
  if vim.b[buf].agent_session then
    return false
  end
  local buftype = vim.bo[buf].buftype
  return buftype == 'terminal' or (buftype == '' and vim.api.nvim_buf_get_name(buf) ~= '')
end

--- Close the prompt and give the transcript window to another chat.
function Chat:release_window()
  self:close_prompt()
  local win = self:is_open() and self.win or nil
  self.win = nil
  return win
end

--- Pick the window for the transcript: another chat's window, the current
--- window, or a new tab when the current window shows a file.
function Chat:take_window()
  local current_win = vim.api.nvim_get_current_win()
  local current_buf = vim.api.nvim_win_get_buf(current_win)

  local other_key = vim.b[current_buf].agent_session
  if other_key and other_key ~= self.session.key then
    local other = require('partials.custom_plugins.agent.session').get(other_key)
    local win = other and other.chat:release_window()
    if win then
      self.previous_buf = other.chat.previous_buf
      self.created_tab = other.chat.created_tab
      return win
    end
  end

  if should_keep(current_win) then
    vim.cmd.tabnew()
    self.created_tab = true
    self.previous_buf = nil
    return vim.api.nvim_get_current_win()
  end

  self.created_tab = false
  self.previous_buf = current_buf
  return current_win
end

--- Close `win`. The last window can't be closed: it gets an empty buffer.
local function close_win(win)
  if not pcall(vim.api.nvim_win_close, win, true) then
    vim.api.nvim_win_call(win, vim.cmd.enew)
  end
end

--- Close the prompt split (the draft stays in the prompt buffer).
function Chat:close_prompt()
  if self.prompt_group then
    pcall(vim.api.nvim_del_augroup_by_id, self.prompt_group)
    self.prompt_group = nil
  end
  if self:prompt_is_open() then
    close_win(self.prompt_win)
  end
  self.prompt_win = nil
end

--- Open the prompt in a split below the transcript window, and keep track of
--- both: close the prompt when the transcript leaves its window, follow the
--- end of the transcript while the user stays there.
function Chat:open_prompt()
  self.prompt_win = vim.api.nvim_open_win(self.prompt_buf, false, {
    split = 'below',
    win = self.win,
    height = config.options.prompt_height,
  })
  -- `[0]` = local to this buffer in this window, like :setlocal
  local wo = vim.wo[self.prompt_win][0]
  wo.number = false
  wo.relativenumber = false
  wo.signcolumn = 'no'
  wo.wrap = true
  -- Keeps its height when other windows are resized or equalized.
  wo.winfixheight = true

  local group = vim.api.nvim_create_augroup('kris_agent_prompt_win_' .. self.prompt_buf, { clear = true })
  self.prompt_group = group
  -- `:q` in the transcript: close the prompt first, so `:q` closes the tab
  -- (or Neovim) instead of leaving the prompt behind.
  vim.api.nvim_create_autocmd('QuitPre', {
    group = group,
    buffer = self.buf,
    callback = function()
      if vim.api.nvim_get_current_win() == self.win then
        self:close_prompt()
      end
    end,
  })
  -- The transcript window closes, or shows another buffer: take the prompt
  -- away too (once that is done: the layout can't change in these events).
  local function check_transcript()
    vim.schedule(function()
      if self.prompt_group == group and not self:is_open() then
        self:close_prompt()
      end
    end)
  end
  vim.api.nvim_create_autocmd('WinClosed', { group = group, pattern = tostring(self.win), callback = check_transcript })
  vim.api.nvim_create_autocmd('BufWinLeave', { group = group, buffer = self.buf, callback = check_transcript })
  -- The prompt split itself was closed (e.g. `:q` in it): the chat stays,
  -- `i` in the transcript opens the prompt again.
  vim.api.nvim_create_autocmd('WinClosed', {
    group = group,
    pattern = tostring(self.prompt_win),
    callback = function()
      vim.schedule(function()
        if self.prompt_group == group and not self:prompt_is_open() then
          self:close_prompt()
        end
      end)
    end,
  })
  -- Moving away from the end stops following new text, `G` follows again.
  vim.api.nvim_create_autocmd('CursorMoved', {
    group = group,
    buffer = self.buf,
    callback = function()
      if vim.api.nvim_get_current_win() == self.win then
        self:update_follow()
      end
    end,
  })
  -- Scrolling (<C-y>, mouse wheel, also with focus in the prompt) does the same.
  vim.api.nvim_create_autocmd('WinScrolled', {
    group = group,
    pattern = tostring(self.win),
    callback = function()
      self:update_follow()
    end,
  })
end

function Chat:open()
  -- Already visible (possibly in another tab): jump to it.
  if self:is_open() and self:prompt_is_open() then
    vim.api.nvim_set_current_win(self.prompt_win)
    return
  end

  if self:is_open() then
    -- Only the prompt was closed: open it again, in the chat's tab.
    vim.api.nvim_set_current_win(self.win)
  else
    self.win = self:take_window()
    vim.api.nvim_win_set_buf(self.win, self.buf)
    -- `[0]` = local to this buffer in this window, like :setlocal
    local wo = vim.wo[self.win][0]
    wo.wrap = true
    wo.linebreak = true
    wo.number = false
    wo.relativenumber = false
    wo.signcolumn = 'no'
    -- Session file name on top. Local to this buffer in this window, so it
    -- goes away when the window shows another buffer.
    wo.winbar = "%{%v:lua.require'partials.custom_plugins.agent'.winbar()%}"
  end

  self:close_prompt()
  self:open_prompt()
  self:scroll_to_end(self.win)

  vim.api.nvim_tabpage_set_var(vim.api.nvim_win_get_tabpage(self.win), 'agent_session', self.session.key)
  vim.api.nvim_set_current_win(self.prompt_win)
  update_laststatus()
end

--- Hide the chat: close the tab it created, or show the buffer it replaced.
function Chat:close()
  self:close_prompt()
  if self:is_open() then
    local closed = self.created_tab and pcall(vim.api.nvim_win_close, self.win, false)
    if not closed then
      vim.api.nvim_win_call(self.win, function()
        if self.previous_buf and vim.api.nvim_buf_is_valid(self.previous_buf) then
          vim.api.nvim_set_current_buf(self.previous_buf)
        else
          vim.cmd.enew()
        end
      end)
    end
  end
  self.win = nil
  update_laststatus()
end

--- Hide the chat when it is in the current tab, otherwise show it.
function Chat:toggle()
  if self:is_open() and vim.api.nvim_win_get_tabpage(self.win) == vim.api.nvim_get_current_tabpage() then
    self:close()
  else
    self:open()
  end
end

--- Scroll the chat window to the end of the transcript and follow it (on
--- sending a prompt).
function Chat:show_end()
  if self:is_open() then
    self:scroll_to_end(self.win)
  end
end

--- Move to the last line and follow new text from now on, like `tail -f`.
function Chat:scroll_to_end(win)
  self.follow = true
  vim.api.nvim_win_set_cursor(win, { vim.api.nvim_buf_line_count(self.buf), 0 })
end

--- After the user scrolled or moved: follow new text only while the cursor
--- is on the last line.
function Chat:update_follow()
  if self:is_open() then
    self.follow = vim.api.nvim_win_get_cursor(self.win)[1] == vim.api.nvim_buf_line_count(self.buf)
  end
end

--- Keep a following window at the end after a change. Not in visual mode in
--- the transcript: that would move the selection.
function Chat:keep_following()
  if not (self.follow and self:is_open()) then
    return
  end
  if vim.api.nvim_get_current_win() == self.win and vim.fn.mode():match('^[vV\22sS\19]') then
    return
  end
  self:scroll_to_end(self.win)
end

-- ---------------------------------------------------------------------------
-- Transcript
-- ---------------------------------------------------------------------------

function Chat:has_file()
  return vim.api.nvim_buf_get_name(self.buf) ~= ''
end

--- Run `fn` with the transcript temporarily modifiable. The chat window
--- follows new text while it is at the end (see `keep_following`).
function Chat:modify(fn)
  self:flush_text()
  vim.bo[self.buf].modifiable = true
  fn()
  vim.bo[self.buf].modifiable = false
  self:update_spinner()
  self:keep_following()
end

local function last_line_text(buf)
  return vim.api.nvim_buf_get_lines(buf, -2, -1, false)[1] or ''
end

--- The text being streamed into the end of the transcript: the format's
--- converter (org converts the agent's markdown), the raw text of the line
--- not finished yet, and how many buffer lines its conversion takes at the end.
--- `lines = 1`: the empty line Chat:append_block() leaves for streaming.
local function new_stream(self, lines)
  return { converter = self.session.format.converter(), raw = '', lines = lines or 1 }
end

-- Streamed text is written at most this often. Every buffer change costs work
-- (redraw, LSP changes and highlighting), and chunks often come in bursts.
local text_flush_ms = 50

--- Append streamed text at the end of the transcript. Collected and written
--- by Chat:flush_text() shortly after, or before any other change.
function Chat:append_text(text)
  if text == '' then
    return
  end
  self.pending_text = (self.pending_text or '') .. text
  if not self.flush_scheduled then
    self.flush_scheduled = true
    vim.defer_fn(function()
      self.flush_scheduled = false
      if vim.api.nvim_buf_is_valid(self.buf) then
        self:flush_text()
      end
    end, text_flush_ms)
  end
end

--- Write the collected streamed text to the transcript.
function Chat:flush_text()
  local text = self.pending_text
  if not text then
    return
  end
  self.pending_text = nil
  -- Without a stream (no block appended since the file was loaded), start on
  -- a new line unless the last one is empty.
  self.stream = self.stream or new_stream(self, last_line_text(self.buf) == '' and 1 or 0)
  local stream = self.stream
  -- Finished lines are converted once; the unfinished one is redone each time.
  local parts = vim.split(stream.raw .. text, '\n', { plain = true })
  stream.raw = table.remove(parts)
  local lines = {}
  for _, line in ipairs(parts) do
    vim.list_extend(lines, stream.converter:line(line))
  end
  local preview = stream.converter:preview(stream.raw)
  vim.list_extend(lines, preview)
  local replace = stream.lines
  stream.lines = #preview
  self:modify(function()
    vim.api.nvim_buf_set_lines(self.buf, -1 - replace, -1, false, lines)
  end)
end

--- End the streamed text: convert its last line for good and close what it
--- left open (org code blocks, quotes). Called before a new block and at the
--- end of a turn.
function Chat:finish_stream()
  self:flush_text()
  local stream = self.stream
  self.stream = nil
  if not stream then
    return
  end
  local lines = stream.converter:line(stream.raw)
  vim.list_extend(lines, stream.converter:finish())
  if stream.lines == 1 and #lines == 1 and lines[1] == last_line_text(self.buf) then
    return
  end
  self:modify(function()
    vim.api.nvim_buf_set_lines(self.buf, -1 - stream.lines, -1, false, lines)
  end)
end

--- Add `text` as its own paragraph, or just start a new paragraph when nil.
--- Afterwards the transcript ends with a blank line followed by an empty
--- line that streamed text is written into.
function Chat:append_block(text)
  self:finish_stream()
  self:modify(function()
    -- Ignore trailing empty lines, they are replaced below.
    local count = vim.api.nvim_buf_line_count(self.buf)
    while count > 0 and vim.api.nvim_buf_get_lines(self.buf, count - 1, count, false)[1] == '' do
      count = count - 1
    end
    local lines = {}
    if count > 0 then
      table.insert(lines, '')
    end
    if text then
      vim.list_extend(lines, vim.split(text, '\n', { plain = true }))
      table.insert(lines, '')
    end
    table.insert(lines, '')
    vim.api.nvim_buf_set_lines(self.buf, count, -1, false, lines)
  end)
  self.stream = new_stream(self)
end

--- Last line of the file header (frontmatter / `#+keyword:` lines), or 0.
function Chat:frontmatter_end()
  return self.session.format.metadata_end(vim.api.nvim_buf_get_lines(self.buf, 0, 50, false))
end

--- Line of the plan header when the plan is at its place after the frontmatter.
function Chat:top_plan_line()
  local line = self:frontmatter_end() + 2
  local text = vim.api.nvim_buf_get_lines(self.buf, line - 1, line, false)[1]
  return self.session.format.plan_header(text) and line or nil
end

--- Put the plan block (`lines`) right after the frontmatter, replacing the plan
--- that is already there. The block is followed by a blank line.
---@return integer line Line of the plan header
function Chat:set_top_plan(lines)
  local existing = self:top_plan_line()
  local fm_end = self:frontmatter_end()
  self:modify(function()
    if existing then
      local rest = vim.api.nvim_buf_get_lines(self.buf, existing - 1, -1, false)
      local count = self.session.format.plan_length(rest)
      vim.api.nvim_buf_set_lines(self.buf, existing - 1, existing - 1 + count, false, lines)
    else
      local insert = vim.list_extend({ '' }, lines)
      local next_line = vim.api.nvim_buf_get_lines(self.buf, fm_end, fm_end + 1, false)[1]
      if next_line and next_line ~= '' then
        table.insert(insert, '')
      end
      vim.api.nvim_buf_set_lines(self.buf, fm_end, fm_end, false, insert)
    end
  end)
  return fm_end + 2
end

--- Show the session's plan (at the top, after the frontmatter) at the top of
--- the transcript window.
---@return boolean found
function Chat:jump_to_plan()
  local line = self:top_plan_line()
  if not line then
    return false
  end
  self:open()
  vim.api.nvim_set_current_win(self.win)
  vim.api.nvim_win_set_cursor(self.win, { line, 0 })
  vim.cmd('normal! zt')
  return true
end

local function slugify(text)
  return (text:lower():gsub('[^%w]+', '-'):gsub('^-+', ''):sub(1, 40):gsub('-+$', ''))
end

--- LSP clients don't follow a buffer rename: attach them again (org-lsp in
--- org transcripts) for the new file name.
local function reattach_lsp(buf)
  for _, client in ipairs(vim.lsp.get_clients({ bufnr = buf })) do
    vim.lsp.buf_detach_client(buf, client.id)
  end
  pcall(vim.api.nvim_exec_autocmds, 'FileType', { group = 'nvim.lsp.enable', buffer = buf, modeline = false })
end

--- One line, no surrounding or repeated whitespace: a header value.
local function clean_title(text)
  return vim.trim((text or ''):gsub('%s+', ' '))
end

--- A title made from the first prompt when none was given: its first
--- non-empty line, at most 60 characters.
local function title_from_prompt(prompt)
  local line = prompt:match('[^\n]*%S[^\n]*') or ''
  local title = clean_title(line)
  if vim.fn.strchars(title) > 60 then
    title = vim.trim(vim.fn.strcharpart(title, 0, 60)) .. '…'
  end
  return title
end

--- The session's human-readable name (`title` in the file header), nil when
--- the file has none (older sessions) or doesn't exist yet.
function Chat:title()
  if not self:has_file() then
    return self.pending_title
  end
  local fields = self.session.format.metadata_read(vim.api.nvim_buf_get_lines(self.buf, 0, 50, false))
  local title = fields and fields.title
  return (title and title ~= '') and title or nil
end

--- Set one field of the file header.
function Chat:set_metadata(key, value)
  local fm_end = self:frontmatter_end()
  local header = vim.api.nvim_buf_get_lines(self.buf, 0, fm_end, false)
  self:modify(function()
    vim.api.nvim_buf_set_lines(self.buf, 0, fm_end, false, self.session.format.metadata_set(header, key, value))
  end)
end

--- Name the file and write its header on the first prompt. The title is the
--- one given when the session started (or by :Agent rename before the first
--- prompt), else it is made from the prompt; the file name follows it.
function Chat:create_file(first_prompt, frontmatter)
  local fmt = self.session.format
  local title = self.pending_title or title_from_prompt(first_prompt)
  self.pending_title = nil
  local slug = slugify(title)
  local name = ('%s-%s.%s'):format(os.date('%Y-%m-%d-%H%M'), slug ~= '' and slug or 'session', fmt.ext)
  local dir = config.session_dir(self.session.profile_name)
  vim.fn.mkdir(dir, 'p')
  vim.api.nvim_buf_set_name(self.buf, vim.fs.joinpath(dir, name))

  local fields = vim.list_slice(frontmatter, 1, #frontmatter)
  if title ~= '' then
    table.insert(fields, 1, { 'title', title })
  end
  self.stream = nil
  self:modify(function()
    vim.api.nvim_buf_set_lines(self.buf, 0, -1, false, fmt.metadata_lines(fields))
  end)
  self:save()
  reattach_lsp(self.buf)
end

--- Give the session a new title: it goes into the file header and the file
--- name follows. The `YYYY-MM-DD-HHMM-` prefix is kept (resume sorts by it);
--- only the part after it changes. Before the first prompt the title is
--- remembered and used by create_file().
---@return boolean ok, string? message
function Chat:rename(text)
  local title = clean_title((vim.trim(text):gsub('%.md$', ''):gsub('%.org$', '')))
  local slug = slugify(title)
  if slug == '' then
    return false, 'empty name'
  end
  if not self:has_file() then
    self.pending_title = title
    return true, ('the session will be named "%s" on the first prompt'):format(title)
  end
  local old = vim.api.nvim_buf_get_name(self.buf)
  local prefix = vim.fs.basename(old):match('^(%d%d%d%d%-%d%d%-%d%d%-%d%d%d%d)%-') or os.date('%Y-%m-%d-%H%M')
  local ext = old:match('%.(%w+)$') or self.session.format.ext
  local new = vim.fs.joinpath(vim.fs.dirname(old), ('%s-%s.%s'):format(prefix, slug, ext))
  if new ~= old and vim.uv.fs_stat(new) then
    return false, 'file already exists: ' .. vim.fs.basename(new)
  end
  self:set_metadata('title', title)
  self:save()
  if new == old then
    return true, ('renamed to "%s"'):format(title)
  end
  local ok, err = vim.uv.fs_rename(old, new)
  if not ok then
    return false, err
  end
  vim.api.nvim_buf_set_name(self.buf, new)
  -- Renaming a buffer leaves an unlisted buffer with the old name behind.
  local stale = vim.fn.bufnr(old)
  if stale ~= -1 and stale ~= self.buf then
    pcall(vim.api.nvim_buf_delete, stale, { force = true })
  end
  self:save()
  reattach_lsp(self.buf)
  return true, ('renamed to "%s" (%s)'):format(title, vim.fs.basename(new))
end

function Chat:save()
  self:flush_text()
  if not self:has_file() then
    return
  end
  vim.api.nvim_buf_call(self.buf, function()
    vim.cmd('silent noautocmd keepalt write!')
  end)
end

--- Number of prompts in the transcript.
function Chat:count_turns()
  local count = 0
  for _, line in ipairs(vim.api.nvim_buf_get_lines(self.buf, 0, -1, false)) do
    if line:match(self.session.format.turn_pattern) then
      count = count + 1
    end
  end
  return count
end

-- ---------------------------------------------------------------------------
-- Spinner (shown at the end of the transcript while the agent works)
-- ---------------------------------------------------------------------------

function Chat:spinner_icon()
  return spinner_frames[self.frame]
end

function Chat:update_spinner()
  vim.api.nvim_buf_clear_namespace(self.buf, ns, 0, -1)
  local text = self.session:activity()
  if not text then
    return
  end
  local last = vim.api.nvim_buf_line_count(self.buf) - 1
  vim.api.nvim_buf_set_extmark(self.buf, ns, last, 0, {
    virt_text = { { ('%s %s'):format(self:spinner_icon(), text), 'Comment' } },
    virt_text_pos = 'eol',
  })
end

function Chat:start_spinner()
  if self.timer then
    return
  end
  self.timer = vim.uv.new_timer()
  self.timer:start(
    0,
    120,
    vim.schedule_wrap(function()
      self.frame = self.frame % #spinner_frames + 1
      self:update_spinner()
      vim.api.nvim__redraw({ statusline = true })
    end)
  )
end

function Chat:stop_spinner()
  if self.timer then
    self.timer:stop()
    self.timer:close()
    self.timer = nil
  end
  self:update_spinner()
end

-- ---------------------------------------------------------------------------
-- Prompt
-- ---------------------------------------------------------------------------

function Chat:get_prompt()
  return table.concat(vim.api.nvim_buf_get_lines(self.prompt_buf, 0, -1, false), '\n')
end

function Chat:set_prompt(text)
  local lines = vim.split(text, '\n', { plain = true })
  vim.api.nvim_buf_set_lines(self.prompt_buf, 0, -1, false, lines)
  if self.prompt_win and vim.api.nvim_win_is_valid(self.prompt_win) then
    vim.api.nvim_win_set_cursor(self.prompt_win, { #lines, #lines[#lines] })
  end
end

--- Returns the prompt text and clears the prompt.
function Chat:take_prompt()
  local text = vim.trim(self:get_prompt())
  vim.api.nvim_buf_set_lines(self.prompt_buf, 0, -1, false, {})
  self.history_index = 0
  self.draft = nil
  return text
end

--- Move through the prompt history. delta = 1 goes back in time, -1 forward.
function Chat:history_step(delta)
  local items = history.list()
  local index = math.max(0, math.min(#items, self.history_index + delta))
  if index == self.history_index then
    return
  end
  if self.history_index == 0 then
    self.draft = self:get_prompt()
  end
  self.history_index = index
  self:set_prompt(index == 0 and (self.draft or '') or items[index])
end

function Chat:set_keymaps()
  local function map(buf, modes, lhs, fn, opts)
    vim.keymap.set(modes, lhs, fn, vim.tbl_extend('force', { buffer = buf }, opts or {}))
  end
  local function send()
    vim.cmd.stopinsert()
    self.session:send(self:take_prompt())
  end
  local function cancel()
    self.session:cancel()
  end
  local function history(delta)
    return function()
      self:history_step(delta)
    end
  end
  -- In insert mode a history key still navigates the completion menu when it is open.
  local function history_insert(lhs, delta)
    return function()
      if vim.fn.pumvisible() == 1 then
        return vim.keycode(lhs)
      end
      vim.schedule(function()
        self:history_step(delta)
      end)
      return ''
    end
  end
  local function bind(buf, group, action, fn, insert_fn)
    config.each_key(group, action, function(mode, lhs)
      if mode == 'i' and insert_fn then
        map(buf, mode, lhs, insert_fn(lhs), { expr = true })
      else
        map(buf, mode, lhs, fn)
      end
    end)
  end

  local prompt = self.prompt_buf
  local group = vim.api.nvim_create_augroup('kris_agent_prompt_' .. prompt, { clear = true })
  vim.api.nvim_create_autocmd('BufWriteCmd', {
    group = group,
    buffer = prompt,
    callback = function()
      vim.bo[prompt].modified = false
      send()
    end,
  })
  -- Never count as modified, so an unsent draft doesn't block :q or :qa.
  vim.api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI', 'BufLeave' }, {
    group = group,
    buffer = prompt,
    callback = function()
      vim.bo[prompt].modified = false
    end,
  })
  bind(prompt, 'prompt', 'send', send)
  bind(prompt, 'prompt', 'cancel', cancel)
  bind(prompt, 'prompt', 'history_prev', history(1), function(lhs)
    return history_insert(lhs, 1)
  end)
  bind(prompt, 'prompt', 'history_next', history(-1), function(lhs)
    return history_insert(lhs, -1)
  end)

  bind(prompt, 'prompt', 'focus_transcript', function()
    if self:is_open() then
      vim.api.nvim_set_current_win(self.win)
    end
  end)

  local transcript = self.buf
  bind(transcript, 'transcript', 'cancel', cancel)
  bind(transcript, 'transcript', 'close', function()
    self:close()
  end)
  bind(transcript, 'transcript', 'focus_prompt', function()
    self:open()
    vim.cmd.startinsert({ bang = true })
  end)
  -- Chat:open() focuses the prompt (and opens it again if it was closed).
  bind(transcript, 'transcript', 'goto_prompt', function()
    self:open()
  end)
end

return Chat
