-- Markdown as the plugin shows it outside session files (which are org, see
-- format/): the plan in the plan approval float, tables aligned.

local tables = require('partials.custom_plugins.agent.format.table')

local M = {}

--- The agent's markdown as lines (plans): kept as they are, except tables,
--- which are written aligned (format/table.lua). Lines in code blocks are
--- never taken for table rows.
function M.convert(text)
  local out = {}
  local fence = nil -- the opening fence of the code block we are in
  local collected = nil -- the table being read: `{ prefix, rows }`

  local function end_table()
    if not collected then
      return
    end
    local lines = tables.format(collected.rows, { prefix = collected.prefix, style = 'markdown' })
    vim.list_extend(out, lines or vim.tbl_map(function(row)
      return collected.prefix .. row
    end, collected.rows))
    collected = nil
  end

  for _, line in ipairs(vim.split(text, '\n', { plain = true })) do
    local prefix, row = tables.row(line)
    if collected and not (row and not fence and prefix == collected.prefix) then
      end_table()
    end
    local marker = line:match('^[%s>]*(```+)') or line:match('^[%s>]*(~~~+)')
    if fence then
      -- A closing fence: same character, at least as long, nothing after it.
      if marker and marker:sub(1, 1) == fence:sub(1, 1) and #marker >= #fence and line:match('^[%s>]*[`~]+%s*$') then
        fence = nil
      end
      table.insert(out, line)
    elseif marker then
      fence = marker
      table.insert(out, line)
    elseif row then
      collected = collected or { prefix = prefix, rows = {} }
      table.insert(collected.rows, row)
    else
      table.insert(out, line)
    end
  end
  end_table()
  return out
end

return M
