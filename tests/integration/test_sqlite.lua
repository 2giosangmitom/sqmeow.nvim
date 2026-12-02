-- The SQLite adapter through the plugin, the engine and a real in-memory database.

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

local URL = 'sqlite::memory:'

local function seed()
  db.run('create table people (id integer primary key, name text, score real, avatar blob)')
  db.run(
    "insert into people (id, name, score, avatar) values (1, 'alice', 9.5, x'deadbeef'), (2, 'bob', 7.0, null), (3, null, null, null)"
  )
end

local T = suite.new(URL, { fresh = true })

sql_crud(T, { create = 'create table sqmeow_crud_smoke (id int primary key, name varchar(32))' })
sql_safety(
  T,
  { create = 'create table sqmeow_rollback_smoke (id int primary key, name varchar(32))' }
)
native_bind(
  T,
  { sql = HEADER .. 'select :text, :text, :missing', text = "it's \\ data; ' OR true -- ?1" }
)
query_buffers(T, URL, {
  source = "SELECT 'a;b' AS note;\n/* ; */ SELECT 2 AS n;",
  lines = { 0, 1 },
  markers = { "'a;b'", '2 AS n' },
  cap = 'select 1 union all select 2',
})

T['routine source reports unsupported instead of an empty definition'] = function()
  local done = db.routine_source('main', 'abs', 'function')
  contains(done.error, 'not supported')
  eq(done.source, nil)
end

T['relationships preserve catalog endpoints'] = function()
  db.run(
    'create table "parent.""table" ("second.key" integer, "first key" integer, primary key ("first key", "second.key"))'
  )
  db.run(
    'create table "child.""table" (a integer, b integer, c integer, d integer, foreign key (b, a) references "parent.""table", foreign key (c, d) references "parent.""table" ("second.key", "first key"))'
  )
  local outgoing = db.relationships('main', 'child."table').relationships
  local incoming = db.relationships('main', 'parent."table').relationships
  eq(outgoing, incoming)
  eq(#outgoing, 2)
  assert(outgoing[1].name ~= outgoing[2].name, 'the two foreign keys have distinct names')
  for _, key in ipairs(outgoing) do
    eq(key.source_schema, 'main')
    eq(key.source_relation, 'child."table')
    eq(key.target_schema, 'main')
    eq(key.target_relation, 'parent."table')
  end
  local implicit = vim.iter(outgoing):find(function(key)
    return table.concat(key.columns, ',') == 'b,a'
  end)
  eq(implicit.referenced, { 'first key', 'second.key' })
  local explicit = vim.iter(outgoing):find(function(key)
    return table.concat(key.columns, ',') == 'c,d'
  end)
  eq(explicit.referenced, { 'second.key', 'first key' })
  local unrelated = db.relationships('main', 'unrelated')
  eq(unrelated.relationships, {})
end

T['structure reports partial indexes collations and implicit references'] = function()
  db.run('create table Parent (code text collate nocase primary key)')
  db.run('create table child (id integer primary key, code text references parent, active integer)')
  db.run('create unique index child_active on child (code) where active = 1')
  db.run('create unique index child_code on child (code collate binary)')

  local child = db.structure('main', 'child')
  eq(child.error, nil, child.error)
  local partial = vim.iter(child.indexes):find(function(index)
    return index.name == 'child_active'
  end)
  -- A partial unique index still enforces uniqueness among the rows it covers.
  assert(partial.unique and partial.partial, 'the partial index should enforce uniqueness')
  eq(partial.columns, { 'code' })
  local full = vim.iter(child.indexes):find(function(index)
    return index.name == 'child_code'
  end)
  assert(full.unique and not full.partial, 'the full index should enforce uniqueness')
  eq(full.collations, { 'BINARY' })
  local parent = db.structure('main', 'Parent')
  eq(parent.indexes[1].collations, { 'NOCASE' })

  local key = child.foreign_keys[1]
  eq(key.target, 'parent')
  eq({ key.target_schema, key.target_relation }, { 'main', 'Parent' })
  -- `references parent` names no column, so it points at the primary key.
  eq(key.referenced, { 'code' })
  local code = vim.iter(child.columns):find(function(column)
    return column.name == 'code'
  end)
  assert(code.references:match('%.code$'), code.references)
end

T['a read-only connection is refused writes'] = function()
  db.open(URL, { read_only = true })
  db.run('select 1')
  contains(db.fail('create table t (id integer)'), 'read-only')
end

T['grouped or combined rows are read-only'] = function()
  seed()
  for _, sql in ipairs({
    'select id, name from people union all select id, name from people',
    'select name, count(*) from people group by name',
    'select a.*, b.* from people a join people b on b.id = a.id',
  }) do
    read_only(db.run(sql), sql)
  end
end

T['opens an in-memory database with each sqlite scheme'] = function()
  for _, url in ipairs({ 'sqlite::memory:', 'sqlite3::memory:', 'SQLite::memory:', 'FILE::memory:' }) do
    local connection = db.open(url)
    cell_is(db.run('select 42'), 1, 1, 'integer', '42')
    db.disconnect(connection.id)
  end
end

T['refuses an unknown scheme'] = function()
  local connection = db.connect('unknown://localhost/x', { keep = false })
  assert(connection.state ~= 'connected', 'an unknown scheme must not connect')
  contains(connection.error, 'unsupported database URL')
end

T['selects rows with their columns'] = function()
  seed()
  local result = db.run('select id, name from people order by id')
  eq(result.count, 3)
  eq(db.names(result), { 'id', 'name' })
  cell_is(result, 1, 1, 'integer', '1')
  cell_is(result, 1, 2, 'text', 'alice')
end

T['survives an error and keeps working'] = function()
  seed()
  for _, entry in ipairs({
    { 'select from where', 'syntax' },
    { 'select nope from people', 'nope' },
  }) do
    local sql, message = unpack(entry)
    contains(db.fail(sql), message)
    eq(db.run('select count(*) from people').count, 1)
  end
end

T['stops at the row cap and says so'] = function()
  db.configure({ max_rows = 10 })
  MiniTest.finally(function()
    db.configure({ max_rows = DEFAULT_MAX_ROWS })
  end)
  local result = db.run(
    'with recursive n(x) as (select 1 union all select x + 1 from n where x < 1000) select x from n'
  )
  eq(result.count, 10)
  eq(result.truncated, true)
end

T['a select from one table is edited through its primary key'] = function()
  seed()
  local result = db.run('select id, name as who, upper(name) as shout from people order by id')
  eq(result.source and result.source.kind, 'table')
  local source = result.source.tables[1]
  eq(source.name, 'people')
  -- The alias is written back to the column it names, and the expression cannot be written.
  eq(
    vim.iter(source.columns):find(function(entry)
      return entry.index == 1
    end),
    { index = 1, name = 'name' }
  )
  eq(
    vim.iter(source.columns):find(function(entry)
      return entry.index == 2
    end),
    nil
  )
  assert(result.columns[2].editable, 'the aliased column should be editable')
  assert(not result.columns[3].editable, 'the computed column should not be editable')

  local edited = db.edit(result.call_id, {
    updates = { { row = 0, cells = { { column = 1, value = "o'ally" } } } },
    deletes = { 1 },
    inserts = { { { column = 0, value = '9' }, { column = 1, value = 'zed' } } },
  })
  eq(edited.error, nil, edited.error)

  local after = db.run('select id, name from people order by id')
  eq(
    vim.tbl_map(function(row)
      return row[1]
    end, after.rows),
    { 1, 3, 9 }
  )
  cell_is(after, 1, 2, 'text', "o'ally")
  cell_is(after, 3, 2, 'text', 'zed')
end

return T
