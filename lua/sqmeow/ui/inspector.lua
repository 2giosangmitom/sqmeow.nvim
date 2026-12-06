--- Read-only cell inspector for built-in JSON and XML database types.

local M = {}

local utils = require('sqmeow.core.utils')

local popup = nil
local current_formatted = nil
local current_minified = nil
local current_label = nil

--- Normalize a database type name for matching.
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

--- Classify a single normalized database type name.
---@param raw string|nil
---@return 'json'|'xml'|nil
local function kind_from_type(raw)
  local norm = normalize_type(raw)
  if norm == '' then
    return nil
  end
  if norm == 'XML' or norm == 'XMLTYPE' or norm:sub(-8) == '.XMLTYPE' then
    return 'xml'
  end
  if norm == 'JSON' or norm == 'JSONB' or norm:find('JSON', 1, true) then
    return 'json'
  end
  return nil
end

--- Detect whether a column has a built-in JSON or XML database type.
---@param column table Column metadata (`declared_type`, `type_name`, `class`).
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
  return nil
end

--- Recursively pretty-print a decoded JSON value with 2-space indentation.
---@param val any
---@param indent integer
---@return string
local function render_json(val, indent)
  if val == nil or val == vim.NIL then
    return 'null'
  end
  local kind = type(val)
  if kind == 'boolean' or kind == 'number' then
    return tostring(val)
  end
  if kind == 'string' then
    return vim.json.encode(val)
  end
  if kind == 'table' then
    if val == vim.empty_dict() then
      return '{}'
    end
    local pad = ('  '):rep(indent + 1)
    local close_pad = ('  '):rep(indent)
    if vim.islist(val) then
      if #val == 0 then
        return '[]'
      end
      local items = {}
      for _, item in ipairs(val) do
        table.insert(items, pad .. render_json(item, indent + 1))
      end
      return '[\n' .. table.concat(items, ',\n') .. '\n' .. close_pad .. ']'
    end
    local keys = vim.tbl_keys(val)
    if #keys == 0 then
      return '{}'
    end
    table.sort(keys, function(a, b)
      return tostring(a) < tostring(b)
    end)
    local items = {}
    for _, key in ipairs(keys) do
      table.insert(
        items,
        pad .. vim.json.encode(tostring(key)) .. ': ' .. render_json(val[key], indent + 1)
      )
    end
    return '{\n' .. table.concat(items, ',\n') .. '\n' .. close_pad .. '}'
  end
  return vim.json.encode(tostring(val))
end

--- Pretty-print and minify a JSON value in pure Lua.
---@param raw any
---@return string formatted
---@return string minified
---@return boolean valid
function M.format_json(raw)
  local text = type(raw) == 'table' and vim.json.encode(raw) or tostring(raw)
  text = text:gsub('\r\n', '\n')
  local ok, decoded = pcall(vim.json.decode, text)
  if ok then
    local formatted = render_json(decoded, 0)
    local ok_min, minified = pcall(vim.json.encode, decoded)
    return formatted, ok_min and minified or vim.trim(text), true
  end
  return text, vim.trim(text), false
end

--- Pretty-print and minify an XML string in pure Lua.
---@param raw any
---@return string formatted
---@return string minified
function M.format_xml(raw)
  local text = tostring(raw):gsub('\r\n', '\n')
  local compact = vim.trim(text):gsub('>%s+<', '><')
  local out = {}
  local depth = 0
  local i = 1
  local len = #compact

  while i <= len do
    local lt = compact:find('<', i, true)
    if not lt then
      local tail = vim.trim(compact:sub(i))
      if tail ~= '' then
        table.insert(out, ('  '):rep(depth) .. tail)
      end
      break
    end
    if lt > i then
      local chunk = vim.trim(compact:sub(i, lt - 1))
      if chunk ~= '' then
        table.insert(out, ('  '):rep(depth) .. chunk)
      end
    end

    if compact:sub(lt, lt + 3) == '<!--' then
      local close = compact:find('-->', lt + 4, true)
      local stop = close and (close + 2) or len
      table.insert(out, ('  '):rep(depth) .. compact:sub(lt, stop))
      i = stop + 1
    elseif compact:sub(lt, lt + 8) == '<![CDATA[' then
      local close = compact:find(']]>', lt + 9, true)
      local stop = close and (close + 2) or len
      table.insert(out, ('  '):rep(depth) .. compact:sub(lt, stop))
      i = stop + 1
    else
      local gt = compact:find('>', lt, true)
      if not gt then
        table.insert(out, ('  '):rep(depth) .. compact:sub(lt))
        break
      end
      local tag = compact:sub(lt, gt)
      if tag:match('^<%?') or tag:match('^<!') then
        table.insert(out, ('  '):rep(depth) .. tag)
        i = gt + 1
      elseif tag:match('^<%/') then
        depth = math.max(0, depth - 1)
        table.insert(out, ('  '):rep(depth) .. tag)
        i = gt + 1
      elseif tag:match('%/>$') then
        table.insert(out, ('  '):rep(depth) .. tag)
        i = gt + 1
      else
        local tag_name = tag:match('^<([%w_:.-]+)')
        local next_lt = compact:find('<', gt + 1, true)
        local close_pat = tag_name and ('</' .. tag_name .. '>') or nil
        if
          close_pat
          and next_lt
          and compact:sub(next_lt, next_lt + #close_pat - 1) == close_pat
          and not compact:sub(gt + 1, next_lt - 1):find('\n', 1, true)
        then
          local inner = compact:sub(gt + 1, next_lt - 1)
          table.insert(out, ('  '):rep(depth) .. tag .. inner .. close_pat)
          i = next_lt + #close_pat
        else
          table.insert(out, ('  '):rep(depth) .. tag)
          depth = depth + 1
          i = gt + 1
        end
      end
    end
  end

  local formatted = #out > 0 and table.concat(out, '\n') or compact
  return formatted, compact
end

--- Actions bound in the cell inspector popup.
M.actions = {}

--- Yank the pretty-printed cell value.
function M.actions.yank()
  if not current_formatted then
    return
  end
  vim.fn.setreg('"', current_formatted)
  pcall(vim.fn.setreg, '+', current_formatted)
  utils.notify('yanked formatted ' .. (current_label or 'cell'))
end

--- Yank the minified cell value.
function M.actions.yank_minified()
  if not current_minified then
    return
  end
  vim.fn.setreg('"', current_minified)
  pcall(vim.fn.setreg, '+', current_minified)
  utils.notify('yanked minified ' .. (current_label or 'cell'))
end

--- Show the mappings available in the cell inspector.
function M.actions.help()
  require('sqmeow.ui.help').open('inspector')
end

--- Close the cell inspector popup.
function M.actions.close()
  M.close()
end

--- Open the read-only inspector for an already-fetched column cell.
---@param column table `{ name, declared_type, type_name, class, value, is_null }`
---@param opts { row: integer|nil }|nil
---@return boolean opened
function M.open_cell(column, opts)
  if type(column) ~= 'table' then
    return false
  end
  local col_name = column.name or 'cell'
  local type_label = column.declared_type or column.type_name or 'unknown'

  local kind = M.detect_kind(column)
  if not kind then
    utils.notify(
      ("column '%s' (%s) is not a built-in JSON or XML type"):format(col_name, type_label),
      vim.log.levels.WARN
    )
    return false
  end

  if column.is_null or column.value == nil or column.value == vim.NIL then
    utils.notify(("cell '%s' is NULL"):format(col_name))
    return false
  end

  local formatted, minified
  if kind == 'json' then
    formatted, minified = M.format_json(column.value)
  else
    formatted, minified = M.format_xml(column.value)
  end

  local display = formatted:gsub('%z', '^@')
  local lines = vim.split(display, '\n', { plain = true })

  local row_suffix = (opts and opts.row ~= nil) and (' · row ' .. tostring(opts.row + 1)) or ''
  local title = (' %s%s (%s) '):format(col_name, row_suffix, type_label)

  M.close()
  local width = math.floor(vim.o.columns * 0.8)
  local height = math.max(math.min(#lines, math.floor(vim.o.lines * 0.8)), 1)
  local opened, open_err = require('sqmeow.ui.popup').open({
    title = title,
    lines = lines,
    width = width,
    height = height,
    filetype = kind,
    wrap = false,
    close_maps = false,
    on_close = M.close,
  })
  if not opened then
    utils.notify(open_err or 'could not open the inspector', vim.log.levels.ERROR)
    return false
  end

  pcall(vim.treesitter.start, opened.bufnr, kind)
  if opened.winid and vim.api.nvim_win_is_valid(opened.winid) then
    vim.wo[opened.winid].foldenable = true
    vim.wo[opened.winid].foldlevel = 99
    vim.wo[opened.winid].foldmethod = 'indent'
  end

  popup = opened
  current_formatted = formatted
  current_minified = minified
  current_label = ('%s (%s)'):format(col_name, kind:upper())
  require('sqmeow.keymap').apply('inspector', opened.bufnr, M.actions)
  return true
end

--- Fetch the full row and inspect one cell by zero-based row and column index.
---@param row integer Zero-based row index within the result.
---@param column_index integer Zero-based column index.
---@return boolean opened
function M.open(row, column_index)
  local call = require('sqmeow.core.state').call
  if not (call and call.call_id) then
    return false
  end

  local columns, err =
    require('sqmeow.rpc.client').request('row', { call_id = call.call_id, row = row })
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

  return M.open_cell(column, { row = row })
end

--- Close the cell inspector popup.
function M.close()
  local closing = popup
  popup = nil
  current_formatted = nil
  current_minified = nil
  current_label = nil
  if closing then
    closing:unmount()
  end
end

return M
