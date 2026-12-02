-- Cases every CQL server must pass. They share one keyspace, and each owns its table.

local db = require('tests.integration.helpers')
local eq = require('tests.integration.cases.assert').eq
local cell_is = require('tests.integration.cases.assert').cell_is
local is_null = require('tests.integration.cases.assert').is_null
local refused_by_driver = require('tests.integration.cases.assert').refused_by_driver
local query_buffers = require('tests.integration.cases.query_buffers').add
local server_smoke = require('tests.integration.cases.server_smoke').add

local KEYSPACE =
  "CREATE KEYSPACE IF NOT EXISTS sqmeow WITH replication = {'class': 'SimpleStrategy', 'replication_factor': 1}"

local function setup()
  -- Creating a keyspace on a fresh server can take a while to agree on its schema.
  db.run(KEYSPACE, { timeout = 60000 })
end

local function create_table(name, definition)
  db.run('DROP TABLE IF EXISTS sqmeow.' .. name)
  db.run('CREATE TABLE sqmeow.' .. name .. ' (' .. definition .. ')')
end

local function scylla_cases(T, ctx)
  query_buffers(T, ctx.url, {
    source = 'SELECT cluster_name FROM system.local;\n/* ; */ SELECT cluster_name FROM system.local;',
    lines = { 0, 1 },
    markers = { false, '/* ; */' },
    cap = 'SELECT keyspace_name FROM system_schema.keyspaces',
    unenforced = true,
  })
  server_smoke(
    T,
    ctx.url,
    { dialect = 'scylla', query = 'select keyspace_name from system_schema.keyspaces' }
  )

  T['native binds preserve text nulls and complete edit keys'] = function()
    create_table(
      'bound_smoke',
      'pk int, ck int, first text, repeated text, missing int, PRIMARY KEY (pk, ck)'
    )
    local text = "it's \\ data; ' OR true -- :name ?"
    local header =
      '-- @param pk int\n-- @param ck int\n-- @param text text\n-- @param missing int = NULL\n'
    db.run(
      header
        .. 'INSERT INTO sqmeow.bound_smoke (pk, ck, first, repeated, missing) VALUES (:pk, :ck, :text, :text, :missing)',
      { parameters = { pk = '1', ck = '2', text = text } }
    )
    local result = db.run(
      '-- @param pk int\n-- @param ck int\nSELECT pk, ck, first, repeated, missing FROM sqmeow.bound_smoke WHERE pk = :pk AND ck = :ck',
      { parameters = { pk = '1', ck = '2' } }
    )
    cell_is(result, 1, 3, 'text', text)
    cell_is(result, 1, 4, 'text', text)
    is_null(result, 1, 5)
    assert(result.source, 'a select naming the whole key is editable')
    eq(db.run('SELECT pk, first FROM sqmeow.bound_smoke').source, nil)
    local structure = db.structure('sqmeow', 'bound_smoke')
    eq(#vim.tbl_filter(function(column)
      return column.primary_key
    end, structure.columns), 2)

    local updated = db.edit(
      result.call_id,
      { updates = { { row = 0, cells = { { column = 2, value = 'updated' } } } } }
    )
    eq(updated.error, nil, updated.error)
    cell_is(
      db.run('SELECT first FROM sqmeow.bound_smoke WHERE pk = 1 AND ck = 2'),
      1,
      1,
      'text',
      'updated'
    )
    local duplicate = db.edit(
      result.call_id,
      { inserts = { { { column = 0, value = '1' }, { column = 1, value = '2' } } } }
    )
    assert(duplicate.error, 'inserting an existing key must not silently overwrite it')
    db.run('DROP TABLE sqmeow.bound_smoke')
  end

  T['connects and reports its dialect'] = function()
    eq(ctx.connection.dialect, 'scylla')
  end

  T['refuses a server that is not there'] = function()
    refused_by_driver(db.connect('scylla://127.0.0.1:1/', { keep = false }))
  end

  T['commands create read update and delete rows'] = function()
    create_table('typed', 'id int PRIMARY KEY, name text, seen timestamp')
    db.run(
      "INSERT INTO sqmeow.typed (id, name, seen) VALUES (1, 'alice', '2024-01-02 03:04:05.678+0000')"
    )
    local result = db.run('SELECT id, name, seen FROM sqmeow.typed')
    eq(result.count, 1)
    cell_is(result, 1, 1, 'integer', '1')
    cell_is(result, 1, 2, 'text', 'alice')
    cell_is(result, 1, 3, 'timestamp', '2024-01-02 03:04:05.678+0000')
    db.run("UPDATE sqmeow.typed SET name = 'bob' WHERE id = 1")
    cell_is(db.run('SELECT name FROM sqmeow.typed WHERE id = 1'), 1, 1, 'text', 'bob')
    db.run('DELETE FROM sqmeow.typed WHERE id = 1')
    eq(db.run('SELECT * FROM sqmeow.typed').count, 0)
    db.run('DROP TABLE sqmeow.typed')
  end

  T['an error keeps the connection'] = function()
    assert(db.fail('SELECT * FROM sqmeow.no_such_table') ~= '', 'the missing table error is empty')
    db.run('SELECT release_version FROM system.local')
  end

  T['cancel after server write reports partial progress'] = function()
    local worker = db.conn
    local observer = db.connect(ctx.url, { keep = false })
    create_table('audit_cancel_reply', 'id int PRIMARY KEY')
    local held = db.run('SELECT id FROM sqmeow.audit_cancel_reply')
    -- Enough writes that the cancellation lands between two of them.
    local count = 3000
    local statements = {}
    for index = 1, count do
      statements[index] = ('INSERT INTO sqmeow.audit_cancel_reply (id) VALUES (%d)'):format(index)
    end
    local handle = db.apply_start(statements, held.call_id, { conn = worker })
    local written = false
    for _ = 1, 300 do
      if written then
        break
      end
      local seen =
        db.run('SELECT id FROM sqmeow.audit_cancel_reply WHERE id = 1', { conn_id = observer.id })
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
    local rows = db.run('SELECT count(*) FROM sqmeow.audit_cancel_reply', { conn_id = observer.id })
    eq(tonumber(rows.cells[1][1].value), sent, 'no write runs after the one it reports')
    db.run('DROP TABLE sqmeow.audit_cancel_reply')
    db.disconnect(observer.id)
  end
end

return {
  add = scylla_cases,
  setup = setup,
}
