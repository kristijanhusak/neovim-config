-- Hand a session over to the agent's own CLI (e.g. `claude --resume <id>`).
-- The ACP process is stopped while the CLI runs, so both never write to the
-- same session. When the CLI exits, Neovim reconnects and copies any new
-- turns into the transcript.

local M = {}

function M.open(session)
  if not session.profile.native then
    return vim.notify('Agent: ' .. session.profile_name .. ' has no native CLI configured', vim.log.levels.WARN)
  end
  if not session.id then
    return vim.notify('Agent: session is not started yet', vim.log.levels.WARN)
  end
  -- The id becomes a CLI argument; one starting with `-` would be read as a flag.
  if not session.id:match('^%w[%w_.:-]*$') then
    return vim.notify('Agent: invalid session id ' .. session.id, vim.log.levels.ERROR)
  end

  session:disconnect()
  session.chat:save()

  vim.cmd.tabnew()
  local buf = vim.api.nvim_get_current_buf()
  -- jobstart() always sets NVIM (this Neovim's socket) in the child, even with
  -- clear_env, so `env -u NVIM` takes it out again.
  local cmd = vim.list_extend({ 'env', '-u', 'NVIM' }, session.profile.native(session))
  vim.fn.jobstart(cmd, {
    term = true,
    cwd = session.cwd,
    env = require('partials.custom_plugins.agent.config').agent_env(session.profile),
    clear_env = true,
    on_exit = function(_, code)
      vim.schedule(function()
        if code == 0 and vim.api.nvim_buf_is_valid(buf) then
          vim.api.nvim_buf_delete(buf, { force = true })
        end
        session.chat:append_block('_(continued in native CLI)_')
        session:connect()
      end)
    end,
  })
  vim.cmd.startinsert()
end

return M
