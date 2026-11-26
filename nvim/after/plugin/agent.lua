--- Snacks picker with a transcript preview (items have `text`, and `file` or
--- `buf`). Falls back to vim.ui.select without Snacks.
local function pick(items, opts, on_choice)
  if not (_G.Snacks and Snacks.picker) then
    return vim.ui.select(items, {
      prompt = opts.prompt,
      format_item = function(item)
        return item.text
      end,
    }, on_choice)
  end
  Snacks.picker.pick({
    title = opts.prompt,
    items = items,
    format = 'text',
    preview = 'file',
    confirm = function(picker, item)
      picker:close()
      if item then
        on_choice(item)
      end
    end,
  })
end

require('partials.custom_plugins.agent').setup({
  -- Session files, one folder per profile: ~/code/agents/claude, ~/code/agents/claude-work
  dir = '~/code/agents',
  -- New sessions as org files (existing .md sessions stay markdown). A profile
  -- can override it: agents = { ['claude-work'] = { format = 'markdown' } }.
  format = 'org',
  -- As in ~/.config/org-lsp/config.toml, so tables line up as org-lsp shows them.
  org_hide_emphasis_markers = true,
  -- One big float over the editor, shared by all sessions (:Agent sessions to switch).
  layout = 'float',
  -- Built-in completion is LSP-based; buffer_lsp gives buffer words, next to
  -- the plugin's own agent_lsp (/commands and @files, so no filepaths_ls here:
  -- it only duplicated the @ paths). org-lsp highlights and conceals the
  -- markup of org prompts (only started there: its `filetypes` are `org`).
  prompt_lsp = vim.list_extend(
    vim.g.builtin_autocompletion and { 'buffer_lsp' } or {},
    vim.g.enable_org_lsp and { 'org_lsp' } or {}
  ),
  pickers = {
    resume = pick,
    sessions = pick,
  },
})
