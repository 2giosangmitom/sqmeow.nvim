#!/usr/bin/env -S nvim -l
require('tests.bootstrap')(true)
-- The keymap table names `<leader>E`, and the help file should say what it will actually be.
vim.g.mapleader = ' '

if vim.tbl_contains(vim.v.argv, '--docs') then
  require('mini.doc').generate()
  return
end

-- The completion tests exercise Neovim's real SQL Tree-sitter parser.
require('nvim-treesitter.configs').setup({ ensure_installed = { 'sql' }, sync_install = true })

-- Everything the plugin writes lives under `core.path`.
vim.fn.delete(require('sqmeow.core.paths').root(), 'rf')

local MiniTest = require('mini.test')
MiniTest.setup()
MiniTest.run({
  collect = {
    find_files = function()
      return vim.fn.globpath('tests/ui', '**/test_*.lua', true, true)
    end,
  },
})

-- `nvim -l` exits when this file returns, but mini.test runs its cases from the event loop.
vim.wait(2 ^ 31 - 1, function()
  return false
end)
