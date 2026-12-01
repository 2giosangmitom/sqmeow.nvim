local MiniTest = require('mini.test')
local eq = MiniTest.expect.equality
local helpers = require('tests.ui.helpers')
local drawer = require('sqmeow.ui.drawer')
local state = require('sqmeow.core.state')

local node
local rendered
local notes
local disconnected

local T = MiniTest.new_set()

local function setup(connections)
  rendered = 0
  notes = {}
  disconnected = {}
  helpers.stub(drawer, 'render', function()
    rendered = rendered + 1
  end)
  drawer.reset()
  rendered = 0
  MiniTest.finally(function()
    drawer.reset()
  end)
  helpers.stub(state, 'connections', connections or {})
  helpers.stub(state, 'current', next(connections or {}))
  helpers.stub(drawer, 'current_node', function()
    return node
  end)
  helpers.stub(require('sqmeow.rpc.client'), 'is_running', function()
    return true
  end)
  helpers.stub(require('sqmeow.rpc.client'), 'request', function(method, params)
    if method == 'disconnect' then
      table.insert(disconnected, params.id)
    end
    return true
  end)
  helpers.stub(require('sqmeow.ui.result'), 'update_winbar', function() end)
  helpers.stub(require('sqmeow.ui.editor'), 'update_winbar', function() end)
  helpers.stub(vim, 'notify', function(message, level)
    table.insert(notes, { message = message, level = level or vim.log.levels.INFO })
  end)
end

T['disconnects an open connection node without deleting it'] = function()
  setup({
    [1] = { id = 1, name = 'dev', dialect = 'postgres', state = 'connected' },
  })
  drawer.on_nodes({ conn_id = 1, path = {}, nodes = { { kind = 'schema', name = 'public' } } })
  rendered = 0
  node = { kind = 'connection', name = 'dev', conn_id = 1 }

  drawer.actions.disconnect()

  eq(disconnected, { 1 })
  eq(state.connections[1], nil)
  eq(drawer.cached_nodes(1, {}), nil)
  eq(rendered, 1)
  eq(notes[1].message:find('disconnected from dev', 1, true) ~= nil, true)
end

T['disconnects the owning connection from a child node'] = function()
  setup({
    [1] = { id = 1, name = 'dev', dialect = 'postgres', state = 'connected' },
  })
  node = { kind = 'table', name = 'users', conn_id = 1, path = { 'public', 'tables', 'users' } }

  drawer.actions.disconnect()

  eq(disconnected, { 1 })
  eq(state.connections[1], nil)
  eq(rendered, 1)
  eq(notes[1].message:find('disconnected from dev', 1, true) ~= nil, true)
end

T['disconnects a cluster connection along with its opened child databases'] = function()
  setup({
    [1] = { id = 1, name = 'pg', dialect = 'postgres', state = 'connected' },
    [2] = {
      id = 2,
      name = 'pg/app',
      dialect = 'postgres',
      state = 'connected',
      parent = 1,
      database = 'app',
    },
  })
  drawer.on_nodes({ conn_id = 1, path = {}, nodes = { { kind = 'database', name = 'app' } } })
  drawer.on_nodes({ conn_id = 2, path = {}, nodes = { { kind = 'schema', name = 'public' } } })
  rendered = 0
  node = { kind = 'connection', name = 'pg', conn_id = 1 }

  drawer.actions.disconnect()

  eq(state.connections[1], nil)
  eq(state.connections[2], nil)
  eq(drawer.cached_nodes(1, {}), nil)
  eq(drawer.cached_nodes(2, {}), nil)
  eq(rendered, 1)
end

T['disconnects an opened database node without closing its parent cluster'] = function()
  setup({
    [1] = { id = 1, name = 'pg', dialect = 'postgres', state = 'connected' },
    [2] = {
      id = 2,
      name = 'pg/app',
      dialect = 'postgres',
      state = 'connected',
      parent = 1,
      database = 'app',
    },
  })
  drawer.on_nodes({ conn_id = 2, path = {}, nodes = { { kind = 'schema', name = 'public' } } })
  node = { kind = 'database', name = 'app', conn_id = 1, path = { 'app' }, expandable = true }
  drawer.actions.toggle()
  eq(drawer.is_expanded(1, { 'app' }), true)
  rendered = 0

  drawer.actions.disconnect()

  eq(disconnected, { 2 })
  eq(state.connections[1] ~= nil, true)
  eq(state.connections[2], nil)
  eq(drawer.cached_nodes(2, {}), nil)
  eq(drawer.is_expanded(1, { 'app' }), false)
  eq(rendered, 1)
  eq(notes[1].message:find('disconnected from pg/app', 1, true) ~= nil, true)
end

T['is a no-op on disconnected connections, unopened databases, and non-connection nodes'] = function()
  setup({
    [1] = { id = 1, name = 'pg', dialect = 'postgres', state = 'connected' },
  })

  node = { kind = 'connection', name = 'offline', conn_id = nil }
  drawer.actions.disconnect()

  node = { kind = 'database', name = 'unopened', conn_id = 1, path = { 'unopened' } }
  drawer.actions.disconnect()

  node = { kind = 'scratchpad', name = 'notes.sql' }
  drawer.actions.disconnect()

  eq(disconnected, {})
  eq(state.connections[1] ~= nil, true)
  eq(rendered, 0)
  eq(notes, {})
end

T['maps D to disconnect by default in the drawer'] = function()
  local resolved = require('sqmeow.keymap').resolve('drawer')
  local found
  for _, entry in ipairs(resolved) do
    if entry.action == 'disconnect' then
      found = entry
      break
    end
  end
  eq(found ~= nil, true)
  eq(found.lhs, { 'D' })
end

return T
