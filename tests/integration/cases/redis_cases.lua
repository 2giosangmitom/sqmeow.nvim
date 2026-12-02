-- Cases every Redis-protocol server must pass.

local db = require('tests.integration.helpers')
local eq = require('tests.integration.cases.assert').eq
local cell_is = require('tests.integration.cases.assert').cell_is
local contains = require('tests.integration.cases.assert').contains
local refused_by_driver = require('tests.integration.cases.assert').refused_by_driver
local query_buffers = require('tests.integration.cases.query_buffers').add
local server_smoke = require('tests.integration.cases.server_smoke').add

local function redis_cases(T, ctx)
  query_buffers(T, ctx.url, {
    source = '# note\nECHO "a;b"\nECHO "日本🐱"',
    lines = { 1, 2 },
    markers = { 'a;b', '日本🐱' },
    unenforced = true,
  })
  server_smoke(T, ctx.url, {
    dialect = 'redis',
    query = 'SET test:lua:visits 41\nINCR test:lua:visits',
    values = { 'OK', '42' },
  })

  T['connects and reports its dialect'] = function()
    eq(ctx.connection.dialect, 'redis')
  end

  T['refuses a server that is not there'] = function()
    refused_by_driver(db.connect('redis://127.0.0.1:1/0', { keep = false }))
  end

  T['commands create read update and delete rows'] = function()
    db.run('SET test:string "hello world"')
    cell_is(db.run('GET test:string'), 1, 1, 'text', 'hello world')
    local structure = db.structure('db0', 'test:string')
    eq(structure.error, nil, structure.error)
    assert(
      vim.iter(structure.properties):any(function(entry)
        local name, value = unpack(entry)
        return (name == 'type') and (value == 'string')
      end),
      vim.inspect(structure.properties)
    )
    db.run('SET test:string updated')
    cell_is(db.run('GET test:string'), 1, 1, 'text', 'updated')
    db.run('DEL test:string')
    cell_is(db.run('EXISTS test:string'), 1, 1, 'integer', '0')
  end

  T['cancelling a blocked command stops it'] = function()
    db.run('DEL test:never')
    local call_id = db.execute('BLPOP test:never 2').call_id
    db.sleep(50)
    db.cancel(call_id)
    eq(db.wait_call(call_id, 3000).state, 'cancelled', 'blocked command must answer cancellation')
    cell_is(db.run('PING'), 1, 1, 'text', 'PONG')
  end

  T['reports an error and keeps working'] = function()
    contains(db.fail('NOPE'), 'unknown command', { caseless = true })
    cell_is(db.run('PING'), 1, 1, 'text', 'PONG')
  end
end

return {
  add = redis_cases,
}
