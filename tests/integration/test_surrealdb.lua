-- The SurrealDB adapter through the plugin, the engine and a real server.
--
-- The suite's connection is the namespace; each case works in a database of its own, opened as a
-- connection with `database` set, as the drawer opens one from a namespace.

local MiniTest = require('mini.test')
local db = require('tests.integration.helpers')
local eq = require('tests.integration.cases.assert').eq
local cell_is = require('tests.integration.cases.assert').cell_is
local contains = require('tests.integration.cases.assert').contains
local is_null = require('tests.integration.cases.assert').is_null
local read_only = require('tests.integration.cases.assert').read_only
local HEADER = require('tests.integration.cases.native_bind').HEADER
local query_buffers = require('tests.integration.cases.query_buffers').add
local server_smoke = require('tests.integration.cases.server_smoke').add
local suite = require('tests.integration.cases.suite')
local server_url = require('tests.integration.servers').server_url

local URL = server_url('surrealdb')

local T, ctx = suite.new(URL)

--- Make an empty database for the case and remove it afterwards.
local function fresh(name)
  local namespace = ctx.connection.id
  db.run(
    'REMOVE DATABASE IF EXISTS ' .. name .. '; DEFINE DATABASE ' .. name,
    { conn_id = namespace }
  )
  local connection = db.open(ctx.url, { database = name })
  MiniTest.finally(function()
    db.disconnect(connection.id)
    db.query('REMOVE DATABASE IF EXISTS ' .. name, { conn_id = namespace })
    db.conn = namespace
  end)
end

query_buffers(T, ctx.url, {
  source = "RETURN 'a;b';\nRETURN '日本🐱';",
  lines = { 0, 1 },
  markers = { "'a;b'", '日本🐱' },
  cap = 'RETURN [1, 2]',
  unenforced = true,
})
server_smoke(T, ctx.url, {
  dialect = 'surrealdb',
  url = URL and (URL .. '/lua'),
  prepare = 'DEFINE DATABASE IF NOT EXISTS lua',
  query = 'RETURN 42',
  values = { '42' },
})

T['routine source reads function body'] = function()
  fresh('routine_source')
  db.run('DEFINE FUNCTION fn::sqmeow_source_func($v: int) { RETURN $v + 17; }')
  local done = db.routine_source('routine_source', 'fn::sqmeow_source_func', 'function')
  eq(done.error, nil, done.error)
  eq(#vim.split(done.source, '\n\n', { plain = true }), 1, done.source)
  contains(done.source, 'DEFINE FUNCTION fn::sqmeow_source_func')
  contains(done.source, '$v + 17')
  assert(db.routine_source('routine_source', 'fn::missing', 'function').error, 'missing function')
end

T['running transaction reports actual commit after cancel'] = function()
  fresh('cancel_outcome')
  db.run('DEFINE TABLE probe SCHEMALESS')
  local call_id = db.execute(
    'BEGIN TRANSACTION; CREATE probe:one SET n=1; SLEEP 300ms; COMMIT TRANSACTION;'
  ).call_id
  db.sleep(100)
  db.cancel(call_id)
  local outcome = db.wait_call(call_id)
  eq(outcome.state, 'done', 'a committed transaction is not cancelled: ' .. tostring(outcome.error))
  eq(db.run('SELECT * FROM probe').count, 1)
end

T['cancelling apply reports the actual commit'] = function()
  fresh('cancel_apply')
  local held = db.run('DEFINE TABLE probe SCHEMALESS')
  local handle =
    db.apply_start({ 'CREATE probe:one SET n = { SLEEP 300ms; RETURN 1; }' }, held.call_id)
  db.sleep(100)
  db.cancel(held.call_id)
  local done = db.apply_wait(handle)
  eq(done.error, nil, 'a committed apply is not cancelled: ' .. tostring(done.error))
  eq(db.run('SELECT * FROM probe').count, 1)
end

T['a running transaction finishes before the connection is reused'] = function()
  fresh('abandoned_transaction')
  db.run('DEFINE TABLE probe SCHEMALESS')
  local running =
    db.execute('BEGIN TRANSACTION; CREATE probe:one SET n=1; SLEEP 300ms; COMMIT TRANSACTION;')
  db.sleep(50)
  -- Submitted while the transaction is still sleeping; it must see the committed record.
  eq(db.run('SELECT * FROM probe').count, 1)
  eq(db.wait_call(running.call_id).state, 'done')
end

T['queued cancel never writes or interrupts the active query'] = function()
  fresh('cancel_queue')
  local held = db.run('DEFINE TABLE probe SCHEMALESS')
  local active = db.execute('SLEEP 300ms; RETURN 1')
  db.sleep(20)
  local submit = {
    function()
      local call_id = db.execute('CREATE probe SET n=1').call_id
      return {
        id = call_id,
        wait = function()
          return db.wait_call(call_id).state
        end,
      }
    end,
    function()
      local call_id =
        db.execute('-- @param n int\nCREATE probe SET n=:n', { parameters = { n = '1' } }).call_id
      return {
        id = call_id,
        wait = function()
          return db.wait_call(call_id).state
        end,
      }
    end,
    function()
      local handle = db.apply_start({ 'CREATE probe SET n=1' }, held.call_id)
      return {
        id = held.call_id,
        wait = function()
          return db.apply_wait(handle).error
        end,
      }
    end,
  }
  for _, queue in ipairs(submit) do
    local queued = queue()
    db.cancel(queued.id)
    contains(queued.wait(), 'cancelled')
  end
  local finished = db.wait_call(active.call_id)
  eq(finished.state, 'done', finished.error)
  eq(db.run('SELECT * FROM probe').count, 0)
end

T['native parameters repeat without interpolating text'] = function()
  fresh('bound_text')
  db.run("CREATE person:alice SET name = 'Alice'")
  local text = "'; DELETE person; RETURN 'injected'; -- :name $other"
  local result =
    db.run(HEADER .. 'RETURN [:text, :text, :missing]', { parameters = { text = text } })
  eq(result.count, 3)
  cell_is(result, 1, 1, 'text', text)
  cell_is(result, 2, 1, 'text', text)
  is_null(result, 3, 1)
  eq(db.run('SELECT * FROM person').count, 1)
end

T['stale edits roll back and computed results are not editable'] = function()
  fresh('edit_safety')
  db.run('CREATE person:alice SET age = 3; CREATE person:bob SET age = 4')
  for _, sql in ipairs({
    'RETURN 1',
    'SELECT age FROM person',
    'SELECT count() FROM person GROUP ALL',
  }) do
    read_only(db.run(sql), sql)
  end
  local result = db.run('SELECT * FROM person ORDER BY id')
  assert(result.source, 'a whole-record select is editable')
  local changes = {
    updates = { { row = 0, cells = { { column = db.column(result, 'age') - 1, value = '5' } } } },
    deletes = { 1 },
  }
  db.run('DELETE person:bob')
  local edited = db.edit(result.call_id, changes)
  contains(edited.error, 'no record had that id')
  cell_is(db.run('SELECT age FROM person:alice'), 1, 1, 'integer', '3')
end

T['commands create read update and delete rows'] = function()
  fresh('crud_smoke')
  db.run("CREATE person:alice SET name = 'alice'")
  local selected = db.run('SELECT name FROM person:alice')
  eq(selected.count, 1)
  cell_is(selected, 1, 1, 'text', 'alice')
  db.run("UPDATE person:alice SET name = 'bob'")
  cell_is(db.run('SELECT name FROM person:alice'), 1, 1, 'text', 'bob')
  db.run('DELETE person:alice')
  eq(db.run('SELECT * FROM person').count, 0)
end

T['connects and lists the databases of its namespace'] = function()
  fresh('listed')
  eq(ctx.connection.dialect, 'surrealdb')
  local top = db.introspect({}, ctx.connection.id)
  local databases = vim.tbl_map(
    function(node)
      return node.name
    end,
    vim.tbl_filter(function(node)
      return node.kind == 'database'
    end, top.nodes)
  )
  assert(vim.tbl_contains(databases, 'listed'), vim.inspect(databases))
  local one = db.connect(ctx.url, { database = 'listed', keep = false })
  eq(one.current_database, 'listed')
  local inside = db.introspect({}, one.id)
  assert(not vim.iter(inside.nodes):any(function(node)
    return node.kind == 'database'
  end), 'a database lists no databases')
  db.disconnect(one.id)
end

T['a transaction block answers with its last statement'] = function()
  fresh('blocks')
  local result =
    db.run('BEGIN TRANSACTION; CREATE thing:1 SET n = 1; SELECT * FROM thing; COMMIT TRANSACTION')
  eq(result.count, 1)
  assert(db.fail('SELECT * FROM') ~= '', 'the syntax error is empty')
end

return T
