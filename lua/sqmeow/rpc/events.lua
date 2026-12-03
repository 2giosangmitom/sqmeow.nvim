--- Turning engine events into interface updates.

local M = {}

local wired = false

local notify = require('sqmeow.core.utils').notify

--- Handle a connection changing state.
---@param payload table
function M.on_connection(payload)
  local state = require('sqmeow.core.state')
  -- An explicit disconnect forgets the connection before its `closed` event arrives,
  -- so pending schema reads are failed before the missing-connection check.
  if payload.state == 'error' or payload.state == 'closed' then
    require('sqmeow.core.schema').invalidate(payload.id)
    require('sqmeow.ui.erd').invalidate(payload.id)
  end
  local connection = state.connections[payload.id]
  if not connection then
    return
  end

  connection.state = payload.state
  connection.dialect = payload.dialect or connection.dialect
  connection.current_database = payload.current_database or connection.current_database
  connection.error = payload.error

  -- Remove closed or failed connections before redrawing the drawer.
  if payload.state == 'error' or payload.state == 'closed' then
    state.remove_connection(payload.id)
  end
  -- A lost connection takes the databases opened from it along. One lost database session
  -- does not prove the server is gone, so its cluster is probed: a dead server reports the
  -- cluster lost too, which closes the rest. The drawer reloads them on reconnect.
  if payload.lost then
    local api = require('sqmeow.api.connection')
    local drawer = require('sqmeow.ui.drawer')
    for _, child in ipairs(state.connection_list()) do
      if child.parent == payload.id then
        api.disconnect(child.id)
        drawer.forget(child.id)
      end
    end
    drawer.forget(payload.id)
    local parent = connection.parent and state.connections[connection.parent]
    if parent and parent.state == 'connected' then
      drawer.invalidate(parent.id, {})
      drawer.load(parent.id, {})
    end
    notify(
      ('lost connection to %s: %s'):format(connection.name, payload.error),
      vim.log.levels.WARN
    )
  end
  state.failures[connection.name] = payload.state == 'error' and payload.error or nil

  if payload.state == 'connected' then
    require('sqmeow.server.session').connected(connection)
    pcall(function()
      require('sqmeow.completion').ensure(payload.id)
    end)
  end

  -- A database opened from a cluster is drawn already open.
  if payload.state == 'connected' and connection.parent then
    vim.schedule(function()
      local drawer = require('sqmeow.ui.drawer')
      drawer.load(payload.id, {})
      -- Load groups directly for MongoDB and SurrealDB's single-schema databases.
      local own = connection.dialect == 'mongodb' or connection.dialect == 'surrealdb'
      if own and connection.database then
        drawer.load(payload.id, { connection.database })
      end
    end)
  end

  require('sqmeow.ui.drawer').render()
  require('sqmeow.ui.editor').update_winbar()

  if payload.state == 'error' then
    notify(
      ('could not connect to %s: %s'):format(connection.name, payload.error),
      vim.log.levels.ERROR
    )
  end
  if payload.notice then
    notify(('%s: %s'):format(connection.name, payload.notice), vim.log.levels.WARN)
  end
end

--- Handle a query changing state.
---@param payload table
function M.on_call(payload)
  local state = require('sqmeow.core.state')
  local result = require('sqmeow.ui.result')

  -- Preserve the locally recorded SQL when merging updates for the same call.
  local previous = state.call or {}
  if previous.call_id == payload.call_id then
    local merged = vim.tbl_extend('force', previous, payload)
    if previous.statement ~= nil then
      merged.statement = previous.statement
    end
    if previous.sql ~= nil then
      merged.sql = previous.sql
    end
    state.call = merged
  else
    state.call = payload
  end

  -- The result buffer displays query errors; notify only for cancellation.
  if payload.state == 'cancelled' then
    notify('query cancelled', vim.log.levels.WARN)
  end
  if payload.appended then
    notify(
      ('%d added row%s the query leaves out shown at the end'):format(
        payload.appended,
        payload.appended == 1 and '' or 's'
      )
    )
  end

  -- A MongoDB `use` changes the database both winbars show.
  local connection = state.connections[payload.conn_id]
  if connection and payload.current_database then
    connection.current_database = payload.current_database
    require('sqmeow.ui.editor').update_winbar()
  end

  -- Absent when the adapter cannot tell, or the call ran nothing, like a restored result.
  if connection and payload.transaction then
    local was = connection.transaction
    local now = payload.transaction ~= 'idle' and payload.transaction or nil
    if state.set_transaction(connection, now) then
      if was and not now and payload.state ~= 'done' then
        notify(('%s: the transaction was rolled back'):format(connection.name), vim.log.levels.WARN)
      end
      require('sqmeow.ui.editor').update_winbar()
    end
  end

  result.render(state.call)

  if payload.state ~= 'executing' then
    state.record_call(state.call)
    require('sqmeow.server.history').append(state.call)
    -- Refresh the drawer's query log after recording the result.
    require('sqmeow.ui.drawer').render()
  end
end

--- Handle an export finishing.
---@param payload table
function M.on_export(payload)
  if payload.error then
    return notify(payload.error, vim.log.levels.ERROR)
  end

  if payload.text then
    vim.fn.setreg('"', payload.text)
    pcall(vim.fn.setreg, '+', payload.text)
    return notify(
      ('copied %d row%s (%d bytes)'):format(
        payload.rows,
        payload.rows == 1 and '' or 's',
        payload.bytes
      )
    )
  end

  notify(('wrote %s (%d bytes)'):format(payload.path, payload.bytes))
end

--- Handle one level of the schema tree arriving.
---@param payload table
function M.on_nodes(payload)
  -- Tagged replies answer a schema read; only the drawer's own untagged ones update its tree.
  if payload.request_id == nil then
    require('sqmeow.ui.drawer').on_nodes(payload)
  end
  require('sqmeow.core.schema').on_nodes(payload)
  pcall(function()
    require('sqmeow.completion').ensure(payload.conn_id)
  end)
end

--- Handle the engine restarting: call ids start over, so nothing held is valid.
function M.on_engine_restart()
  require('sqmeow.ui.drawer').cancel_edits()
  require('sqmeow.ui.structure').close()
  require('sqmeow.ui.relationships').close()
  require('sqmeow.core.schema').reset()
  require('sqmeow.ui.erd').invalidate()
  require('sqmeow.ui.explain').invalidate()
  require('sqmeow.ui.result').forget()
end

--- Handle the engine stopping or exiting: nothing it was asked will be answered.
function M.on_engine_stop()
  require('sqmeow.core.schema').reset('engine stopped')
  require('sqmeow.ui.erd').invalidate()
  require('sqmeow.ui.explain').invalidate()
end

--- Subscribe to engine events. Safe to call repeatedly.
function M.ensure()
  if wired then
    return
  end
  wired = true

  local rpc = require('sqmeow.rpc.client')
  rpc.on('conn:state', M.on_connection)
  rpc.on('call:state', M.on_call)
  rpc.on('explain:done', function(payload)
    require('sqmeow.ui.explain').on_done(payload)
  end)
  rpc.on('schema:nodes', M.on_nodes)
  rpc.on('routine:done', function(payload)
    vim.schedule(function()
      require('sqmeow.ui.drawer').on_routine(payload)
      require('sqmeow.ui.structure').on_routine(payload)
    end)
  end)
  rpc.on('export:done', M.on_export)
  rpc.on('relationships:done', function(payload)
    vim.schedule(function()
      require('sqmeow.ui.relationships').on_done(payload)
      require('sqmeow.core.schema').on_relationships(payload)
    end)
  end)
  rpc.on('structure:done', function(payload)
    vim.schedule(function()
      require('sqmeow.ui.structure').on_done(payload)
      require('sqmeow.core.schema').on_structure(payload)
    end)
  end)
  -- These handlers issue RPC requests. Defer them until Neovim has read the initiating reply.
  rpc.on('call:view', function(payload)
    vim.schedule(function()
      require('sqmeow.ui.result').on_view(payload)
    end)
  end)
  rpc.on('apply:done', function(payload)
    vim.schedule(function()
      require('sqmeow.ui.edit').on_applied(payload)
    end)
  end)
end

return M
