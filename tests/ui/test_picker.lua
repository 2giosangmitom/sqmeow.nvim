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
    {
      name = 'id',
      type_name = 'int4',
      nullable = false,
      primary_key = true,
      default = "nextval('orders_id_seq'::regclass)",
    },
    { name = 'user_id', type_name = 'int4', nullable = false, primary_key = false },
    { name = 'total', type_name = 'numeric', nullable = true, primary_key = false },
    { name = 'active', type_name = 'bool', nullable = false, primary_key = false },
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
  tables = {
    sample_table,
    {
      schema = 'public',
      relation = 'active_orders',
      kind = 'view',
      columns = {
        { name = 'id', type_name = 'int4', nullable = false, primary_key = false },
      },
    },
  },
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
  eq(by_id.insert.sql:find('-- @param user_id int', 1, true) ~= nil, true)
  eq(by_id.insert.sql:find('-- @param total float', 1, true) ~= nil, true)
  eq(by_id.insert.sql:find('-- @param active bool', 1, true) ~= nil, true)
  eq(by_id.insert.sql:find('-- @param id ', 1, true), nil)
  eq(by_id.insert.sql:find('RETURNING *;', 1, true) ~= nil, true)

  eq(by_id.update ~= nil, true)
  eq(by_id.update.sql:find('WHERE "id" = :id', 1, true) ~= nil, true)

  eq(by_id.delete ~= nil, true)
  eq(
    by_id.delete.sql:find('DELETE FROM "public"."orders"\nWHERE "id" = :id;', 1, true) ~= nil,
    true
  )
end

T['templates.build respects dialect limit, alias, and returning syntax'] = function()
  local mssql = templates.build(sample_table, 'mssql')
  eq(mssql[1].sql:find('SELECT TOP (100)', 1, true) ~= nil, true)

  local oracle = templates.build(sample_table, 'oracle')
  eq(oracle[1].sql:find('FETCH FIRST 100 ROWS ONLY;', 1, true) ~= nil, true)
  eq(oracle[2].sql:find('FROM "public"."orders" t', 1, true) ~= nil, true)
  eq(oracle[2].sql:find('LEFT JOIN "public"."users" r1 ON', 1, true) ~= nil, true)
  eq(oracle[2].sql:find(' AS ', 1, true), nil)

  local mysql = templates.build(sample_table, 'mysql')
  local ins = vim.tbl_filter(function(item)
    return item.id == 'insert'
  end, mysql)[1]
  eq(ins.sql:find('RETURNING', 1, true), nil)
end

T['templates.build keeps non-generated PKs in INSERT and omits UPDATE/DELETE without PK'] = function()
  local manual_pk = {
    schema = 'public',
    relation = 'countries',
    columns = {
      { name = 'code', type_name = 'text', nullable = false, primary_key = true },
      { name = 'name', type_name = 'text', nullable = false, primary_key = false },
    },
  }
  local built = templates.build(manual_pk, 'postgres')
  local ins = vim.tbl_filter(function(item)
    return item.id == 'insert'
  end, built)[1]
  eq(ins.sql:find('-- @param code text', 1, true) ~= nil, true)
  eq(ins.sql:find('-- @param name text', 1, true) ~= nil, true)

  local no_pk = {
    schema = 'public',
    relation = 'events',
    columns = {
      { name = 'kind', type_name = 'text', nullable = false, primary_key = false },
      { name = 'payload', type_name = 'text', nullable = true, primary_key = false },
    },
  }
  local no_pk_ids = vim.tbl_map(function(item)
    return item.id
  end, templates.build(no_pk, 'postgres'))
  eq(vim.tbl_contains(no_pk_ids, 'update'), false)
  eq(vim.tbl_contains(no_pk_ids, 'delete'), false)
end

T['templates.build sanitizes digit-leading and colliding parameter names'] = function()
  local tricky = {
    schema = 'public',
    relation = 'metrics',
    columns = {
      { name = '2025', type_name = 'int4', primary_key = false },
      { name = 'a-b', type_name = 'text', primary_key = false },
      { name = 'a_b', type_name = 'text', primary_key = false },
      { name = 'a_b_2', type_name = 'text', primary_key = false },
    },
  }
  local built = templates.build(tricky, 'postgres')
  local ins = vim.tbl_filter(function(item)
    return item.id == 'insert'
  end, built)[1]
  eq(ins.sql:find('-- @param p_2025 int', 1, true) ~= nil, true)
  eq(ins.sql:find('-- @param a_b text', 1, true) ~= nil, true)
  eq(ins.sql:find('-- @param a_b_2 text', 1, true) ~= nil, true)
  eq(ins.sql:find('-- @param a_b_2_2 text', 1, true) ~= nil, true)
end

T['templates.format_preview includes columns, case-exact FK badges, and indexes'] = function()
  local lines = templates.format_preview({
    schema = 'public',
    relation = 'items',
    columns = {
      { name = 'OwnerID', type_name = 'int4', nullable = false, primary_key = false },
      { name = 'ownerid', type_name = 'int4', nullable = true, primary_key = false },
    },
    foreign_keys = {
      { columns = { 'OwnerID' }, referenced = { 'id' }, target_relation = 'users' },
    },
    indexes = {
      { name = 'items_owner_idx', columns = { 'OwnerID' }, primary = false, unique = false },
    },
  })
  eq(lines[1], '# public.items')
  eq(lines[4]:find('FK -> users.id', 1, true) ~= nil, true)
  eq(lines[5]:find('FK ->', 1, true), nil)
  eq(table.concat(lines, '\n'):find('[INDEX] items_owner_idx (OwnerID)', 1, true) ~= nil, true)
end

T['picker.build_items lists tables, views, and qualified columns'] = function()
  local items = picker.build_items(sample_schema)
  eq(#items, 7)
  eq(items[1].kind, 'table')
  eq(items[1].label, 'orders')
  eq(items[1].qualified, '"public"."orders"')
  eq(items[2].kind, 'column')
  eq(items[2].label, 'orders.id')
  eq(items[2].qualified, '"public"."orders"."id"')
  eq(items[2].sub, 'int4')
  eq(items[6].kind, 'view')
  eq(items[6].label, 'active_orders')
  eq(items[7].qualified, '"public"."active_orders"."id"')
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

T['picker.insert_or_open_sql isolates different connections and conflicting @param headers'] = function()
  local win = require('sqmeow.ui.layout').editing_window()
  local prev_buf = vim.api.nvim_win_get_buf(win)
  local scratch_text = vim.api.nvim_create_buf(false, true)
  vim.bo[scratch_text].filetype = 'text'
  vim.api.nvim_win_set_buf(win, scratch_text)
  vim.api.nvim_set_current_win(win)

  local buf1 = picker.insert_or_open_sql('-- @param id int\nDELETE FROM orders WHERE id = :id;', {
    connection = 'dev',
    dialect = 'postgres',
    relation = 'orders',
    schema = 'public',
    label = 'Template',
  })
  eq(vim.bo[buf1].filetype, 'sql')
  eq(vim.b[buf1].sqmeow_connection, 'dev')

  -- Plain SELECT on the same connection reuses the buffer.
  local same_buf = picker.insert_or_open_sql('SELECT 2;', {
    connection = 'dev',
    dialect = 'postgres',
    relation = 'orders',
  })
  eq(same_buf, buf1)

  -- Another parameterized template opens a fresh buffer to avoid duplicate -- @param headers.
  local buf2 = picker.insert_or_open_sql('-- @param id int\nDELETE FROM orders WHERE id = :id;', {
    connection = 'dev',
    dialect = 'postgres',
    relation = 'orders',
  })
  eq(buf2 ~= buf1, true)

  -- A template for a different connection opens a fresh buffer bound to that connection.
  local buf3 = picker.insert_or_open_sql('SELECT 3;', {
    connection = 'prod',
    dialect = 'postgres',
    relation = 'orders',
  })
  eq(buf3 ~= buf2, true)
  eq(vim.b[buf3].sqmeow_connection, 'prod')

  if vim.api.nvim_win_is_valid(win) and vim.api.nvim_buf_is_valid(prev_buf) then
    vim.api.nvim_win_set_buf(win, prev_buf)
    vim.api.nvim_set_current_win(win)
  end
  for _, b in ipairs({ buf1, buf2, buf3, scratch_text }) do
    if vim.api.nvim_buf_is_valid(b) then
      vim.api.nvim_buf_delete(b, { force = true })
    end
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
