-- SQL Server through the plugin, the engine and a real server.

local MiniTest = require('mini.test')
local db = require('tests.integration.helpers')
local eq = require('tests.integration.cases.assert').eq
local cell_is = require('tests.integration.cases.assert').cell_is
local contains = require('tests.integration.cases.assert').contains
local HEADER = require('tests.integration.cases.native_bind').HEADER
local native_bind = require('tests.integration.cases.native_bind').add
local query_buffers = require('tests.integration.cases.query_buffers').add
local bracket = require('tests.integration.cases.relationships').bracket
local relationships = require('tests.integration.cases.relationships').add
local server_smoke = require('tests.integration.cases.server_smoke').add
local sql_crud = require('tests.integration.cases.sql_crud').add
local sql_safety = require('tests.integration.cases.sql_safety').add
local suite = require('tests.integration.cases.suite')
local server_url = require('tests.integration.servers').server_url

local T, ctx = suite.new(server_url('mssql'))

sql_crud(T, {
  create = 'create table sqmeow_crud_smoke (id int primary key, name varchar(32))',
  prepare = true,
})
sql_safety(T, {
  create = 'create table sqmeow_rollback_smoke (id int primary key, name varchar(32))',
  prepare = true,
})
native_bind(T, {
  sql = HEADER .. 'SELECT :text AS first, :text AS repeated, :missing AS missing',
  text = "'; DROP TABLE dbo.sqmeow_bound; -- 日本🐱 @P99",
})
relationships(T, { schema = 'dbo', quote = bracket })
query_buffers(T, ctx.url, {
  source = "DECLARE @n int=7;\nSELECT @n AS n;\nGO -- next\nSELECT N'a;b' AS note;",
  lines = { 0, 3 },
  markers = { '@n AS n', "N'a;b'" },
  cap = 'SELECT 1 AS n UNION ALL SELECT 2',
  unenforced = true,
})
server_smoke(T, ctx.url, { dialect = 'mssql', query = 'select 42 as answer', values = { '42' } })

T['connects and reports its dialect'] = function()
  eq(ctx.connection.dialect, 'mssql')
end

T['selects a literal row'] = function()
  local result = db.run('SELECT 1 AS id')
  eq(result.count, 1)
  cell_is(result, 1, 1, 'integer', '1')
end

T['reports an error and keeps working'] = function()
  contains(db.fail('SELECT nope FROM nowhere'), 'nowhere')
  eq(db.run('SELECT 1 AS id').count, 1)
end

T['routine source preserves function and procedure bodies'] = function()
  db.run(
    'CREATE OR ALTER FUNCTION dbo.sqmeow_source_func(@v int) RETURNS int AS BEGIN RETURN @v + 17; END'
  )
  db.run("CREATE OR ALTER PROCEDURE dbo.sqmeow_source_proc AS SELECT 'procedure body';")
  contains(db.routine_source('dbo', 'sqmeow_source_func', 'function').source, 'RETURN @v + 17')
  contains(db.routine_source('dbo', 'sqmeow_source_proc', 'procedure').source, 'procedure body')
  assert(
    db.routine_source('dbo', 'sqmeow_source_proc', 'function').error,
    'a procedure is not a function'
  )
  db.run('DROP FUNCTION dbo.sqmeow_source_func')
  db.run('DROP PROCEDURE dbo.sqmeow_source_proc')
end

T['keeps variables within GO batches'] = function()
  local query = require('sqmeow.api.query')
  local connection = db.open(ctx.url, { name = 'mssql_batches', keep = false })
  local buf = vim.api.nvim_create_buf(false, true)
  MiniTest.finally(function()
    vim.api.nvim_buf_delete(buf, { force = true })
    db.disconnect(connection.id)
  end)

  vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
    'DECLARE @n int = 7;',
    'SELECT @n AS n;',
    'GO',
    'SELECT 99 AS n;',
  })
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_win_set_cursor(0, { 2, 0 })

  local statement = db.wait_call(assert(query.execute_statement()))
  eq(statement.state, 'done', statement.error)
  eq(statement.cells[1][1].value, '7', 'the statement sees the batch variable')
  local whole = db.wait_call(assert(query.execute_buffer()))
  eq(whole.state, 'done', whole.error)
  eq(whole.cells[1][1].value, '7', 'the buffer starts on the first batch')
  eq(#whole.results, 2, 'each batch is a result')
  eq(whole.results[2].cells[1][1].value, '99', 'the second batch runs')
end

T['foreign key actions do not ask for destructive confirmation'] = function()
  local config = require('sqmeow.config').get()
  local confirm = config.query.confirm_destructive
  config.query.confirm_destructive = true
  local select = vim.ui.select
  local prompts = {}
  vim.ui.select = function(_, opts, on_choice)
    table.insert(prompts, opts.prompt)
    on_choice('Cancel')
  end
  MiniTest.finally(function()
    config.query.confirm_destructive = confirm
    vim.ui.select = select
    db.run('DROP TABLE IF EXISTS dbo.sqmeow_fk_child')
    db.run('DROP TABLE IF EXISTS dbo.sqmeow_fk_parent')
  end)

  db.run('CREATE TABLE dbo.sqmeow_fk_parent (id int PRIMARY KEY)')
  db.run(
    [[CREATE TABLE dbo.sqmeow_fk_child (
      parent_id int REFERENCES dbo.sqmeow_fk_parent(id) ON DELETE CASCADE ON UPDATE NO ACTION
    )]],
    { confirmed = false }
  )
  eq(#prompts, 0)

  local refused = db.execute('SELECT 1; DELETE FROM dbo.sqmeow_fk_child', { confirmed = false })
  eq(refused.error, 'waiting for confirmation')
  eq(#prompts, 1)
  contains(prompts[1], 'DELETE')
end

T['read-only checks filter fragments before execution'] = function()
  local writer = db.conn
  local reader = db.open(ctx.url, { name = 'mssql_readonly', read_only = true })
  MiniTest.finally(function()
    db.disconnect(reader.id)
    db.conn = writer
  end)
  local refused =
    db.execute('SELECT 1 AS n', { where = '1=1; DELETE FROM sqmeow_should_never_be_executed' })
  eq(refused.call_id, nil)
  contains(refused.error, 'read-only')
  local result = db.run('SELECT 1 AS n', { where = 'n=1' })
  assert(result.count > 0, 'a valid filter should still work')
end

return T
