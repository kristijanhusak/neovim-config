local dir = require('partials.custom_plugins.dir')

vim.api.nvim_create_autocmd('TextChanged', {
  buffer = 0,
  callback = function(event)
    dir.attach(event.buf)
  end,
})
