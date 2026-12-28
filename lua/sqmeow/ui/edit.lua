--- Changes staged against the result on screen, and the windows that make and approve them.

local M = {}

local utils = require('sqmeow.core.utils')

--- Staged edits by call id: `updates[row][column]`, `deletes[row]`, `inserts[column]`, and `history`.
local stores = {}

--- The float being typed in, or the review, whichever is open.
local popup = nil
local popup_call_id = nil

local function active_id()
  local call = require('sqmeow.core.state').call
  return call and call.call_id or 0
end

local function bucket(call_id, create)
  call_id = call_id or active_id()
  local store = stores[call_id]
  if not store and create ~= false then
    store = { updates = {}, deletes = {}, inserts = {}, history = {} }
    stores[call_id] = store
  end
  return store
end

local function close()
  local closing = popup
  popup = nil
  popup_call_id = nil
  if closing then
    closing:unmount()
  end
end

local function remember(store, undo)
  table.insert(store.history, undo)
end

local function redraw()
  require('sqmeow.ui.result').redraw()
end

--- Forget staged edits of results the engine no longer holds.
function M.forget()
  stores = {}
  close()
end

--- How many changes are staged.
---@param call_id integer|nil Defaults to the active result.
---@return integer
function M.count(call_id)
  local store = bucket(call_id, false)
  if not store then
    return 0
  end
  local total = #store.inserts
  for _, cells in pairs(store.updates) do
    total = total + vim.tbl_count(cells)
  end
  return total + vim.tbl_count(store.deletes)
end

--- Ask what to do with staged changes before something would drop them.
---@param continue fun() Runs once they are discarded.
---@param call_id integer|nil Defaults to the active result.
---@return boolean asked False when nothing is staged, so the caller goes ahead now.
function M.settle(continue, call_id)
  local id = call_id or active_id()
  local staged = M.count(id)
  if staged == 0 then
    return false
  end
  vim.ui.select({ 'Discard them', 'Review them', 'Cancel' }, {
    prompt = ('%d staged change%s would be lost'):format(staged, staged == 1 and '' or 's'),
  }, function(choice)
    if choice == 'Discard them' then
      M.reset(id)
      require('sqmeow.ui.result').redraw()
      continue()
    elseif choice == 'Review them' then
      -- Review the result that owns the staged changes, not whichever is active.
      local result = require('sqmeow.ui.result')
      if result.focus_tab_by_call(id) or id == active_id() then
        M.review()
      end
    end
  end)
  return true
end

--- Forget staged changes for one result, or all when no id is given.
---@param call_id integer|nil Defaults to the active result.
---@return integer dropped How many there were.
function M.reset(call_id)
  if call_id == nil then
    call_id = active_id()
  end
  local dropped = M.count(call_id)
  stores[call_id] = nil
  if popup_call_id == call_id or popup_call_id == nil then
    close()
  end
  return dropped
end

--- The staged value of a cell, if it has one.
---@param row integer Zero-based row of the result.
---@param column integer Zero-based column.
---@param call_id integer|nil Defaults to the active result.
---@return any value A string, or `vim.NIL`.
---@return boolean staged
function M.staged(row, column, call_id)
  local store = bucket(call_id, false)
  local cells = store and store.updates[row]
  if cells and cells[column] ~= nil then
    return cells[column], true
  end
  return nil, false
end

--- Whether a row has a staged cell.
---@param row integer
---@param call_id integer|nil Defaults to the active result.
---@return boolean
function M.changed(row, call_id)
  local store = bucket(call_id, false)
  return store ~= nil and store.updates[row] ~= nil and next(store.updates[row]) ~= nil
end

--- Whether a row is staged for deletion.
---@param row integer
---@param call_id integer|nil Defaults to the active result.
---@return boolean
function M.deleted(row, call_id)
  local store = bucket(call_id, false)
  return store ~= nil and store.deletes[row] == true
end

--- The rows staged to be added, each `[column] = value` with zero-based columns.
---@param call_id integer|nil Defaults to the active result.
---@return table[]
function M.inserts(call_id)
  local store = bucket(call_id, false)
  return store and store.inserts or {}
end

--- Stage a new value for a cell of a row the result holds, or of a new row.
---@param target { row: integer|nil, insert: integer|nil } Which row: `row` in the result, or the `insert`th new one.
---@param column integer Zero-based.
---@param value any A string, or `vim.NIL` for `NULL`.
---@param call_id integer|nil Defaults to the active result.
function M.set(target, column, value, call_id)
  local store = bucket(call_id, true)
  local cells
  if target.insert then
    cells = store.inserts[target.insert]
  else
    store.updates[target.row] = store.updates[target.row] or {}
    cells = store.updates[target.row]
  end
  if not cells then
    return
  end

  local previous = cells[column]
  cells[column] = value
  remember(store, function()
    cells[column] = previous
    if target.row and vim.tbl_isempty(cells) then
      store.updates[target.row] = nil
    end
  end)
  redraw()
end

--- Stage a new row.
---@param values table|nil `[column] = value` to start it with.
---@param call_id integer|nil Defaults to the active result.
function M.add_row(values, call_id)
  local store = bucket(call_id, true)
  table.insert(store.inserts, values or {})
  local added = #store.inserts
  remember(store, function()
    table.remove(store.inserts, added)
  end)
  redraw()
end

--- Stage rows for deletion, or take them back out when every one of them already was.
---@param targets { row: integer|nil, insert: integer|nil }[]
---@param call_id integer|nil Defaults to the active result.
function M.toggle_delete(targets, call_id)
  local store = bucket(call_id, true)
  local rows, added = {}, {}
  for _, target in ipairs(targets) do
    if target.insert then
      table.insert(added, target.insert)
    elseif target.row then
      table.insert(rows, target.row)
    end
  end

  local keep = #rows > 0 and vim.iter(rows):all(function(row)
    return store.deletes[row]
  end)
  local before = {}
  for _, row in ipairs(rows) do
    -- Store `false` to remember that the row was not deleted.
    before[row] = store.deletes[row] or false
    store.deletes[row] = (not keep) or nil
  end

  -- Remove higher indices first to keep lower indices stable.
  table.sort(added, function(a, b)
    return a > b
  end)
  local removed = {}
  for _, index in ipairs(added) do
    table.insert(removed, { index = index, row = table.remove(store.inserts, index) })
  end

  remember(store, function()
    for row, was in pairs(before) do
      store.deletes[row] = was or nil
    end
    for position = #removed, 1, -1 do
      table.insert(store.inserts, removed[position].index, removed[position].row)
    end
  end)
  redraw()
end

--- Undo the most recent change.
---@param call_id integer|nil Defaults to the active result.
---@return boolean undone
function M.undo(call_id)
  local store = bucket(call_id, false)
  local undo = store and table.remove(store.history)
  if not undo then
    return false
  end
  undo()
  redraw()
  return true
end

--- The staged changes, shaped the way the engine's `plan` reads them.
---@param call_id integer|nil Defaults to the active result.
---@return table
function M.changes(call_id)
  local store = bucket(call_id, false) or { updates = {}, deletes = {}, inserts = {} }
  local function cells(values)
    local list = {}
    for column, value in pairs(values) do
      if type(value) == 'table' then
        table.insert(list, { column = column, sql = value.sql })
      else
        -- A `NULL` is sent as no value at all, which the engine reads as `NULL`.
        table.insert(list, { column = column, value = value ~= vim.NIL and value or nil })
      end
    end
    table.sort(list, function(a, b)
      return a.column < b.column
    end)
    return list
  end

  local planned = { updates = {}, deletes = {}, inserts = {} }
  for row, values in pairs(store.updates) do
    table.insert(planned.updates, { row = row, cells = cells(values) })
  end
  table.sort(planned.updates, function(a, b)
    return a.row < b.row
  end)
  for row in pairs(store.deletes) do
    table.insert(planned.deletes, row)
  end
  table.sort(planned.deletes)
  for _, values in ipairs(store.inserts) do
    table.insert(planned.inserts, cells(values))
  end
  return planned
end

-- -- windows ---------------------------------------------------------------------------------

--- What a cell holds now.
---@param call sqmeow.CallSummary
---@param target { row: integer|nil, insert: integer|nil }
---@param column integer
---@return string|nil text Nil for `NULL`.
local function current_text(call, target, column)
  local value, staged
  if target.insert then
    local store = bucket(call.call_id, false)
    value = ((store and store.inserts[target.insert]) or {})[column]
    staged = value ~= nil
  else
    value, staged = M.staged(target.row, column, call.call_id)
  end
  if staged then
    if type(value) == 'table' then
      return value.sql
    end
    return value ~= vim.NIL and value or nil
  end
  if target.insert then
    return ''
  end

  -- Edit the original value, including line breaks.
  local row =
    require('sqmeow.rpc.client').request('row', { call_id = call.call_id, row = target.row })
  local cell = row and row[column + 1]
  if not cell or cell.is_null then
    return nil
  end
  return cell.value
end

--- How big the cell editor has to be to show every line whole.
---@param lines string[]
---@return { width: integer, height: integer }
local function editor_size(lines)
  local width = 40
  for _, line in ipairs(lines) do
    width = math.max(width, vim.api.nvim_strwidth(line) + 2)
  end
  width = math.min(width, math.max(math.floor(vim.o.columns * 0.8), 1))

  local rows = 0
  for _, line in ipairs(lines) do
    rows = rows + math.max(math.ceil(vim.api.nvim_strwidth(line) / width), 1)
  end
  return {
    width = width,
    height = math.min(math.max(rows, 1), math.max(math.floor(vim.o.lines * 0.5), 1)),
  }
end

--- The cell editor's keys, by mode.
local FOOTER = {
  insert = ' <C-s> save   <Esc> normal   <C-c> cancel ',
  normal = ' <CR> save   q cancel ',
}

--- Open a float to change one cell.
---@param target { row: integer|nil, insert: integer|nil, column: integer, name: string }
---@param sql boolean|nil Take a SQL expression, such as `now()`, rather than a value.
function M.edit_cell(target, sql)
  local call = require('sqmeow.core.state').call
  local described = call and call.columns and call.columns[target.column + 1]
  if not (call and described and described.editable) then
    return utils.notify(('`%s` cannot be edited'):format(target.name), vim.log.levels.WARN)
  end

  local nui, err = utils.nui({ 'popup' }, 'the cell editor')
  if not nui then
    return utils.notify(err, vim.log.levels.ERROR)
  end

  local text = current_text(call, target, target.column)
  if sql then
    local staged = target.row and select(2, M.staged(target.row, target.column))
    local value = staged and M.staged(target.row, target.column)
    text = type(value) == 'table' and value.sql or ''
  end
  local lines = vim.split(text or '', '\n', { plain = true })

  close()
  popup_call_id = call.call_id
  popup = nui.Popup({
    enter = true,
    focusable = true,
    relative = 'cursor',
    position = { row = 1, col = 0 },
    size = editor_size(lines),
    zindex = 60,
    border = {
      style = require('sqmeow.config').border(),
      text = {
        top = (' %s%s%s '):format(
          target.name,
          (described.type_name or '') ~= '' and ' · ' .. described.type_name or '',
          sql and ' (SQL expression)' or text == nil and ' (NULL)' or ''
        ),
        bottom = FOOTER.insert,
        bottom_align = 'center',
      },
    },
    buf_options = {
      buftype = 'nofile',
      bufhidden = 'wipe',
      swapfile = false,
      filetype = sql and 'sql' or described.class == 'json' and 'json' or '',
    },
    win_options = { wrap = true, number = false, relativenumber = false },
  })
  popup:mount()
  vim.api.nvim_buf_set_lines(popup.bufnr, 0, -1, false, lines)
  vim.api.nvim_win_set_cursor(popup.winid, { #lines, #lines[#lines] })
  vim.cmd.startinsert({ bang = true })

  local bufnr = popup.bufnr
  local function save()
    local value = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), '\n')
    vim.cmd.stopinsert()
    close()
    if sql then
      if vim.trim(value) ~= '' then
        M.set(target, target.column, { sql = value }, call.call_id)
      end
      return
    end
    M.set(target, target.column, value, call.call_id)
  end

  popup:map('n', '<CR>', save, { nowait = true })
  -- One mode per call: nui passes the mode straight to `nvim_buf_set_keymap`, which takes one.
  popup:map('n', '<C-s>', save, { nowait = true })
  popup:map('i', '<C-s>', save, { nowait = true })
  popup:map('n', 'q', close, { nowait = true })
  popup:map('n', '<Esc>', close, { nowait = true })
  popup:map('i', '<C-c>', function()
    vim.cmd.stopinsert()
    close()
  end, { nowait = true })
  popup:on('BufLeave', close, { once = true })

  -- The footer names the keys of the mode being typed in.
  local shown = popup
  local function footer(keys)
    if popup == shown then
      shown.border:set_text('bottom', keys, 'center')
    end
  end
  popup:on('InsertEnter', function()
    footer(FOOTER.insert)
  end)
  popup:on('InsertLeave', function()
    footer(FOOTER.normal)
  end)

  -- Grown and shrunk with what is typed.
  local editor = popup
  popup:on({ 'TextChanged', 'TextChangedI' }, function()
    if popup ~= editor or not vim.api.nvim_win_is_valid(editor.winid) then
      return
    end
    local size = editor_size(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))
    editor:update_layout({ size = size })
    -- A window that was too short scrolled to follow the cursor, and one that now fits it all
    -- should show it from the top.
    vim.api.nvim_win_call(editor.winid, function()
      if vim.fn.line('$') <= size.height then
        vim.fn.winrestview({ topline = 1 })
      end
    end)
  end)
end

--- The filetype planned statements are shown with.
local function filetype(call)
  local connection = require('sqmeow.core.state').connections[call.conn_id]
  local ft = require('sqmeow.core.dialects').filetype(connection and connection.dialect)
  return ft ~= 'redis' and ft or ''
end

--- The result whose changes are being applied, while they are.
---@type integer|nil
local applying = nil

--- The call id of the result whose changes are being applied, if any.
---@return integer|nil
function M.applying()
  return applying
end

--- Ask the engine to run approved statements, which a cancel of `call_id` stops.
---@param call { conn_id: integer, call_id: integer }
---@param statements string[]
function M.apply(call, statements)
  local _, err = require('sqmeow.rpc.client').request(
    'apply',
    { conn_id = call.conn_id, call_id = call.call_id, statements = statements }
  )
  if err then
    return utils.notify(err, vim.log.levels.ERROR)
  end
  applying = call.call_id
  redraw()
end

--- What happened to applied statements.
---@param payload { conn_id: integer, statements: integer, error: string|nil }
function M.on_applied(payload)
  local applied_id = applying
  applying = nil
  if payload.error then
    redraw()
    return utils.notify(payload.error, vim.log.levels.ERROR)
  end

  if applied_id then
    M.reset(applied_id)
  end
  utils.notify(
    ('applied %d statement%s'):format(payload.statements, payload.statements == 1 and '' or 's')
  )

  local call = require('sqmeow.core.state').call
  if
    call
    and call.conn_id == payload.conn_id
    and (not applied_id or call.call_id == applied_id)
  then
    require('sqmeow.ui.result').rerun(nil, true)
  end
end

--- Show the statements the staged changes plan into, and apply them on `<C-s>`.
function M.review()
  local call = require('sqmeow.core.state').call
  if M.count() == 0 then
    return utils.notify('there are no changes to review')
  end
  if not (call and call.call_id) then
    return
  end

  local statements, err =
    require('sqmeow.rpc.client').request('plan', { call_id = call.call_id, changes = M.changes() })
  if not statements then
    return utils.notify(err or 'the changes could not be planned', vim.log.levels.ERROR)
  end

  local nui, nui_err = utils.nui({ 'popup' }, 'the review')
  if not nui then
    return utils.notify(nui_err, vim.log.levels.ERROR)
  end

  local lines = {}
  for _, statement in ipairs(statements) do
    vim.list_extend(lines, vim.split(statement .. (filetype(call) == 'sql' and ';' or ''), '\n'))
  end

  close()
  popup_call_id = call.call_id
  local opened, open_err = require('sqmeow.ui.popup').open({
    title = (' Review %d change%s '):format(M.count(), M.count() == 1 and '' or 's'),
    bottom = ' <C-s> apply   q back ',
    lines = lines,
    width = math.floor(vim.o.columns * 0.7),
    height = math.max(math.min(#lines, math.floor(vim.o.lines * 0.6)), 1),
    filetype = filetype(call),
    zindex = 60,
    on_close = close,
    extra_maps = {
      {
        mode = 'n',
        lhs = '<C-s>',
        handler = function()
          close()
          M.apply(call, statements)
        end,
      },
    },
  })
  if not opened then
    return utils.notify(open_err or 'could not open the popup', vim.log.levels.ERROR)
  end
  popup = opened
  popup_call_id = call.call_id
end

return M
