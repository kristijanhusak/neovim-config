-- Chat UI of a session:
--   * transcript: the session file (markdown or org, see format/), read-only,
--     agent output is appended to it
--   * prompt: small scratch buffer where the user types, in a float pinned to
--     the bottom of the transcript window (so the chat looks like one window)

local config = require('partials.custom_plugins.agent.config')
local history = require('partials.custom_plugins.agent.history')

local Chat = {}
Chat.__index = Chat

local ns = vim.api.nvim_create_namespace('agent_chat')
-- Blank virtual lines after the transcript, as tall as the prompt float, so the
-- last lines can be scrolled above the float instead of hiding behind it.
local pad_ns = vim.api.nvim_create_namespace('agent_chat_padding')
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
  if session.format.highlight then
    session.format.highlight(self.buf)
  end
  vim.b[self.buf].agent_session = session.key

  self.prompt_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(self.prompt_buf, ('agent://prompt/%d'):format(session.key))
  vim.bo[self.prompt_buf].bufhidden = 'hide'
  vim.bo[self.prompt_buf].filetype = session.format.filetype
  vim.b[self.prompt_buf].agent_session = session.key
  -- `:w` (and every mapping that runs it) sends the prompt, see BufWriteCmd below.
  vim.bo[self.prompt_buf].buftype = 'acwrite'
  if session.format.highlight then
    session.format.highlight(self.prompt_buf)
  end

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
-- Windows
-- ---------------------------------------------------------------------------

function Chat:is_open()
  return self.win ~= nil and vim.api.nvim_win_is_valid(self.win) and vim.api.nvim_win_get_buf(self.win) == self.buf
end

local function is_valid_win(win)
  return win ~= nil and vim.api.nvim_win_is_valid(win)
end

-- ---------------------------------------------------------------------------
-- Float layout (config `layout = 'float'`): one float shared by all sessions.
-- It shows one transcript at a time; opening another chat swaps its buffer.
-- ---------------------------------------------------------------------------

---@type integer?
local float_win = nil

local function float_layout()
  return config.options.layout == 'float'
end

local function float_valid()
  return is_valid_win(float_win)
end

--- Session whose transcript the float shows, nil when none.
local function float_session()
  if not float_valid() then
    return nil
  end
  local key = vim.b[vim.api.nvim_win_get_buf(float_win)].agent_session
  return key and require('partials.custom_plugins.agent.session').get(key)
end

local function float_title(buf)
  local name = vim.fs.basename(vim.api.nvim_buf_get_name(buf))
  return ' ' .. (name ~= '' and name or 'new session') .. ' '
end

--- Centered, `float.chat` of the editor. The size given to nvim_open_win()
--- leaves out the border (2) and the statusline (1).
local function float_config(buf)
  local size = config.options.float.chat
  local columns, lines = vim.o.columns, vim.o.lines - vim.o.cmdheight
  local width = math.max(20, math.floor(columns * size.width) - 2)
  local height = math.max(5, math.floor(lines * size.height) - 3)
  return {
    relative = 'editor',
    width = width,
    height = height,
    row = math.floor((lines - height - 3) / 2),
    col = math.floor((columns - width - 2) / 2),
    border = 'rounded',
    title = float_title(buf),
    title_pos = 'center',
    -- Below the prompt float (40) and question floats (50).
    zindex = 30,
  }
end

--- Statusline of the float: the user's own when set, otherwise the plugin's.
local function float_statusline()
  if vim.go.statusline ~= '' then
    return vim.go.statusline
  end
  return "%{%v:lua.require'partials.custom_plugins.agent'.statusline()%}"
end

--- Hide the float, whichever session it shows.
local function close_float()
  local shown = float_session()
  if shown then
    shown.chat:close()
  elseif float_valid() then
    local win = float_win
    float_win = nil
    pcall(vim.api.nvim_win_close, win, true)
  end
  float_win = nil
end

--- Hide the float when it covers `win` (a window the agent opens something in).
function Chat.hide_float_over(win)
  if float_valid() and vim.api.nvim_win_get_tabpage(float_win) == vim.api.nvim_win_get_tabpage(win) then
    close_float()
  end
end

local float_group = vim.api.nvim_create_augroup('kris_agent_chat_float', { clear = true })

-- A file opened in the float (:edit, gf...) goes to a normal window instead.
vim.api.nvim_create_autocmd('BufWinEnter', {
  group = float_group,
  callback = function(event)
    if vim.api.nvim_get_current_win() ~= float_win or vim.b[event.buf].agent_session then
      return
    end
    vim.schedule(function()
      if not (float_valid() and vim.api.nvim_win_get_buf(float_win) == event.buf) then
        return
      end
      local cursor = vim.api.nvim_win_get_cursor(float_win)
      close_float()
      -- Closing the float focuses a normal window; if not, the first one of the tab.
      local win = vim.api.nvim_get_current_win()
      if vim.api.nvim_win_get_config(win).relative ~= '' then
        win = vim.fn.win_getid(1)
        vim.api.nvim_set_current_win(win)
      end
      vim.api.nvim_win_set_buf(win, event.buf)
      pcall(vim.api.nvim_win_set_cursor, win, cursor)
    end)
  end,
})

vim.api.nvim_create_autocmd('VimResized', {
  group = float_group,
  callback = function()
    if float_valid() then
      vim.api.nvim_win_set_config(float_win, float_config(vim.api.nvim_win_get_buf(float_win)))
      local shown = float_session()
      if shown then
        shown.chat:place_prompt()
      end
    end
  end,
})

-- A new session file, or a renamed one: update the title.
vim.api.nvim_create_autocmd('BufFilePost', {
  group = float_group,
  callback = function(event)
    if float_valid() and vim.api.nvim_win_get_buf(float_win) == event.buf then
      vim.api.nvim_win_set_config(float_win, { title = float_title(event.buf), title_pos = 'center' })
    end
  end,
})

--- The float for this chat: reuse it (taking it from the chat it shows), or open it.
function Chat:take_float()
  local shown = float_session()
  if shown and shown ~= self.session then
    shown.chat:release_window()
  end
  if float_valid() then
    vim.api.nvim_win_set_config(float_win, { title = float_title(self.buf), title_pos = 'center' })
    return float_win
  end
  float_win = vim.api.nvim_open_win(self.buf, false, float_config(self.buf))
  vim.wo[float_win].winhighlight = 'NormalFloat:Normal'
  return float_win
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
  if float_layout() then
    return self:take_float()
  end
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

--- Rows of the window's text area. nvim_win_get_height() counts the winbar
--- row too; getwininfo() reports it separately.
local function text_height(win)
  return vim.fn.getwininfo(win)[1].height
end

--- Float config of the prompt: the bottom rows of the transcript window, full width.
--- `relative = 'win'` rows count from the top of the text area (below the winbar).
function Chat:prompt_float_config()
  local height = config.options.prompt_height
  return {
    relative = 'win',
    win = self.win,
    anchor = 'SW',
    row = text_height(self.win),
    col = 0,
    width = vim.api.nvim_win_get_width(self.win),
    height = height,
    -- Only a line on top, to separate it from the transcript.
    border = { '', '─', '', '', '', '', '', '' },
    -- Below question floats (zindex 50).
    zindex = 40,
  }
end

--- Rows the prompt float covers at the bottom of the transcript window.
local function prompt_rows()
  return config.options.prompt_height + 1
end

--- Cap 'scrolloff' of the transcript window (window-local, this buffer only) so
--- the last line can stay right above the prompt float. With a larger value,
--- Neovim would scroll back and hide the last lines under the float whenever
--- fewer rows than 'scrolloff' are visible above it (small windows).
function Chat:fit_scrolloff()
  if not self:is_open() then
    return
  end
  local above = text_height(self.win) - prompt_rows()
  local wanted = is_valid_win(self.prompt_win) and math.min(vim.go.scrolloff, above - 1, prompt_rows())
    or vim.go.scrolloff
  vim.wo[self.win][0].scrolloff = math.max(0, wanted)
end

--- Keep blank virtual lines after the last line while the prompt float is open.
function Chat:update_padding()
  vim.api.nvim_buf_clear_namespace(self.buf, pad_ns, 0, -1)
  if not is_valid_win(self.prompt_win) then
    return
  end
  local lines = {}
  for _ = 1, prompt_rows() do
    table.insert(lines, { { '', '' } })
  end
  local last = vim.api.nvim_buf_line_count(self.buf) - 1
  vim.api.nvim_buf_set_extmark(self.buf, pad_ns, last, 0, { virt_lines = lines })
end

--- Fit the prompt float to the transcript window again (after a resize).
function Chat:place_prompt()
  if self:is_open() and is_valid_win(self.prompt_win) then
    vim.api.nvim_win_set_config(self.prompt_win, self:prompt_float_config())
    self:fit_scrolloff()
    -- Before WinScrolled sees the new size, so it doesn't stop following.
    self:keep_following()
  end
end

--- Close the prompt float (the draft stays in the prompt buffer).
function Chat:close_prompt()
  if is_valid_win(self.prompt_win) then
    pcall(vim.api.nvim_win_close, self.prompt_win, true)
  end
  self.prompt_win = nil
  if self.float_group then
    pcall(vim.api.nvim_del_augroup_by_id, self.float_group)
    self.float_group = nil
  end
  self:update_padding()
  self:fit_scrolloff()
end

--- Open the prompt float over the bottom of the transcript window, and keep it
--- there: follow resizes, close it when the transcript leaves the window.
function Chat:open_prompt()
  self.prompt_win = vim.api.nvim_open_win(self.prompt_buf, false, self:prompt_float_config())
  local wo = vim.wo[self.prompt_win][0]
  wo.number = false
  wo.relativenumber = false
  wo.signcolumn = 'no'
  wo.wrap = true
  wo.winhighlight = 'NormalFloat:Normal,FloatBorder:WinSeparator'
  self:update_padding()
  self:fit_scrolloff()

  local group = vim.api.nvim_create_augroup('kris_agent_float_' .. self.prompt_buf, { clear = true })
  self.float_group = group
  vim.api.nvim_create_autocmd({ 'WinResized', 'VimResized' }, {
    group = group,
    callback = function()
      self:place_prompt()
    end,
  })
  -- The transcript window closes, or shows another buffer: take the prompt away too.
  vim.api.nvim_create_autocmd('WinClosed', {
    group = group,
    pattern = tostring(self.win),
    callback = function()
      self:close_prompt()
    end,
  })
  vim.api.nvim_create_autocmd({ 'BufWinLeave', 'QuitPre' }, {
    group = group,
    buffer = self.buf,
    callback = function()
      self:close_prompt()
    end,
  })
  -- The transcript's statusline counts the prompt's focus as its own (see
  -- statusline.lua), but a window switch only redraws the statuslines of the
  -- window left and the window entered. Coming from (or going to) a window
  -- other than the transcript, redraw it by hand.
  vim.api.nvim_create_autocmd({ 'WinEnter', 'WinLeave' }, {
    group = group,
    buffer = self.prompt_buf,
    callback = function()
      -- After the switch: on WinLeave the new window isn't current yet.
      vim.schedule(function()
        if self:is_open() then
          vim.api.nvim__redraw({ win = self.win, statusline = true })
        end
      end)
    end,
  })
  -- A motion (G, j, a search...) that puts the cursor under the float scrolls it
  -- into view. Moving away from the end stops following new text, `G` follows again.
  vim.api.nvim_create_autocmd('CursorMoved', {
    group = group,
    buffer = self.buf,
    callback = function()
      if vim.api.nvim_get_current_win() == self.win and is_valid_win(self.prompt_win) then
        self:reveal_line(vim.api.nvim_win_get_cursor(self.win)[1])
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
      if not self.follow and self:is_open() then
        self:cursor_above_prompt()
      end
    end,
  })
  -- The prompt float itself was closed (e.g. :q in it).
  vim.api.nvim_create_autocmd('WinClosed', {
    group = group,
    pattern = tostring(self.prompt_win),
    callback = function()
      vim.schedule(function()
        if self.prompt_win and not is_valid_win(self.prompt_win) then
          self:close_prompt()
        end
      end)
    end,
  })
end

function Chat:open()
  -- The float belongs to one tab: from another tab, close it and open it here.
  if float_valid() and vim.api.nvim_win_get_tabpage(float_win) ~= vim.api.nvim_get_current_tabpage() then
    close_float()
  end

  -- Already visible (possibly in another tab): jump to it.
  if self:is_open() and is_valid_win(self.prompt_win) then
    vim.api.nvim_set_current_win(self.prompt_win)
    return
  end

  if not self:is_open() then
    self.win = self:take_window()
    vim.api.nvim_win_set_buf(self.win, self.buf)
    -- `[0]` = local to this buffer in this window, like :setlocal
    local wo = vim.wo[self.win][0]
    wo.wrap = true
    wo.linebreak = true
    wo.number = false
    wo.relativenumber = false
    wo.signcolumn = 'no'
    if self.win == float_win then
      -- The file name is the float's title. A float has no statusline unless
      -- its local value is set.
      wo.winbar = ''
      wo.statusline = float_statusline()
    else
      -- Session file name on top. Window-local for this buffer only (like :setlocal),
      -- so it goes away when the window shows another buffer.
      wo.winbar = "%{%v:lua.require'partials.custom_plugins.agent'.winbar()%}"
      -- Drop a local value left from the float (the global one applies).
      wo.statusline = ''
    end
    self:scroll_to_end(self.win)
  end

  self:open_prompt()
  self:scroll_to_end(self.win)

  vim.api.nvim_tabpage_set_var(vim.api.nvim_win_get_tabpage(self.win), 'agent_session', self.session.key)
  vim.api.nvim_set_current_win(self.prompt_win)
end

--- Hide the chat: close the tab it created, or show the buffer it replaced.
function Chat:close()
  self:close_prompt()
  if self:is_open() and self.win == float_win then
    float_win = nil
    pcall(vim.api.nvim_win_close, self.win, true)
  elseif self:is_open() then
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
end

--- Hide the chat when it is in the current tab, otherwise show it. The float
--- stays open while focus is in another window: from there, focus it instead.
function Chat:toggle()
  local in_this_tab = self:is_open() and vim.api.nvim_win_get_tabpage(self.win) == vim.api.nvim_get_current_tabpage()
  local current = vim.api.nvim_get_current_win()
  if in_this_tab and self.win == float_win and current ~= self.win and current ~= self.prompt_win then
    self:open()
  elseif in_this_tab then
    self:close()
  else
    self:open()
  end
end

--- Lowest top line that shows line `line` above the prompt float.
local function topline_for(win, line)
  -- text_height counts virtual lines below a line as part of the next line, so
  -- the padding is never included here: aim for the rows above the float.
  local rows = text_height(win) - prompt_rows()
  -- First top line whose rows down to `line` (wrapped lines included) fit.
  -- Every line takes at least one row, so it is at most `rows` lines up. Keep
  -- the search that close: text height of far rows is costly (with
  -- 'conceallevel' and 'wrap', treesitter parses every row it is asked about).
  local low, high = math.max(0, line - rows), line - 1
  while low < high do
    local mid = math.floor((low + high) / 2)
    if vim.api.nvim_win_text_height(win, { start_row = mid, end_row = line - 1 }).all <= rows then
      high = mid
    else
      low = mid + 1
    end
  end
  return low + 1
end

--- Scroll the transcript window so line `line` is above the prompt float.
--- For the last line, the padding (blank virtual lines) fills the rows under it.
function Chat:reveal_line(line)
  local topline = topline_for(self.win, line)
  vim.api.nvim_win_call(self.win, function()
    if vim.fn.winsaveview().topline < topline then
      vim.fn.winrestview({ topline = topline })
    end
  end)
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
  local last = vim.api.nvim_buf_line_count(self.buf)
  vim.api.nvim_win_set_cursor(win, { last, 0 })
  if win == self.win and self:is_open() and is_valid_win(self.prompt_win) then
    self:reveal_line(last)
  end
end

--- Is the transcript window at the end: cursor on the last line, and that
--- line above the prompt float?
function Chat:at_end()
  local last = vim.api.nvim_buf_line_count(self.buf)
  if vim.api.nvim_win_get_cursor(self.win)[1] ~= last then
    return false
  end
  if not is_valid_win(self.prompt_win) then
    return true
  end
  return vim.fn.line('w0', self.win) >= topline_for(self.win, last)
end

--- After the user scrolled or moved: follow new text only while at the end.
function Chat:update_follow()
  if self:is_open() then
    self.follow = self:at_end()
  end
end

--- Neovim counts the rows under the prompt float as visible, so scrolling up a
--- little leaves the cursor there, and the next change would scroll it back
--- into view (CursorMoved). Move it to the last line above the float instead,
--- like Neovim does with a cursor that left the window.
function Chat:cursor_above_prompt()
  local win = self.win
  local top = vim.fn.line('w0', win)
  local rows = text_height(win) - prompt_rows()
  local fit = vim.api.nvim_win_text_height(win, { start_row = top - 1, max_height = rows }).end_row + 1
  if vim.api.nvim_win_text_height(win, { start_row = top - 1, end_row = fit - 1 }).all > rows then
    fit = fit - 1 -- only partly above the float
  end
  if vim.api.nvim_win_get_cursor(win)[1] > math.max(fit, top) then
    vim.api.nvim_win_set_cursor(win, { math.max(fit, top), 0 })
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
  self:update_padding()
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

-- Streamed text is written at most this often. Every buffer change costs a
-- treesitter reparse (and conceal), and chunks often come in bursts.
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
  -- Chat:open() focuses the prompt float (and opens it again if it was closed).
  bind(transcript, 'transcript', 'goto_prompt', function()
    self:open()
  end)
end

return Chat
