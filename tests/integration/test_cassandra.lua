-- The ScyllaDB adapter through the plugin, the engine and a real Apache Cassandra server.

local db = require('tests.integration.helpers')
local scylla_cases = require('tests.integration.cases.scylla_cases')
local suite = require('tests.integration.cases.suite')
local server_url = require('tests.integration.servers').server_url

local T, ctx = suite.new(server_url('cassandra'), { setup = scylla_cases.setup })

scylla_cases.add(T, ctx)

T['the server really is cassandra'] = function()
  -- ScyllaDB reports 3.0.8 here.
  local result = db.run('SELECT release_version FROM system.local')
  local version = result.cells[1][1].value
  assert(vim.startswith(version, '5'), version)
end

return T
