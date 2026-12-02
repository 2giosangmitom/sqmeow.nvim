-- MySQL-protocol compatibility on an actual MariaDB server, through the plugin and the engine.

local db = require('tests.integration.helpers')
local eq = require('tests.integration.cases.assert').eq
local cell_is = require('tests.integration.cases.assert').cell_is
local query_buffers = require('tests.integration.cases.query_buffers').add
local backtick = require('tests.integration.cases.relationships').backtick
local relationships = require('tests.integration.cases.relationships').add
local server_smoke = require('tests.integration.cases.server_smoke').add
local sql_crud = require('tests.integration.cases.sql_crud').add
local suite = require('tests.integration.cases.suite')
local server_url = require('tests.integration.servers').server_url

local T, ctx = suite.new(server_url('mariadb'))

sql_crud(T, {
  create = 'create table sqmeow_crud_smoke (id int primary key, name varchar(32)) engine = InnoDB',
  prepare = true,
})
relationships(T, { quote = backtick })
query_buffers(T, ctx.url, {
  source = "SELECT 'a;b' AS note;\n/* ; */ SELECT 2 AS n;",
  lines = { 0, 1 },
  markers = { "'a;b'", '2 AS n' },
  cap = 'select 1 union all select 2',
})
server_smoke(T, ctx.url, { dialect = 'mysql', query = 'select 42 as answer', values = { '42' } })

T['selects rows with their columns'] = function()
  eq(ctx.connection.dialect, 'mysql')
  local result = db.run("select 1 as id, 'alice' as name")
  eq(db.names(result), { 'id', 'name' })
  cell_is(result, 1, 1, 'integer', '1')
  cell_is(result, 1, 2, 'text', 'alice')
end

return T
