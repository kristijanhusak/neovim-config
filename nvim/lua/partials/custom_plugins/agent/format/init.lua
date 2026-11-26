-- Session file formats: markdown (format/markdown.lua) and org (format/org.lua).
--
-- A format module has:
--   name, ext, filetype
--   now()                          time for headers (`15:30` / `[2026-11-27 Fri 15:30]`)
--   heading(title, time?)          turn header (`## You · 15:30` / `* You [...]`)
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
--   convert(text)                  (org) the agent's markdown as lines
--   highlight(buf)                 (markdown) start highlighting in a buffer
--
-- New sessions use the profile's `format`, else `config.options.format`.
-- Existing files use the format of their extension.

local config = require('partials.custom_plugins.agent.config')

local M = {}

local modules = {
  markdown = 'partials.custom_plugins.agent.format.markdown',
  org = 'partials.custom_plugins.agent.format.org',
}

local by_ext = { md = 'markdown', org = 'org' }

function M.get(name)
  return require(modules[name] or modules.markdown)
end

--- Format of an existing session file (by extension), nil for other files.
function M.for_file(file)
  local name = file and by_ext[file:match('%.(%w+)$') or '']
  return name and M.get(name) or nil
end

--- Format for new sessions of a profile.
function M.for_profile(profile_name)
  local profile = config.profile(profile_name)
  return M.get(profile and profile.format or config.options.format)
end

--- Extensions of session files, for globbing.
M.extensions = { 'md', 'org' }

--- Agent text as lines in `format` (markdown stays as it is).
function M.convert(format, text)
  if format.convert then
    return format.convert(text)
  end
  return vim.split(text, '\n', { plain = true })
end

return M
