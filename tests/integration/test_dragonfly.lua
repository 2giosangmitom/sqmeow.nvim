-- The Redis adapter through the plugin, the engine and a real Dragonfly server.

local db = require('tests.integration.helpers')
local contains = require('tests.integration.cases.assert').contains
local redis_cases = require('tests.integration.cases.redis_cases').add
local suite = require('tests.integration.cases.suite')
local server_url = require('tests.integration.servers').server_url

local T, ctx = suite.new(server_url('dragonfly'))

redis_cases(T, ctx)

T['the server really is dragonfly'] = function()
  -- Otherwise a URL pointed at a Redis server would pass every case above and prove nothing.
  local info = db.run('INFO server')
  local cell = (info.cells[1] or {})[1]
  contains(cell and cell.value, 'dragonfly_version')
end

return T
