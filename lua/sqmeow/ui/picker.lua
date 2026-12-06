--- Fuzzy database object picker and schema-aware SQL template picker.
---
--- Supports Snacks.picker, telescope.nvim, fzf-lua, and Neovim's built-in `vim.ui.select`.

local M = {}

local templates = require('sqmeow.core.templates')
local utils = require('sqmeow.core.utils')

---@alias sqmeow.PickerBackend 'snacks'|'telescope'|'fzf-lua'|'select'

local PICKER_ORDER = { 'snacks', 'telescope', 'fzf-lua', 'select' }

--- Check whether a picker plugin is installed and loadable.
---@param name sqmeow.PickerBackend
---@return boolean
function M.is_available(name)
  if name == 'select' then
    return true
  end
  if name == 'snacks' then
    local ok, snacks = pcall(require, 'snacks')
    return ok and type(snacks) == 'table' and snacks.picker ~= nil
  end
  if name == 'telescope' then
    local ok = pcall(require, 'telescope.pickers')
    return ok
  end
  if name == 'fzf-lua' then
    local ok = pcall(require, 'fzf-lua')
    return ok
  end
  return false
end

--- Resolve which picker backend to use based on config or explicit override.
---@param preferred string|nil `'auto'`, `'snacks'`, `'telescope'`, `'fzf-lua'`, or `'select'`.
---@return sqmeow.PickerBackend backend
---@return string|nil fallback_notice
function M.resolve_backend(preferred)
  local wanted = preferred or require('sqmeow.config').get().ui.picker or 'auto'
  if wanted ~= 'auto' then
    if M.is_available(wanted) then
      return wanted, nil
    end
    return 'select', ("picker '%s' is not available; falling back to vim.ui.select"):format(wanted)
  end
  for _, candidate in ipairs(PICKER_ORDER) do
    if M.is_available(candidate) then
      return candidate, nil
    end
  end
  return 'select', nil
end

---@class sqmeow.PickerItem
---@field kind 'table'|'view'|'column'
---@field text string Searchable text.
---@field label string Display label (`orders` or `orders.id`).
---@field qualified string Dialect-quoted qualified relation or column reference.
---@field sub string Secondary metadata (`N cols · M FKs` or column type).
---@field table sqmeow.SchemaTable
---@field column table|nil
---@field preview_lines string[]

--- Icon for a picker item's kind.
---@param kind 'table'|'view'|'column'
---@return string
local function item_icon(kind)
  local icons = require('sqmeow.core.icons')
  if kind == 'view' then
    return (icons.get('view'))
  end
  if kind == 'column' then
    return (icons.get('column'))
  end
  return (icons.get('table'))
end

--- Build flat table, view, and column picker items from a loaded `sqmeow.Schema`.
---@param schema sqmeow.Schema
---@return sqmeow.PickerItem[]
function M.build_items(schema)
  local sql_mod = require('sqmeow.core.sql')
  local dialect = schema.dialect
  local items = {}
  for _, tbl in ipairs(schema.tables or {}) do
    local preview_lines = templates.format_preview(tbl)
    local cols = tbl.columns or {}
    local fks = tbl.foreign_keys or {}
    local parts = templates.relation_parts(tbl.schema, tbl.relation)
    local qtbl = sql_mod.qualify(dialect, parts)
    local tbl_label = (tbl.schema and tbl.schema ~= '' and tbl.schema ~= schema.schema)
        and (tbl.schema .. '.' .. tbl.relation)
      or tbl.relation
    local is_view = tbl.kind == 'view' or tbl.kind == 'materialized view'

    table.insert(items, {
      kind = is_view and 'view' or 'table',
      text = ('%s %s'):format(tbl_label, tbl.schema or ''),
      label = tbl_label,
      qualified = qtbl,
      sub = is_view and ('view · %d cols'):format(#cols)
        or ('%d cols · %d FKs'):format(#cols, #fks),
      table = tbl,
      preview_lines = preview_lines,
    })

    for _, col in ipairs(cols) do
      local col_name = col.name or ''
      local col_label = tbl_label .. '.' .. col_name
      local col_parts = vim.list_extend(vim.deepcopy(parts), { col_name })
      table.insert(items, {
        kind = 'column',
        text = ('%s %s'):format(col_label, col.type_name or ''),
        label = col_label,
        qualified = sql_mod.qualify(dialect, col_parts),
        sub = col.type_name or '',
        table = tbl,
        column = col,
        preview_lines = preview_lines,
      })
    end
  end
  return items
end

--- Whether a buffer already contains `-- @param` annotations.
---@param buf integer
---@return boolean
local function buffer_has_params(buf)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  for _, line in ipairs(lines) do
    if line:match('^%s*%-%-%s*@param%s+') then
      return true
    end
  end
  return false
end

--- Insert SQL into the current writable SQL editing buffer, or open a bound scratch buffer.
---@param text string
---@param opts { connection: string|nil, dialect: string|nil, relation: string|nil, schema: string|nil, label: string|nil }
---@return integer buf
---@return integer win
function M.insert_or_open_sql(text, opts)
  local editing_win = require('sqmeow.ui.layout').editing_window()
  local cur_buf = vim.api.nvim_win_get_buf(editing_win)
  local ft = vim.bo[cur_buf].filetype
  local is_sql = vim.b[cur_buf].sqmeow_editor == true
    or ft == 'sql'
    or ft == 'mysql'
    or ft == 'plsql'
    or ft == 'surql'
    or ft == 'cql'
  local lines = vim.split(text, '\n', { plain = true })

  local pinned = vim.b[cur_buf].sqmeow_connection
  local conn_matches = (pinned == nil or pinned == '' or pinned == opts.connection)
  local has_param_conflict = text:find('-- @param ', 1, true) ~= nil and buffer_has_params(cur_buf)

  if
    is_sql
    and conn_matches
    and not has_param_conflict
    and vim.bo[cur_buf].modifiable
    and vim.bo[cur_buf].buftype ~= 'terminal'
    and vim.bo[cur_buf].buftype ~= 'prompt'
  then
    vim.api.nvim_set_current_win(editing_win)
    local row = vim.api.nvim_win_get_cursor(editing_win)[1]
    local cur_line = vim.api.nvim_buf_get_lines(cur_buf, row - 1, row, false)[1] or ''
    if vim.trim(cur_line) == '' then
      vim.api.nvim_buf_set_lines(cur_buf, row - 1, row, false, lines)
    else
      vim.api.nvim_buf_set_lines(cur_buf, row, row, false, vim.list_extend({ '' }, lines))
    end
    return cur_buf, editing_win
  end

  local buf = vim.api.nvim_create_buf(true, true)
  local base = ('[%s: %s]'):format(opts.label or 'Template', opts.relation or 'query')
  local suffix, count = '', 0
  while not pcall(vim.api.nvim_buf_set_name, buf, base .. suffix) do
    count = count + 1
    suffix = (' (%d)'):format(count)
  end
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'hide'
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = require('sqmeow.core.dialects').filetype(opts.dialect)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modified = false

  if opts.relation then
    vim.b[buf].sqmeow_relation = { name = opts.relation, schema = opts.schema }
  end
  require('sqmeow.ui.editor').attach(buf, opts.connection)
  vim.api.nvim_win_set_buf(editing_win, buf)
  vim.api.nvim_set_current_win(editing_win)
  return buf, editing_win
end

--- Preview a table's rows in the result grid, optionally opening the SELECT in an editor first.
---@param schema sqmeow.Schema
---@param tbl sqmeow.SchemaTable
---@param grid_only boolean
local function preview_table(schema, tbl, grid_only)
  local sql_mod = require('sqmeow.core.sql')
  local page_size = require('sqmeow.config').get().ui.result.page_size
  local limit = (page_size and page_size > 0) and page_size or nil
  local parts = templates.relation_parts(tbl.schema, tbl.relation)
  local statement = sql_mod.select_from(schema.dialect, parts, limit)
  if not statement then
    return
  end

  local source_buf = nil
  if not grid_only then
    source_buf = M.insert_or_open_sql(statement .. ';', {
      connection = schema.connection,
      dialect = schema.dialect,
      relation = tbl.relation,
      schema = tbl.schema,
      label = 'Preview',
    })
  end

  require('sqmeow.api.connection').use(schema.conn_id)
  require('sqmeow.api.query').execute(
    statement,
    { conn_id = schema.conn_id, history = false, source_buf = source_buf }
  )
end

--- Shared action dispatchers used by every picker backend.
---@param schema sqmeow.Schema
---@param find_opts table|nil
---@return table<string, fun(item: sqmeow.PickerItem|nil)>
local function make_actions(schema, find_opts)
  return {
    open_sql = function(item)
      if not (item and item.table) then
        return
      end
      preview_table(schema, item.table, false)
    end,
    grid_peek = function(item)
      if not (item and item.table) then
        return
      end
      preview_table(schema, item.table, true)
    end,
    open_erd = function(item)
      if not (item and item.table) then
        return
      end
      require('sqmeow.api.view').diagram({
        conn_id = schema.conn_id,
        schema = item.table.schema,
        relation = item.table.relation,
      })
    end,
    open_structure = function(item)
      if not (item and item.table) then
        return
      end
      require('sqmeow.ui.structure').open(
        schema.conn_id,
        item.table.schema or '',
        item.table.relation
      )
    end,
    open_templates = function(item)
      if not (item and item.table) then
        return
      end
      M.select_template(item.table, schema)
    end,
    yank_name = function(item)
      if not item then
        return
      end
      local val = item.qualified or item.label
      vim.fn.setreg('"', val)
      pcall(vim.fn.setreg, '+', val)
      utils.notify('yanked ' .. val)
    end,
    refresh = function()
      M.open_find(find_opts)
    end,
  }
end

--- Open the object picker with Snacks.picker.
---@param schema sqmeow.Schema
---@param items sqmeow.PickerItem[]
---@param actions table<string, fun(item: sqmeow.PickerItem|nil)>
local function open_snacks(schema, items, actions)
  local snacks = require('snacks')

  local snack_items = vim.tbl_map(function(item)
    return vim.tbl_extend('force', item, {
      preview = { text = table.concat(item.preview_lines, '\n'), ft = 'markdown' },
    })
  end, items)

  local function wrap(fn)
    return function(picker, item)
      picker:close()
      fn(item)
    end
  end

  snacks.picker({
    title = ('DB Objects [%s]'):format(schema.connection or 'db'),
    items = snack_items,
    preview = 'preview',
    format = function(item)
      local icon = item_icon(item.kind)
      if item.kind ~= 'column' then
        return {
          { icon .. ' ', 'Special' },
          { item.label, 'Title' },
          { '  (' .. item.sub .. ')', 'Comment' },
        }
      end
      return {
        { icon .. ' ', 'DiagnosticInfo' },
        { item.label, 'Normal' },
        { '  ' .. item.sub, 'Comment' },
      }
    end,
    confirm = wrap(actions.open_sql),
    actions = {
      open_sql = wrap(actions.open_sql),
      grid_peek = wrap(actions.grid_peek),
      open_erd = wrap(actions.open_erd),
      open_structure = wrap(actions.open_structure),
      open_templates = wrap(actions.open_templates),
      yank_name = wrap(actions.yank_name),
      refresh_schema = wrap(actions.refresh),
    },
    win = {
      input = {
        keys = {
          ['<M-p>'] = { 'grid_peek', mode = { 'i', 'n' }, desc = 'Grid Peek' },
          ['<M-e>'] = { 'open_erd', mode = { 'i', 'n' }, desc = 'Open ERD' },
          ['<M-s>'] = { 'open_structure', mode = { 'i', 'n' }, desc = 'Table Structure' },
          ['<M-t>'] = { 'open_templates', mode = { 'i', 'n' }, desc = 'SQL Templates' },
          ['<M-y>'] = { 'yank_name', mode = { 'i', 'n' }, desc = 'Yank Name' },
          ['<M-r>'] = { 'refresh_schema', mode = { 'i', 'n' }, desc = 'Refresh Schema' },
        },
      },
      list = {
        keys = {
          ['p'] = { 'grid_peek', mode = { 'n' }, desc = 'Grid Peek' },
          ['e'] = { 'open_erd', mode = { 'n' }, desc = 'Open ERD' },
          ['gE'] = { 'open_erd', mode = { 'n' }, desc = 'Open ERD' },
          ['K'] = { 'open_structure', mode = { 'n' }, desc = 'Table Structure' },
          ['t'] = { 'open_templates', mode = { 'n' }, desc = 'SQL Templates' },
          ['y'] = { 'yank_name', mode = { 'n' }, desc = 'Yank Name' },
          ['r'] = { 'refresh_schema', mode = { 'n' }, desc = 'Refresh Schema' },
        },
      },
    },
  })
end

--- Open the object picker with telescope.nvim.
---@param schema sqmeow.Schema
---@param items sqmeow.PickerItem[]
---@param actions table<string, fun(item: sqmeow.PickerItem|nil)>
local function open_telescope(schema, items, actions)
  local pickers = require('telescope.pickers')
  local finders = require('telescope.finders')
  local conf = require('telescope.config').values
  local previewers = require('telescope.previewers')
  local t_actions = require('telescope.actions')
  local action_state = require('telescope.actions.state')

  local function run(prompt_bufnr, fn)
    local selection = action_state.get_selected_entry()
    t_actions.close(prompt_bufnr)
    fn(selection and selection.value or nil)
  end

  pickers
    .new({}, {
      prompt_title = ('DB Objects [%s]'):format(schema.connection or 'db'),
      finder = finders.new_table({
        results = items,
        entry_maker = function(item)
          local display = ('%s %s  %s'):format(item_icon(item.kind), item.label, item.sub)
          return {
            value = item,
            display = display,
            ordinal = item.text,
          }
        end,
      }),
      sorter = conf.generic_sorter({}),
      previewer = previewers.new_buffer_previewer({
        title = 'Structure',
        define_preview = function(self, entry)
          if not (entry and entry.value) then
            return
          end
          vim.api.nvim_buf_set_lines(self.state.bufnr, 0, -1, false, entry.value.preview_lines)
          vim.bo[self.state.bufnr].filetype = 'markdown'
        end,
      }),
      attach_mappings = function(prompt_bufnr, map)
        t_actions.select_default:replace(function()
          run(prompt_bufnr, actions.open_sql)
        end)
        local function bind(modes, lhs, fn)
          for _, mode in ipairs(modes) do
            map(mode, lhs, function()
              run(prompt_bufnr, fn)
            end)
          end
        end
        bind({ 'i', 'n' }, '<M-p>', actions.grid_peek)
        bind({ 'i', 'n' }, '<M-e>', actions.open_erd)
        bind({ 'i', 'n' }, '<M-s>', actions.open_structure)
        bind({ 'i', 'n' }, '<M-t>', actions.open_templates)
        bind({ 'i', 'n' }, '<M-y>', actions.yank_name)
        bind({ 'i', 'n' }, '<M-r>', actions.refresh)
        bind({ 'n' }, 'p', actions.grid_peek)
        bind({ 'n' }, 'e', actions.open_erd)
        bind({ 'n' }, 'K', actions.open_structure)
        bind({ 'n' }, 't', actions.open_templates)
        bind({ 'n' }, 'y', actions.yank_name)
        bind({ 'n' }, 'r', actions.refresh)
        return true
      end,
    })
    :find()
end

--- Open the object picker with fzf-lua.
---@param schema sqmeow.Schema
---@param items sqmeow.PickerItem[]
---@param actions table<string, fun(item: sqmeow.PickerItem|nil)>
local function open_fzf_lua(schema, items, actions)
  local fzf = require('fzf-lua')

  local lines = {}
  for idx, item in ipairs(items) do
    -- Prefix each entry with its 1-based index (hidden via `--with-nth=2..`) so duplicate
    -- display strings still map unambiguously to their exact item.
    local line = ('%d\t%s %s  %s'):format(idx, item_icon(item.kind), item.label, item.sub)
    table.insert(lines, line)
  end

  local function resolve_entry(entry_str)
    if type(entry_str) ~= 'string' then
      return nil
    end
    local idx = tonumber(entry_str:match('^(%d+)\t'))
    return idx and items[idx] or nil
  end

  local previewer = nil
  local ok_prev, builtin = pcall(require, 'fzf-lua.previewer.builtin')
  if ok_prev and builtin and builtin.base then
    local Previewer = builtin.base:extend()
    function Previewer:new(o, opts, fzf_win)
      Previewer.super.new(self, o, opts, fzf_win)
      setmetatable(self, Previewer)
      return self
    end
    function Previewer:populate_preview_buf(entry_str)
      local item = resolve_entry(entry_str)
      local tmpbuf = self:get_tmp_buffer()
      vim.api.nvim_buf_set_lines(tmpbuf, 0, -1, false, item and item.preview_lines or {})
      vim.bo[tmpbuf].filetype = 'markdown'
      self:set_preview_buf(tmpbuf)
    end
    previewer = Previewer
  end

  local function wrap(fn)
    return function(selected)
      fn(resolve_entry(selected and selected[1]))
    end
  end

  fzf.fzf_exec(lines, {
    prompt = ('DB Objects [%s]> '):format(schema.connection or 'db'),
    fzf_opts = {
      ['--delimiter'] = '\t',
      ['--with-nth'] = '2..',
    },
    previewer = previewer,
    actions = {
      default = wrap(actions.open_sql),
      ['alt-p'] = wrap(actions.grid_peek),
      ['alt-e'] = wrap(actions.open_erd),
      ['alt-s'] = wrap(actions.open_structure),
      ['alt-t'] = wrap(actions.open_templates),
      ['alt-y'] = wrap(actions.yank_name),
      ['alt-r'] = wrap(actions.refresh),
    },
  })
end

--- Open the object picker with Neovim's built-in `vim.ui.select`.
---@param schema sqmeow.Schema
---@param items sqmeow.PickerItem[]
---@param actions table<string, fun(item: sqmeow.PickerItem|nil)>
local function open_select(schema, items, actions)
  vim.ui.select(items, {
    prompt = ('DB Objects [%s]'):format(schema.connection or 'db'),
    format_item = function(item)
      return ('%s %s  (%s)'):format(item_icon(item.kind), item.label, item.sub)
    end,
  }, function(choice)
    if not choice then
      return
    end
    local menu = {
      { label = 'Open SQL Preview', run = actions.open_sql },
      { label = 'Grid Peek', run = actions.grid_peek },
      { label = 'Table Structure', run = actions.open_structure },
      { label = 'Open ERD', run = actions.open_erd },
      { label = 'SQL Templates', run = actions.open_templates },
      { label = 'Yank Qualified Name', run = actions.yank_name },
      { label = 'Refresh Schema', run = actions.refresh },
    }
    vim.ui.select(menu, {
      prompt = ('Action [%s]'):format(choice.label),
      format_item = function(entry)
        return entry.label
      end,
    }, function(action_choice)
      if action_choice then
        action_choice.run(choice)
      end
    end)
  end)
end

--- Open the template selector for a single loaded table.
---@param tbl sqmeow.SchemaTable
---@param schema sqmeow.Schema
function M.select_template(tbl, schema)
  local list = templates.build(tbl, schema.dialect)
  if #list == 0 then
    return utils.notify('no SQL templates available for ' .. (tbl.relation or 'this table'))
  end
  vim.ui.select(list, {
    prompt = ('SQL Template [%s]'):format(tbl.relation),
    format_item = function(item)
      return item.name .. '  —  ' .. item.desc
    end,
  }, function(choice)
    if not choice then
      return
    end
    M.insert_or_open_sql(choice.sql, {
      connection = schema.connection,
      dialect = schema.dialect,
      relation = tbl.relation,
      schema = tbl.schema,
      label = 'Template',
    })
  end)
end

--- Fuzzy-search tables, views, and columns in the active schema.
---@param opts table|nil `sqmeow.SchemaOpts` plus optional `picker` backend override.
---@return boolean started
---@return string|nil err
function M.open_find(opts)
  opts = opts or {}
  local backend, notice = M.resolve_backend(opts.picker)
  if notice then
    utils.notify(notice, vim.log.levels.WARN)
  end

  local schema_opts = {
    conn_id = opts.conn_id,
    connection = opts.connection,
    schema = opts.schema,
    relation = opts.relation,
    hops = opts.hops,
    include_views = true,
  }
  return require('sqmeow.api.view').schema(schema_opts, function(schema, err)
    vim.schedule(function()
      if not schema then
        return utils.notify(err or 'could not read schema', vim.log.levels.ERROR)
      end
      local items = M.build_items(schema)
      if #items == 0 then
        return utils.notify('no tables or views found in schema', vim.log.levels.WARN)
      end
      local actions = make_actions(schema, opts)
      if backend == 'snacks' then
        open_snacks(schema, items, actions)
      elseif backend == 'telescope' then
        open_telescope(schema, items, actions)
      elseif backend == 'fzf-lua' then
        open_fzf_lua(schema, items, actions)
      else
        open_select(schema, items, actions)
      end
    end)
  end)
end

--- Match a table by optional `relation` name inside a loaded schema.
---@param schema sqmeow.Schema
---@param relation string
---@return sqmeow.SchemaTable|nil
local function find_table(schema, relation)
  local target = relation:lower()
  local bare = target:match('%.([^%.]+)$')
  local fallback = nil
  for _, tbl in ipairs(schema.tables or {}) do
    local rel = (tbl.relation or ''):lower()
    local fq = (tbl.schema and tbl.schema ~= '') and (tbl.schema:lower() .. '.' .. rel) or rel
    if fq == target or (not bare and rel == target) then
      return tbl
    end
    if bare and not fallback and rel == bare then
      fallback = tbl
    end
  end
  return fallback
end

--- Generate a schema-aware SQL template for a table in the active schema.
---@param opts table|nil `sqmeow.SchemaOpts` (`conn_id`, `connection`, `schema`, `relation`).
---@return boolean started
---@return string|nil err
function M.open_template(opts)
  opts = opts or {}
  local schema_opts = {
    conn_id = opts.conn_id,
    connection = opts.connection,
    schema = opts.schema,
    relation = opts.relation,
    hops = opts.relation and 0 or nil,
  }
  return require('sqmeow.api.view').schema(schema_opts, function(schema, err)
    vim.schedule(function()
      if not schema then
        return utils.notify(err or 'could not read schema', vim.log.levels.ERROR)
      end
      local tables = schema.tables or {}
      if #tables == 0 then
        return utils.notify('no tables found in schema', vim.log.levels.WARN)
      end
      if opts.relation and opts.relation ~= '' then
        local matched = find_table(schema, opts.relation)
        if matched then
          return M.select_template(matched, schema)
        end
      end
      if #tables == 1 then
        return M.select_template(tables[1], schema)
      end
      local tbl_icon = require('sqmeow.core.icons').get('table')
      vim.ui.select(tables, {
        prompt = ('Select Table for SQL Template [%s]'):format(schema.connection or 'db'),
        format_item = function(tbl)
          return ('%s %s (%d cols)'):format(tbl_icon, tbl.relation, #(tbl.columns or {}))
        end,
      }, function(chosen)
        if chosen then
          M.select_template(chosen, schema)
        end
      end)
    end)
  end)
end

return M
