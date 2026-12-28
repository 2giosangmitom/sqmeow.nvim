-- Require this module directly.

local M = {}

local notify = require('sqmeow.core.utils').notify

local function engine()
  require('sqmeow.rpc.events').ensure()
  return require('sqmeow.rpc.client')
end

local function resume()
  if require('sqmeow.config').get().ui.persist_session then
    require('sqmeow.server.session').restore()
  end
end

local db_filetypes = {
  sql = true,
  mysql = true,
  plsql = true,
  surql = true,
  cql = true,
  redis = true,
  ['sqmeow-result'] = true,
  ['sqmeow-drawer'] = true,
}

---@param bufnr integer|nil
---@return integer
local function resolve_buf(bufnr)
  if bufnr and bufnr ~= 0 and vim.api.nvim_buf_is_valid(bufnr) then
    return bufnr
  end
  return vim.api.nvim_get_current_buf()
end

---@param buf integer
---@return 'result'|'drawer'|'preview'|'alter'|'routine'|'query'|nil
local function detect_role(buf)
  if not vim.api.nvim_buf_is_valid(buf) then
    return nil
  end
  local ft = vim.bo[buf].filetype
  local name = vim.api.nvim_buf_get_name(buf)
  if ft == 'sqmeow-result' or name:find('sqmeow://result', 1, true) then
    return 'result'
  end
  if ft == 'sqmeow-drawer' or name:find('sqmeow://drawer', 1, true) then
    return 'drawer'
  end
  if name:match('%[Preview: ') then
    return 'preview'
  end
  if name:match('%[Alter: ') then
    return 'alter'
  end
  if name:match('%[Routine: ') then
    return 'routine'
  end
  if
    db_filetypes[ft]
    or vim.b[buf].sqmeow_editor
    or vim.b[buf].sqmeow_connection
    or name:find('sqmeow://', 1, true)
  then
    return 'query'
  end
  return nil
end

---@param spec table|nil
---@param call table|nil
---@return boolean
local function is_filtered(spec, call)
  if call and call.aggregated then
    return true
  end
  if not spec then
    return false
  end
  return (spec.where or '') ~= ''
    or (spec.order_by or '') ~= ''
    or (spec.group_by or '') ~= ''
    or (spec.aggregates or '') ~= ''
    or (spec.having or '') ~= ''
    or (spec.filters and #spec.filters > 0)
    or (spec.sort and #spec.sort > 0)
    or (spec.hidden and not vim.tbl_isempty(spec.hidden))
    or false
end

--- Return the connection, buffer role, and query details for `bufnr`, or nil
--- outside database buffers. The result grid reports the displayed query and
--- its current column. Elsewhere, query details come from the matching
--- connection. `staged_changes` counts edits across all open results.
---@param bufnr integer|nil Buffer handle; defaults to the current buffer.
---@return sqmeow.Status|nil status
---@usage >lua
---   local info = require('sqmeow.api.view').status()
---   if info then
---     print(('%s · %s'):format(info.connection or info.role, info.state or 'idle'))
---   end
--- <
function M.status(bufnr)
  local buf = resolve_buf(bufnr)
  local role = detect_role(buf)
  if not role then
    return nil
  end

  local state = require('sqmeow.core.state')
  local result = require('sqmeow.ui.result')
  local edit = require('sqmeow.ui.edit')
  local call = state.call

  local conn = nil
  if role == 'result' and call then
    if call.conn_id and state.connections[call.conn_id] then
      conn = state.connections[call.conn_id]
    elseif call.connection and call.connection ~= '' then
      conn = state.connection_by_name(call.connection)
        or { name = call.connection, dialect = call.dialect }
    end
  end
  if not conn then
    conn = require('sqmeow.api.connection').target(buf)
  end
  if not conn and vim.b[buf].sqmeow_connection then
    local pinned = vim.b[buf].sqmeow_connection
    conn = state.connection_by_name(pinned) or { name = pinned }
  end
  if not conn then
    conn = state.current_connection()
  end

  local info = {
    connection = conn and conn.name or nil,
    dialect = conn and conn.dialect or nil,
    database = conn and (conn.current_database or conn.database) or nil,
    read_only = (conn and conn.read_only == true) or false,
    role = role,
    staged_changes = edit.count(),
    filtered = false,
  }

  if role == 'result' then
    info.column = result.current_column(call)
  end

  if call then
    local call_conn = call.conn_id and state.connections[call.conn_id]
    local call_name = (call_conn and call_conn.name) or call.connection
    local matches_conn = role == 'result'
      or not info.connection
      or not call_name
      or call_name == info.connection

    if matches_conn then
      info.state = call.state
      info.rows = call.rows
      info.view_rows = call.view_rows
      info.affected = call.affected
      info.truncated = call.truncated == true
      info.elapsed_ms = call.elapsed_ms
      if call.state == 'error' then
        info.error = call.error
      end
      if call.elapsed_ms ~= nil then
        info.elapsed = result.format_duration(call.elapsed_ms)
      end
      if call.columns and #call.columns > 0 then
        local page, total = result.pages(call)
        info.page = page
        info.total_pages = total
      end
      if call.results and #call.results > 1 then
        info.total_results = #call.results
        for index, entry in ipairs(call.results) do
          if entry.call_id == call.call_id then
            info.result_index = index
            break
          end
        end
      end
      info.filtered = is_filtered(result.spec(), call)
    end
  end

  return info
end

--- Format the current grid column and its SQL type (e.g. `󰠵 user_id (int4)`).
--- Return `''` outside the result grid.
---@return string
function M.column()
  local buf = vim.api.nvim_get_current_buf()
  if detect_role(buf) ~= 'result' then
    return ''
  end
  local col = require('sqmeow.ui.result').current_column()
  if not (col and col.name and col.name ~= '') then
    return ''
  end
  local icon = require('sqmeow.core.icons').get('column')
  local prefix = (icon and icon ~= '') and (icon .. ' ') or '󰠵 '
  if col.type_name and col.type_name ~= '' then
    return ('%s%s (%s)'):format(prefix, col.name, col.type_name:lower())
  end
  return prefix .. col.name
end

--- Show the result in a float, or put it back in its split.
function M.toggle_float()
  require('sqmeow.ui.result').toggle_float()
end

--- Review the SQL for staged edits. Press `<C-s>` in the review buffer to apply it.
function M.review()
  require('sqmeow.ui.edit').review()
end

--- Filter and sort retained rows with Polars SQL WHERE and ORDER BY. This works
--- on disconnected and restored results without rerunning the query. Pass
--- empty strings to clear these clauses.
---@param view { where: string|nil, order_by: string|nil }
---@return boolean started
---@usage >lua
---   require('sqmeow.api.view').filter({ where = "name like 'a%'", order_by = 'age desc' })
--- <
function M.filter(view)
  return require('sqmeow.ui.result').filter(view.where or '', view.order_by or '')
end

--- Aggregate retained rows locally with Polars SQL. You can export the
--- read-only result. Clear `group_by`, `aggregates`, and `having` to return
--- to the source rows.
---@param view { group_by: string|nil, aggregates: string|nil, having: string|nil, where: string|nil, order_by: string|nil }
---@return boolean started
---@usage >lua
---   require('sqmeow.api.view').aggregate({
---     group_by = 'country', aggregates = 'COUNT(*) AS users, SUM(amount) AS total',
---     having = 'users >= 10', order_by = 'total DESC',
---   })
--- <
function M.aggregate(view)
  return require('sqmeow.ui.result').aggregate(view)
end

--- Filter and sort retained rows in memory. Column indices start at zero.
--- Omit the filter's column to search all columns.
---@param view { filters: { column: integer|nil, op: string, value: string|nil }[]|nil, sort: { column: integer, descending: boolean|nil }[]|nil }
--- `op`: `eq`, `ne`, `lt`, `le`, `gt`, `ge`, `contains`, `starts_with`, `is_null`, `not_null`.
---@usage >lua
---   require('sqmeow.api.view').view({ filters = { { column = 1, op = 'contains', value = 'al' } } })
--- <
function M.view(view)
  local result = require('sqmeow.ui.result')
  local spec = result.spec()
  spec.filters = view.filters or spec.filters
  spec.sort = view.sort or spec.sort
  if view.sort then
    -- Clear the filter bar's ORDER BY when a structured sort takes over.
    spec.order_by = ''
  end
  result.send_view()
end

--- Browse a table's incoming and outgoing foreign keys (`gR`).
---
--- Requires an open connection on a supported dialect. The view reads only
--- foreign-key metadata and shows `None` for empty sections.
---@tag sqmeow-relationships
---@toc_entry Relationships
---@param conn_id integer
---@param schema string
---@param relation string
---@usage >lua
---   require('sqmeow.api.view').relationships(1, 'public', 'orders')
--- <
function M.relationships(conn_id, schema, relation)
  require('sqmeow.ui.relationships').open(conn_id, schema, relation)
end

---@class sqmeow.SchemaTable
---@field schema string|nil Empty or nil for schema-less adapters.
---@field relation string
---@field kind string|nil Node kind (`'table'`, `'view'`, `'materialized view'`, `'relation'`).
---@field columns table[]|nil Column nodes (nil in an internal catalog entry): `name`, `type_name`, `nullable`, `primary_key`, optional
--- `default`, and `generated` when the adapter identifies an identity or computed column.
---@field indexes table[]|nil `name`, `columns`, `unique`, `primary`, `partial`,
--- `collations` (per key column, empty when unknown).
---@field foreign_keys table[]|nil `name`, `columns`, `referenced`, `target`
--- (display name), plus the referenced table's `target_schema` and
--- `target_relation`. For manually built input, `target` alone can name the
--- table as `relation` or `schema.relation`.

---@class sqmeow.Schema
---@field conn_id integer
---@field connection string
---@field dialect string
---@field schema string Schema of the first table or the requested `relation`.
---@field relation string|nil Focal table of a neighborhood.
---@field hops integer|nil Neighborhood depth.
---@field tables sqmeow.SchemaTable[]

---@class sqmeow.SchemaOpts
---@field conn_id integer|nil Open connection id; defaults to the buffer's target.
---@field connection string|nil Open connection name when `conn_id` is omitted.
---@field schema string|nil Schema to read; defaults to the connection's default schema.
---@field relation string|nil Read only this table and its foreign-key neighbors.
---@field hops integer|nil Neighborhood depth when `relation` is set (default 1;
--- 0 reads only `relation`).
---@field include_views boolean|nil Include views alongside tables (default false).

--- Read table structures (columns, indexes, foreign keys) for a schema or
--- table neighborhood (`hops` foreign keys away).
---
--- Render the result with |sqmeow.api.export.mermaid()|. Not supported on
--- Redis, MongoDB, or unattached server connections.
---@tag sqmeow-schema
---@toc_entry Schema structure
---@param opts sqmeow.SchemaOpts|nil
---@param callback fun(schema: sqmeow.Schema|nil, err: string|nil)
---@return boolean started False when nothing was requested.
---@return string|nil err Reason the request could not start.
---@usage >lua
---   require('sqmeow.api.view').schema({ relation = 'orders', hops = 2 }, function(schema, err)
---     if not schema then
---       return vim.notify(err, vim.log.levels.ERROR)
---     end
---     require('sqmeow.api.export').mermaid(schema, { path = 'orders.mmd' })
---   end)
--- <
function M.schema(opts, callback)
  return require('sqmeow.core.schema').collect(opts, callback)
end

--- Open an interactive entity-relationship diagram (`gE` in the drawer).
---
--- Crow's foot notation read outward: `┼┼` one, `┼○` zero or one, `<○` zero
--- or more. In the diagram: `gd`/`gr` follow keys, `<CR>` refocuses, `<BS>`
--- goes back, `+`/`-` adjust hops, `za` toggles columns, `C` toggles keys only,
--- `O` toggles schema overview, and `x` copies Mermaid.
---
--- Options live under `ui.erd` in |sqmeow-config|; highlights use `SqmeowErd*`.
---@tag sqmeow-diagram
---@toc_entry Entity-relationship diagram
---@param opts sqmeow.SchemaOpts|nil `hops` defaults to `ui.erd.hops`.
---@return boolean started False when nothing was requested.
---@return string|nil err Reason the request could not start.
---@usage >lua
---   require('sqmeow.api.view').diagram({ relation = 'orders', hops = 2 })
--- <
function M.diagram(opts)
  return require('sqmeow.ui.erd').open(opts)
end

---@class sqmeow.FindOpts
---@field conn_id integer|nil Open connection id; defaults to the buffer's target.
---@field connection string|nil Open connection name when `conn_id` is omitted.
---@field schema string|nil Defaults to the connection's default schema.
---@field relation string|nil Limit the search to a relation and its foreign-key neighbors.
---@field hops integer|nil Neighborhood depth when `relation` is set (default 1).
---@field columns boolean|nil Start with all columns in the schema.

--- Find tables, views, or columns for a picker.
---
--- For fuzzy search, bind an adapter from the examples below to a key.
--- Use `<C-l>` to browse a relation's columns and `<BS>` (normal mode) or
--- `<M-h>` to return to relations. Confirming a column yanks its qualified
--- name. fzf-lua supports modifier shortcuts, Enter and Tab. Customize the
--- action keys with `keymaps.picker` (see |sqmeow-keymaps|).
---
--- For your own picker, pass a callback that receives a page or `(nil, err)`.
--- Each page has `title`, `items`, `actions`, and `preview(item, render)`.
--- Match on an item's `text` and display its `label` and `sub`. Each item
--- has a `kind` (`table`, `view`, `column`, or `template`). Relations and
--- columns also have a dialect-quoted `qualified` name.
--- Pass the original item to `page.actions.open_sql(item)` to run the
--- default action. Other actions include `grid_peek`, `open_erd`,
--- `open_structure`, `open_templates`, `yank_name`, and `refresh`.
--- The preview calls `render(lines, filetype)` and loads structure on demand.
--- Column navigation, refresh, and SQL templates send new pages to the same
--- callback. A template page has `simple = true` and only `open_sql`.
---
--- To update a picker in place, pass a second callback to `columns` or
--- `back`. It receives the replacement page, or `nil` to keep the current one.
---@tag sqmeow-find
---@toc_entry Object search
---@param opts sqmeow.FindOpts|nil
---@param callback sqmeow.PickerCallback Called with a page or an error after the request starts.
---@return boolean started False when nothing was requested.
---@return string|nil err Reason the request could not start.
---@usage >lua
---   require('sqmeow.pickers.telescope').find({ schema = 'public' })
---   require('sqmeow.pickers.fzf_lua').find({ columns = true })
---   require('sqmeow.pickers.snacks').find()
--- <
function M.find(opts, callback)
  return require('sqmeow.ui.picker').find(opts, callback)
end

--- Generate dialect-quoted SQL templates (`SELECT`, `SELECT` + FK `JOIN`s,
--- parameterized `INSERT`, PK-scoped `UPDATE`, PK-scoped `DELETE`) from real
--- table metadata.
--- Row-scoped writes require a unique primary key. Templates open in a
--- connection-bound scratch buffer unless the current SQL buffer is empty
--- and already bound to the same connection.
---
--- Pass `relation` to get its templates directly. If the schema has multiple
--- tables and no relation is specified, `page.actions.open_sql(item)` on the
--- first page sends the selected table's templates to the same callback.
--- On the template page, that action inserts the selected SQL.
--- Pages use the same format as |sqmeow-find|.
---@tag sqmeow-template
---@toc_entry SQL templates
---@param opts sqmeow.SchemaOpts|nil
---@param callback sqmeow.PickerCallback Called with a page or an error after the request starts.
---@return boolean started False when nothing was requested.
---@return string|nil err Reason the request could not start.
---@usage >lua
---   require('sqmeow.pickers.telescope').template({ relation = 'orders' })
---   require('sqmeow.pickers.fzf_lua').template()
---   require('sqmeow.pickers.snacks').template({ schema = 'public' })
--- <
function M.template(opts, callback)
  return require('sqmeow.ui.picker').template(opts, callback)
end

--- Open the result window (uses `'winfixbuf'` on Neovim 0.11+).
function M.open()
  require('sqmeow.ui.result').open()
end

--- Close the result window.
function M.close()
  require('sqmeow.ui.result').close()
end

--- Close the current temporary editor, returning to the buffer it replaced.
---@return boolean closed
function M.close_editor()
  return require('sqmeow.ui.editor').close()
end

--- Reopen a result from query history.
---@param call_id integer From the query log.
function M.reopen(call_id)
  local result = require('sqmeow.ui.result')
  if
    require('sqmeow.ui.edit').settle(function()
      M.reopen(call_id)
    end, result.summary_for(call_id) and call_id or nil)
  then
    return
  end
  local state = require('sqmeow.core.state')
  result.open()
  result.focus_tab_by_call(call_id)

  for _, summary in ipairs(state.calls) do
    if summary.call_id == call_id then
      summary = vim.deepcopy(summary)
      summary.tab_key = 'call:' .. call_id
      state.call = summary
      break
    end
  end

  -- Fetch the rows without rerunning the query.
  result.render(state.call)
end

--- Show an archived result the engine dropped, from the copy next to the log.
---@param entry table From the query log, with a saved result.
---@param opts { reuse_tab?: boolean }|nil Reuse the current tab when replacing its result.
---@return integer|nil call_id
---@return string|nil error
function M.restore(entry, opts)
  opts = opts or {}
  local state = require('sqmeow.core.state')
  local result = require('sqmeow.ui.result')
  local connection = entry.connection and state.connection_by_name(entry.connection)
  local conn_id = connection and connection.id or 0
  local reuse = opts.reuse_tab and result.current_tab() or nil

  result.open()
  local call_id, err = engine().request('restore', {
    path = entry.result,
    others = entry.results,
    conn_id = conn_id,
    dialect = entry.dialect,
  })
  if not call_id then
    notify(err or 'the saved result could not be read', vim.log.levels.ERROR)
    return nil, err
  end

  local key = reuse and reuse.key or ('call:' .. tostring(entry.call_id or entry.result))
  state.call = {
    call_id = call_id,
    conn_id = conn_id,
    state = 'executing',
    statement = entry.statement,
    -- Restoring an archived result does not create another history entry.
    history = false,
    connection = entry.connection,
    dialect = entry.dialect,
    ran_at = entry.at,
    tab_key = key,
    tab_title = reuse and reuse.title or nil,
  }
  result.render(state.call)
  return call_id
end

--- Create a scratchpad. `/` in the name makes folders.
---@param name string|nil Name with extension (`report.sql`, `reports/monthly.sql`). Given: created directly; missing: prompts.
---@param default string|nil Prefilled prompt when asking, such as a folder followed by `/`.
---@param store table|nil Internal file operations for the selected drawer section.
function M.scratchpad(name, default, store)
  require('sqmeow.rpc.events').ensure()
  store = store or require('sqmeow.ui.editor')

  -- ` :Sqmeow scratch <name>` passes the desired name directly.
  if name and vim.trim(name) ~= '' then
    local _, err = store.create(name)
    if err then
      return notify(err, vim.log.levels.ERROR)
    end
    require('sqmeow.ui.drawer').render()
    return
  end

  vim.ui.input({ prompt = 'New scratchpad: ', default = default }, function(input)
    if not input or vim.trim(input) == '' then
      return
    end
    local _, err = store.create(input)
    if err then
      return notify(err, vim.log.levels.ERROR)
    end
    require('sqmeow.ui.drawer').render()
  end)
end

--- Show the schema drawer.
---@return integer win
function M.open_drawer()
  require('sqmeow.rpc.events').ensure()
  local win = require('sqmeow.ui.drawer').open()
  resume()
  return win
end

--- Hide the schema drawer.
function M.close_drawer()
  require('sqmeow.ui.drawer').close()
end

--- Open the drawer and the result window.
function M.open_all()
  require('sqmeow.rpc.events').ensure()

  require('sqmeow.ui.drawer').open()
  require('sqmeow.ui.result').open()
  resume()
end

--- Show everything, or hide all when anything shows.
function M.toggle()
  local layout = require('sqmeow.ui.layout')
  if layout.anything_open() then
    require('sqmeow.ui.inspector').close()
    require('sqmeow.ui.relationships').close()
    require('sqmeow.ui.drawer').close()
    require('sqmeow.ui.result').close()
    return
  end
  M.open_all()
end

return M
