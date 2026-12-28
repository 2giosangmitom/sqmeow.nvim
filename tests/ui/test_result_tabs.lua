local MiniTest = require('mini.test')
local eq = MiniTest.expect.equality
local helpers = dofile('tests/ui/helpers.lua')
local state = require('sqmeow.core.state')
local result = require('sqmeow.ui.result')
local edit = require('sqmeow.ui.edit')
local config = require('sqmeow.config')
local data, next_id
local original_request, original_ensure

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      state.reset()
      result.forget()
      next_id = 1
      config.apply({ ui = { result = { page_size = 10, column_icons = false } } })
      original_ensure = helpers.swap(require('sqmeow.rpc.events'), 'ensure', function() end)
      original_request = helpers.swap(
        require('sqmeow.rpc.client'),
        'request',
        function(method, args)
          eq(method, 'rows')
          return { rows = { data[args.offset + 1] }, indices = { args.offset }, total = #data }
        end
      )
    end,
    post_case = function()
      result.close()
      result.forget()
      require('sqmeow.rpc.client').request = original_request
      require('sqmeow.rpc.events').ensure = original_ensure
      state.reset()
      config.apply({})
    end,
  },
})

local function render(key, title, row)
  data = { row or { 'a', 1 } }
  local summary = {
    call_id = next_id,
    conn_id = 1,
    state = 'done',
    rows = #data,
    statement = 'select ' .. title,
    tab_key = key,
    tab_title = title,
    columns = {
      { name = 'x', type_name = 'text', class = 'text', numeric = false },
      { name = 'y', type_name = 'integer', class = 'number', numeric = true },
    },
  }
  next_id = next_id + 1
  result.render(summary)
  result.open()
  return summary
end

local function winbar()
  return vim.wo[result.window()].winbar
end

local function tabbar()
  return winbar()
end

local function info()
  if not result.info_row() then
    return ''
  end
  return helpers.result_lines()[1] or ''
end

local function result_lines_joined()
  return table.concat(helpers.result_lines(), '\n')
end

T['sticky header pins the table-info row together with the column names'] = function()
  local rows = {}
  for i = 1, 60 do
    rows[i] = { 'row' .. i, i }
  end
  helpers.swap(require('sqmeow.rpc.client'), 'request', function(method, args)
    eq(method, 'rows')
    local slice = vim.list_slice(rows, args.offset + 1, args.offset + args.limit)
    return {
      rows = slice,
      indices = vim.fn.range(args.offset, args.offset + #slice - 1),
      total = #rows,
    }
  end)
  state.call = {
    call_id = 100,
    conn_id = 1,
    state = 'done',
    rows = #rows,
    statement = 'select one',
    tab_key = 'one',
    tab_title = 'one',
    columns = {
      { name = 'x', type_name = 'text', class = 'text', numeric = false, nulls = false },
      { name = 'y', type_name = 'integer', class = 'number', numeric = true, nulls = false },
    },
  }
  result.render(state.call)
  result.open()
  render('two', 'two', { 'bbb', 2 })
  config.get().ui.result.sticky_header = true
  result.actions.prev_tab()
  local grid = result.window()
  assert(grid ~= nil, 'expected a result window')
  vim.api.nvim_win_call(grid, function()
    vim.api.nvim_win_set_cursor(grid, { 10, 0 })
    vim.fn.winrestview({ topline = 5 })
  end)
  vim.api.nvim_exec_autocmds('WinScrolled', {
    group = 'sqmeow_result_' .. result.buffer(),
    pattern = tostring(grid),
  })
  local sticky = assert(result.sticky_window())
  eq(vim.api.nvim_win_get_height(sticky), 2)
  eq(vim.api.nvim_win_get_config(sticky).row, 0)
  local lines = vim.api.nvim_buf_get_lines(result.buffer(), 0, 2, false)
  helpers.contains(lines[1], 'rows')
  helpers.contains(lines[2], 'x')
end

T['result tabs keep separate grids, switch with actions, and close one at a time'] = function()
  local first = render('k1', 'one', { 'a', 1 })
  helpers.absent(winbar(), '1 one')
  eq(result.info_row(), false)
  render('k2', 'two', { 'bbb', 2 })
  helpers.contains(tabbar(), '1 one')
  helpers.contains(tabbar(), '2 two')
  helpers.absent(winbar(), '1 row')
  eq(result.info_row(), true)
  helpers.contains(info(), '1 row')

  result.actions.prev_tab()
  eq(result.current_tab().key, 'k1')
  eq(state.call.call_id, first.call_id)
  helpers.contains(result_lines_joined(), 'a')
  helpers.contains(tabbar(), '1 one')
  result.open()
  vim.api.nvim_win_set_cursor(result.window(), { 4, 0 })
  eq(result.goto_column(1), true)
  local cell = assert(result.current_cell())
  eq(cell.value, 'a')
  eq(cell.column, 0)

  result.actions.next_tab()
  eq(result.current_tab().key, 'k2')
  helpers.contains(result_lines_joined(), 'bbb')

  result.actions.close_tab()
  eq(result.current_tab().key, 'k1')
  eq(result.call_id_for_key('k2'), nil)
  eq(result.window() ~= nil, true)
  eq(result.info_row(), false)
  helpers.absent(tabbar(), 'two')
end

T['table info is a read-only row above the column names when tabs exist'] = function()
  render('k1', 'one', { 'a', 1 })
  eq(result.info_row(), false)
  render('k2', 'two', { 'b', 2 })
  eq(result.info_row(), true)
  local lines = helpers.result_lines()
  helpers.contains(lines[1], '1 row')
  helpers.contains(lines[2], 'x')
  helpers.contains(lines[4], 'b')
  eq(vim.bo[result.buffer()].modifiable, false)
  helpers.contains(info(), '1 row')
  helpers.absent(info(), '×')
end

T['multiple tabs keep using the winbar when the result winbar is disabled'] = function()
  render('k1', 'one', { 'a', 1 })
  render('k2', 'two', { 'b', 2 })
  config.apply({ ui = { winbar = { result = false } } })
  result.update_winbar(state.call)
  helpers.contains(winbar(), '1 one')
  helpers.contains(winbar(), '2 two')
  eq(result.info_row(), true)
  helpers.contains(info(), '1 row')
end

T['tab close button closes the chosen tab'] = function()
  render('k1', 'one', { 'a', 1 })
  render('k2', 'two', { 'b', 2 })
  helpers.contains(tabbar(), '×')
  result.click_close_tab(1)
  eq(result.current_tab().key, 'k2')
  eq(result.call_id_for_key('k1'), nil)
  eq(result.info_row(), false)
end

T['table tabs show the table icon without their schema path'] = function()
  local glyph = require('sqmeow.core.icons').get('table')
  render('table:1:public.people', 'people', { 'first', 1 })
  render('table:1:public.orders', 'orders', { 'second', 2 })
  helpers.contains(tabbar(), glyph)
  helpers.contains(tabbar(), 'people')
  helpers.contains(tabbar(), 'orders')
  helpers.absent(tabbar(), 'public')
  helpers.absent(info(), 'public')
end

T['rendering an existing table tab replaces it instead of adding another'] = function()
  render('table:1:people', 'people', { 'first', 1 })
  render('table:1:orders', 'orders', { 'second', 2 })
  eq(result.focus_tab('table:1:people'), true)
  eq(result.current_tab().key, 'table:1:people')

  render('table:1:people', 'people', { 'new', 3 })
  eq(result.call_id_for_key('table:1:people'), 3)
  eq(result.summary_for(1), nil)
  eq(result.summary_for(3).call_id, 3)
  helpers.contains(result_lines_joined(), 'new')

  result.actions.next_tab()
  eq(result.current_tab().key, 'table:1:orders')
end

T['dirty markers belong to the tab whose result has staged changes'] = function()
  render('k1', 'one', { 'a', 1 })
  render('k2', 'two', { 'b', 2 })
  edit.add_row({ 'new', 3 }, 2)
  helpers.contains(tabbar(), '2 two ●')
  helpers.absent(tabbar(), '1 one ●')

  result.actions.prev_tab()
  eq(result.current_tab().key, 'k1')
  helpers.contains(tabbar(), '2 two ●')
  helpers.absent(tabbar(), '1 one ●')
end

T['tab pick labels visible tabs and switches or closes by letter'] = function()
  render('k1', 'one', { 'a', 1 })
  render('k2', 'two', { 'b', 2 })
  local seen
  local original = helpers.swap(vim.fn, 'getcharstr', function()
    seen = tabbar()
    return 'a'
  end)
  MiniTest.finally(function()
    vim.fn.getcharstr = original
  end)
  eq(result.actions.pick_tab(), true)
  helpers.contains(seen, '%#SqmeowTabPick#a%*')
  helpers.contains(seen, '%#SqmeowTabPick#b%*')
  helpers.absent(seen, '×')
  eq(result.current_tab().key, 'k1')
  helpers.absent(tabbar(), 'SqmeowTabPick')

  vim.fn.getcharstr = function()
    return 'b'
  end
  eq(result.actions.pick_close_tab(), true)
  eq(result.call_id_for_key('k2'), nil)
  eq(result.current_tab().key, 'k1')
end

T['tab pick cancels on escape and leaves tabs alone'] = function()
  render('k1', 'one', { 'a', 1 })
  render('k2', 'two', { 'b', 2 })
  local original = helpers.swap(vim.fn, 'getcharstr', function()
    return '\27'
  end)
  MiniTest.finally(function()
    vim.fn.getcharstr = original
  end)
  eq(result.actions.pick_tab(), false)
  eq(result.current_tab().key, 'k2')
  helpers.absent(tabbar(), 'SqmeowTabPick')

  vim.fn.getcharstr = function()
    error('Vim:Interrupt')
  end
  eq(result.actions.pick_tab(), false)
  eq(result.current_tab().key, 'k2')
end

T['tab pick labels a single tab'] = function()
  render('k1', 'one', { 'a', 1 })
  local seen
  local original = helpers.swap(vim.fn, 'getcharstr', function()
    seen = tabbar()
    return 'a'
  end)
  MiniTest.finally(function()
    vim.fn.getcharstr = original
  end)
  eq(result.actions.pick_tab(), true)
  helpers.contains(seen, '%#SqmeowTabPick#a%*')
  eq(result.current_tab().key, 'k1')
end

T['editor keymaps can pick and close result tabs without moving the cursor'] = function()
  render('k1', 'one', { 'a', 1 })
  render('k2', 'two', { 'b', 2 })
  vim.cmd('split')
  local sql = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(sql)
  local editor = require('sqmeow.ui.editor')
  editor.attach(sql, nil)
  eq(vim.fn.maparg('gt', 'n', false, true).buffer, 1)
  local original = helpers.swap(vim.fn, 'getcharstr', function()
    return 'b'
  end)
  MiniTest.finally(function()
    vim.fn.getcharstr = original
  end)
  eq(editor.actions.pick_close_tab(), true)
  eq(result.call_id_for_key('k2'), nil)
  eq(vim.api.nvim_get_current_buf(), sql)

  vim.fn.getcharstr = function()
    return 'a'
  end
  eq(editor.actions.pick_tab(), true)
  eq(result.current_tab().key, 'k1')
  eq(vim.api.nvim_get_current_win(), result.window())
end

T['cell operations work after switching back to an already-drawn tab'] = function()
  render('k1', 'one', { 'a', 1 })
  render('k2', 'two', { 'bbb', 2 })
  result.actions.prev_tab()
  result.actions.next_tab()
  eq(result.current_tab().key, 'k2')
  result.open()
  -- Info row, header, and rule put the first data row on line 4.
  vim.api.nvim_win_set_cursor(result.window(), { 4, 0 })
  local cell = assert(result.current_cell())
  eq(cell.value, 'bbb')
  eq(result.goto_column(2), true)
end

T['a late completion for a closed tab does not replace the active tab'] = function()
  local first = render('k1', 'one', { 'a', 1 })
  state.call = {
    call_id = 99,
    conn_id = 1,
    state = 'executing',
    statement = 'select slow',
    tab_key = 'k2',
    tab_title = 'two',
  }
  result.render(state.call)
  result.open()
  result.actions.close_tab()
  eq(result.current_tab().key, 'k1')

  require('sqmeow.rpc.events').on_call({
    call_id = 99,
    conn_id = 1,
    state = 'done',
    rows = 1,
    statement = 'select slow',
    columns = {
      { name = 'x', type_name = 'text', class = 'text', numeric = false },
    },
  })

  eq(result.current_tab().key, 'k1')
  eq(result.current_tab().title, 'one')
  eq(state.call.call_id, first.call_id)
end

T['reviewing staged changes focuses the tab that owns them'] = function()
  local first = render('k1', 'one', { 'a', 1 })
  edit.set({ row = 0 }, 0, 'staged', first.call_id)
  render('k2', 'two', { 'b', 2 })
  eq(result.current_tab().key, 'k2')

  local reviewed = nil
  local original_review = helpers.swap(edit, 'review', function()
    reviewed = result.current_tab().key
  end)
  MiniTest.finally(function()
    edit.review = original_review
  end)
  local original_select = helpers.swap(vim.ui, 'select', function(_, _, on_choice)
    on_choice('Review them')
  end)
  MiniTest.finally(function()
    vim.ui.select = original_select
  end)

  result.click_close_tab(1)
  eq(reviewed, 'k1')
  eq(result.current_tab().key, 'k1')
  eq(result.call_id_for_key('k1'), first.call_id)
end

T['relation tab keys share one format'] = function()
  eq(result.table_tab_key(1, 'people'), 'table:1:people')
  eq(result.table_tab_key(1, 'public.people'), 'table:1:public.people')
end

T['multiple_tabs disabled replaces the result instead of opening a tab'] = function()
  config.apply({ ui = { result = { multiple_tabs = false, column_icons = false, page_size = 10 } } })
  local first = render('k1', 'one', { 'a', 1 })
  local second = render('k2', 'two', { 'b', 2 })
  eq(result.current_tab().key, nil)
  eq(result.call_id_for_key('k2'), nil)
  eq(result.summary_for(first.call_id), nil)
  eq(state.call.call_id, second.call_id)
  eq(result.info_row(), false)
  helpers.absent(winbar(), '1 one')

  result.actions.next_tab()
  eq(state.call.call_id, second.call_id)
  eq(result.actions.pick_tab(), false)
  eq(result.actions.pick_close_tab(), false)

  result.actions.close_tab()
  eq(result.is_open(), false)
end

return T
