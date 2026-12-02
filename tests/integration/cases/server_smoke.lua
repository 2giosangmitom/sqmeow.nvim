-- One connection and query per server, reading the row the way the detail view does.

local MiniTest = require('mini.test')
local db = require('tests.integration.helpers')
local eq = require('tests.integration.cases.assert').eq

local function server_smoke(T, url, opts)
  local dialect = opts.dialect
  local query = opts.query
  local values = opts.values
  local connect = opts.connect or {}
  local prepare = opts.prepare
  local connect_url = opts.url

  T['connects and executes through RPC'] = function()
    local previous = db.conn
    local connection =
      db.open(connect_url or url, vim.tbl_extend('force', { name = 'smoke-' .. dialect }, connect))
    MiniTest.finally(function()
      db.disconnect(connection.id)
      db.conn = previous
    end)
    eq(connection.dialect, dialect)
    local current = require('sqmeow.core.state').current_connection().dialect
    eq(current, dialect)
    if prepare then
      db.run(prepare)
    end
    local summary = db.run(query)
    assert(summary.count > 0, 'the probe should return at least one row')
    local results = summary.results or { summary }
    local row = db.request('row', { call_id = summary.call_id, row = 0 })
    assert(row.ok and (#row.value > 0), row.error)
    for index, value in ipairs(values or {}) do
      local reply = db.request('row', { call_id = results[index].call_id, row = 0 })
      eq(reply.value[1].value, value)
    end
  end
end

return {
  add = server_smoke,
}
