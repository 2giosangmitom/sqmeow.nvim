-- The ScyllaDB adapter through the plugin, the engine and a real ScyllaDB server.

local db = require('tests.integration.helpers')
local scylla_cases = require('tests.integration.cases.scylla_cases')
local suite = require('tests.integration.cases.suite')
local server_url = require('tests.integration.servers').server_url

local T, ctx = suite.new(server_url('scylla'), { setup = scylla_cases.setup })

scylla_cases.add(T, ctx)

T['the server really is scylla'] = function()
  -- Only ScyllaDB has this table.
  db.run('SELECT version FROM system.versions')
end

return T
