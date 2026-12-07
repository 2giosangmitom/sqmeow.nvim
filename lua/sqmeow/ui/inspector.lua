--- Read-only cell inspector with optional database formatting for JSON and XML.

local M = {}

local rpc = require('sqmeow.rpc.client')
local utils = require('sqmeow.core.utils')

local popup = nil
local current = nil

local JSON_TYPES = {
  JSON = true,
  JSONB = true,
  JSON_OBJECT = true,
  JSON_ARRAY = true,
}

---@param raw string|nil
---@return string
local function normalize_type(raw)
  if type(raw) ~= 'string' then
    return ''
  end
  local name = vim.trim(raw)
  local paren = name:find('(', 1, true)
  if paren then
    name = vim.trim(name:sub(1, paren - 1))
  end
  while name:sub(-2) == '[]' do
    name = vim.trim(name:sub(1, -3))
  end
  return name:upper()
end

---@param raw string|nil
---@return 'json'|'xml'|nil
local function kind_from_type(raw)
  local norm = normalize_type(raw)
  if norm == 'XML' or norm == 'XMLTYPE' or norm:sub(-8) == '.XMLTYPE' then
    return 'xml'
  end
  if JSON_TYPES[norm] then
    return 'json'
  end
end

---@param column table
---@return 'json'|'xml'|nil
function M.detect_kind(column)
  if type(column) ~= 'table' then
    return nil
  end
  local kind = kind_from_type(column.declared_type) or kind_from_type(column.type_name)
  if kind then
    return kind
  end
  if column.class == 'json' then
    return 'json'
  end
end

local function display_lines(text)
  local display = text:gsub('\r\n', '\n'):gsub('%z', '^@')
  return vim.split(display, '\n', { plain = true })
end

local function popup_size(lines)
  return {
    width = math.floor(vim.o.columns * 0.8),
    height = math.max(math.min(#lines, math.floor(vim.o.lines * 0.8)), 1),
  }
end

local function yank(text, label)
  vim.fn.setreg('"', text)
  pcall(vim.fn.setreg, '+', text)
  utils.notify('yanked ' .. label)
end

M.actions = {}

function M.actions.yank()
  if current then
    yank(current.formatted or current.original, current.label)
  end
end

function M.actions.yank_minified()
  if current then
    yank(current.compact or current.original, current.label)
  end
end

function M.actions.help()
  require('sqmeow.ui.help').open('inspector')
end

function M.actions.close()
  M.close()
end

--- The original stays visible if formatting is unsupported or fails.
function M.on_formatted(payload)
  if
    not (
      current
      and current.request_id
      and current.request_id == payload.request_id
      and popup
      and utils.shows(popup.winid, popup.bufnr)
    )
  then
    return
  end

  current.request_id = nil
  current.compact = payload.compact
  if type(payload.formatted) == 'string' and payload.formatted ~= current.original then
    current.formatted = payload.formatted
    local lines = display_lines(payload.formatted)
    require('sqmeow.ui.buffer').set_lines(popup.bufnr, lines)
    popup:update_layout({ size = popup_size(lines) })
  end
end

--- Open the inspector before requesting any formatting.
---@param column table
---@param opts? { row: integer|nil, call_id: integer|nil }
---@return boolean opened
function M.open_cell(column, opts)
  if type(column) ~= 'table' then
    return false
  end
  local col_name = column.name or 'cell'
  local type_label = column.declared_type or column.type_name or 'unknown'
  local is_null = column.is_null or column.value == nil or column.value == vim.NIL
  local kind = not is_null and M.detect_kind(column) or nil
  local original = is_null and 'NULL' or tostring(column.value)
  local lines = display_lines(original)
  local size = popup_size(lines)
  local row_suffix = (opts and opts.row ~= nil) and (' · row ' .. tostring(opts.row + 1)) or ''

  M.close()
  local opened, open_err = require('sqmeow.ui.popup').open({
    title = (' %s%s (%s) '):format(col_name, row_suffix, type_label),
    lines = lines,
    width = size.width,
    height = size.height,
    filetype = kind,
    wrap = false,
    close_maps = false,
    on_close = M.close,
  })
  if not opened then
    utils.notify(open_err or 'could not open the inspector', vim.log.levels.ERROR)
    return false
  end

  if kind then
    pcall(vim.treesitter.start, opened.bufnr, kind)
    if opened.winid and vim.api.nvim_win_is_valid(opened.winid) then
      vim.wo[opened.winid].foldenable = true
      vim.wo[opened.winid].foldlevel = 99
      vim.wo[opened.winid].foldmethod = 'indent'
    end
  end

  popup = opened
  current = { original = original, label = col_name }
  require('sqmeow.keymap').apply('inspector', opened.bufnr, M.actions)
  if kind and opts and opts.call_id then
    require('sqmeow.rpc.events').ensure()
    local inspected = current
    inspected.request_id = rpc.format_cell(opts.call_id, kind, original)
  end
  return true
end

--- Fetch the full row and inspect one cell by zero-based row and column index.
---@param row integer
---@param column_index integer
---@return boolean opened
function M.open(row, column_index)
  local call = require('sqmeow.core.state').call
  if not (call and call.call_id) then
    return false
  end

  local columns, err = rpc.request('row', { call_id = call.call_id, row = row })
  if not columns then
    utils.notify(err or 'that row is not there', vim.log.levels.WARN)
    return false
  end

  local column = columns[column_index + 1]
  if not column then
    return false
  end

  local described = call.columns and call.columns[column_index + 1]
  if described then
    column.class = column.class or described.class
    column.type_name = column.type_name or described.type_name
  end

  return M.open_cell(column, { row = row, call_id = call.call_id })
end

function M.close()
  local closing = popup
  popup = nil
  current = nil
  if closing then
    closing:unmount()
  end
end

return M
