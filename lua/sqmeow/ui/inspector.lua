--- Read-only cell inspector for built-in JSON and XML database types.

local M = {}

local utils = require('sqmeow.core.utils')

local popup = nil
local current_formatted = nil
local current_minified = nil
local current_label = nil

local JSON_TYPES = {
  JSON = true,
  JSONB = true,
  JSON_OBJECT = true,
  JSON_ARRAY = true,
}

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
  if JSON_TYPES[norm] then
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

--- Scan valid JSON text into raw tokens, preserving numeric literals verbatim.
---@param text string
---@return string[]
local function tokenize_json(text)
  local tokens = {}
  local i = 1
  local len = #text

  while i <= len do
    local ch = text:sub(i, i)
    if ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r' then
      i = i + 1
    elseif ch == '{' or ch == '}' or ch == '[' or ch == ']' or ch == ':' or ch == ',' then
      table.insert(tokens, ch)
      i = i + 1
    elseif ch == '"' then
      local j = i + 1
      while j <= len do
        local c = text:sub(j, j)
        if c == '\\' then
          j = j + 2
        elseif c == '"' then
          break
        else
          j = j + 1
        end
      end
      table.insert(tokens, text:sub(i, j))
      i = j + 1
    else
      local stop = text:find('[%s%{%}%[%]:,]', i)
      local token_end = stop and (stop - 1) or len
      table.insert(tokens, text:sub(i, token_end))
      i = token_end + 1
    end
  end

  return tokens
end

--- Pretty-print and minify a JSON value in pure Lua without losing numeric precision.
---@param raw any
---@return string formatted
---@return string minified
---@return boolean valid
function M.format_json(raw)
  local text = type(raw) == 'table' and vim.json.encode(raw) or tostring(raw)
  text = text:gsub('\r\n', '\n')
  local ok = pcall(vim.json.decode, text)
  if not ok then
    return text, vim.trim(text), false
  end

  local tokens = tokenize_json(text)
  local out = {}
  local depth = 0
  local i = 1
  local count = #tokens

  while i <= count do
    local tok = tokens[i]
    local next_tok = tokens[i + 1]

    if (tok == '{' and next_tok == '}') or (tok == '[' and next_tok == ']') then
      table.insert(out, tok .. next_tok)
      i = i + 2
    elseif tok == '{' or tok == '[' then
      depth = depth + 1
      table.insert(out, tok .. '\n' .. ('  '):rep(depth))
      i = i + 1
    elseif tok == '}' or tok == ']' then
      depth = math.max(0, depth - 1)
      table.insert(out, '\n' .. ('  '):rep(depth) .. tok)
      i = i + 1
    elseif tok == ',' then
      table.insert(out, ',\n' .. ('  '):rep(depth))
      i = i + 1
    elseif tok == ':' then
      table.insert(out, ': ')
      i = i + 1
    else
      table.insert(out, tok)
      i = i + 1
    end
  end

  return table.concat(out), table.concat(tokens), true
end

--- Find the closing `>` of an XML tag, ignoring `>` inside quoted attribute values.
---@param text string
---@param start integer Index of `<`.
---@return integer|nil
local function find_tag_end(text, start)
  local quote = nil
  local len = #text
  for j = start + 1, len do
    local ch = text:sub(j, j)
    if quote then
      if ch == quote then
        quote = nil
      end
    elseif ch == '"' or ch == "'" then
      quote = ch
    elseif ch == '>' then
      return j
    end
  end
  return nil
end

--- Tokenize XML text without stripping whitespace inside CDATA or text nodes.
---@param text string
---@return table[]
local function tokenize_xml(text)
  local tokens = {}
  local i = 1
  local len = #text

  while i <= len do
    local lt = text:find('<', i, true)
    if not lt then
      table.insert(tokens, { kind = 'text', raw = text:sub(i) })
      break
    end
    if lt > i then
      table.insert(tokens, { kind = 'text', raw = text:sub(i, lt - 1) })
    end

    if text:sub(lt, lt + 3) == '<!--' then
      local close = text:find('-->', lt + 4, true)
      local stop = close and (close + 2) or len
      table.insert(tokens, { kind = 'comment', raw = text:sub(lt, stop) })
      i = stop + 1
    elseif text:sub(lt, lt + 8) == '<![CDATA[' then
      local close = text:find(']]>', lt + 9, true)
      local stop = close and (close + 2) or len
      table.insert(tokens, { kind = 'cdata', raw = text:sub(lt, stop) })
      i = stop + 1
    else
      local gt = find_tag_end(text, lt)
      if not gt then
        table.insert(tokens, { kind = 'text', raw = text:sub(lt) })
        break
      end
      local tag = text:sub(lt, gt)
      if tag:match('^<%?') or tag:match('^<!') then
        table.insert(tokens, { kind = 'decl', raw = tag })
      elseif tag:match('^<%/') then
        local name = tag:match('^<%/([%w_:.-]+)')
        table.insert(tokens, { kind = 'close', raw = tag, name = name })
      elseif tag:match('%/>$') then
        table.insert(tokens, { kind = 'selfclose', raw = tag })
      else
        local name = tag:match('^<([%w_:.-]+)')
        table.insert(tokens, { kind = 'open', raw = tag, name = name })
      end
      i = gt + 1
    end
  end

  return tokens
end

--- Find the index of the matching closing tag for `tokens[open_idx]`.
---@param tokens table[]
---@param open_idx integer
---@return integer|nil
local function find_matching_close(tokens, open_idx)
  local target = tokens[open_idx].name
  if not target then
    return nil
  end
  local nesting = 0
  for idx = open_idx + 1, #tokens do
    local tok = tokens[idx]
    if tok.kind == 'open' and tok.name == target then
      nesting = nesting + 1
    elseif tok.kind == 'close' and tok.name == target then
      if nesting == 0 then
        return idx
      end
      nesting = nesting - 1
    end
  end
  return nil
end

--- Whether an element slice should stay intact on one line (text-only or mixed content).
---@param tokens table[]
---@param open_idx integer
---@param close_idx integer
---@return boolean
local function is_inline_or_mixed(tokens, open_idx, close_idx)
  local has_direct_text = false
  local has_child_tag = false
  local has_direct_cdata = false
  local child_depth = 0
  for idx = open_idx + 1, close_idx - 1 do
    local tok = tokens[idx]
    if tok.kind == 'open' then
      if child_depth == 0 then
        has_child_tag = true
      end
      child_depth = child_depth + 1
    elseif tok.kind == 'close' then
      child_depth = math.max(0, child_depth - 1)
    elseif child_depth == 0 then
      if tok.kind == 'text' then
        if tok.raw:find('%S') then
          has_direct_text = true
        end
      elseif tok.kind == 'cdata' then
        has_direct_cdata = true
      else
        has_child_tag = true
      end
    end
  end
  -- Keep mixed-content elements (direct text + child tags), inline text, and inline CDATA intact.
  if has_direct_text then
    return true
  end
  if has_direct_cdata and not has_child_tag then
    return true
  end
  return false
end

--- Concatenate token raw strings for a slice `[from, to]`.
---@param tokens table[]
---@param from integer
---@param to integer
---@return string
local function join_tokens(tokens, from, to)
  local parts = {}
  for idx = from, to do
    table.insert(parts, tokens[idx].raw)
  end
  return table.concat(parts)
end

--- Pretty-print and minify an XML string in pure Lua, preserving CDATA and mixed-content text.
---@param raw any
---@return string formatted
---@return string minified
function M.format_xml(raw)
  local text = tostring(raw):gsub('\r\n', '\n')
  local tokens = tokenize_xml(text)
  local out = {}
  local min_parts = {}
  local depth = 0
  local i = 1
  local count = #tokens

  while i <= count do
    local tok = tokens[i]
    if tok.kind == 'text' then
      if tok.raw:find('%S') then
        table.insert(out, ('  '):rep(depth) .. tok.raw)
        table.insert(min_parts, tok.raw)
      end
      i = i + 1
    elseif tok.kind == 'open' then
      local close_idx = find_matching_close(tokens, i)
      if close_idx and is_inline_or_mixed(tokens, i, close_idx) then
        local slice = join_tokens(tokens, i, close_idx)
        table.insert(out, ('  '):rep(depth) .. slice)
        table.insert(min_parts, slice)
        i = close_idx + 1
      else
        table.insert(out, ('  '):rep(depth) .. tok.raw)
        table.insert(min_parts, tok.raw)
        depth = depth + 1
        i = i + 1
      end
    elseif tok.kind == 'close' then
      depth = math.max(0, depth - 1)
      table.insert(out, ('  '):rep(depth) .. tok.raw)
      table.insert(min_parts, tok.raw)
      i = i + 1
    else
      table.insert(out, ('  '):rep(depth) .. tok.raw)
      table.insert(min_parts, tok.raw)
      i = i + 1
    end
  end

  local formatted = #out > 0 and table.concat(out, '\n') or vim.trim(text)
  local minified = #min_parts > 0 and table.concat(min_parts) or vim.trim(text)
  return formatted, minified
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
