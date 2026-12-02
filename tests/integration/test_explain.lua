local MiniTest = require('mini.test')
local eq = require('tests.integration.cases.assert').eq
local db = require('tests.integration.helpers')
local contains = require('tests.integration.cases.assert').contains
local suite = require('tests.integration.cases.suite')
local server_url = require('tests.integration.servers').server_url
local query_api = require('sqmeow.api.query')
local state = require('sqmeow.core.state')
local viewer = require('sqmeow.ui.explain')

local function wait_for_plan(id)
  local result
  db.wait('explain ' .. id, function()
    for _, event in ipairs(db.events['explain:done']) do
      if event.call_id == id then
        result = event
        return true
      end
    end
  end)
  return result
end

local function explain(sql, opts)
  opts = vim.tbl_extend('force', { conn_id = db.conn }, opts or {})
  local id, err = query_api.explain(sql, opts)
  if not id then
    return { error = err }
  end
  local plan = wait_for_plan(id)
  local view = viewer.state()
  if view then
    plan.viewer = vim.bo[view.buf].filetype
    plan.display = table.concat(vim.api.nvim_buf_get_lines(view.buf, 0, -1, false), '\n')
    viewer.close()
  end
  return plan
end

local T = MiniTest.new_set()
local postgres_url = server_url('postgres')
local postgres = suite.new(postgres_url)
T['explain safety on PostgreSQL'] = postgres

postgres['does not execute an estimate or a second statement and preserves the displayed result'] = function()
  db.run('CREATE TEMPORARY TABLE explain_rows (n int)')
  db.run('CREATE TEMPORARY SEQUENCE explain_sequence')
  local query = "SELECT nextval('explain_sequence')"
  local history_size = require('sqmeow.config').get().query.history_size
  db.configure({ history_size = 1 })
  MiniTest.finally(function()
    db.configure({ history_size = history_size })
  end)
  local held = db.run('SELECT 42')
  for _, source in ipairs({
    query,
    '/* outer /* inner */ comment */ EXPLAIN (ANALYZE, BUFFERS) ' .. query .. '; -- trailing',
    'WITH a AS (SELECT 1 AS price$usd$), b AS (INSERT INTO explain_rows VALUES (1) RETURNING *) SELECT * FROM b',
  }) do
    local estimate = explain(source)
    eq(estimate.error, nil, estimate.error)
    eq(estimate.analyze, false)
    eq(vim.json.decode(estimate.raw)[1]['Execution Time'], nil)
    eq(estimate.viewer, 'sqmeow-explain')
    eq(state.call.call_id, held.call_id)
  end
  local batch = explain('SELECT 1 AS price$usd$; INSERT INTO explain_rows VALUES (1);')
  contains(batch.error, 'one statement')
  local still_held = db.request('rows', { call_id = held.call_id, offset = 0, limit = 1 })
  eq(still_held.value.rows, { { 42 } })
  eq(db.run('SELECT * FROM explain_rows').count, 0)
  eq(db.run('SELECT is_called FROM explain_sequence').rows, { { false } })

  local measured = explain(query, { analyze = true })
  eq(measured.error, nil, measured.error)
  eq(type(vim.json.decode(measured.raw)[1]['Execution Time']), 'number')
  eq(db.run('SELECT is_called FROM explain_sequence').rows, { { true } })
end

postgres['permits DML estimates but refuses DML analysis on a read-only connection'] = function()
  local writer = db.conn
  db.run('CREATE TABLE IF NOT EXISTS sqmeow_explain_readonly (n int)')
  local reader = db.open(postgres_url, { keep = false, read_only = true })
  MiniTest.finally(function()
    db.disconnect(reader.id)
    db.run('DROP TABLE sqmeow_explain_readonly', { conn_id = writer })
  end)
  local statement = 'UPDATE sqmeow_explain_readonly SET n = 1'
  local estimate = explain(statement, { conn_id = reader.id })
  eq(estimate.error, nil, estimate.error)
  eq(vim.json.decode(estimate.raw)[1].Plan.Operation, 'Update')
  contains(explain(statement, { conn_id = reader.id, analyze = true }).error, 'read-only')
end

postgres['selects the cursor statement with the engine lexer'] = function()
  local result = explain("SELECT 'it; stays together' AS label;\nSELECT 2;", { line = 1 })
  eq(result.error, nil, result.error)
  eq(result.sql, 'SELECT 2')
end

postgres['cancels an accepted analysis without replacing the current result'] = function()
  local held = db.run('SELECT 42')
  local id = assert(query_api.explain('SELECT pg_sleep(10)', { conn_id = db.conn, analyze = true }))
  assert(query_api.cancel(), 'the analysis should be cancellable')
  local outcome = wait_for_plan(id)
  eq(outcome.cancelled, true, outcome.error)
  eq(state.call.call_id, held.call_id)
end

for _, entry in ipairs({
  { 'cockroach', 'CockroachDB', 'SELECT 1', 'values', analyze = true, caseless = true },
  { 'mysql', 'MySQL', 'SELECT 1', 'query_block', analyze = true },
  { 'mariadb', 'MariaDB', 'SELECT 1', 'query_block', analyze = true },
  { 'sqlite', 'SQLite', 'SELECT 1', 'SCAN CONSTANT ROW', url = 'sqlite::memory:' },
  { 'duckdb', 'DuckDB', 'SELECT 1', 'DUMMY_SCAN', url = 'duckdb::memory:', analyze = true },
  { 'mssql', 'SQL Server', 'SELECT 1', 'ShowPlanXML' },
  { 'oracle', 'Oracle', 'SELECT 1 FROM dual', 'FAST DUAL' },
  { 'clickhouse', 'ClickHouse', 'SELECT 1', 'Expression' },
  { 'mongodb', 'MongoDB', '{"find":"explain_probe"}', 'queryPlanner', analyze = true },
  { 'surrealdb', 'SurrealDB', "SELECT * FROM [{name: 'probe'}]", 'SelectProject', analyze = true },
}) do
  local dialect, engine, sql, text = unpack(entry)
  local cases = suite.new(entry.url or server_url(dialect))
  T['explain on ' .. dialect] = cases

  cases['opens the native estimated plan'] = function()
    local result = explain(sql)
    eq(result.error, nil, result.error)
    eq(result.engine, engine)
    eq(result.viewer, 'sqmeow-explain')
    contains(result.raw, text, { caseless = entry.caseless })
    contains(result.display, 'ESTIMATED')
    if dialect == 'mssql' then
      eq(db.run('SELECT 1').count, 1)
    end
  end
  if dialect == 'mssql' then
    cases['rejects a batch instead of entering Showplan mode for multiple statements'] = function()
      contains(explain('SELECT 1; SELECT 2;').error, 'one SELECT or DML statement')
      eq(db.run('SELECT 1').count, 1)
    end
  end
  if entry.analyze then
    cases['returns runtime statistics on explicit opt-in'] = function()
      local result = explain(sql, { analyze = true })
      eq(result.error, nil, result.error)
      eq(result.analyze, true)
      eq(result.viewer, 'sqmeow-explain')
      contains(result.display, 'ANALYZED')
    end
  end
end

local redis = suite.new(server_url('redis'))
T['explain on Redis Search'] = redis
redis['explains a search predicate and reports unsupported plain commands'] = function()
  local created = db.query('FT.CREATE sqmeow_explain_search ON HASH PREFIX 1 exp: SCHEMA text TEXT')
  if created.error and created.error:find('unknown command', 1, true) then
    MiniTest.skip('Redis Search is not installed')
  end
  eq(created.state, 'done', created.error)
  MiniTest.finally(function()
    db.run('FT.DROPINDEX sqmeow_explain_search')
  end)
  local result = explain('FT.SEARCH sqmeow_explain_search "hello" DIALECT 2')
  eq(result.error, nil, result.error)
  eq(result.engine, 'Redis Search')
  eq(result.viewer, 'sqmeow-explain')
  contains(result.raw, 'hello')
  contains(explain('GET key').error, 'FT.SEARCH')
end

return T
