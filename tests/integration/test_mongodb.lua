-- The MongoDB adapter through the plugin, the engine and a real server.

local db = require('tests.integration.helpers')
local eq = require('tests.integration.cases.assert').eq
local cell_is = require('tests.integration.cases.assert').cell_is
local contains = require('tests.integration.cases.assert').contains
local is_null = require('tests.integration.cases.assert').is_null
local refused_by_driver = require('tests.integration.cases.assert').refused_by_driver
local query_buffers = require('tests.integration.cases.query_buffers').add
local server_smoke = require('tests.integration.cases.server_smoke').add
local suite = require('tests.integration.cases.suite')
local server_url = require('tests.integration.servers').server_url

local function empty(collection)
  return db.run('{"delete": "' .. collection .. '", "deletes": [{"q": {}, "limit": 0}]}')
end

local T, ctx = suite.new(server_url('mongodb'))

query_buffers(T, ctx.url, {
  source = '// note\n{"ping":1}\n{"ping": 1}',
  lines = { 1, 2 },
  markers = { '{"ping":1}', '{"ping": 1}' },
  cap = '{"aggregate":1,"pipeline":[{"$documents":[{"note":"a;b"},{"note":"c"}]}],"cursor":{}}',
  unenforced = true,
})
server_smoke(T, ctx.url, { dialect = 'mongodb', query = '{"ping": 1}' })

T['connects and reports its dialect'] = function()
  eq(ctx.connection.dialect, 'mongodb')
end

T['refuses a server that is not there'] = function()
  refused_by_driver(
    db.connect('mongodb://127.0.0.1:1/x?serverSelectionTimeoutMS=500', { keep = false })
  )
end

T['only a find keeping its ids can be edited'] = function()
  empty('projected')
  db.run('{"insert": "projected", "documents": [{"_id": 1, "v": 1}]}')
  local kept = db.run('{"find": "projected", "projection": {"v": 1}}')
  assert(kept.source, 'a find keeping _id is editable')
  local dropped = db.run('{"find": "projected", "projection": {"_id": 0}}')
  eq(dropped.source, nil)
  local elsewhere = db.run('{"find": "projected_nowhere", "$db": "sqmeow_empty"}')
  eq(elsewhere.source and elsewhere.source.kind, 'collection')
  assert(vim.startswith(elsewhere.source.name, 'sqmeow_empty.'), elsewhere.source.name)
  local edited = db.edit(
    kept.call_id,
    { updates = { { row = 0, cells = { { column = db.column(kept, 'v') - 1, value = '2' } } } } }
  )
  eq(edited.error, nil, edited.error)
  local updated = db.run('{"find": "projected"}')
  cell_is(updated, 1, db.column(updated, 'v'), 'integer', '2')
  db.run('{"drop": "projected"}')
end

T['a write the server refuses fails the apply'] = function()
  empty('refused')
  db.run('{"insert": "refused", "documents": [{"_id": 1}]}')
  local found = db.run('{"find": "refused"}')
  local edited = db.edit(found.call_id, { inserts = { { { column = 0, value = '1' } } } })
  eq(edited.stage, 'apply', edited.error)
  contains(edited.error, 'E11000')
  db.run('{"drop": "refused"}')
end

T['commands create read update and delete rows'] = function()
  empty('insert_find')
  local inserted = db.run(
    '{"insert": "insert_find", "documents": [{"_id": 1, "name": "alice", "tags": ["a"]}, {"_id": 2, "name": "bob", "age": 30}]}'
  )
  eq(inserted.affected, 2)
  local schema = db.default_schema()
  local collections = db.introspect({ schema, 'tables' })
  local listed = vim.iter(collections.nodes):any(function(node)
    return node.name == 'insert_find'
  end)
  assert(listed, 'the collection should be listed in the schema')
  local fields = db.introspect({ schema, 'tables', 'insert_find' })
  local has_id_key = vim.iter(fields.nodes):any(function(node)
    return node.name == '_id' and node.primary_key
  end)
  assert(has_id_key, '_id should be identified as the primary key')

  local found = db.run('{"find": "insert_find", "sort": {"_id": 1}}')
  eq(db.names(found), { '_id', 'name', 'tags', 'age' })
  cell_is(found, 1, 2, 'text', 'alice')
  cell_is(found, 1, 3, 'json', '["a"]')
  is_null(found, 2, 3)
  cell_is(found, 2, 4, 'integer', '30')
  db.run(
    '{"update": "insert_find", "updates": [{"q": {"_id": 1}, "u": {"$set": {"name": "updated"}}}]}'
  )
  local updated = db.run('{"find": "insert_find", "filter": {"_id": 1}}')
  cell_is(updated, 1, db.column(updated, 'name'), 'text', 'updated')
  empty('insert_find')
  eq(db.run('{"find": "insert_find"}').count, 0)
  db.run('{"drop": "insert_find"}')
end

T['cancel after server write reports partial progress'] = function()
  local worker = db.conn
  local observer = db.connect(ctx.url, { keep = false })
  empty('audit_cancel_reply')
  local held = db.run('{"find": "audit_cancel_reply"}')
  -- Enough writes that the cancellation lands between two of them.
  local count = 3000
  local commands = {}
  for index = 1, count do
    commands[index] = ('{"insert": "audit_cancel_reply", "documents": [{"_id": %d}]}'):format(index)
  end
  local handle = db.apply_start(commands, held.call_id, { conn = worker })
  local written = false
  for _ = 1, 300 do
    if written then
      break
    end
    local seen =
      db.run('{"find": "audit_cancel_reply", "filter": {"_id": 1}}', { conn_id = observer.id })
    written = seen.count > 0
    if not written then
      db.sleep(10)
    end
  end
  assert(written, 'the first write must reach the server before cancellation')
  db.cancel(held.call_id)
  local done = db.apply_wait(handle)
  -- Writes already sent cannot be taken back, so the outcome says how far it got.
  assert(done.error, 'a cancelled apply reports it')
  assert(not vim.startswith(done.error, 'nothing was applied'), done.error)
  local sent, total = done.error:match('(%d+) of (%d+)')
  sent = assert(tonumber(sent), done.error)
  eq(tonumber(total), count)
  assert(sent >= 1 and sent < count, done.error)
  local rows = db.run('{"count": "audit_cancel_reply"}', { conn_id = observer.id })
  eq(
    tonumber(rows.cells[1][db.column(rows, 'n')].value),
    sent,
    'no write runs after the one it reports'
  )
  db.run('{"drop": "audit_cancel_reply"}')
  db.disconnect(observer.id)
end

T['reports an error and keeps working'] = function()
  contains(db.fail('{"nope": 1}'), 'no such command', { caseless = true })
  eq(db.names(db.run('{"ping": 1}')), { 'ok' })
end

return T
