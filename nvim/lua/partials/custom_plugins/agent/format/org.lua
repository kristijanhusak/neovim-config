-- Org session files. Same interface as format/markdown.lua (see format/init.lua).
--
--   #+agent: claude                  (metadata as #+keyword: lines)
--   #+session_id: ...
--   #+startup: showeverything
--
--   * Plan [2026-11-27 Fri 15:41] · revision 2 [2026-11-27 Fri 16:07]
--   ** Context                       (the plan, converted from markdown)
--
--   * You [2026-11-27 Fri 15:30]
--   * Claude [2026-11-27 Fri 15:30]  (agent text converted from markdown)

local md_to_org = require('partials.custom_plugins.agent.format.md_to_org')

local M = {
  name = 'org',
  ext = 'org',
  filetype = 'org',
}

-- English day names: os.date('%a') follows the locale.
local days = { 'Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat' }

--- Inactive timestamp: `[2026-11-27 Fri 15:30]`.
function M.now()
  local date = os.date('*t')
  return ('[%s %s %s]'):format(os.date('%Y-%m-%d'), days[date.wday], os.date('%H:%M'))
end

--- `* You [2026-11-27 Fri 15:30]`, or `* You (native)` without a time.
function M.heading(title, time)
  return time and ('* %s %s'):format(title, time) or ('* %s'):format(title)
end

M.turn_pattern = '^%* You'

--- `#+key: value` lines, plus `#+startup: showeverything` so the transcript
--- never opens folded (org-lsp honors it).
function M.metadata_lines(fields)
  local lines = {}
  for _, field in ipairs(fields) do
    table.insert(lines, ('#+%s: %s'):format(field[1], field[2]))
  end
  table.insert(lines, '#+startup: showeverything')
  return lines
end

--- Last of the `#+keyword:` lines at the top of `lines`, or 0.
function M.metadata_end(lines)
  local last = 0
  for index, line in ipairs(lines) do
    if not line:match('^#%+[%w_]+:') then
      break
    end
    last = index
  end
  return last
end

--- The header `lines` with `#+key: value` set: an existing `#+key:` line
--- (any case) is replaced, else the line goes first.
function M.metadata_set(lines, key, value)
  local result = vim.list_slice(lines, 1, #lines)
  local line = ('#+%s: %s'):format(key, value)
  for index = 1, M.metadata_end(result) do
    if result[index]:lower():match('^#%+([%w_]+):') == key then
      result[index] = line
      return result
    end
  end
  table.insert(result, 1, line)
  return result
end

function M.metadata_read(lines)
  local fields = {}
  for i = 1, M.metadata_end(lines) do
    local key, value = lines[i]:match('^#%+([%w_]+):%s*(.*)$')
    fields[key:lower()] = value
  end
  return fields.session_id and fields or nil
end

--- The plan as a top-level heading, its markdown converted (its headings
--- become level 2 and deeper, so they stay under it).
function M.plan_block(plan, info)
  local header = ('* Plan %s'):format(info.first)
  if info.revision > 1 then
    header = header .. (' · revision %d %s'):format(info.revision, info.now)
  end
  local lines = { header }
  vim.list_extend(lines, md_to_org.convert(plan))
  return lines
end

function M.plan_header(line)
  if not (line and line:match('^%* Plan%f[%s%z]')) then
    return nil
  end
  return {
    first = line:match('^%* Plan (%[[^%]]+%])'),
    revision = tonumber(line:match('revision (%d+)')) or 1,
  }
end

--- The plan heading and everything up to the next top-level heading, without
--- the blank lines before it.
function M.plan_length(lines)
  local count = 1
  while lines[count + 1] and not lines[count + 1]:match('^%* ') do
    count = count + 1
  end
  while count > 1 and vim.trim(lines[count]) == '' do
    count = count - 1
  end
  return count
end

function M.decision(decision, title, suffix)
  return ('#+begin_quote\n*%s* · %s%s\n#+end_quote'):format(decision, title, suffix or '')
end

function M.answer(question, answer)
  return ('#+begin_quote\n*%s*\n→ %s\n#+end_quote'):format(question, answer)
end

function M.aside(text)
  return ('/(%s)/'):format(text)
end

M.converter = md_to_org.new

--- Agent text (markdown) as org lines.
M.convert = md_to_org.convert

return M
