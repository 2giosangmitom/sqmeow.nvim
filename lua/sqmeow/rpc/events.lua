--- Dispatch engine events to the UI.

local M = {}

local wired = false

local notify = require('sqmeow.core.utils').notify

--- Handle a connection changing state.
---@param payload table
function M.on_connection(payload)
  local state = require('sqmeow.core.state')
  -- Invalidate pending schema reads before looking up the connection. An
  -- explicit disconnect may have removed it before `closed` arrives.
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
  -- Close the children of a lost connection. If one child goes away, probe
  -- its parent to see if the whole cluster is down. The drawer reloads
  -- children on reconnect.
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
      -- Load groups directly when the database row doubles as its schema.
      local own = require('sqmeow.core.dialects').database_is_schema(connection.dialect)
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

  -- Keep local SQL and tab identity when merging updates for the same call.
  local owner = result.summary_for(payload.call_id)
  local active = state.call
  local matches_active = active ~= nil and active.call_id == payload.call_id
  local previous = owner or (matches_active and active) or {}
  local merged
  if previous.call_id == payload.call_id then
    merged = vim.tbl_extend('force', previous, payload)
    if previous.statement ~= nil then
      merged.statement = previous.statement
    end
    if previous.sql ~= nil then
      merged.sql = previous.sql
    end
    if previous.tab_key ~= nil then
      merged.tab_key = previous.tab_key
    end
    if previous.tab_title ~= nil then
      merged.tab_title = previous.tab_title
    end
  else
    merged = payload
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

  if owner and not matches_active then
    result.update_call(merged)
  elseif owner or matches_active or not result.seen_call(payload.call_id) then
    -- A never-seen call comes straight from the engine (e.g. a refreshed
    -- view) and takes over the current tab, as before.
    state.call = merged
    result.render(merged)
  end
  -- Seen but tab-less (its tab was closed while it ran): record it below
  -- without letting it replace the tab on screen.

  if payload.state ~= 'executing' then
    state.record_call(merged)
    require('sqmeow.server.history').append(merged)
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

--- Clear state keyed by call id because the new engine reuses those ids.
function M.on_engine_restart()
  require('sqmeow.ui.drawer').cancel_edits()
  require('sqmeow.ui.inspector').close()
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
  rpc.on('cell:formatted', function(payload)
    require('sqmeow.ui.inspector').on_formatted(payload)
  end)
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
