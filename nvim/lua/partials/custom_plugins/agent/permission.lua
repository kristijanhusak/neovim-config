-- Handles `session/request_permission`: the agent wants to run a tool
-- (or exit plan mode) and needs the user to pick one of the given options.

local config = require('partials.custom_plugins.agent.config')
local diffs = require('partials.custom_plugins.agent.diff')
local markdown = require('partials.custom_plugins.agent.markdown')
local question = require('partials.custom_plugins.agent.question')

local M = {}

local icons = { allow_once = '✓', allow_always = '✓✓', reject_once = '✗', reject_always = '✗✗' }

--- Plan approval (ExitPlanMode). Its input may be empty, so it is also
--- recognized by the tool name or the adapter's title.
local function is_plan_request(tool_call)
  local input = tool_call.rawInput or {}
  return type(input.plan) == 'string'
    or tool_call.name == 'ExitPlanMode'
    or tool_call.title == 'Approve Plan'
    or tool_call.title == 'Ready to code?'
end

--- The plan block at the top of the transcript as text, without its header.
--- For a resumed session, whose last plan isn't in memory. Returns text and
--- filetype, or nil.
local function transcript_plan(session)
  local line = session.chat:top_plan_line()
  if not line then
    return nil
  end
  local rest = vim.api.nvim_buf_get_lines(session.chat.buf, line - 1, -1, false)
  local lines = vim.list_slice(rest, 2, session.format.plan_length(rest))
  local text = vim.trim(table.concat(lines, '\n'))
  return text ~= '' and text or nil, session.format.filetype
end

--- The plan to show with an approval request, in this order:
---   1. `rawInput.plan`: Claude Code adds the plan file's content to the input.
---   2. The agent's text since the prompt or the last approval: when the model
---      skips the plan file, the input is empty and the plan is in its reply.
---   3. The latest plan (memory, else the top of the transcript), when the
---      request comes without new text (e.g. right after "keep planning").
---@return string? plan, string? filetype, boolean is_new A new plan to record
local function plan_for(session, tool_call)
  local input = tool_call.rawInput or {}
  if type(input.plan) == 'string' and vim.trim(input.plan) ~= '' then
    return vim.trim(input.plan), 'markdown', true
  end
  local reply = vim.trim(table.concat(session.reply_text or {}))
  if reply ~= '' then
    return reply, 'markdown', true
  end
  if session.last_plan then
    return session.last_plan, 'markdown', false
  end
  local text, filetype = transcript_plan(session)
  return text, filetype, false
end

--- A shell command retried outside the sandbox (`dangerouslyDisableSandbox`
--- in its input). The adapter sends it as a plain Bash request; the CLI marks
--- it "Bash command (unsandboxed)", and so do we.
local function is_unsandboxed(tool_call)
  local input = tool_call.rawInput
  return type(input) == 'table' and input.dangerouslyDisableSandbox == true
end

--- Title of a request in the float and the transcript.
local function title_of(tool_call)
  local title = tool_call.title or 'Permission'
  return is_unsandboxed(tool_call) and (title .. ' (unsandboxed)') or title
end

--- What to show above the options: a diff, the command or the raw input
--- (nothing for an empty input).
local function context_for(tool_call)
  local input = tool_call.rawInput or {}
  for _, item in ipairs(tool_call.content or {}) do
    if item.type == 'diff' then
      local diff = diffs.of(item)
      return ('--- %s\n+++ %s\n%s'):format(item.path, item.path, diff), 'diff'
    end
  end
  if type(input.command) == 'string' then
    if is_unsandboxed(tool_call) then
      -- A comment, so the context stays valid shell for the highlighting.
      return '# ⚠ Runs OUTSIDE the sandbox: no limits on files, network or sockets.\n\n' .. input.command, 'sh'
    end
    return input.command, 'sh'
  end
  if type(input) ~= 'table' or next(input) == nil then
    return nil
  end
  return vim.inspect(input), 'lua'
end

--- Write a plan into the transcript as soon as it is proposed, so it is part
--- of the session whatever the decision is. A session has one plan, kept at
--- the top of the transcript right after the frontmatter; a revised plan
--- replaces it (the header keeps the first time and counts revisions).
---@return integer line Line of the plan header
local function record_plan(session, plan)
  local chat, fmt = session.chat, session.format
  local now = fmt.now()
  local info = { first = now, revision = 1, now = now }
  local existing = chat:top_plan_line()
  if existing then
    local header = fmt.plan_header(vim.api.nvim_buf_get_lines(chat.buf, existing - 1, existing, false)[1])
    info.revision = header.revision + 1
    info.first = header.first or now
  end
  return chat:set_top_plan(fmt.plan_block(plan, info))
end

--- Program of a shell request that can be allowed for the rest of the
--- session (`config.session_commands`), nil for any other request. Only a
--- plain single command counts: `docker ps -a` (also with `2>&1`), not
--- `docker ps; curl …`, `docker $(…)`, `docker … > file` or several lines, so
--- a grant never lets another program run along. Never a command marked to
--- run unsandboxed (only seen with Claude's sandbox on).
local function session_program(tool_call)
  local input = tool_call.rawInput
  local command = type(input) == 'table' and input.command
  if type(command) ~= 'string' or is_unsandboxed(tool_call) then
    return nil
  end
  -- stderr into stdout redirects nothing to a file.
  command = vim.trim((command:gsub('%s2>&1%f[%s%z]', ' ')))
  if command:find('[;&|`<>\n\r]') or command:find('$(', 1, true) then
    return nil
  end
  local program = command:match('^(%S+)')
  return vim.tbl_contains(config.options.session_commands or {}, program) and program or nil
end

--- Write the decision into the transcript. For a plan, say where the plan is.
local function record(session, tool_call, decision, has_plan)
  local suffix = has_plan and ' (plan at the top)' or ''
  session.chat:append_block(session.format.decision(decision, title_of(tool_call), suffix))
end

--- An allowed call of one of our own tools (open_file, show_diff) already got
--- the user's OK for its path: the tool must not ask about it again. The
--- adapter names the tool in `_meta.claudeCode.toolName`.
local function remember_approval(session, tool_call, option)
  local meta = tool_call._meta and tool_call._meta.claudeCode or {}
  local input = tool_call.rawInput or {}
  local is_ours = type(meta.toolName) == 'string' and vim.startswith(meta.toolName, 'mcp__nvim__')
  if is_ours and vim.startswith(option.kind or '', 'allow') and type(input.path) == 'string' then
    require('partials.custom_plugins.agent.mcp.tools').approve(session, input.path)
  end
end

function M.ask(session, params, respond)
  local tool_call = params.toolCall or {}
  local options = params.options or {}
  local plan_request = is_plan_request(tool_call)
  local context, filetype, is_new
  if plan_request then
    context, filetype, is_new = plan_for(session, tool_call)
    context = context or '_(The agent sent no plan with this request.)_'
    filetype = filetype or 'markdown'
  else
    context, filetype = context_for(tool_call)
  end

  local allow_once = nil
  for _, option in ipairs(options) do
    if option.kind == 'allow_once' then
      allow_once = option
      break
    end
  end

  -- Allowed for the session already: answer without asking.
  local program = not plan_request and allow_once and session_program(tool_call)
  if program and session.command_grants and session.command_grants[program] then
    respond({ outcome = { outcome = 'selected', optionId = allow_once.optionId } })
    record(session, tool_call, ('%s (%s allowed for this session)'):format(allow_once.name, program))
    return
  end

  -- The float's choices: the agent's options, and after "Yes" the session
  -- grant when the command qualifies. `picks[i]` is what choice i answers.
  local reject_index = nil
  local choices, picks = {}, {}
  for _, option in ipairs(options) do
    table.insert(choices, { label = option.name, icon = icons[option.kind] })
    table.insert(picks, { option = option })
    if option.kind == 'reject_once' and not reject_index then
      reject_index = #choices
    end
    if option == allow_once and program then
      table.insert(choices, { label = ('Yes, for this session: %s commands'):format(program), icon = '✓' })
      table.insert(picks, { option = option, grant = program })
    end
  end

  -- A new plan is also kept at the top of the transcript, as the session's plan.
  -- The next approval shows only text written after this one.
  if plan_request then
    if is_new then
      session.last_plan = context
      record_plan(session, context)
      session.chat:save()
    end
    session.reply_text = {}
  end

  session:set_waiting(true)
  question.ask({
    owner = session.key,
    title = title_of(tool_call),
    -- A markdown plan with its tables aligned, as in the transcript.
    context = (plan_request and filetype == 'markdown') and table.concat(markdown.convert(context), '\n') or context,
    filetype = filetype,
    options = choices,
    cancel_index = reject_index,
    max_size = plan_request and config.options.float.plan_max_size or nil,
    -- Answering waits until the whole request was in view (not for plans,
    -- which are read for their content and only change the mode).
    must_read = not plan_request,
  }, function(result)
    session:set_waiting(false)
    local pick = result and result.index and picks[result.index]
    local option = pick and pick.option
    if pick and pick.grant then
      session.command_grants = session.command_grants or {}
      session.command_grants[pick.grant] = true
    end
    if option then
      remember_approval(session, tool_call, option)
      respond({ outcome = { outcome = 'selected', optionId = option.optionId } })
    else
      respond({ outcome = { outcome = 'cancelled' } })
    end
    local decision = pick and choices[result.index].label or 'Cancelled'
    record(session, tool_call, decision, plan_request and session.chat:top_plan_line() ~= nil)
  end)
end

return M
