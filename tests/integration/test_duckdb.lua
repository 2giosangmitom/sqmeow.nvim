-- The DuckDB adapter through the plugin, the engine and a real in-memory database.

local MiniTest = require('mini.test')
local db = require('tests.integration.helpers')
local eq = require('tests.integration.cases.assert').eq
local cell_is = require('tests.integration.cases.assert').cell_is
local contains = require('tests.integration.cases.assert').contains
local read_only = require('tests.integration.cases.assert').read_only
local HEADER = require('tests.integration.cases.native_bind').HEADER
local native_bind = require('tests.integration.cases.native_bind').add
local DEFAULT_MAX_ROWS = require('tests.integration.cases.query_buffers').DEFAULT_MAX_ROWS
local query_buffers = require('tests.integration.cases.query_buffers').add
local sql_crud = require('tests.integration.cases.sql_crud').add
local sql_safety = require('tests.integration.cases.sql_safety').add
local suite = require('tests.integration.cases.suite')

local URL = 'duckdb::memory:'
-- Runs until it is cancelled on one thread.
local ENDLESS = 'SELECT sum(a.i * b.i) FROM range(1000000) AS a(i), range(1000000) AS b(i)'

--- Start `ENDLESS` and wait until the engine reports it running.
local function occupy()
  local active = db.execute(ENDLESS)
  assert(active.call_id, active.error)
  db.sleep(50)
  assert(db.running(active.call_id), 'the blocking query should still run')
  return active.call_id
end

--- Queue `submit` behind a running query, cancel it, and check it never wrote.
local function cancelled_write(submit)
  db.run('SET threads=1')
  db.run('CREATE TABLE cancelled_writes(id INTEGER)')
  -- Retain a result before blocking the connection. Apply cancellation uses that result's id.
  local held = db.run('SELECT 1')
  local active = occupy()
  local queued = submit(held)
  db.sleep(20)
  assert(db.cancel(queued.id).ok, 'the engine should take the cancellation')
  local outcome = queued.wait()
  assert(db.running(active), 'cancelling queued work leaves the active query')
  local cancelled = db.cancel(active)
  assert(cancelled.ok, cancelled.error or 'cancellation should be accepted')
  eq(db.wait_call(active).state, 'cancelled')
  local rows = db.run('SELECT * FROM cancelled_writes')
  eq(rows.count, 0, 'cancelled queued work must never reach SQL')
  return outcome
end

local T = suite.new(URL, { fresh = true })

sql_crud(T, { create = 'create table sqmeow_crud_smoke (id int primary key, name varchar(32))' })
sql_safety(
  T,
  { create = 'create table sqmeow_rollback_smoke (id int primary key, name varchar(32))' }
)
native_bind(T, {
  sql = HEADER
    .. 'select cast(:text as varchar), cast(:text as varchar), cast(:missing as integer)',
  text = "alice' OR true; DROP TABLE people; -- :name ?",
})
query_buffers(T, URL, {
  source = "SELECT 'a;b' AS note;\n/* ; */ SELECT 2 AS n;",
  lines = { 0, 1 },
  markers = { "'a;b'", '2 AS n' },
  cap = 'select * from range(2)',
})

T['cell inspector uses native JSON formatting on the retained value'] = function()
  local held = db.run([[SELECT '{"label": "it''s data; --", "items": [1, 2]}'::JSON AS payload]])
  local inspector = require('sqmeow.ui.inspector')
  local calls_before = #db.events['call:state']

  assert(inspector.open(0, 0))
  local bufnr = vim.api.nvim_get_current_buf()
  db.wait('database-formatted JSON', function()
    return vim.api.nvim_buf_line_count(bufnr) > 1
  end)
  inspector.actions.yank_minified()
  inspector.close()

  eq(vim.fn.getreg('"'), [[{"label":"it's data; --","items":[1,2]}]])
  eq(require('sqmeow.core.state').call.call_id, held.call_id)
  eq(#db.events['call:state'], calls_before)
end

T['cancelled execute never starts a queued write'] = function()
  local outcome = cancelled_write(function()
    local call_id = db.execute('INSERT INTO cancelled_writes VALUES (1)').call_id
    return {
      id = call_id,
      wait = function()
        return db.wait_call(call_id)
      end,
    }
  end)
  eq(outcome.state, 'cancelled')
end

T['cancelled bound execute never starts a queued write'] = function()
  local outcome = cancelled_write(function()
    local call_id = db.execute(
      '-- @param id int\nINSERT INTO cancelled_writes VALUES (:id)',
      { parameters = { id = '1' } }
    ).call_id
    return {
      id = call_id,
      wait = function()
        return db.wait_call(call_id)
      end,
    }
  end)
  eq(outcome.state, 'cancelled')
end

T['cancelled apply never starts a queued transaction'] = function()
  local outcome = cancelled_write(function(held)
    local handle = db.apply_start({ 'INSERT INTO cancelled_writes VALUES (1)' }, held.call_id)
    return {
      id = held.call_id,
      wait = function()
        return db.apply_wait(handle)
      end,
    }
  end)
  contains(outcome.error, 'cancelled')
end

T['cancelling queued work does not interrupt the active query'] = function()
  db.run('SET threads=1')
  local active = db.execute('SELECT sum(i) FROM range(300000000) AS t(i)')
  db.sleep(10)
  local queued = db.execute('SELECT 2')
  db.sleep(10)
  local cancelled = db.cancel(queued.call_id)
  assert(cancelled.ok, cancelled.error or 'cancellation should be accepted')
  eq(db.wait_call(queued.call_id, 3000).state, 'cancelled')
  local rows = db.wait_call(active.call_id, 10000)
  eq(rows.state, 'done', rows.error)
  eq(rows.count, 1)
end

T['cancelling active work keeps the connection usable'] = function()
  db.run('SET threads=1')
  local call_id = db.execute(ENDLESS).call_id
  db.sleep(20)
  db.cancel(call_id)
  eq(db.wait_call(call_id, 5000).state, 'cancelled')
  db.run('SELECT 1')
end

T['abandoning apply rolls back before the next request'] = function()
  db.run('SET threads=1')
  db.run('CREATE TABLE abandoned(id INTEGER); INSERT INTO abandoned VALUES (1)')
  local held = db.run('SELECT 1')
  local handle = db.apply_start({ 'UPDATE abandoned SET id=2', ENDLESS }, held.call_id)
  db.sleep(50)
  db.cancel(held.call_id)
  contains(db.apply_wait(handle, 5000).error, 'nothing was applied')
  cell_is(db.run('SELECT id FROM abandoned', { timeout = 5000 }), 1, 1, 'integer', '1')
end

T['relationships preserve catalog endpoints'] = function()
  db.run('create schema "schema.with.dot"')
  db.run(
    'create table "schema.with.dot"."parent.""table" (a integer, b integer, primary key (b, a))'
  )
  db.run(
    'create table "schema.with.dot"."child.""table" (c integer, d integer, e integer, f integer, foreign key (d, c) references "schema.with.dot"."parent.""table" (b, a), foreign key (e, f) references "schema.with.dot"."parent.""table" (b, a))'
  )
  local outgoing = db.relationships('schema.with.dot', 'child."table').relationships
  local incoming = db.relationships('schema.with.dot', 'parent."table').relationships
  eq(outgoing, incoming)
  eq(#outgoing, 2)
  local key = vim.iter(outgoing):find(function(entry)
    return table.concat(entry.columns, ',') == 'd,c'
  end)
  eq(key.source_schema, 'schema.with.dot')
  eq(key.source_relation, 'child."table')
  eq(key.target_schema, 'schema.with.dot')
  eq(key.target_relation, 'parent."table')
  eq(key.referenced, { 'b', 'a' })
end

T['a read-only file is refused writes by duckdb'] = function()
  local url = 'duckdb:' .. vim.fs.joinpath(db.data, 'read-only.duckdb')
  local writer = db.open(url)
  db.run('create table t (id integer)')
  db.disconnect(writer.id)
  -- Retry the read-only open while the engine finishes closing the file.
  local reader
  for _ = 1, 50 do
    reader = db.connect(url, { read_only = true })
    if reader.state == 'connected' then
      break
    end
    db.sleep(100)
  end
  eq(reader.state, 'connected', reader.error)
  db.run('select * from t')
  contains(db.fail('insert into t values (1)'), 'read-only')
  db.disconnect(reader.id)
end

T['grouped rows have no editable source'] = function()
  db.run('create table grouped_people (id integer primary key, name varchar)')
  db.run("insert into grouped_people values (1, 'alice'), (2, 'alice')")
  read_only(db.run('select name, count(*) from grouped_people group by name'))
end

T['opens an in-memory database'] = function()
  local connection = db.open(URL)
  eq(connection.dialect, 'duckdb')
  db.disconnect(connection.id)
end

T['reads back rows it wrote'] = function()
  db.run('create table people (id integer primary key, name varchar)')
  db.run("insert into people values (1, 'alice'), (2, 'bob')")
  local result = db.run('select id, name from people order by id')
  eq(result.count, 2)
  cell_is(result, 1, 1, 'integer', '1')
  cell_is(result, 2, 2, 'text', 'bob')
end

T['stops at the row cap and says so'] = function()
  db.configure({ max_rows = 10 })
  MiniTest.finally(function()
    db.configure({ max_rows = DEFAULT_MAX_ROWS })
  end)
  local result = db.run('select * from range(1000)')
  eq(result.count, 10)
  eq(result.truncated, true)
end

T['reports an error and keeps working'] = function()
  assert(db.fail('select from where') ~= '', 'the syntax error is empty')
  eq(db.run('select 1').count, 1)
end

return T
