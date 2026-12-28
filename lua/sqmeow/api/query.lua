-- Require this module directly.

local M = {}

local notify = require('sqmeow.core.utils').notify

local function engine()
  require('sqmeow.rpc.events').ensure()
  return require('sqmeow.rpc.client')
end

local function turn_page(to)
  local state = require('sqmeow.core.state')
  local result = require('sqmeow.ui.result')

  local call = state.call
  if not (call and call.call_id) then
    return notify('there is no result to page', vim.log.levels.WARN)
  end

  local size = math.max(require('sqmeow.config').get().ui.result.page_size, 1)
  result.show_page(to(result.offset(), size, call.view_rows or call.rows or 0))
end

--- Run statements and open the result window. The engine reports completion
--- by event. If you omit `opts.conn_id`, resolve `opts.source_buf` (or the
--- current buffer) with |sqmeow.api.connection.target()|. Staged edits or
--- destructive SQL can prompt before submission.
---@param sql string One or more statements in the connection's dialect.
---@param opts table|nil `conn_id` picks a connection; `source_buf` picks the
--- buffer for binding lookup; `line` picks a statement by zero-based line.
--- `where`/`order_by` wrap one query; `history = false` skips logging and archiving;
--- `confirmed = true` skips the destructive prompt; `parameters` maps names to
--- raw input strings, skipping prompts.
---@return integer|nil call_id Accepted run id; nil when rejected or waiting input.
---@return string|nil error Reason, or what is being waited on.
function M.execute(sql, opts)
  opts = opts or {}
  local state = require('sqmeow.core.state')
  local connection, reason
  if opts.conn_id then
    connection = state.connections[opts.conn_id]
    reason = 'the connection this result came from is not open'
  else
    connection, reason = require('sqmeow.api.connection').target(opts.source_buf)
  end

  if not connection then
    reason = reason or 'connect to a database first'
    notify(reason, vim.log.levels.ERROR)
    return nil, reason
  end
  if sql:match('^%s*$') then
    return nil, 'there is nothing to run'
  end

  local source_buf = opts.source_buf
      and vim.api.nvim_buf_is_valid(opts.source_buf)
      and opts.source_buf
    or nil
  local tab_key = opts.tab_key
  local tab_title = opts.tab_title
  if not tab_key then
    if source_buf then
      tab_key = vim.b[source_buf].sqmeow_result_tab_key or ('query:' .. source_buf)
    else
      tab_key = 'query'
    end
  end
  if not tab_title then
    if source_buf then
      local name = vim.api.nvim_buf_get_name(source_buf)
      local preview = name:match('%[Preview:%s*([^%]]+)%]')
      tab_title = vim.b[source_buf].sqmeow_result_tab_title
        or (preview and vim.trim(preview))
        or (name ~= '' and vim.fn.fnamemodify(name, ':t') or '')
    end
    if not tab_title or tab_title == '' then
      tab_title = 'Query · ' .. connection.name
    end
  end
  local result = require('sqmeow.ui.result')
  local destination_id = result.call_id_for_key(tab_key)
  -- Selections still use parameter declarations from their scratchpad header.
  local parameter_source = opts.parameter_source
  if not parameter_source and source_buf then
    parameter_source = table.concat(vim.api.nvim_buf_get_lines(source_buf, 0, -1, false), '\n')
  end
  -- Skip the parameter RPC for plain queries. `::` casts and `://` URLs
  -- are not parameters. The engine parses dialect tokens and binds values.
  local probe = sql:gsub('::', ''):gsub('://', '')
  if opts.parameters == nil and (probe:find(':', 1, true) or sql:find('@param', 1, true)) then
    local definitions, err = engine().request('query_parameters', {
      conn_id = connection.id,
      sql = sql,
      line = opts.line,
      parameter_source = parameter_source,
    })
    if not definitions then
      notify(err or 'could not discover query parameters', vim.log.levels.ERROR)
      return nil, err
    end
    if #definitions > 0 then
      local pending = vim.tbl_extend('force', opts, {
        conn_id = connection.id,
        parameter_source = parameter_source,
      })
      local parameters = {}
      local function prompt(index)
        local definition = definitions[index]
        if not definition then
          pending.parameters = parameters
          M.execute(sql, pending)
          return
        end
        if parameters[definition.name] ~= nil then
          prompt(index + 1)
          return
        end
        vim.ui.input({
          prompt = definition.kind == 'auto' and (definition.name .. ': ')
            or ('%s (%s): '):format(definition.name, definition.kind),
          default = definition.default or '',
        }, function(value)
          if value == nil then
            return
          end
          parameters[definition.name] = value
          prompt(index + 1)
        end)
      end
      prompt(1)
      return nil, 'waiting for parameter values'
    end
  end
  -- Settle staged edits before replacing the destination result.
  if
    require('sqmeow.ui.edit').settle(function()
      M.execute(sql, opts)
    end, destination_id)
  then
    return nil, 'waiting for a decision about the staged changes'
  end

  if not opts.confirmed and require('sqmeow.config').get().query.confirm_destructive then
    local dangers, inspect_err = engine().request('inspect', {
      conn_id = connection.id,
      sql = sql,
      line = opts.line,
    })
    if dangers == nil and inspect_err ~= nil then
      notify(inspect_err, vim.log.levels.ERROR)
      return nil, inspect_err
    end
    if type(dangers) == 'table' and #dangers > 0 then
      vim.ui.select({ 'Run it', 'Cancel' }, {
        prompt = ('%s, on %s. Run it?'):format(table.concat(dangers, '; '), connection.name),
      }, function(choice)
        if choice == 'Run it' then
          local confirmed = { conn_id = connection.id, confirmed = true }
          M.execute(sql, vim.tbl_extend('force', opts, confirmed))
        end
      end)
      return nil, 'waiting for confirmation'
    end
  end

  result.open()

  -- Archive rows only if this query is logged and history persistence is on.
  local recorded = opts.history ~= false
  local archive = recorded
      and require('sqmeow.config').get().query.persist_history
      and require('sqmeow.server.history').result_path()
    or nil

  local call_id, err = engine().request('execute', {
    conn_id = connection.id,
    sql = sql,
    line = opts.line,
    archive = archive,
    where = opts.where,
    order_by = opts.order_by,
    columns = opts.columns,
    inserted = opts.inserted,
    parameters = opts.parameters,
    parameter_source = parameter_source,
  })
  if not call_id then
    notify(err or 'the query was refused', vim.log.levels.ERROR)
    return nil, err
  end

  -- Keep the original SQL for result display and history.
  state.call = {
    call_id = call_id,
    conn_id = connection.id,
    state = 'executing',
    statement = sql,
    history = recorded,
    archive = archive,
    tab_key = tab_key,
    tab_title = tab_title,
  }
  result.render(state.call)
  return call_id
end

--- Run the whole current buffer.
---@return integer|nil call_id
---@return string|nil error See |sqmeow.api.query.execute()|, including deferred prompts.
function M.execute_buffer()
  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  return M.execute(table.concat(lines, '\n'), { source_buf = vim.api.nvim_get_current_buf() })
end

--- Run the statement under the cursor.
---@return integer|nil call_id
---@return string|nil error See |sqmeow.api.query.execute()|, including deferred prompts.
function M.execute_statement()
  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  return M.execute(table.concat(lines, '\n'), {
    line = vim.api.nvim_win_get_cursor(0)[1] - 1,
    source_buf = vim.api.nvim_get_current_buf(),
  })
end

--- Run the most recent visual selection.
---@return integer|nil call_id
---@return string|nil error
function M.execute_selection()
  local buf = vim.api.nvim_get_current_buf()
  local mode = vim.fn.mode()
  local active = mode == 'v' or mode == 'V' or mode == '\22'
  local first = vim.fn.getpos(active and 'v' or "'<")
  local last = vim.fn.getpos(active and '.' or "'>")
  if first[2] == 0 or last[2] == 0 then
    return nil, 'there is no visual selection to run'
  end
  -- Use Neovim's selection rules for blocks, reversed ranges, exclusive ends,
  -- tabs, and multibyte characters.
  local lines = vim.fn.getregion(first, last, {
    type = active and mode or vim.fn.visualmode(),
    exclusive = vim.o.selection == 'exclusive',
  })
  if active then
    vim.cmd('normal! \27')
  end
  return M.execute(table.concat(lines, '\n'), { source_buf = buf })
end

--- Run a one-based, inclusive line range from the current buffer.
---@param first integer First line, counted from one.
---@param last integer Last line, inclusive.
---@return integer|nil call_id
---@return string|nil error
function M.execute_range(first, last)
  local buf = vim.api.nvim_get_current_buf()
  local lines = vim.api.nvim_buf_get_lines(buf, first - 1, last, true)
  return M.execute(table.concat(lines, '\n'), { source_buf = buf })
end

--- Cancel the edit apply, latest pending plan, or current query.
--- Returns true once cancellation is requested. The database may finish
--- work that it has already received.
---@return boolean stopped Whether the engine accepted cancellation.
function M.cancel()
  local state = require('sqmeow.core.state')
  -- Changes being applied or an in-flight silent EXPLAIN are stopped by their own call ids.
  local call_id = require('sqmeow.ui.edit').applying()
    or require('sqmeow.ui.explain').active_call_id()
  if not call_id then
    if not state.call or state.call.state ~= 'executing' then
      return false
    end
    call_id = state.call.call_id
  end

  local stopped = engine().request('cancel', { call_id = call_id })
  return stopped == true
end

--- Show the next page of the current result.
function M.next_page()
  turn_page(function(offset, size)
    return offset + size
  end)
end

--- Show the previous page of the current result.
function M.prev_page()
  turn_page(function(offset, size)
    return offset - size
  end)
end

--- Show the first page of the current result.
function M.first_page()
  turn_page(function()
    return 0
  end)
end

--- Show the last page of the current result.
function M.last_page()
  turn_page(function(_, size, rows)
    return math.max(math.ceil(rows / size) - 1, 0) * size
  end)
end

--- Show the next statement's result from a multi-statement run.
function M.next_result()
  require('sqmeow.ui.result').actions.next_result()
end

--- Show the previous statement's result from a multi-statement run.
function M.prev_result()
  require('sqmeow.ui.result').actions.prev_result()
end

--- Open the estimated or analyzed execution plan for a statement without
--- replacing results or writing to history.
---
--- Set `analyze = true` for runtime statistics (may execute writes). Supported
--- on PostgreSQL, CockroachDB, MySQL, MariaDB, SQLite, DuckDB, SQL Server,
--- Oracle, ClickHouse, MongoDB, SurrealDB, and Redis Search (`FT.SEARCH` /
--- `FT.AGGREGATE` predicates without `PARAMS`). SQL Server, Oracle, SQLite,
--- ClickHouse, and Redis Search return estimates only.
---@param sql string Statement or buffer text to explain.
---@param opts table|nil `conn_id`, `source_buf`, `line` (zero-based), `analyze`.
---@return integer|nil call_id
---@return string|nil error
function M.explain(sql, opts)
  opts = opts or {}
  local state = require('sqmeow.core.state')
  local connection, reason
  if opts.conn_id then
    connection = state.connections[opts.conn_id]
    reason = 'the connection this result came from is not open'
  else
    connection, reason = require('sqmeow.api.connection').target(opts.source_buf)
  end

  if not connection then
    reason = reason or 'connect to a database first'
    notify(reason, vim.log.levels.ERROR)
    return nil, reason
  end

  return require('sqmeow.ui.explain').run(
    connection,
    sql,
    { analyze = opts.analyze, line = opts.line }
  )
end

--- Explain the statement under the cursor in the current buffer.
---@param opts table|nil Forwarded to |sqmeow.api.query.explain()|.
---@return integer|nil call_id
---@return string|nil error
function M.explain_statement(opts)
  local buf = vim.api.nvim_get_current_buf()
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local merged = vim.tbl_extend('force', opts or {}, {
    line = vim.api.nvim_win_get_cursor(0)[1] - 1,
    source_buf = buf,
  })
  return M.explain(table.concat(lines, '\n'), merged)
end

--- Explain the current or most recent visual selection.
---@param opts table|nil Forwarded to |sqmeow.api.query.explain()|.
---@return integer|nil call_id
---@return string|nil error
function M.explain_selection(opts)
  local buf = vim.api.nvim_get_current_buf()
  local mode = vim.fn.mode()
  local active = mode == 'v' or mode == 'V' or mode == '\22'
  local first = vim.fn.getpos(active and 'v' or "'<")
  local last = vim.fn.getpos(active and '.' or "'>")
  if first[2] == 0 or last[2] == 0 then
    return nil, 'there is no visual selection to explain'
  end
  local lines = vim.fn.getregion(first, last, {
    type = active and mode or vim.fn.visualmode(),
    exclusive = vim.o.selection == 'exclusive',
  })
  if active then
    vim.cmd('normal! \27')
  end
  local merged = vim.tbl_extend('force', opts or {}, { source_buf = buf })
  return M.explain(table.concat(lines, '\n'), merged)
end

--- Explain a one-based, inclusive line range from the current buffer.
---@param first integer First line, counted from one.
---@param last integer Last line, inclusive.
---@param opts table|nil Forwarded to |sqmeow.api.query.explain()|.
---@return integer|nil call_id
---@return string|nil error
function M.explain_range(first, last, opts)
  local buf = vim.api.nvim_get_current_buf()
  local lines = vim.api.nvim_buf_get_lines(buf, first - 1, last, true)
  local merged = vim.tbl_extend('force', opts or {}, { source_buf = buf })
  return M.explain(table.concat(lines, '\n'), merged)
end

return M
