-- Session file formats. There is one, org (format/org.lua); the interface
-- below is what the rest of the plugin uses, so another renderer can be
-- added as a module with the same fields and listed in `modules`.
--
-- A format module has:
--   name, ext, filetype
--   now()                          time for headers (`[2026-11-27 Fri 15:30]`)
--   heading(title, time?)          turn header (`* You [...]`)
--   turn_pattern                   Lua pattern matching every prompt header
--   metadata_lines(fields)         file header for `{ { key, value }, ... }`
--   metadata_end(lines)            last line of the file header, or 0
--   metadata_read(lines)           header fields, nil when it isn't a session file
--   metadata_set(lines, key, value)  the header `lines` with one field replaced or added
--   plan_block(plan, info)         plan lines for the top (`info`: first, revision, now)
--   plan_header(line)              `{ first, revision }` if `line` starts a plan block
--   plan_length(lines)             lines of the plan block starting at lines[1]
--   decision(decision, title, suffix?), answer(question, answer), aside(text)
--   converter()                    streaming converter of the agent's markdown:
--                                  :line(l), :preview(l), :finish() -> lines
--   convert(text)                  the agent's markdown as lines (plans, replayed turns)

local M = {}

local modules = {
  org = 'partials.custom_plugins.agent.format.org',
}

local by_ext = { org = 'org' }

--- Format of new sessions.
function M.default()
  return require(modules.org)
end

--- Format of an existing session file (by extension), nil for other files.
function M.for_file(file)
  local name = file and by_ext[file:match('%.(%w+)$') or '']
  return name and require(modules[name]) or nil
end

--- Extensions of session files, for globbing.
M.extensions = vim.tbl_keys(by_ext)

return M
