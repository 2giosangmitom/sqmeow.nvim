-- The MySQL adapter through the plugin, the engine and a real server.

local MiniTest = require('mini.test')
local db = require('tests.integration.helpers')
local eq = require('tests.integration.cases.assert').eq
local cell_is = require('tests.integration.cases.assert').cell_is
local contains = require('tests.integration.cases.assert').contains
local refused_by_driver = require('tests.integration.cases.assert').refused_by_driver
local HEADER = require('tests.integration.cases.native_bind').HEADER
local native_bind = require('tests.integration.cases.native_bind').add
local query_buffers = require('tests.integration.cases.query_buffers').add
local backtick = require('tests.integration.cases.relationships').backtick
local relationships = require('tests.integration.cases.relationships').add
local server_smoke = require('tests.integration.cases.server_smoke').add
local sql_crud = require('tests.integration.cases.sql_crud').add
local sql_safety = require('tests.integration.cases.sql_safety').add
local suite = require('tests.integration.cases.suite')
local server_url = require('tests.integration.servers').server_url

local T, ctx = suite.new(server_url('mysql'))

sql_crud(T, {
  create = 'create table sqmeow_crud_smoke (id int primary key, name varchar(32)) engine = InnoDB',
  prepare = true,
})
sql_safety(
  T,
  { create = 'create temporary table sqmeow_rollback_smoke (id int primary key, name varchar(32))' }
)
native_bind(T, {
  sql = HEADER .. 'select cast(:text as char), cast(:text as char), cast(:missing as signed)',
  text = "it's \\ data; ' OR true -- $1 ?",
})
relationships(T, { quote = backtick })
query_buffers(T, ctx.url, {
  source = "SELECT 'a;b' AS note;\n/* ; */ SELECT 2 AS n;",
  lines = { 0, 1 },
  markers = { "'a;b'", '2 AS n' },
  cap = 'select 1 union all select 2',
})
server_smoke(T, ctx.url, { dialect = 'mysql', query = 'select 42 as answer', values = { '42' } })

T['connects and reports its dialect'] = function()
  eq(ctx.connection.dialect, 'mysql')
end

T['refuses a server that is not there'] = function()
  refused_by_driver(db.connect('mysql://nobody@127.0.0.1:1/none', { keep = false }))
end

T['selects rows with their columns'] = function()
  local result = db.run("select 1 as id, 'alice' as name")
  eq(db.names(result), { 'id', 'name' })
  cell_is(result, 1, 1, 'integer', '1')
  cell_is(result, 1, 2, 'text', 'alice')
end

T['SQL templates omit auto-increment and generated columns'] = function()
  db.run('drop table if exists sqmeow_templates')
  db.run([[
    create table sqmeow_templates (
      id int primary key auto_increment,
      qty int not null,
      doubled int generated always as (qty * 2) stored
    )
  ]])
  MiniTest.finally(function()
    db.run('drop table sqmeow_templates')
  end)
  local structure = db.structure(db.default_schema(), 'sqmeow_templates')
  eq(structure.error, nil, structure.error)
  eq(structure.columns[1].generated, true)
  eq(structure.columns[3].generated, true)

  local built = require('sqmeow.core.templates').build(structure, 'mysql')
  local insert = assert(vim.iter(built):find(function(template)
    return template.id == 'insert'
  end))
  db.run(insert.sql, { parameters = { qty = '3' } })
  cell_is(db.run('select doubled from sqmeow_templates'), 1, 1, 'integer', '6')
end

T['drawer u selects a database from a server-wide connection'] = function()
  local drawer = require('sqmeow.ui.drawer')
  local state = require('sqmeow.core.state')
  local observer = db.conn
  local schema = assert(db.default_schema(), 'the MySQL test URL should select a database')
  local url = ctx.url:gsub('^(%w+://[^/?#]*)/[^?#]*', '%1/', 1)
  local cluster = db.open(url, { name = 'mysql-all-databases', keep = false })
  vim.cmd('new')
  local editor = vim.api.nvim_get_current_buf()
  vim.bo[editor].filetype = 'sql'
  MiniTest.finally(function()
    drawer.close()
    vim.api.nvim_buf_delete(editor, { force = true })
    db.disconnect(cluster.id)
    state.set_current(observer)
    db.conn = observer
  end)

  local win = drawer.open()
  drawer.expand(cluster.id, {})
  db.wait('MySQL databases to reach the drawer', function()
    return drawer.cached_nodes(cluster.id, {})
  end)
  local lines = vim.fn.range(1, vim.api.nvim_buf_line_count(drawer.buffer()))
  local line = vim.iter(lines):find(function(i)
    vim.api.nvim_win_set_cursor(win, { i, 0 })
    local node = drawer.current_node()
    return node and node.conn_id == cluster.id and node.kind == 'database' and node.name == schema
  end)
  assert(line, 'the selected MySQL database should be visible in the drawer')

  vim.api.nvim_set_current_win(win)
  vim.api.nvim_feedkeys('u', 'mx', false)
  local child = assert(state.child_connection(cluster.id, schema))
  db.wait('selected MySQL database to connect', function()
    return child.state ~= 'connecting'
  end)
  eq(child.state, 'connected', child.error)
  eq(vim.b[editor].sqmeow_connection, child.name)

  db.conn = nil
  local opts = { source_buf = editor }
  db.run('create temporary table sqmeow_switch_probe (id int)', opts)
  local result = db.run('select database(), count(*) from sqmeow_switch_probe', opts)
  cell_is(result, 1, 1, 'text', schema)
  cell_is(result, 1, 2, 'integer', '0')
end

T['routine source preserves function and procedure bodies'] = function()
  local schema = db.default_schema()
  db.run('drop function if exists sqmeow_source_func')
  db.run('drop procedure if exists sqmeow_source_proc')
  db.run('create function sqmeow_source_func(v int) returns int deterministic return v + 17')
  db.run("create procedure sqmeow_source_proc() begin select 'procedure body'; end")
  local fn = db.routine_source(schema, 'sqmeow_source_func', 'function')
  contains(fn.source, 'FUNCTION')
  contains(fn.source, 'v + 17')
  local procedure = db.routine_source(schema, 'sqmeow_source_proc', 'procedure')
  contains(procedure.source, 'procedure body')
  assert(
    db.routine_source(schema, "sqmeow_source_func`'--", 'function').error,
    'the quoted name should not resolve to an existing function'
  )
  db.run('drop function sqmeow_source_func')
  db.run('drop procedure sqmeow_source_proc')
end

T['procedure results keep each schema and value'] = function()
  db.run('drop procedure if exists audit_multi_results')
  db.run('create procedure audit_multi_results() begin select 1 as a; select 2 as b, 3 as c; end')
  local call = db.run('call audit_multi_results()')
  local tabular = vim.tbl_filter(function(result)
    return #(result.columns or {}) > 0
  end, (call.results or { call }))
  eq(#tabular, 2)
  eq(tabular[1].columns[1].name, 'a')
  eq(tabular[2].columns[1].name, 'b')
  eq(tabular[2].columns[2].name, 'c')
  cell_is(tabular[2], 1, 2, 'integer', '3')
  db.run('drop procedure audit_multi_results')
end

T['cancellation after insert preserves success and reuse'] = function()
  db.run('drop table if exists audit_late_cancel')
  db.run('create table audit_late_cancel (id int)')
  db.run('drop procedure if exists audit_late_write')
  db.run(
    'create procedure audit_late_write() begin insert into audit_late_cancel values (1); do sleep(0.3); end'
  )
  local call_id = db.execute('call audit_late_write()').call_id
  db.sleep(100)
  db.cancel(call_id)
  local outcome = db.wait_call(call_id)
  eq(outcome.state, 'done', 'a completed write must keep its success: ' .. tostring(outcome.error))
  eq(db.run('select * from audit_late_cancel').count, 1)
  db.run('drop procedure audit_late_write')
  db.run('drop table audit_late_cancel')
end

T['read cancellation keeps the connection usable'] = function()
  local call_id = db.execute('select sleep(2), 1').call_id
  db.sleep(100)
  db.cancel(call_id)
  local outcome = db.wait_call(call_id)
  if outcome.state ~= 'cancelled' then
    -- MySQL may answer SLEEP's documented interrupted value instead of ER_QUERY_INTERRUPTED.
    eq(outcome.state, 'done', outcome.error)
    cell_is(outcome, 1, 1, 'integer', '1')
    assert(outcome.elapsed_ms < 1000, outcome.elapsed_ms .. ' ms')
  end
  db.run('select 1')
end

T['atomic edits reject a hidden commit before changing rows'] = function()
  db.run('create temporary table guarded_apply (id int primary key, value int)')
  db.run('insert into guarded_apply values (1, 10)')
  local held = db.run('select * from guarded_apply')
  local done =
    db.apply({ 'update guarded_apply set value = 20 where id = 1; commit' }, held.call_id)
  assert(done.error, 'a hidden commit must be refused')
  cell_is(db.run('select value from guarded_apply'), 1, 1, 'integer', '10')
  db.run('drop temporary table guarded_apply')
end

T['a cancelled edit batch is not committed on reuse'] = function()
  local observer = db.conn
  db.run('drop table if exists abandoned_apply')
  db.run('create table abandoned_apply (id int primary key, value int) engine = InnoDB')
  db.run('insert into abandoned_apply values (1, 10)')
  local worker = db.connect(ctx.url, { keep = false })
  local session = db.run('select cast(connection_id() as signed)', { conn_id = worker.id })
  local id = session.cells[1][1].value
  local handle = db.apply_start({
    'update abandoned_apply set value = 20 where id = 1',
    'select sleep(2) /* sqmeow_abandoned_apply */',
  }, session.call_id, { conn = worker.id })
  local active = false
  for _ = 1, 300 do
    if active then
      break
    end
    local seen = db.run(
      'select count(*) from information_schema.processlist where id = '
        .. id
        .. " and info = 'select sleep(2) /* sqmeow_abandoned_apply */'",
      { conn_id = observer }
    )
    active = seen.cells[1][1].value == '1'
    if not active then
      db.sleep(10)
    end
  end
  assert(active, 'the update must reach the server before the apply is cancelled')
  db.cancel(session.call_id)
  assert(db.apply_wait(handle, 5000).error, 'a cancelled apply reports it')
  local reuse = db.apply(
    { 'update abandoned_apply set value = 30 where id = 1' },
    session.call_id,
    { conn = worker.id }
  )
  db.disconnect(worker.id)
  -- A locking read waits for the cancelled transaction to release its row lock.
  local rows = db.run(
    'select value from abandoned_apply where id = 1 for update',
    { conn_id = observer, timeout = 5000 }
  )
  local value = rows.cells[1][1].value
  assert(value ~= '20', 'the cancelled edit must not be committed')
  eq(value, reuse.error and '10' or '30', 'reuse: ' .. tostring(reuse.error))
  db.run('drop table abandoned_apply', { conn_id = observer })
end

T['a read-only connection is refused writes by the server'] = function()
  db.run('drop table if exists read_only_target')
  db.run('create table read_only_target (id int)')
  db.run('drop function if exists read_only_probe')
  db.run(
    'create function read_only_probe() returns int deterministic modifies sql data begin insert into read_only_target values (1); return 1; end'
  )
  local writer = db.conn
  local reader = db.open(ctx.url, { read_only = true })
  MiniTest.finally(function()
    db.disconnect(reader.id)
    db.conn = writer
  end)
  db.run('select 1')
  contains(db.fail('create table read_only_probe (id int)'), 'read-only')
  -- A read the statement check lets through is still refused by the session.
  contains(db.fail('select read_only_probe()'), 'READ ONLY')
  db.run('drop function read_only_probe', { conn_id = writer })
  db.run('drop table read_only_target', { conn_id = writer })
end

return T
