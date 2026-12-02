-- The Redis adapter through the plugin, the engine and a real Redis server.

local redis_cases = require('tests.integration.cases.redis_cases').add
local suite = require('tests.integration.cases.suite')
local server_url = require('tests.integration.servers').server_url

local T, ctx = suite.new(server_url('redis'))

redis_cases(T, ctx)

return T
