-- An apply is one transaction: a failing statement takes the ones before it back.

local db = require('tests.integration.helpers')
local eq = require('tests.integration.cases.assert').eq
local cell_is = require('tests.integration.cases.assert').cell_is
local contains = require('tests.integration.cases.assert').contains

local select = 'select name from sqmeow_rollback_smoke where id = 1'

local function failed_apply_rolls_back(create)
  db.run(create)
  db.run("insert into sqmeow_rollback_smoke values (1, 'before')")
  local seen = db.run(select)
  local failed = db.apply({
    "update sqmeow_rollback_smoke set name = 'after' where id = 1",
    'insert into sqmeow_rollback_missing values (1)',
  }, seen.call_id)
  contains(failed.error, 'sqmeow_rollback_missing', { caseless = true })
  cell_is(db.run(select), 1, 1, 'text', 'before')

  local reused =
    db.apply({ "update sqmeow_rollback_smoke set name = 'reused' where id = 1" }, seen.call_id)
  eq(reused.error, nil, reused.error)
  cell_is(db.run(select), 1, 1, 'text', 'reused')
  db.run('drop table sqmeow_rollback_smoke')
end

local function sql_safety(T, opts)
  local create = opts.create
  local prepare = opts.prepare

  T['a failing statement rolls back the ones before it'] = function()
    if prepare then
      db.query('drop table if exists sqmeow_rollback_smoke')
    end
    failed_apply_rolls_back(create)
  end
end

return {
  add = sql_safety,
}
