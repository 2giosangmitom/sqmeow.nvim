-- The Oracle Database adapter through the plugin, the engine and a real server.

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

local PAUSE =
  'create or replace function audit_pause return number as begin dbms_session.sleep(0.3); return 0; end;'
local BLOCK =
  'create or replace function audit_block return number as begin dbms_session.sleep(1); return 0; end;'

local T, ctx = suite.new(server_url('oracle'))

sql_crud(T, {
  create = 'create table sqmeow_crud_smoke (id int primary key, name varchar2(32))',
  prepare = true,
})
sql_safety(T, {
  create = 'create table sqmeow_rollback_smoke (id int primary key, name varchar2(32))',
  prepare = true,
})
native_bind(T, {
  sql = HEADER .. 'select :text as first, :text as repeated, :missing as missing from dual',
  text = "Alice' ; DELETE FROM users -- 日本",
})
relationships(T, { schema = 'SQMEOW', quote = double_quote })
query_buffers(T, ctx.url, {
  source = "SELECT 'a;b' AS note FROM dual;\nSELECT 2 AS n FROM dual;",
  lines = { 0, 1 },
  markers = { "'a;b'", '2 AS n' },
  cap = 'select level from dual connect by level <= 2',
  unenforced = true,
})
server_smoke(
  T,
  ctx.url,
  { dialect = 'oracle', query = 'select 42 as answer from dual', values = { '42' } }
)

T['connects and reports its dialect'] = function()
  eq(ctx.connection.dialect, 'oracle')
end

T['refuses a server that is not there'] = function()
  refused_by_driver(db.connect('oracle://sqmeow:sqmeow@127.0.0.1:1/FREE', { keep = false }))
end

T['selects rows with their columns'] = function()
  local result = db.run("select 1 as id, 'alice' as name from dual")
  eq(db.names(result), { 'ID', 'NAME' })
  cell_is(result, 1, 1, 'integer', '1')
  cell_is(result, 1, 2, 'text', 'alice')
end

T['routine source preserves ordered body lines'] = function()
  local schema = db.default_schema()
  db.run(
    'CREATE OR REPLACE FUNCTION SQMEOW_SOURCE_FUNC(v NUMBER) RETURN NUMBER AS\nBEGIN\nRETURN v + 17;\nEND;'
  )
  db.run('CREATE OR REPLACE PROCEDURE SQMEOW_SOURCE_PROC AS\nBEGIN\nNULL;\nEND;')
  local fn = db.routine_source(schema, 'SQMEOW_SOURCE_FUNC', 'function')
  eq(fn.error, nil, fn.error)
  assert(vim.startswith(fn.source, 'CREATE OR REPLACE FUNCTION'), fn.source)
  contains(fn.source, 'RETURN v + 17;\nEND;')
  contains(db.routine_source(schema, 'SQMEOW_SOURCE_PROC', 'procedure').source, 'NULL;\nEND;')
  assert(
    db.routine_source(schema, 'SQMEOW_SOURCE_PROC', 'function').error,
    'a procedure is not a function'
  )
  db.run('DROP FUNCTION SQMEOW_SOURCE_FUNC')
  db.run('DROP PROCEDURE SQMEOW_SOURCE_PROC')
end

T['cancelled writes queued behind a running query never start'] = function()
  db.run('drop table if exists audit_cancel_regression')
  db.run('create table audit_cancel_regression (id number)')
  db.run(BLOCK)
  local held = db.run('select 1 from dual')
  local submit = {
    function()
      local call_id = db.execute('insert into audit_cancel_regression values (1)').call_id
      return {
        id = call_id,
        wait = function()
          return db.wait_call(call_id).state
        end,
      }
    end,
    function()
      local call_id = db.execute(
        '-- @param id int\ninsert into audit_cancel_regression values (:id)',
        { parameters = { id = '1' } }
      ).call_id
      return {
        id = call_id,
        wait = function()
          return db.wait_call(call_id).state
        end,
      }
    end,
    function()
      local handle =
        db.apply_start({ 'insert into audit_cancel_regression values (1)' }, held.call_id)
      return {
        id = held.call_id,
        wait = function()
          return db.apply_wait(handle).error
        end,
      }
    end,
  }
  for _, queue in ipairs(submit) do
    local active = db.execute('select audit_block() from dual')
    db.sleep(50)
    local queued = queue()
    eq(db.cancel(queued.id).value, true, 'the queued write should be cancellable')
    contains(queued.wait(), 'cancelled')
    eq(db.wait_call(active.call_id).state, 'done')
    eq(db.run('select id from audit_cancel_regression').count, 0)
  end
  db.run('drop table audit_cancel_regression')
  db.run('drop function audit_block')
end

T['cancelling apply rolls back before commit and reuse'] = function()
  db.run('drop table if exists audit_cancel_apply')
  db.run('create table audit_cancel_apply (id number)')
  db.run('insert into audit_cancel_apply values (1)')
  db.run(PAUSE)
  local held = db.run('select id from audit_cancel_apply')
  local handle = db.apply_start(
    { 'update audit_cancel_apply set id=2', 'update audit_cancel_apply set id=id + audit_pause()' },
    held.call_id
  )
  db.sleep(100)
  db.cancel(held.call_id)
  contains(db.apply_wait(handle).error, 'cancelled')
  cell_is(db.run('select id from audit_cancel_apply'), 1, 1, 'integer', '1')
  db.run('drop table audit_cancel_apply')
  db.run('drop function audit_pause')
end

T['a cancelled apply rolls back before the next request'] = function()
  db.run('drop table if exists audit_abandoned_apply')
  db.run('create table audit_abandoned_apply (id number)')
  db.run('insert into audit_abandoned_apply values (1)')
  db.run(PAUSE)
  local held = db.run('select id from audit_abandoned_apply')
  local handle = db.apply_start({
    'update audit_abandoned_apply set id=2',
    'update audit_abandoned_apply set id=id + audit_pause()',
  }, held.call_id)
  db.sleep(100)
  db.cancel(held.call_id)
  -- Submitted before the apply reports back: it must already see the rollback.
  cell_is(db.run('select id from audit_abandoned_apply'), 1, 1, 'integer', '1')
  assert(db.apply_wait(handle).error, 'a cancelled apply reports it')
  db.run('drop table audit_abandoned_apply')
  db.run('drop function audit_pause')
end

T['atomic edits reject a hidden commit before any write'] = function()
  db.run('drop table if exists audit_atomic_guard')
  db.run('create table audit_atomic_guard (id number)')
  local held = db.run('select * from audit_atomic_guard')
  local done = db.apply({ 'insert into audit_atomic_guard values (1)', 'commit' }, held.call_id)
  contains(done.error, 'atomic Oracle edits')
  eq(db.run('select * from audit_atomic_guard').count, 0)
  db.run('drop table audit_atomic_guard')
end

return T
