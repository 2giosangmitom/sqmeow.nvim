-- The ClickHouse adapter through the plugin, the engine and a real server.

local MiniTest = require('mini.test')
local db = require('tests.integration.helpers')
local eq = require('tests.integration.cases.assert').eq
local cell_is = require('tests.integration.cases.assert').cell_is
local contains = require('tests.integration.cases.assert').contains
local read_only = require('tests.integration.cases.assert').read_only
local refused_by_driver = require('tests.integration.cases.assert').refused_by_driver
local HEADER = require('tests.integration.cases.native_bind').HEADER
local native_bind = require('tests.integration.cases.native_bind').add
local DEFAULT_MAX_ROWS = require('tests.integration.cases.query_buffers').DEFAULT_MAX_ROWS
local query_buffers = require('tests.integration.cases.query_buffers').add
local server_smoke = require('tests.integration.cases.server_smoke').add
local suite = require('tests.integration.cases.suite')
local server_url = require('tests.integration.servers').server_url

local T, ctx = suite.new(server_url('clickhouse'))

native_bind(
  T,
  { sql = HEADER .. 'select :text, :text, :missing', text = "x'; SELECT 99; -- \\ 雪\n" }
)
query_buffers(T, ctx.url, {
  source = "SELECT 'a;b' AS note;\n/* ; */ SELECT 2 AS n;",
  lines = { 0, 1 },
  markers = { "'a;b'", '2 AS n' },
  cap = 'select number from numbers(2)',
})
server_smoke(
  T,
  ctx.url,
  { dialect = 'clickhouse', query = 'select 42 as answer', values = { '42' } }
)

T['connects and reports its dialect'] = function()
  eq(ctx.connection.dialect, 'clickhouse')
end

T['refuses a server that is not there'] = function()
  refused_by_driver(db.connect('clickhouse://127.0.0.1:1', { keep = false }))
end

T['routine source reads sql function definition'] = function()
  db.run('CREATE OR REPLACE FUNCTION sqmeow_source_func AS (v) -> v + 17')
  local done = db.routine_source('default', 'sqmeow_source_func', 'function')
  eq(done.error, nil, done.error)
  eq(#vim.split(done.source, '\n\n', { plain = true }), 1, done.source)
  contains(done.source, 'CREATE FUNCTION')
  contains(done.source, 'v + 17')
  assert(
    db.routine_source('default', 'sqmeow_source_func', 'procedure').error,
    'a function is not a procedure'
  )
  db.run('DROP FUNCTION sqmeow_source_func')
end

T['a read-only connection refuses writes'] = function()
  local writer = db.conn
  local reader = db.open(ctx.url, { read_only = true })
  MiniTest.finally(function()
    db.disconnect(reader.id)
    db.conn = writer
  end)
  db.run('select 1')
  contains(db.fail('create table ro_refused (a Int8) engine = Memory'), 'read-only')
end

T['results are read-only'] = function()
  local result = db.run('select 1 as a')
  read_only(result)
  assert(db.apply({ 'select 1' }, result.call_id).error, 'the result cannot be edited')
end

T['commands create read update and delete rows'] = function()
  db.run('DROP TABLE IF EXISTS sqmeow_crud_smoke')
  db.run('CREATE TABLE sqmeow_crud_smoke (id Int32, name String) ENGINE = MergeTree ORDER BY id')
  db.run("INSERT INTO sqmeow_crud_smoke VALUES (1, 'alice')")
  local selected = db.run('SELECT name FROM sqmeow_crud_smoke WHERE id = 1')
  local schema = db.default_schema()
  local tables = db.introspect({ schema, 'tables' })
  local listed = vim.iter(tables.nodes):any(function(node)
    return node.name == 'sqmeow_crud_smoke'
  end)
  assert(listed, 'the table should be listed in the schema')
  local columns = db.introspect({ schema, 'tables', 'sqmeow_crud_smoke' })
  eq(#columns.nodes, 2)
  eq(selected.count, 1)
  cell_is(selected, 1, 1, 'text', 'alice')
  db.run(
    "ALTER TABLE sqmeow_crud_smoke UPDATE name = 'bob' WHERE id = 1 SETTINGS mutations_sync = 1"
  )
  cell_is(db.run('SELECT name FROM sqmeow_crud_smoke WHERE id = 1'), 1, 1, 'text', 'bob')
  db.run('ALTER TABLE sqmeow_crud_smoke DELETE WHERE id = 1 SETTINGS mutations_sync = 1')
  eq(db.run('SELECT * FROM sqmeow_crud_smoke').count, 0)
  db.run('DROP TABLE sqmeow_crud_smoke')
end

T['stops at the row cap'] = function()
  db.configure({ max_rows = 10 })
  MiniTest.finally(function()
    db.configure({ max_rows = DEFAULT_MAX_ROWS })
  end)
  local result = db.run('select number from numbers(100)')
  eq(result.count, 10)
  eq(result.truncated, true)
end

T['reports a server error'] = function()
  contains(db.fail('select nope from nowhere'), 'nowhere')
  eq(db.run('select 1').count, 1)
end

return T
