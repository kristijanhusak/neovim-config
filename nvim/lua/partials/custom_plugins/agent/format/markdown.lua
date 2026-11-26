-- Markdown session files: everything the plugin writes into (or reads from) a
-- transcript that depends on the file format. See format/init.lua for the
-- interface; format/org.lua is the other implementation.

local tables = require('partials.custom_plugins.agent.format.table')

local M = {
  name = 'markdown',
  ext = 'md',
  filetype = 'markdown',
}

--- Time shown in headers: `15:30`.
function M.now()
  return os.date('%H:%M')
end

--- `## You · 15:30`, or `## You (native)` without a time.
function M.heading(title, time)
  return time and ('## %s · %s'):format(title, time) or ('## %s'):format(title)
end

--- Matches the header of every prompt (`Chat:count_turns`).
M.turn_pattern = '^## You'

--- Frontmatter lines for `{ { key, value }, ... }`.
function M.metadata_lines(fields)
  local lines = { '---' }
  for _, field in ipairs(fields) do
    table.insert(lines, ('%s: %s'):format(field[1], field[2]))
  end
  table.insert(lines, '---')
  return lines
end

--- Last line of the frontmatter (its closing `---`) in `lines`, or 0.
function M.metadata_end(lines)
  if lines[1] ~= '---' then
    return 0
  end
  for index = 2, #lines do
    if lines[index] == '---' then
      return index
    end
  end
  return 0
end

--- The frontmatter `lines` with `key: value` set: an existing `key:` line is
--- replaced, else the line goes right after the opening `---`.
function M.metadata_set(lines, key, value)
  local result = vim.list_slice(lines, 1, #lines)
  local line = ('%s: %s'):format(key, value)
  for index = 2, M.metadata_end(result) - 1 do
    if result[index]:match('^([%w_]+):') == key then
      result[index] = line
      return result
    end
  end
  table.insert(result, 2, line)
  return result
end

--- Frontmatter fields of a session file's first lines, nil without `session_id`.
function M.metadata_read(lines)
  local last = M.metadata_end(lines)
  local fields = {}
  for i = 2, last - 1 do
    local key, value = lines[i]:match('^([%w_]+):%s*(.*)$')
    if key then
      fields[key] = value
    end
  end
  return fields.session_id and fields or nil
end

local function quote(lines)
  local result = {}
  for _, line in ipairs(lines) do
    table.insert(result, line == '' and '>' or ('> ' .. line))
  end
  return result
end

--- Plan block for the top of the transcript: a quote with a header line.
--- `info`: `{ first, revision, now }`; revision 1 shows only `first`.
function M.plan_block(plan, info)
  local header = ('> **Plan** · %s'):format(info.first)
  if info.revision > 1 then
    header = header .. (' · revision %d · %s'):format(info.revision, info.now)
  end
  local lines = { header, '>' }
  vim.list_extend(lines, quote(M.convert(plan)))
  return lines
end

--- `{ first, revision }` from a plan header line, nil if it isn't one.
function M.plan_header(line)
  if not (line and vim.startswith(line, '> **Plan**')) then
    return nil
  end
  return {
    first = line:match('^> %*%*Plan%*%* · (%d+:%d+)'),
    revision = tonumber(line:match('revision (%d+)')) or 1,
  }
end

--- Number of lines of the plan block that starts at `lines[1]`.
function M.plan_length(lines)
  local count = 0
  for _, line in ipairs(lines) do
    if not vim.startswith(line, '>') then
      break
    end
    count = count + 1
  end
  return count
end

--- A permission decision: `> **Allow** · Edit foo.lua`.
function M.decision(decision, title, suffix)
  return ('> **%s** · %s%s'):format(decision, title, suffix or '')
end

--- A question from `ask_user` with its answer.
function M.answer(question, answer)
  return ('> **%s**\n> → %s'):format(question, answer)
end

--- A short aside, like `_(cancelled)_`.
function M.aside(text)
  return ('_(%s)_'):format(text)
end

--- Agent text is markdown already: written as it comes.
--- Agent text is markdown already: written as it comes, except tables, which
--- are collected and written aligned (format/table.lua). Code blocks are
--- tracked so a `|` line in one is left alone.
local Converter = {}
Converter.__index = Converter

function M.converter()
  -- `fence`: the opening fence of the code block we are in. `table`: rows of
  -- the table being received, `{ prefix, rows }`.
  return setmetatable({ fence = nil, table = nil }, Converter)
end

--- The collected table as aligned lines (as they came when it isn't one),
--- and its layout (see tables.format).
function Converter:end_table()
  local collected = self.table
  self.table = nil
  if not collected then
    return {}
  end
  local lines, layout = tables.format(collected.rows, { prefix = collected.prefix, style = 'markdown' })
  if lines then
    return lines, layout
  end
  return vim.tbl_map(function(row)
    return collected.prefix .. row
  end, collected.rows)
end

function Converter:line(line)
  local out = {}
  -- Whether this line was taken into the table (see Converter:preview()).
  self.took_row = false
  local prefix, row = tables.row(line)
  if self.table and not (row and not self.fence and prefix == self.table.prefix) then
    out = self:end_table()
  end
  local fence = line:match('^[%s>]*(```+)') or line:match('^[%s>]*(~~~+)')
  if self.fence then
    -- A closing fence: same character, at least as long, nothing after it.
    if
      fence
      and fence:sub(1, 1) == self.fence:sub(1, 1)
      and #fence >= #self.fence
      and line:match('^[%s>]*[`~]+%s*$')
    then
      self.fence = nil
    end
  elseif fence then
    self.fence = fence
  elseif row then
    self.table = self.table or { prefix = prefix, rows = {} }
    table.insert(self.table.rows, row)
    self.took_row = true
    return out
  end
  table.insert(out, line)
  return out
end

--- The line still being streamed, and a table still being received,
--- leaving the state as it is. Only the table's finished rows are aligned;
--- a row still arriving is shown as it is below them. Aligned with it, the
--- table would shift with every chunk as the row's cells grow (and its
--- half-written markup, `**b` before the closing `**`, counts as text).
function Converter:preview(line)
  local copy = setmetatable(vim.deepcopy(self), Converter)
  local out = copy:line(line)
  local arriving = copy.took_row and table.remove(copy.table.rows) or nil
  local prefix = copy.table and copy.table.prefix
  local lines, layout = copy:end_table()
  vim.list_extend(out, lines)
  if arriving then
    -- Its finished cells padded to the columns above, so finishing it moves nothing.
    table.insert(out, layout and tables.format_row(arriving, layout, { prefix = prefix, style = 'markdown' }) or line)
  end
  return out
end

function Converter:finish()
  local out = self:end_table()
  self.fence = nil
  return out
end

--- Agent text as lines, tables aligned (plans, replayed messages).
function M.convert(text)
  local converter = M.converter()
  local out = {}
  for _, line in ipairs(vim.split(text, '\n', { plain = true })) do
    vim.list_extend(out, converter:line(line))
  end
  vim.list_extend(out, converter:finish())
  return out
end

-- ---------------------------------------------------------------------------
-- Highlighting
-- ---------------------------------------------------------------------------
--
-- The markdown highlight query hides fence lines (```lang) with `conceal_lines`.
-- With 'conceallevel' > 0, Neovim 0.13 then parses row by row when drawing,
-- which takes seconds on a long buffer (a 17k-line log: ~21s for the first
-- draw, ~0.1s without it). `@noconceal` doesn't help: it only undoes `conceal`,
-- and any `conceal_lines` left in the query keeps the slow path on. So the
-- directives are removed from the query text, like after/ftplugin/markdown.lua
-- does for regular files (which skips buffers with a 'buftype').

local query_source = nil

--- The markdown highlight query without the fence concealing.
local function source()
  if not query_source then
    local content = {}
    for _, file in ipairs(vim.treesitter.query.get_files('markdown', 'highlights')) do
      local text = table.concat(vim.fn.readfile(file), '\n')
      -- Fence text and line: drop both directives, so ``` and the language stay visible.
      text = text:gsub('%(#set!%s+conceal%s+""%)%s*%(#set!%s+conceal_lines%s+""%)', '')
      -- Any other conceal_lines would still turn the slow path on.
      text = text:gsub('%(#set!%s+conceal_lines%s+"[^"]*"%)', '')
      table.insert(content, text)
    end
    query_source = table.concat(content, '\n')
  end
  return query_source
end

--- Start treesitter highlighting in `buf` with the query above (replaces any
--- highlighter that is already running there).
function M.highlight(buf)
  local parser = vim.treesitter.get_parser(buf, 'markdown', { error = false })
  if not parser then
    return
  end
  vim.treesitter.stop(buf)
  vim.treesitter.highlighter.new(parser, { queries = { markdown = source() } })
end

return M
