-- Picker and SQL template tests stub optional picker plugins to run without them.
---@diagnostic disable: duplicate-set-field
local MiniTest = require('mini.test')

local eq = MiniTest.expect.equality
local helpers = require('tests.ui.helpers')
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

T['templates.build omits row-scoped writes for a ClickHouse sorting key'] = function()
  local ids = vim.tbl_map(
    function(item)
      return item.id
    end,
    templates.build({
      schema = 'default',
      relation = 'events',
      columns = {
        { name = 'id', type_name = 'Int64', primary_key = true },
        { name = 'payload', type_name = 'String', primary_key = false },
      },
      indexes = { { primary = true, unique = false, columns = { 'id' } } },
    }, 'clickhouse')
  )
  eq(ids, { 'select', 'insert' })
end

T['templates.build inserts defaults when all columns are generated'] = function()
  local built = templates.build({
    schema = 'public',
    relation = 'sequence_rows',
    columns = {
      { name = 'id', type_name = 'bigint', primary_key = true, generated = true },
    },
  }, 'postgres')
  eq(built[2].sql, 'INSERT INTO "public"."sequence_rows" DEFAULT VALUES\nRETURNING *;')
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

T['picker.build_items separates relations from columns'] = function()
  local items = picker.build_items(sample_schema)
  eq(#items, 2)
  eq(items[1].kind, 'table')
  eq(items[1].label, 'orders')
  eq(items[1].qualified, '"public"."orders"')
  eq(items[2].kind, 'view')
  eq(items[2].label, 'active_orders')
  local columns = picker.build_items(sample_schema, true, items[1].table)
  eq(#columns, 4)
  eq(columns[1].kind, 'column')
  eq(columns[1].label, 'id')
  eq(columns[1].qualified, '"public"."orders"."id"')
  eq(columns[1].sub, 'int4')
  local all = picker.build_items(sample_schema, true)
  eq(#all, 5)
  eq(all[1].label, 'orders.id')
  eq(all[5].qualified, '"public"."active_orders"."id"')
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

T['fzf picker drills into columns, returns to relations, and reuses loaded structure'] = function()
  local catalog = vim.deepcopy(sample_schema)
  for _, tbl in ipairs(catalog.tables) do
    tbl.columns = nil
    tbl.indexes = nil
    tbl.foreign_keys = nil
  end
  local collected, loaded = 0, 0
  local schema = require('sqmeow.core.schema')
  helpers.stub(schema, 'collect', function(_, callback, catalog_only)
    eq(catalog_only, true)
    collected = collected + 1
    callback(catalog)
    return true
  end)
  local finish_load
  helpers.stub(schema, 'load_structure', function(conn_id, tbl, done)
    eq(conn_id, 1)
    loaded = loaded + 1
    finish_load = function(err)
      if not err then
        tbl.columns = vim.deepcopy(sample_table.columns)
        tbl.indexes = vim.deepcopy(sample_table.indexes)
        tbl.foreign_keys = vim.deepcopy(sample_table.foreign_keys)
      end
      done(err)
    end
  end)
  local prompt
  helpers.stub(package.loaded, 'fzf-lua.shell', {
    stringify_data = function(fn)
      prompt = fn
      return 'prompt-command'
    end,
  })
  helpers.stub(package.loaded, 'fzf-lua.utils', {
    fzf_version = function()
      return { 0, 75, 0 }
    end,
    has = function()
      return true
    end,
  })
  local calls = {}
  helpers.stub(package.loaded, 'fzf-lua', {
    fzf_exec = function(lines, opts)
      calls[#calls + 1] = { lines = lines, opts = opts }
    end,
  })
  helpers.stub(vim.ui, 'select', function()
    error('unexpected fallback')
  end)
  local function wait_call(n)
    helpers.wait_for('fzf picker should open', function()
      return #calls >= n
    end)
    return calls[n]
  end
  assert(picker.open_find({ picker = 'fzf-lua' }))
  local relations = wait_call(1)
  local function reload()
    local lines, finished = {}, false
    relations.lines(function(line)
      if line then
        lines[#lines + 1] = line
      else
        finished = true
      end
    end)
    return lines,
      function()
        helpers.wait_for('fzf reload should finish', function()
          return finished
        end)
        eq(#calls, 1)
        return lines
      end
  end
  local buf = vim.api.nvim_create_buf(false, true)
  MiniTest.finally(function()
    vim.api.nvim_buf_delete(buf, { force = true })
  end)
  relations.opts.winopts.on_create({ bufnr = buf })
  local terminal_maps = {}
  for _, map in ipairs(vim.api.nvim_buf_get_keymap(buf, 't')) do
    terminal_maps[map.lhs] = map.rhs
  end
  eq(terminal_maps['<C-L>'] or terminal_maps['<C-l>'], '<C-L>')
  local back_map = vim.api.nvim_buf_call(buf, function()
    return vim.fn.maparg('<M-h>', 't', false, true)
  end)
  eq(back_map.buffer, 1)
  eq(back_map.rhs, '<M-h>')
  local actions = relations.opts.actions
  eq(actions['ctrl-l'].reload, true)
  eq(actions['alt-h'].reload, true)
  eq(actions['ctrl-l'].postfix, 'clear-query')
  eq(relations.opts.keymap.fzf.load, 'transform-prompt:prompt-command')
  local _, wait_reload = reload()
  local relation_lines = wait_reload()
  eq(#relation_lines, 2)
  eq(prompt(), 'Tables & Views [dev]> ')
  eq(loaded, 0)

  actions['ctrl-l'].fn({})
  _, wait_reload = reload()
  eq(wait_reload(), relation_lines)
  eq(loaded, 0)

  actions['ctrl-l'].fn({ relation_lines[1] })
  local column_lines
  column_lines, wait_reload = reload()
  eq(#column_lines, 0)
  finish_load('could not load structure')
  eq(wait_reload(), relation_lines)
  eq(prompt(), 'Tables & Views [dev]> ')
  eq(loaded, 1)

  actions['ctrl-l'].fn({ relation_lines[1] })
  column_lines, wait_reload = reload()
  eq(#column_lines, 0)
  finish_load()
  eq(#wait_reload(), 4)
  eq(column_lines[1]:find('orders', 1, true), nil)
  eq(prompt(), 'Columns [orders]> ')
  eq(loaded, 2)
  actions['alt-h'].fn({ column_lines[1] })
  _, wait_reload = reload()
  eq(wait_reload(), relation_lines)
  eq(prompt(), 'Tables & Views [dev]> ')

  actions['ctrl-l'].fn({ relation_lines[1] })
  _, wait_reload = reload()
  eq(wait_reload(), column_lines)
  actions['alt-h'].fn({ column_lines[1] })
  _, wait_reload = reload()
  eq(wait_reload(), relation_lines)
  actions['alt-t'].fn({ relation_lines[1] })
  local sql = wait_call(2)
  eq(#sql.lines, 5)
  eq(sql.opts.prompt, 'SQL Template [orders]> ')
  eq(collected, 1)
  eq(loaded, 2)
end

T['fzf all-column search respects configured action keys'] = function()
  local cfg = require('sqmeow.config').get()
  helpers.stub(cfg, 'keymaps', { picker = { back = '<C-b>', open_templates = false } })
  helpers.stub(require('sqmeow.core.schema'), 'collect', function(_, callback, catalog_only)
    eq(catalog_only, false)
    callback(vim.deepcopy(sample_schema))
    return true
  end)
  local found
  helpers.stub(package.loaded, 'fzf-lua.shell', {})
  helpers.stub(package.loaded, 'fzf-lua.utils', {})
  helpers.stub(package.loaded, 'fzf-lua', {
    fzf_exec = function(lines, opts)
      found = { lines = lines, opts = opts }
    end,
  })
  assert(picker.open_find({ picker = 'fzf-lua', columns = true }))
  helpers.wait_for('column picker should open', function()
    return found ~= nil
  end)
  local function contents()
    local lines = {}
    found.lines(function(line)
      if line then
        lines[#lines + 1] = line
      end
    end)
    return lines
  end
  local lines = contents()
  eq(found.opts.fzf_opts['--header-lines'], 1)
  eq(#lines, 6)
  eq(lines[1], '0\tColumns [public]')
  eq(lines[2]:find('orders.id', 1, true) ~= nil, true)
  eq(found.opts.actions['ctrl-b'] ~= nil, true)
  eq(found.opts.actions['alt-h'], nil)
  eq(found.opts.actions['alt-t'], nil)
  local original = found
  found.opts.actions['ctrl-b'].fn({ lines[2] })
  lines = contents()
  eq(found, original)
  eq(#lines, 3)
  eq(lines[1], '0\tTables & Views [dev]')
end

T['picker reuses only an empty SQL buffer pinned to the target connection'] = function()
  local win = require('sqmeow.ui.layout').editing_window()
  local prev_buf = vim.api.nvim_win_get_buf(win)
  local buf = vim.api.nvim_create_buf(false, false)
  local hidden = vim.o.hidden
  local opened = {}
  local split
  MiniTest.finally(function()
    vim.o.hidden = hidden
    if split and split ~= win then
      vim.api.nvim_win_close(split, true)
    end
    vim.bo[buf].modified = false
    vim.api.nvim_win_set_buf(win, prev_buf)
    vim.api.nvim_buf_delete(buf, { force = true })
    for _, scratch in ipairs(opened) do
      vim.api.nvim_buf_delete(scratch, { force = true })
    end
  end)
  vim.bo[buf].filetype = 'sql'
  vim.b[buf].sqmeow_connection = 'dev'
  vim.api.nvim_win_set_buf(win, buf)

  local buf1 = picker.insert_or_open_sql('-- @param id int\nDELETE FROM orders WHERE id = :id;', {
    connection = 'dev',
    dialect = 'postgres',
    relation = 'orders',
    schema = 'public',
    label = 'Template',
  })
  eq(buf1, buf)

  local original = { 'SELECT', '', '  1;' }
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, original)
  vim.api.nvim_win_set_cursor(win, { 2, 0 })
  vim.o.hidden = false
  local buf2
  buf2, split = picker.insert_or_open_sql('SELECT 2;', {
    connection = 'dev',
    dialect = 'postgres',
    relation = 'orders',
  })
  eq(buf2 ~= buf, true)
  opened[#opened + 1] = buf2
  eq(split ~= win, true)
  eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), original)
  eq(vim.b[buf2].sqmeow_connection, 'dev')

  vim.api.nvim_buf_set_lines(buf2, 0, -1, false, { '' })
  local buf3 = picker.insert_or_open_sql('SELECT 3;', {
    connection = 'prod',
    dialect = 'postgres',
    relation = 'orders',
  })
  eq(buf3 ~= buf2, true)
  opened[#opened + 1] = buf3
  eq(vim.b[buf3].sqmeow_connection, 'prod')
end

T['a template selected from another connection runs there from an unbound editor'] = function()
  local connection = require('sqmeow.api.connection')
  local query = require('sqmeow.api.query')
  local state = require('sqmeow.core.state')
  local old_current = state.current
  local dev = helpers.connect('sqlite::memory:', { name = 'picker-dev' })
  local prod = helpers.connect('sqlite::memory:', { name = 'picker-prod' })
  MiniTest.finally(function()
    require('sqmeow.ui.result').close()
    connection.disconnect(dev)
    connection.disconnect(prod)
    if old_current then
      connection.use(old_current)
    end
  end)
  for _, id in ipairs({ dev, prod }) do
    eq(
      helpers.run('CREATE TABLE orders(id INTEGER PRIMARY KEY); INSERT INTO orders VALUES (1)', {
        conn_id = id,
        history = false,
      }).state,
      'done'
    )
  end

  local win = require('sqmeow.ui.layout').editing_window()
  local original = vim.api.nvim_win_get_buf(win)
  local buf = helpers.temp_buf()
  local scratch
  MiniTest.finally(function()
    vim.api.nvim_win_set_buf(win, original)
    if scratch and scratch ~= buf then
      vim.api.nvim_buf_delete(scratch, { force = true })
    end
  end)
  vim.bo[buf].filetype = 'sql'
  vim.api.nvim_win_set_buf(win, buf)
  connection.use(prod)

  helpers.stub(vim.ui, 'select', function(items, _, choose)
    choose(vim.iter(items):find(function(item)
      return item.id == 'delete'
    end))
    scratch = vim.api.nvim_win_get_buf(win)
  end)
  helpers.stub(vim.ui, 'input', function(_, reply)
    reply('1')
  end)
  assert(
    require('sqmeow.api.view').template({ conn_id = dev, relation = 'orders', picker = 'select' })
  )
  helpers.wait_for('the DELETE template should open', function()
    return scratch ~= nil
  end)
  eq(scratch ~= buf, true)
  eq(vim.b[scratch].sqmeow_connection, 'picker-dev')
  eq(vim.b[buf].sqmeow_connection, nil)
  local previous_call = state.call.call_id
  query.execute_buffer()
  helpers.wait_for('the generated DELETE should finish', function()
    return state.call.call_id ~= previous_call and state.call.state == 'done'
  end)
  eq(state.call.conn_id, dev)
  eq(helpers.run('SELECT * FROM orders', { conn_id = dev, history = false }).rows, 0)
  eq(helpers.run('SELECT * FROM orders', { conn_id = prod, history = false }).rows, 1)
end

T['the object picker opens an ERD for a view'] = function()
  local erd = require('sqmeow.ui.erd')
  local id = helpers.connect('sqlite::memory:', { name = 'picker-view' })
  MiniTest.finally(function()
    erd.close()
    require('sqmeow.ui.result').close()
    require('sqmeow.api.connection').disconnect(id)
  end)
  eq(
    helpers.run('CREATE VIEW orders AS SELECT 1 AS id', { conn_id = id, history = false }).state,
    'done'
  )
  helpers.stub(vim.ui, 'select', function(items, _, choose)
    choose(vim.iter(items):find(function(item)
      return item.kind == 'view' or item.label == 'Open ERD'
    end))
  end)
  assert(require('sqmeow.api.view').find({ conn_id = id, picker = 'select' }))
  helpers.wait_for('the selected view should be drawn', function()
    local view = erd.state()
    return view ~= nil and view.drawing ~= nil
  end)
  local relations = erd.state().drawing.schema.tables
  eq(#relations, 1)
  eq(relations[1].relation, 'orders')
  eq(relations[1].kind, 'view')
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
