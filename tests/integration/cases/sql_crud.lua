-- A CRUD round trip every SQL dialect must pass, through queries and through staged edits.

local db = require('tests.integration.helpers')
local eq = require('tests.integration.cases.assert').eq
local cell_is = require('tests.integration.cases.assert').cell_is

local select = 'select name from sqmeow_crud_smoke where id = 1'
local editable = 'select id, name from sqmeow_crud_smoke where id = 1'

local function update(value)
  return { updates = { { row = 0, cells = { { column = 1, value = value } } } } }
end

--- Create, read, update and delete rows, then edit one through a plan, and refuse a stale edit.
local function crud_round_trip(create)
  db.run(create)
  db.run("insert into sqmeow_crud_smoke (id, name) values (1, 'alice')")
  local selected = db.run(select)
  eq(selected.count, 1)
  cell_is(selected, 1, 1, 'text', 'alice')

  db.run("update sqmeow_crud_smoke set name = 'bob' where id = 1")
  cell_is(db.run(select), 1, 1, 'text', 'bob')

  local result = db.run(editable)
  eq(result.source and result.source.kind, 'table', 'a select from one table is editable')
  eq(#result.source.tables, 1)
  assert(result.columns[2].editable, 'the name column can be written back')
  local planned = db.plan(result.call_id, update('planned'))
  assert(planned.ok, planned.error)
  -- Edits locate rows by their primary key, not by the values they show.
  local statement = table.concat(planned.value, '\n')
  assert(statement:lower():match('where.*%f[%w_]id%f[^%w_]'), statement)
  assert(
    not statement:find("'bob'", 1, true),
    'edits must locate rows by their primary key: ' .. statement
  )
  local applied = db.apply(planned.value, result.call_id)
  eq(applied.error, nil, applied.error)
  cell_is(db.run(select), 1, 1, 'text', 'planned')

  local refreshed = db.run(editable)
  local stale = db.plan(refreshed.call_id, update('missing'))
  assert(stale.ok, stale.error)
  db.run('delete from sqmeow_crud_smoke where id = 1')
  eq(db.run('select * from sqmeow_crud_smoke').count, 0)
  local late = db.apply(stale.value, refreshed.call_id)
  assert(late.error, 'a stale edit must not silently succeed after its row was deleted')
  db.run('drop table sqmeow_crud_smoke')
end

local function sql_crud(T, opts)
  local create = opts.create
  local prepare = opts.prepare

  T['commands create read update and delete rows'] = function()
    if prepare then
      db.query('drop table if exists sqmeow_crud_smoke')
    end
    crud_round_trip(create)
  end
end

return {
  add = sql_crud,
}
