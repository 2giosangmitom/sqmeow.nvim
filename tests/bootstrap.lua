-- Plugins shared by the headless test runners and help generation.
return function(with_treesitter)
  vim.env.LAZY_STDPATH = '.tests'
  local bootstrap = '.tests/data/nvim/lazy/lazy.nvim/bootstrap.lua'
  if vim.uv.fs_stat(bootstrap) then
    dofile(bootstrap)
  else
    local source = vim.fn.system({
      'curl',
      '-fsSL',
      '--proto',
      '=https',
      'https://raw.githubusercontent.com/folke/lazy.nvim/main/bootstrap.lua',
    })
    assert(vim.v.shell_error == 0, source)
    assert(load(source))()
  end

  local spec = {
    { dir = vim.uv.cwd() },
    'nvim-mini/mini.nvim',
    'MunifTanjim/nui.nvim',
  }
  if with_treesitter then
    -- Master supports Neovim 0.10+.
    spec[#spec + 1] = { 'nvim-treesitter/nvim-treesitter', branch = 'master' }
  end
  require('lazy.minit').setup({ spec = spec })

  vim.opt.swapfile = false
  vim.opt.more = false
end
