return {
  '~/code/acp-agent.nvim',
  dir = '~/code/acp-agent.nvim',
  -- The statusline reads it in chat windows.
  lazy = false,
  config = function()
    local profiles = require('acp_agent.profiles')
    require('acp_agent').setup({
      format = 'org',
      global_statusline = true,
      -- Session files, one folder per profile: ~/code/agents/claude, ~/code/agents/claude-work
      dir = '~/code/agents',
      -- As in ~/.config/org-lsp/config.toml, so tables line up as org-lsp shows them.
      org = { hide_emphasis_markers = true },
      agents = {
        claude = profiles.claude({ label = 'personal', config_dir = '~/.claude' }),
        ['claude-work'] = profiles.claude({ label = 'work', config_dir = '~/.claude-work' }),
      },
      session_commands = { 'docker' },
      -- Prompts get the enabled servers (buffer_lsp, org_lsp) on their own.
      -- No filepaths_ls: it only duplicates the agent's own @file completion.
      prompt_lsp = { exclude = { 'filepaths_ls' } },
      picker = 'snacks_picker',
    })
  end,
}
