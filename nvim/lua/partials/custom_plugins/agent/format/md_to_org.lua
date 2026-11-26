-- Streaming markdown -> org conversion of the agent's text (it always writes
-- markdown). Works line by line: `:line(l)` converts a finished line and keeps
-- the state that spans lines (code blocks, quotes); `:preview(l)` converts the
-- line still being streamed without changing that state, so it can be redone
-- as more text arrives; `:finish()` closes open blocks.
--
--   # Title           -> ** Title (one level deeper: under the turn heading)
--   ```lua ... ```    -> #+begin_src lua ... #+end_src (#+begin_example without a language)
--   > quote           -> #+begin_quote ... #+end_quote
--   * item / + item   -> - item (a `* ` line is a heading in org)
--   | a | b |         -> aligned org table, |---+---| rule (see format/table.lua)
--   ---               -> -----
--   **b** __b__       -> *b*
--   *i* _i_           -> /i/
--   ~~s~~             -> +s+
--   `code`            -> ~code~ (=code= when it has a ~)
--   [t](u) ![a](u) <u> -> [[u][t]] [[u]] [[u]]

local tables = require('partials.custom_plugins.agent.format.table')

local M = {}

local Converter = {}
Converter.__index = Converter

function M.new()
  -- `table`: rows of the table being received, `{ prefix, rows }`.
  return setmetatable({ fence = nil, fence_end = nil, quote = false, table = nil }, Converter)
end

-- ---------------------------------------------------------------------------
-- Inline markup
-- ---------------------------------------------------------------------------

--- `*`/`_` emphasis only between non-word characters, so `2*3*4` and
--- `snake_case_name` are left alone.
local function emphasis(text, char, open, close)
  local pattern = ('()%%%s([^%%s%%%s][^%%%s]-)%%%s()'):format(char, char, char, char)
  return (
    text:gsub(pattern, function(from, inner, to)
      local before, after = text:sub(from - 1, from - 1), text:sub(to, to)
      if before:match('[%w]') or after:match('[%w]') or inner:match('%s$') then
        return nil
      end
      return open .. inner .. close
    end)
  )
end

local function inline(text)
  -- Code, links and URLs are converted first and hidden behind placeholders,
  -- so emphasis rules don't touch them.
  local saved = {}
  local function save(value)
    table.insert(saved, value)
    return '\1' .. #saved .. '\1'
  end
  text = text:gsub('(`+)(.-)%1', function(_, code)
    code = code:match('^ (.-) $') or code
    if code == '' then
      return nil
    end
    return save(code:find('~', 1, true) and ('=%s='):format(code) or ('~%s~'):format(code))
  end)
  text = text:gsub('!%[([^%]]*)%]%(([^%)%s]+)[^%)]*%)', function(_, url)
    return save(('[[%s]]'):format(url))
  end)
  text = text:gsub('%[([^%]]+)%]%(([^%)%s]+)[^%)]*%)', function(label, url)
    return save(('[[%s][%s]]'):format(url, label))
  end)
  text = text:gsub('<(https?://[^>%s]+)>', function(url)
    return save(('[[%s]]'):format(url))
  end)
  text = text:gsub('https?://[%w%-%._~:/%?#@!%$&%%%+,;=]+', save)
  -- Bold becomes \2...\2 until italics are done, so its `*` isn't taken for one.
  text = text:gsub('%*%*(.-)%*%*', '\2%1\2')
  text = text:gsub('%f[%w_]__([^_].-)__%f[^%w_]', '\2%1\2')
  text = text:gsub('~~(.-)~~', '+%1+')
  text = emphasis(text, '*', '/', '/')
  text = emphasis(text, '_', '/', '/')
  text = text:gsub('\2', '*')
  return (text:gsub('\1(%d+)\1', function(index)
    return saved[tonumber(index)]
  end))
end

-- ---------------------------------------------------------------------------
-- Lines
-- ---------------------------------------------------------------------------

local function block_line(line)
  local hashes, title = line:match('^(#+)%s+(.-)%s*$')
  if hashes then
    return ('*'):rep(#hashes + 1) .. ' ' .. inline((title:gsub('%s+#+$', '')))
  end
  local rule = line:match('^%s*([%-%*_])') and line:gsub('%s', '')
  if rule and #rule >= 3 and rule == rule:sub(1, 1):rep(#rule) then
    return '-----'
  end
  local indent, rest = line:match('^(%s*)[%*%+]%s+(.*)$')
  if indent then
    return indent .. '- ' .. inline(rest)
  end
  return inline(line)
end

--- In a source block, lines that look like org syntax get a comma in front.
local function escape_code(line)
  if line:match('^%s*,*%*') or line:match('^%s*,*#%+') then
    return (line:gsub('^(%s*)', '%1,', 1))
  end
  return line
end

--- A cell of the agent's markdown table in org. Org has no escaped `|`.
local function table_cell(text)
  return (inline(text):gsub('\\|', '\\vert{}'))
end

--- The collected table as org lines (aligned), and no table collected
--- anymore. Also its layout (see tables.format).
function Converter:end_table()
  local collected = self.table
  self.table = nil
  if not collected then
    return {}
  end
  local lines, layout = tables.format(collected.rows, { prefix = collected.prefix, style = 'org', cell = table_cell })
  if lines then
    return lines, layout
  end
  -- Rows without a delimiter row aren't a markdown table: plain lines.
  return vim.tbl_map(function(row)
    return collected.prefix .. inline(row)
  end, collected.rows)
end

--- Convert one finished line, updating the state. Returns the org lines.
function Converter:line(line)
  local out = {}
  -- Whether this line was taken into the table (see Converter:preview()).
  self.took_row = false
  if self.fence then
    if self.quote then
      line = line:match('^%s*>%s?(.*)$') or line
    end
    local fence = line:match('^%s*([`~]+)%s*$')
    if fence and fence:sub(1, 1) == self.fence:sub(1, 1) and #fence >= #self.fence then
      table.insert(out, self.indent .. self.fence_end)
      self.fence = nil
    else
      table.insert(out, escape_code(line))
    end
    return out
  end

  local quoted = line:match('^%s*>%s?(.*)$')
  -- A table ends at a line that isn't one of its rows (also when it leaves
  -- or enters a quote); its rows come out before what follows.
  local prefix, row = tables.row(quoted or line)
  if self.table and not (row and prefix == self.table.prefix and (quoted ~= nil) == self.quote) then
    vim.list_extend(out, (self:end_table()))
  end

  if self.quote and not quoted then
    table.insert(out, '#+end_quote')
    self.quote = false
  elseif quoted then
    if not self.quote then
      table.insert(out, '#+begin_quote')
      self.quote = true
    end
    line = quoted
  end

  local indent, fence, info = line:match('^(%s*)(```+)%s*(.-)%s*$')
  if not fence then
    indent, fence, info = line:match('^(%s*)(~~~+)%s*(.-)%s*$')
  end
  if row then
    self.table = self.table or { prefix = prefix, rows = {} }
    table.insert(self.table.rows, row)
    self.took_row = true
    return out
  end

  if fence then
    local lang = info:match('^[%w_%+%-]+')
    self.fence, self.indent = fence, indent
    self.fence_end = lang and '#+end_src' or '#+end_example'
    table.insert(out, indent .. (lang and ('#+begin_src ' .. lang) or '#+begin_example'))
    return out
  end

  table.insert(out, block_line(line))
  return out
end

--- Convert the line still being streamed, leaving the state as it is. A
--- table still being received is shown too: its finished rows aligned, a row
--- still arriving converted as it is below them. Aligned with it, the table
--- would shift with every chunk as the row's cells grow (and its half-written
--- markup, `**b` before the closing `**`, counts as text).
function Converter:preview(line)
  local copy = setmetatable(vim.deepcopy(self), Converter)
  local out = copy:line(line)
  local arriving = copy.took_row and table.remove(copy.table.rows) or nil
  local prefix = copy.table and copy.table.prefix
  local lines, layout = copy:end_table()
  vim.list_extend(out, lines)
  if arriving then
    -- Its finished cells padded to the columns above, so finishing it moves nothing.
    table.insert(
      out,
      layout and tables.format_row(arriving, layout, { prefix = prefix, style = 'org', cell = table_cell })
        or prefix .. inline(arriving)
    )
  end
  return out
end

--- Close what is still open (a code block or a quote) and reset.
function Converter:finish()
  local out = self:end_table()
  if self.fence then
    table.insert(out, self.indent .. self.fence_end)
  end
  if self.quote then
    table.insert(out, '#+end_quote')
  end
  self.fence, self.fence_end, self.quote = nil, nil, false
  return out
end

--- Convert a whole text at once (plans, replayed messages).
function M.convert(text)
  local converter = M.new()
  local out = {}
  for _, line in ipairs(vim.split(text, '\n', { plain = true })) do
    vim.list_extend(out, converter:line(line))
  end
  vim.list_extend(out, converter:finish())
  return out
end

M.inline = inline

return M
