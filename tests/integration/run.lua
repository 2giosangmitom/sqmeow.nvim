-- Run one file in its own editor. Test modules resolve from the checkout, while the
-- plugin sees a disposable working directory and data root.
local root = assert(vim.uv.cwd(), 'could not resolve the repository directory')
local file = vim.fn.fnamemodify(arg[1], ':p')
local filter = arg[2]
-- Install missing dependencies, but avoid fetching updates for every test file.
vim.env.LAZY_OFFLINE = '1'
require('tests.bootstrap')(false)

local data = vim.fn.tempname()
assert(vim.fn.mkdir(data, 'p') == 1, 'could not create integration test directory')
vim.api.nvim_create_autocmd('VimLeavePre', {
  once = true,
  callback = function()
    require('sqmeow').stop()
    vim.uv.chdir(root)
    vim.fn.delete(data, 'rf')
  end,
})

package.path = root .. '/?.lua;' .. package.path
vim.api.nvim_set_current_dir(data)
vim.opt.shadafile = 'NONE'
require('sqmeow').setup({
  core = { path = vim.fs.joinpath(data, 'sqmeow'), log_level = 'warn' },
  query = { persist_history = false, confirm_destructive = false },
  ui = { persist_session = false },
})

local helpers = require('tests.integration.helpers')
helpers.data = data
helpers.root = root

local MiniTest = require('mini.test')
MiniTest.setup()
local cases = MiniTest.collect({
  find_files = function()
    return { file }
  end,
  filter_cases = function(case)
    return not filter or table.concat(case.desc, ' ', 2):find(filter, 1, true) ~= nil
  end,
})
assert(#cases > 0, 'no integration cases matched ' .. (filter or file))
MiniTest.execute(cases)

-- `nvim -l` exits when this file returns, but mini.test runs its cases on the event loop.
vim.wait(2 ^ 31 - 1, function()
  return false
end)
