-- Query parameters bind natively: injection-like text stays data, a repeated name binds the same
-- value, and a typed NULL default stays NULL.

local db = require('tests.integration.helpers')
local eq = require('tests.integration.cases.assert').eq
local cell_is = require('tests.integration.cases.assert').cell_is
local is_null = require('tests.integration.cases.assert').is_null

local function native_bind(T, opts)
  local sql = opts.sql
  local text = opts.text

  T['bound text repeats and typed null stays null'] = function()
    local result = db.run(sql, { parameters = { text = text } })
    eq(result.count, 1)
    cell_is(result, 1, 1, 'text', text)
    cell_is(result, 1, 2, 'text', text)
    is_null(result, 1, 3)
  end
end

--- The `-- @param` header the native bind cases share.
local HEADER = '-- @param text text\n-- @param missing int = NULL\n'

return {
  add = native_bind,
  HEADER = HEADER,
}
