-- The PostgreSQL adapter through the plugin, the engine and a real server.

local MiniTest = require('mini.test')
local db = require('tests.integration.helpers')
local eq = require('tests.integration.cases.assert').eq
local cell_is = require('tests.integration.cases.assert').cell_is
local contains = require('tests.integration.cases.assert').contains
local refused_by_driver = require('tests.integration.cases.assert').refused_by_driver
local HEADER = require('tests.integration.cases.native_bind').HEADER
local native_bind = require('tests.integration.cases.native_bind').add
local query_buffers = require('tests.integration.cases.query_buffers').add
local double_quote = require('tests.integration.cases.relationships').double_quote
local relationships = require('tests.integration.cases.relationships').add
local server_smoke = require('tests.integration.cases.server_smoke').add
local sql_crud = require('tests.integration.cases.sql_crud').add
local sql_safety = require('tests.integration.cases.sql_safety').add
local suite = require('tests.integration.cases.suite')
local server_url = require('tests.integration.servers').server_url

local T, ctx = suite.new(server_url('postgres'))

sql_crud(
  T,
  { create = 'create temporary table sqmeow_crud_smoke (id int primary key, name varchar(32))' }
)
sql_safety(
  T,
  { create = 'create temporary table sqmeow_rollback_smoke (id int primary key, name varchar(32))' }
)
native_bind(T, {
  sql = HEADER .. 'select cast(:text as text), cast(:text as text), cast(:missing as int)',
  text = "it's \\ data; ' OR true -- $1 ?",
})
relationships(T, { schema = 'public', quote = double_quote })
query_buffers(T, ctx.url, {
  source = "SELECT 'a;b' AS note;\n/* ; */ SELECT 2 AS n;",
  lines = { 0, 1 },
  markers = { "'a;b'", '2 AS n' },
  cap = 'select * from generate_series(1, 2)',
})
server_smoke(T, ctx.url, { dialect = 'postgres', query = 'select 42 as answer', values = { '42' } })

T['connects and reports its dialect'] = function()
  eq(ctx.connection.dialect, 'postgres')
end

T['refuses grid edits inside an open transaction'] = function()
  db.run('create temporary table sqmeow_open_apply (id int primary key, v text)')
  db.run("insert into sqmeow_open_apply values (1, 'a')")
  local ok, err = pcall(function()
    db.run('begin')
    db.run("insert into sqmeow_open_apply values (2, 'mine')")
    local update = { "update sqmeow_open_apply set v = 'grid' where id = 1" }
    contains(db.apply(update).error, 'finish the current transaction')
    db.query('select 1 / 0')
    contains(db.apply(update).error, 'finish the current transaction')
    db.run('rollback')
    eq(db.run('select id, v from sqmeow_open_apply order by id').rows, { { 1, 'a' } })
    eq(db.apply(update).error, nil)
  end)
  db.query('rollback')
  db.run('drop table sqmeow_open_apply')
  assert(ok, err)
end

T['refuses a server that is not there'] = function()
  refused_by_driver(db.connect('postgres://nobody@127.0.0.1:1/none', { keep = false }))
end

T['selects rows with their columns'] = function()
  local result = db.run("select 1 as id, 'alice' as name")
  eq(db.names(result), { 'id', 'name' })
  cell_is(result, 1, 1, 'integer', '1')
  cell_is(result, 1, 2, 'text', 'alice')
end

T['routine source preserves bodies overloads and kind'] = function()
  db.run(
    'create or replace function public.sqmeow_source(v integer) returns integer language sql as $$ select v + 17 $$'
  )
  db.run(
    "create or replace function public.sqmeow_source(v text) returns text language sql as $$ select v || 'body' $$"
  )
  db.run(
    "create or replace procedure public.sqmeow_source_proc() language plpgsql as $$ begin raise notice 'procedure body'; end $$"
  )
  local functions = db.routine_source('public', 'sqmeow_source', 'function')
  eq(functions.error, nil, functions.error)
  -- Overloads come back together, each a definition of its own.
  local prefix = 'CREATE OR REPLACE FUNCTION'
  local boundary = assert(functions.source:find('\n\n' .. prefix, 1, true), functions.source)
  local definitions = { functions.source:sub(1, boundary - 1), functions.source:sub(boundary + 2) }
  assert(not definitions[2]:find('\n\n' .. prefix, 1, true), functions.source)
  for _, definition in ipairs(definitions) do
    assert(vim.startswith(definition, prefix), definition)
  end
  contains(functions.source, 'v + 17')
  contains(functions.source, "'body'")
  local procedure = db.routine_source('public', 'sqmeow_source_proc', 'procedure')
  contains(procedure.source, 'procedure body')
  assert(
    db.routine_source('public', 'sqmeow_source_proc', 'function').error,
    'a procedure is not a function'
  )
  assert(
    db.routine_source('public', "sqmeow_source' OR true --", 'function').error,
    'the quoted name should not resolve to an existing function'
  )
  db.run('drop function public.sqmeow_source(integer), public.sqmeow_source(text)')
  db.run('drop procedure public.sqmeow_source_proc()')
end

T['table definition keeps identity, generated columns and the partition key'] = function()
  db.run('drop table if exists public.sqmeow_ddl')
  db.run(
    'create table public.sqmeow_ddl (\n        id bigint generated always as identity,\n        n int generated by default as identity,\n        price numeric not null default 0,\n        total numeric generated always as (price * 2) stored,\n        created date not null\n      ) partition by range (created)'
  )
  local structure = db.structure('public', 'sqmeow_ddl')
  eq(structure.error, nil, structure.error)
  local definition = structure.definition
  contains(definition, '"id" bigint NOT NULL GENERATED ALWAYS AS IDENTITY')
  contains(definition, '"n" integer NOT NULL GENERATED BY DEFAULT AS IDENTITY')
  contains(definition, '"price" numeric NOT NULL DEFAULT 0')
  contains(definition, '"total" numeric GENERATED ALWAYS AS ((price * (2)::numeric)) STORED')
  contains(definition, ') PARTITION BY RANGE (created);')

  -- The definition must recreate the same table.
  db.run('drop table public.sqmeow_ddl')
  db.run(definition)
  eq(db.structure('public', 'sqmeow_ddl').definition, definition)
  db.run('drop table public.sqmeow_ddl')
end

T['SQL templates bind UUID keys and skip generated columns'] = function()
  db.run('drop table if exists public.sqmeow_templates')
  db.run([[
    create table public.sqmeow_templates (
      id bigint generated always as identity,
      token uuid,
      qty integer not null,
      doubled integer generated always as (qty * 2) stored,
      primary key (id, token)
    )
  ]])
  MiniTest.finally(function()
    db.run('drop table public.sqmeow_templates')
  end)
  local structure = db.structure('public', 'sqmeow_templates')
  eq(structure.error, nil, structure.error)
  eq(structure.columns[1].generated, true)
  eq(structure.columns[4].generated, true)

  local by_id = {}
  for _, template in ipairs(require('sqmeow.core.templates').build(structure, 'postgres')) do
    by_id[template.id] = template.sql
  end
  local token = '00000000-0000-0000-0000-000000000042'
  local inserted = db.run(by_id.insert, { parameters = { token = token, qty = '2' } })
  local id = inserted.cells[1][1].value
  cell_is(inserted, 1, 4, 'integer', '4')
  local updated = db.run(by_id.update, { parameters = { id = id, token = token, qty = '3' } })
  cell_is(updated, 1, 4, 'integer', '6')
  db.run(by_id.delete, { parameters = { id = id, token = token } })
  eq(db.run('select * from public.sqmeow_templates').count, 0)
end

T['cancellation after insert preserves success and reuse'] = function()
  db.run('drop table if exists audit_late_cancel')
  db.run('create table audit_late_cancel (id int)')
  local call_id = db.execute(
    'do $$ begin insert into audit_late_cancel values (1); perform pg_sleep(0.3); end $$'
  ).call_id
  db.sleep(100)
  db.cancel(call_id)
  local outcome = db.wait_call(call_id)
  eq(outcome.state, 'done', 'a completed write must keep its success: ' .. tostring(outcome.error))
  eq(db.run('select * from audit_late_cancel').count, 1)
  db.run('drop table audit_late_cancel')
end

T['read cancellation keeps the connection usable'] = function()
  local call_id = db.execute('select pg_sleep(2)').call_id
  db.sleep(100)
  db.cancel(call_id)
  eq(db.wait_call(call_id).state, 'cancelled')
  db.run('select 1')
end

T['a read-only connection stays read-only after set_config'] = function()
  -- Use a SELECT that calls a writing function to exercise the server's read-only check.
  db.run('drop table if exists read_only_target')
  db.run('create table read_only_target (id int)')
  db.run(
    'create or replace function read_only_probe() returns int language sql as $$ insert into read_only_target values (1) returning 1 $$'
  )
  local writer = db.conn
  local reader = db.open(ctx.url, { read_only = true })
  MiniTest.finally(function()
    db.disconnect(reader.id)
    db.conn = writer
  end)
  db.run("select set_config('default_transaction_read_only', 'off', false)")
  contains(db.fail('create table read_only_probe (id int)'), 'read-only')
  -- The server, not just the statement check, refuses the write.
  contains(db.fail('select read_only_probe()'), 'read-only')
  eq(db.run('select * from read_only_target', { conn_id = writer }).count, 0)
  db.run('drop function read_only_probe()', { conn_id = writer })
  db.run('drop table read_only_target', { conn_id = writer })
end

T['a cancelled apply cannot be committed by a later apply'] = function()
  local observer = db.conn
  db.run('drop table if exists native_aborted_apply')
  db.run('create table native_aborted_apply (v int)')
  db.run('insert into native_aborted_apply values (10)')
  local worker = db.connect(ctx.url, { keep = false })
  local held = db.run('select 1', { conn_id = worker.id })
  local handle = db.apply_start(
    { 'update native_aborted_apply set v = 11', 'select pg_sleep(2) /* native_aborted_apply */' },
    held.call_id,
    { conn = worker.id }
  )
  local active = false
  for _ = 1, 200 do
    if active then
      break
    end
    local seen = db.run(
      "select count(*)::int8 from pg_stat_activity where state = 'active' and query = 'select pg_sleep(2) /* native_aborted_apply */'",
      { conn_id = observer }
    )
    active = seen.cells[1][1].value == '1'
    if not active then
      db.sleep(10)
    end
  end
  assert(active, 'the first update must have run before the apply is cancelled')
  db.cancel(held.call_id)
  assert(db.apply_wait(handle, 5000).error, 'a cancelled apply reports it')
  local reuse = db.apply({ 'select 1' }, held.call_id, { conn = worker.id, timeout = 5000 })
  cell_is(
    db.run('select v from native_aborted_apply', { conn_id = observer }),
    1,
    1,
    'integer',
    '10',
    'a later apply must not commit abandoned edits (reuse: ' .. tostring(reuse.error) .. ')'
  )
  db.disconnect(worker.id)
  db.run('drop table native_aborted_apply', { conn_id = observer })
end

T['fetches a real postgres definition through the drawer editor'] = function()
  local drawer = require('sqmeow.ui.drawer')
  local state = require('sqmeow.core.state')
  local connection = db.open(ctx.url, { name = 'routine-edit-smoke', keep = false })
  local opts = { conn_id = connection.id }
  local original = drawer.current_node
  MiniTest.finally(function()
    rawset(drawer, 'current_node', original)
    db.run('DROP FUNCTION IF EXISTS public.sqmeow_editor_body(integer)', opts)
    db.run('DROP PROCEDURE IF EXISTS public.sqmeow_editor_proc()', opts)
    db.disconnect(connection.id)
  end)
  db.run(
    'CREATE OR REPLACE FUNCTION public.sqmeow_editor_body(n integer) RETURNS integer LANGUAGE sql AS $$ SELECT n + 17 $$',
    opts
  )
  db.run(
    'CREATE OR REPLACE PROCEDURE public.sqmeow_editor_proc() LANGUAGE plpgsql AS $$ BEGIN NULL; END $$',
    opts
  )

  local function content()
    return table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
  end
  local selected
  rawset(drawer, 'current_node', function()
    return selected
  end)
  for _, routine in ipairs({
    { name = 'sqmeow_editor_body', kind = 'function', group = 'functions', body = 'SELECT n + 17' },
    {
      name = 'sqmeow_editor_proc',
      kind = 'procedure',
      group = 'procedures',
      body = 'BEGIN NULL; END',
    },
  }) do
    selected = {
      kind = routine.kind,
      name = routine.name,
      conn_id = connection.id,
      path = { 'public', routine.group, routine.name },
    }
    local call_id = state.call.call_id
    drawer.actions.edit()
    db.wait('the routine definition should reach its bound editor', function()
      return vim.api.nvim_buf_get_name(0):find('[Routine: public.' .. routine.name .. ']', 1, true)
    end, 5000)
    eq(vim.b.sqmeow_connection, 'routine-edit-smoke', 'the editor is bound to its connection')
    contains(content(), routine.body)
    eq(state.call.call_id, call_id, 'editing leaves the result alone')
    vim.api.nvim_buf_delete(0, { force = true })

    drawer.actions.structure()
    db.wait('K should inspect the routine definition in a read-only popup', function()
      return vim.api.nvim_win_get_config(0).relative ~= ''
        and not vim.bo.modifiable
        and content():find(routine.body, 1, true)
    end, 5000)
    eq(vim.b.sqmeow_editor, nil, 'the popup is not an editor')
    eq(vim.bo.filetype, 'sql', 'the popup highlights SQL')
    eq(state.call.call_id, call_id, 'inspecting leaves the result alone')
    require('sqmeow.ui.structure').close()
  end
end

return T
