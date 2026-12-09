--- Schema-aware SQL template generation and object preview formatting.

local M = {}

local sql = require('sqmeow.core.sql')

local postgres_dialects = { postgres = true, postgresql = true, cockroachdb = true }

--- Parts suitable for `sqmeow.core.sql.qualify()`.
---@param schema string|nil
---@param relation string
---@return string[]
function M.relation_parts(schema, relation)
  if schema and schema ~= '' then
    return { schema, relation }
  end
  return { relation }
end

--- Dialect-quoted qualified name for a schema table.
---@param dialect string|nil
---@param tbl sqmeow.SchemaTable
---@return string
function M.qualified_name(dialect, tbl)
  return sql.qualify(dialect, M.relation_parts(tbl.schema, tbl.relation))
end

--- Dialect-appropriate row-limit clause for `SELECT` templates.
---@param dialect string|nil
---@param limit integer
---@return string top_prefix
---@return string tail_suffix
local function limit_clauses(dialect, limit)
  local d = (dialect or ''):lower()
  if d == 'mssql' then
    return ('TOP (%d) '):format(limit), ';'
  end
  if d == 'oracle' then
    return '', ('\nFETCH FIRST %d ROWS ONLY;'):format(limit)
  end
  return '', ('\nLIMIT %d;'):format(limit)
end

--- Dialect-appropriate `RETURNING` suffix for `INSERT`/`UPDATE` templates.
---@param dialect string|nil
---@return string
local function returning_suffix(dialect)
  local d = (dialect or ''):lower()
  if postgres_dialects[d] or d == 'sqlite' then
    return '\nRETURNING *;'
  end
  return ';'
end

--- Map a database column type name to a valid `-- @param` kind (`text`, `int`, `float`, `bool`).
---@param type_name string|nil
---@param default_kind 'text'|'int'|'float'|'bool'|nil
---@return 'text'|'int'|'float'|'bool'
function M.param_kind(type_name, default_kind)
  if type(type_name) ~= 'string' or vim.trim(type_name) == '' then
    return default_kind or 'text'
  end
  local name = vim.trim(type_name)
  local paren = name:find('(', 1, true)
  if paren then
    name = vim.trim(name:sub(1, paren - 1))
  end
  while name:sub(-2) == '[]' do
    name = vim.trim(name:sub(1, -3))
  end
  local norm = name:upper()
  if norm:find('BOOL', 1, true) then
    return 'bool'
  end
  if
    norm:find('FLOAT', 1, true)
    or norm:find('DOUBLE', 1, true)
    or norm:find('REAL', 1, true)
    or norm:find('NUMERIC', 1, true)
    or norm:find('DECIMAL', 1, true)
    or norm:find('MONEY', 1, true)
  then
    return 'float'
  end
  if
    norm:find('INT', 1, true)
    or norm:find('SERIAL', 1, true)
    or norm == 'LONG'
    or norm == 'OID'
    or norm == 'COUNTER'
    or norm == 'NUMBER'
    or norm == 'BIT'
  then
    return 'int'
  end
  return 'text'
end

--- Whether the database will supply the value in `INSERT`.
---@param col table
---@return boolean
local function generated_on_insert(col)
  return col.generated == true
    or (col.primary_key == true and type(col.default) == 'string' and vim.trim(col.default) ~= '')
end

--- Append a `-- @param` header and return the SQL expression for its bind value.
---@param headers string[]
---@param used table<string, boolean>
---@param col table
---@param default_kind 'text'|'int'|'float'|'bool'
---@param dialect string
---@return string
local function add_param(headers, used, col, default_kind, dialect)
  local base = (col.name or 'param'):gsub('[^%w_]', '_')
  if base == '' then
    base = 'param'
  elseif base:match('^%d') then
    base = 'p_' .. base
  end
  local pname = base
  local suffix = 2
  while used[pname] do
    pname = base .. '_' .. tostring(suffix)
    suffix = suffix + 1
  end
  used[pname] = true
  table.insert(
    headers,
    ('-- @param %s %s'):format(pname, M.param_kind(col.type_name, default_kind))
  )
  local placeholder = ':' .. pname
  if postgres_dialects[dialect] and (col.type_name or ''):lower() == 'uuid' then
    return ('CAST(%s AS uuid)'):format(placeholder)
  end
  return placeholder
end

local default_values = {
  postgres = 'DEFAULT VALUES',
  postgresql = 'DEFAULT VALUES',
  cockroachdb = 'DEFAULT VALUES',
  sqlite = 'DEFAULT VALUES',
  duckdb = 'DEFAULT VALUES',
  mssql = 'DEFAULT VALUES',
  mysql = '() VALUES ()',
  mariadb = '() VALUES ()',
}

---@class sqmeow.SqlTemplate
---@field id string
---@field name string
---@field desc string
---@field sql string

--- Build dialect-quoted SQL templates from a table's schema metadata.
---@param tbl sqmeow.SchemaTable
---@param dialect string|nil
---@return sqmeow.SqlTemplate[]
function M.build(tbl, dialect)
  local qtbl = M.qualified_name(dialect, tbl)
  local cols = tbl.columns or {}
  local fks = tbl.foreign_keys or {}
  local d = (dialect or ''):lower()

  local pk_cols = {}
  local update_cols = {}
  local ins_cols = {}
  local all_col_names = {}
  for _, col in ipairs(cols) do
    local qcol = sql.quote(dialect, col.name)
    table.insert(all_col_names, qcol)
    if col.primary_key then
      table.insert(pk_cols, col)
    elseif not col.generated then
      table.insert(update_cols, col)
    end
    if not generated_on_insert(col) then
      table.insert(ins_cols, col)
    end
  end

  local top_prefix, tail_suffix = limit_clauses(dialect, 100)
  local ret_suffix = returning_suffix(dialect)
  local alias_kw = d == 'oracle' and ' ' or ' AS '
  -- A ClickHouse primary key orders storage; duplicate keys are allowed.
  local has_unique_pk = #pk_cols > 0 and d ~= 'clickhouse'
  local templates = {}

  -- 1. Explicit-column SELECT.
  local sel_cols = #all_col_names > 0 and ('  ' .. table.concat(all_col_names, ',\n  ')) or '  *'
  table.insert(templates, {
    id = 'select',
    name = 'SELECT (explicit columns)',
    desc = ('List all %d column%s'):format(#cols, #cols == 1 and '' or 's'),
    sql = ('SELECT %s\n%s\nFROM %s%s')
      :format(top_prefix, sel_cols, qtbl, tail_suffix)
      :gsub('^SELECT \n', 'SELECT\n'),
  })

  -- 2. SELECT with foreign-key JOINs.
  if #fks > 0 then
    local join_lines = {}
    local select_lines = { '  t.*' }
    for idx, fk in ipairs(fks) do
      local alias = 'r' .. tostring(idx)
      local target_schema = fk.target_schema or ''
      local target_rel = fk.target_relation or fk.target or ''
      if target_schema == '' and target_rel:find('.', 1, true) then
        local split_schema, split_rel = target_rel:match('^([^%.]+)%.(.+)$')
        if split_schema and split_rel then
          target_schema = split_schema
          target_rel = split_rel
        end
      end
      local qtarget = sql.qualify(dialect, M.relation_parts(target_schema, target_rel))
      local conds = {}
      for i, fc in ipairs(fk.columns or {}) do
        local rc = (fk.referenced and fk.referenced[i]) or 'id'
        table.insert(
          conds,
          ('t.%s = %s.%s'):format(sql.quote(dialect, fc), alias, sql.quote(dialect, rc))
        )
      end
      table.insert(
        join_lines,
        ('LEFT JOIN %s%s%s ON %s'):format(qtarget, alias_kw, alias, table.concat(conds, ' AND '))
      )
      table.insert(select_lines, ('  %s.*'):format(alias))
    end
    table.insert(templates, {
      id = 'select_join',
      name = ('SELECT + Foreign Key JOINs (%d FK%s)'):format(#fks, #fks == 1 and '' or 's'),
      desc = 'Auto-join referenced parent tables from foreign keys',
      sql = (('SELECT %s\n%s\nFROM %s%st\n%s%s'):format(
        top_prefix,
        table.concat(select_lines, ',\n'),
        qtbl,
        alias_kw,
        table.concat(join_lines, '\n'),
        tail_suffix
      )):gsub('^SELECT \n', 'SELECT\n'),
    })
  end

  -- 3. Parameterized INSERT.
  if #ins_cols > 0 then
    local ins_headers, ins_used, ins_names, ins_vals = {}, {}, {}, {}
    for _, col in ipairs(ins_cols) do
      table.insert(ins_names, '  ' .. sql.quote(dialect, col.name))
      table.insert(ins_vals, '  ' .. add_param(ins_headers, ins_used, col, 'text', d))
    end
    table.insert(templates, {
      id = 'insert',
      name = 'INSERT (parameterized)',
      desc = 'Insert row with -- @param placeholders',
      sql = ('%s\nINSERT INTO %s (\n%s\n)\nVALUES (\n%s\n)%s'):format(
        table.concat(ins_headers, '\n'),
        qtbl,
        table.concat(ins_names, ',\n'),
        table.concat(ins_vals, ',\n'),
        ret_suffix
      ),
    })
  elseif #cols > 0 and default_values[d] then
    table.insert(templates, {
      id = 'insert',
      name = 'INSERT (default values)',
      desc = 'Let the database supply every column value',
      sql = ('INSERT INTO %s %s%s'):format(qtbl, default_values[d], ret_suffix),
    })
  end

  -- 4. PK-scoped UPDATE.
  if #update_cols > 0 and has_unique_pk then
    local upd_headers, upd_used, set_lines, where_lines = {}, {}, {}, {}
    for _, col in ipairs(update_cols) do
      local value = add_param(upd_headers, upd_used, col, 'text', d)
      table.insert(set_lines, ('  %s = %s'):format(sql.quote(dialect, col.name), value))
    end
    for _, col in ipairs(pk_cols) do
      local value = add_param(upd_headers, upd_used, col, 'int', d)
      table.insert(where_lines, ('%s = %s'):format(sql.quote(dialect, col.name), value))
    end
    table.insert(templates, {
      id = 'update',
      name = 'UPDATE (PK-scoped)',
      desc = 'UPDATE scoped to primary key with -- @param placeholders',
      sql = ('%s\nUPDATE %s\nSET\n%s\nWHERE %s%s'):format(
        table.concat(upd_headers, '\n'),
        qtbl,
        table.concat(set_lines, ',\n'),
        table.concat(where_lines, ' AND '),
        ret_suffix
      ),
    })
  end

  -- 5. PK-scoped DELETE.
  if has_unique_pk then
    local del_headers, del_used, del_where = {}, {}, {}
    for _, col in ipairs(pk_cols) do
      local value = add_param(del_headers, del_used, col, 'int', d)
      table.insert(del_where, ('%s = %s'):format(sql.quote(dialect, col.name), value))
    end
    table.insert(templates, {
      id = 'delete',
      name = 'DELETE (PK-scoped)',
      desc = 'DELETE scoped to primary key with -- @param placeholders',
      sql = ('%s\nDELETE FROM %s\nWHERE %s;'):format(
        table.concat(del_headers, '\n'),
        qtbl,
        table.concat(del_where, ' AND ')
      ),
    })
  end

  return templates
end

--- Render a Markdown structure preview for a table (shared across all picker backends).
---@param tbl sqmeow.SchemaTable
---@return string[] lines
function M.format_preview(tbl)
  local title = (tbl.schema and tbl.schema ~= '') and (tbl.schema .. '.' .. tbl.relation)
    or tbl.relation
  local lines = { '# ' .. title, '', '## Columns' }

  local fk_map = {}
  for _, fk in ipairs(tbl.foreign_keys or {}) do
    local tgt_tbl = fk.target_relation or fk.target or ''
    for i, col_name in ipairs(fk.columns or {}) do
      local ref = (fk.referenced and fk.referenced[i]) or ''
      fk_map[col_name] = ref ~= '' and (tgt_tbl .. '.' .. ref) or tgt_tbl
    end
  end

  local name_width = 0
  for _, col in ipairs(tbl.columns or {}) do
    name_width = math.max(name_width, math.min(24, vim.fn.strdisplaywidth(col.name or '')))
  end
  for _, col in ipairs(tbl.columns or {}) do
    local badges = {}
    if col.primary_key then
      table.insert(badges, 'PK')
    end
    local fk_target = col.name and fk_map[col.name] or nil
    if fk_target then
      table.insert(badges, 'FK -> ' .. fk_target)
    end
    if col.nullable == false and not col.primary_key then
      table.insert(badges, 'NOT NULL')
    end
    local badge_str = #badges > 0 and ('  [' .. table.concat(badges, ', ') .. ']') or ''
    local name = col.name or ''
    local padding = string.rep(' ', math.max(2, name_width - vim.fn.strdisplaywidth(name) + 2))
    table.insert(lines, '  ' .. name .. padding .. (col.type_name or '') .. badge_str)
  end

  if tbl.indexes and #tbl.indexes > 0 then
    table.insert(lines, '')
    table.insert(lines, '## Indexes')
    for _, idx in ipairs(tbl.indexes) do
      local kind = idx.primary and 'PK' or (idx.unique and 'UNIQUE' or 'INDEX')
      table.insert(
        lines,
        ('  [%s] %s (%s)'):format(kind, idx.name or '', table.concat(idx.columns or {}, ', '))
      )
    end
  end

  return lines
end

return M
