-- Picker and SQL template tests stub optional picker plugins to run without them.
---@diagnostic disable: duplicate-set-field
local MiniTest = require('mini.test')

local eq = MiniTest.expect.equality
local templates = require('sqmeow.core.templates')
local picker = require('sqmeow.ui.picker')

local sample_table = {
  schema = 'public',
  relation = 'orders',
  columns = {
    { name = 'id', type_name = 'int4', nullable = false, primary_key = true },
    { name = 'user_id', type_name = 'int4', nullable = false, primary_key = false },
    { name = 'total', type_name = 'numeric', nullable = true, primary_key = false },
  },
  indexes = {
    { name = 'orders_pkey', columns = { 'id' }, primary = true, unique = true },
    { name = 'orders_user_idx', columns = { 'user_id' }, primary = false, unique = false },
  },
  foreign_keys = {
    {
      name = 'orders_user_fk',
      columns = { 'user_id' },
      referenced = { 'id' },
      target_schema = 'public',
      target_relation = 'users',
    },
  },
}

local sample_schema = {
  conn_id = 1,
  connection = 'dev',
  dialect = 'postgres',
  schema = 'public',
  tables = { sample_table },
}

local T = MiniTest.new_set({
  hooks = {
    pre_once = function()
      require('sqmeow').setup()
    end,
  },
})

T['templates.build generates SELECT, FK JOIN, INSERT, UPDATE, and DELETE'] = function()
  local built = templates.build(sample_table, 'postgres')
  local by_id = {}
  for _, item in ipairs(built) do
    by_id[item.id] = item
  end

  eq(by_id.select ~= nil, true)
  eq(by_id.select.sql:find('FROM "public"."orders"', 1, true) ~= nil, true)
  eq(by_id.select.sql:find('LIMIT 100;', 1, true) ~= nil, true)

  eq(by_id.select_join ~= nil, true)
  eq(
    by_id.select_join.sql:find('LEFT JOIN "public"."users" AS r1 ON t."user_id" = r1."id"', 1, true)
      ~= nil,
    true
  )

  eq(by_id.insert ~= nil, true)
  eq(by_id.insert.sql:find('-- @param user_id int4', 1, true) ~= nil, true)
  eq(by_id.insert.sql:find('RETURNING *;', 1, true) ~= nil, true)

  eq(by_id.update ~= nil, true)
  eq(by_id.update.sql:find('WHERE "id" = :id', 1, true) ~= nil, true)

  eq(by_id.delete ~= nil, true)
  eq(
    by_id.delete.sql:find('DELETE FROM "public"."orders"\nWHERE "id" = :id;', 1, true) ~= nil,
    true
  )
end

T['templates.build respects dialect limit and returning syntax'] = function()
  local mssql = templates.build(sample_table, 'mssql')
  eq(mssql[1].sql:find('SELECT TOP (100)', 1, true) ~= nil, true)

  local oracle = templates.build(sample_table, 'oracle')
  eq(oracle[1].sql:find('FETCH FIRST 100 ROWS ONLY;', 1, true) ~= nil, true)

  local mysql = templates.build(sample_table, 'mysql')
  local ins = vim.tbl_filter(function(item)
    return item.id == 'insert'
  end, mysql)[1]
  eq(ins.sql:find('RETURNING', 1, true), nil)
end

T['templates.format_preview includes columns, badges, and indexes'] = function()
  local lines = templates.format_preview(sample_table)
  local joined = table.concat(lines, '\n')
  eq(lines[1], '# public.orders')
  eq(joined:find('[PK]', 1, true) ~= nil, true)
  eq(joined:find('[FK -> users.id, NOT NULL]', 1, true) ~= nil, true)
  eq(joined:find('## Indexes', 1, true) ~= nil, true)
  eq(joined:find('[INDEX] orders_user_idx (user_id)', 1, true) ~= nil, true)
end

T['picker.build_items lists tables and table.column entries with previews'] = function()
  local items = picker.build_items(sample_schema)
  eq(#items, 4)
  eq(items[1].kind, 'table')
  eq(items[1].label, 'orders')
  eq(items[1].qualified, '"public"."orders"')
  eq(items[2].kind, 'column')
  eq(items[2].label, 'orders.id')
  eq(items[2].sub, 'int4')
  eq(items[2].preview_lines[1], '# public.orders')
end

T['picker.resolve_backend auto-detects snacks, telescope, fzf-lua, and select'] = function()
  local saved = {
    snacks = package.loaded['snacks'],
    telescope = package.loaded['telescope.pickers'],
    fzf = package.loaded['fzf-lua'],
  }
  local function restore()
    package.loaded['snacks'] = saved.snacks
    package.loaded['telescope.pickers'] = saved.telescope
    package.loaded['fzf-lua'] = saved.fzf
  end

  local ok, err = pcall(function()
    package.loaded['snacks'] = false
    package.loaded['telescope.pickers'] = false
    package.loaded['fzf-lua'] = false
    eq(picker.resolve_backend('auto'), 'select')

    local backend, notice = picker.resolve_backend('telescope')
    eq(backend, 'select')
    eq(notice ~= nil, true)

    package.loaded['fzf-lua'] = { fzf_exec = function() end }
    eq(picker.resolve_backend('auto'), 'fzf-lua')

    package.loaded['telescope.pickers'] = { new = function() end }
    eq(picker.resolve_backend('auto'), 'telescope')

    package.loaded['snacks'] = { picker = function() end }
    eq(picker.resolve_backend('auto'), 'snacks')
    eq(picker.resolve_backend('fzf-lua'), 'fzf-lua')
  end)
  restore()
  if not ok then
    error(err)
  end
end

T['picker.insert_or_open_sql opens scratch buffer and inserts into SQL buffers'] = function()
  local win = require('sqmeow.ui.layout').editing_window()
  local prev_buf = vim.api.nvim_win_get_buf(win)
  local scratch_text = vim.api.nvim_create_buf(false, true)
  vim.bo[scratch_text].filetype = 'text'
  vim.api.nvim_win_set_buf(win, scratch_text)
  vim.api.nvim_set_current_win(win)

  local buf = picker.insert_or_open_sql('SELECT 1;', {
    connection = 'dev',
    dialect = 'postgres',
    relation = 'orders',
    schema = 'public',
    label = 'Template',
  })
  eq(vim.bo[buf].filetype, 'sql')
  eq(vim.b[buf].sqmeow_editor, true)
  eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { 'SELECT 1;' })

  picker.insert_or_open_sql('SELECT 2;', {
    connection = 'dev',
    dialect = 'postgres',
    relation = 'orders',
  })
  eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { 'SELECT 1;', '', 'SELECT 2;' })

  if vim.api.nvim_win_is_valid(win) and vim.api.nvim_buf_is_valid(prev_buf) then
    vim.api.nvim_win_set_buf(win, prev_buf)
    vim.api.nvim_set_current_win(win)
  end
  if vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_delete(buf, { force = true })
  end
  if vim.api.nvim_buf_is_valid(scratch_text) then
    vim.api.nvim_buf_delete(scratch_text, { force = true })
  end
end

T['config.validate validates ui.picker values'] = function()
  local config = require('sqmeow.config')
  for _, value in ipairs({ 'auto', 'snacks', 'telescope', 'fzf-lua', 'select' }) do
    eq(config.validate({ ui = { picker = value } }), {})
  end
  local errs = config.validate({ ui = { picker = 'invalid' } })
  eq(#errs, 1)
end

return T
