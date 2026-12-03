---@diagnostic disable: duplicate-set-field
local MiniTest = require('mini.test')
local eq = MiniTest.expect.equality

local config = require('sqmeow.config')
local editor = require('sqmeow.ui.editor')
local result = require('sqmeow.ui.result')
local state = require('sqmeow.core.state')

local T = MiniTest.new_set({
  hooks = {
    post_case = function()
      pcall(result.close)
      result.forget()
      state.reset()
      config.apply({})
      for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_valid(buf) and buf ~= vim.api.nvim_get_current_buf() then
          pcall(vim.api.nvim_buf_delete, buf, { force = true })
        end
      end
    end,
  },
})

T['granular winbar toggles editor, result, and connection label independently'] = function()
  state.add_connection({
    id = 1,
    name = 'dev',
    url = 'sqlite://:memory:',
    dialect = 'sqlite',
    state = 'connected',
  })
  local ed_buf = vim.api.nvim_get_current_buf()
  editor.attach(ed_buf, 'dev')
  eq(vim.wo.winbar:find('dev', 1, true) ~= nil, true)

  config.apply({
    ui = {
      winbar = {
        editor = false,
        result = true,
        show_connection = false,
      },
    },
  })
  editor.update_winbar()
  eq(vim.wo.winbar, '')

  local rwin = result.open()
  state.call = {
    call_id = 2,
    conn_id = 1,
    state = 'done',
    rows = 3,
    elapsed_ms = 4,
    columns = {
      { name = 'id', type_name = 'int4', class = 'number', nulls = false, numeric = true },
    },
  }
  result.update_winbar(state.call)
  eq(vim.wo[rwin].winbar:find('SqmeowWinbar', 1, true), nil)
  eq(vim.wo[rwin].winbar:find('3 rows', 1, true) ~= nil, true)

  -- Disabling result winbar clears sqmeow's winbar, but preserves externally owned winbars.
  config.apply({
    ui = {
      winbar = {
        editor = true,
        result = false,
        show_connection = false,
      },
    },
  })
  result.update_winbar(state.call)
  eq(vim.wo[rwin].winbar, '')
  vim.wo[rwin].winbar = 'external-winbar'
  result.update_winbar(state.call)
  eq(vim.wo[rwin].winbar, 'external-winbar')
end

T['non-row statements render summary in result buffer when result winbar is disabled'] = function()
  config.apply({ ui = { winbar = false } })
  result.open()
  local handle = result.buffer()
  local ns = vim.api.nvim_create_namespace('sqmeow')

  -- Executing state renders with Comment highlight.
  state.call = {
    call_id = 10,
    conn_id = 1,
    state = 'executing',
  }
  result.render(state.call)
  eq(vim.api.nvim_buf_get_lines(handle, 0, -1, false), { 'running…' })
  local marks = vim.api.nvim_buf_get_extmarks(handle, ns, 0, -1, { details = true })
  eq(#marks, 1)
  eq(marks[1][4].hl_group, 'Comment')

  -- Completed DML (UPDATE/DELETE/INSERT) renders affected row count and duration with SqmeowSignAdded.
  state.call = {
    call_id = 11,
    conn_id = 1,
    state = 'done',
    affected = 2,
    elapsed_ms = 5,
    columns = {},
  }
  result.render(state.call)
  local lines = vim.api.nvim_buf_get_lines(handle, 0, -1, false)
  eq(#lines, 1)
  eq(lines[1]:find('2 rows affected', 1, true) ~= nil, true)
  eq(lines[1]:find('5ms', 1, true) ~= nil, true)
  marks = vim.api.nvim_buf_get_extmarks(handle, ns, 0, -1, { details = true })
  eq(#marks, 1)
  eq(marks[1][4].hl_group, 'SqmeowSignAdded')

  -- Transitioning from a non-grid line ("running…" / "2 rows affected" / error) to a grid result
  -- replaces the buffer cleanly without leaving the previous text underneath the table.
  config.apply({ ui = { winbar = false } })
  state.call = {
    call_id = 12,
    conn_id = 1,
    state = 'executing',
  }
  result.render(state.call)
  eq(vim.api.nvim_buf_get_lines(handle, 0, -1, false), { 'running…' })

  local rpc = require('sqmeow.rpc.client')
  local orig_request = rpc.request
  rpc.request = function(method)
    if method == 'rows' then
      return { rows = { { '1' } }, indices = { 1 }, total = 1 }
    end
  end
  state.call = {
    call_id = 12,
    conn_id = 1,
    state = 'done',
    rows = 1,
    elapsed_ms = 2,
    columns = {
      { name = 'id', type_name = 'int4', class = 'number', nulls = false, numeric = true },
    },
  }
  result.render(state.call)
  rpc.request = orig_request

  local grid_lines = vim.api.nvim_buf_get_lines(handle, 0, -1, false)
  for _, line in ipairs(grid_lines) do
    eq(line:find('running…', 1, true), nil)
    eq(line:find('rows affected', 1, true), nil)
  end

  -- Re-enabling the result winbar clears the fallback line from the buffer body on non-row calls.
  state.call = {
    call_id = 13,
    conn_id = 1,
    state = 'done',
    affected = 1,
    elapsed_ms = 3,
    columns = {},
  }
  result.render(state.call)
  config.apply({ ui = { winbar = true } })
  result.update_winbar(state.call)
  eq(vim.api.nvim_buf_get_lines(handle, 0, -1, false), { '' })

  -- Disabling the result winbar again restores the non-row summary in the buffer body.
  config.apply({ ui = { winbar = false } })
  result.update_winbar(state.call)
  lines = vim.api.nvim_buf_get_lines(handle, 0, -1, false)
  eq(#lines, 1)
  eq(lines[1]:find('1 row affected', 1, true) ~= nil, true)
  eq(lines[1]:find('3ms', 1, true) ~= nil, true)
  marks = vim.api.nvim_buf_get_extmarks(handle, ns, 0, -1, { details = true })
  eq(#marks, 1)
  eq(marks[1][4].hl_group, 'SqmeowSignAdded')
end

T['the editor winbar shows a transaction the connection holds open'] = function()
  local helpers = require('tests.ui.helpers')
  helpers.stub(result, 'render', function() end)
  helpers.stub(require('sqmeow.server.history'), 'append', function() end)
  helpers.stub(require('sqmeow.ui.drawer'), 'render', function() end)
  local messages = {}
  helpers.stub(vim, 'notify', function(message)
    table.insert(messages, message)
  end)
  local changes = {}
  local group = vim.api.nvim_create_augroup('sqmeow.test.transaction', { clear = true })
  MiniTest.finally(function()
    vim.api.nvim_del_augroup_by_id(group)
  end)
  vim.api.nvim_create_autocmd('User', {
    group = group,
    pattern = 'SqmeowTransactionChanged',
    callback = function(event)
      table.insert(changes, event.data.transaction or 'ended')
    end,
  })

  state.add_connection({
    id = 1,
    name = 'dev',
    url = 'postgres://localhost/dev',
    dialect = 'postgres',
    state = 'connected',
  })
  local buf = vim.api.nvim_get_current_buf()
  editor.attach(buf, 'dev')
  local on_call = require('sqmeow.rpc.events').on_call
  local view = require('sqmeow.api.view')

  on_call({ call_id = 1, conn_id = 1, state = 'done', transaction = 'open' })
  eq(
    vim.wo.winbar,
    '%#SqmeowWinbar# dev (postgres) %*%#SqmeowWinbarTransaction#· in transaction %*'
  )
  eq(view.status(buf).transaction, 'open')

  on_call({ call_id = 2, conn_id = 1, state = 'error', error = 'boom', transaction = 'failed' })
  eq(
    vim.wo.winbar:find('%#SqmeowWinbarTransactionFailed#· transaction failed', 1, true) ~= nil,
    true
  )

  -- A restored result ran nothing, so it leaves the transaction alone.
  on_call({ call_id = 3, conn_id = 1, state = 'done' })
  eq(view.status(buf).transaction, 'failed')

  on_call({ call_id = 4, conn_id = 1, state = 'done', transaction = 'idle' })
  eq(vim.wo.winbar, '%#SqmeowWinbar# dev (postgres) %*')
  eq(view.status(buf).transaction, nil)
  eq(messages, {})

  on_call({ call_id = 5, conn_id = 1, state = 'done', transaction = 'open' })
  on_call({ call_id = 6, conn_id = 1, state = 'error', error = 'gone', transaction = 'idle' })
  eq(messages, { 'sqmeow: dev: the transaction was rolled back' })

  on_call({ call_id = 7, conn_id = 1, state = 'done', transaction = 'open' })
  state.remove_connection(1)
  eq(changes, { 'open', 'failed', 'ended', 'open', 'ended', 'open', 'ended' })
end

T['a multi-line error shows only its first line in the winbar'] = function()
  local rwin = result.open()
  state.call = {
    call_id = 20,
    conn_id = 1,
    state = 'error',
    error = 'ERROR: column "emial" does not exist\nHINT: Perhaps you meant to reference the column "c.email".',
  }
  eq(result.describe(state.call), 'error: ERROR: column "emial" does not exist')

  state.call.error = 'ERROR: invalid input syntax for type integer: "50%"\nLINE 1: ...'
  result.update_winbar(state.call)
  local winbar = vim.wo[rwin].winbar
  eq(winbar:find('\n', 1, true), nil)
  eq(winbar:find('"50%%"', 1, true) ~= nil, true)
  eq(winbar:find('LINE 1', 1, true), nil)
end

return T
