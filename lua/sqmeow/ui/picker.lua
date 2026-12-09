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
    local ok, pickers = pcall(require, 'telescope.pickers')
    return ok and type(pickers) == 'table' and type(pickers.new) == 'function'
  end
  if name == 'fzf-lua' then
    local ok, fzf = pcall(require, 'fzf-lua')
    return ok and type(fzf) == 'table' and type(fzf.fzf_exec) == 'function'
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
---@field kind 'table'|'view'|'column'|'template'
---@field text string Searchable text.
---@field label string Display label (`orders` or `orders.id`).
---@field qualified string Dialect-quoted qualified relation or column reference.
---@field sub string Secondary metadata (`N cols · M FKs` or column type).
---@field table sqmeow.SchemaTable
---@field column table|nil
---@field preview_lines string[]|nil
---@field sql string|nil
---@field id string|nil

--- Icon for a picker item's kind.
---@param kind 'table'|'view'|'column'|'template'
---@return string
local function item_icon(kind)
  local icons = require('sqmeow.core.icons')
  if kind == 'template' then
    return ''
  end
  if kind == 'view' then
    return (icons.get('view'))
  end
  if kind == 'column' then
    return (icons.get('column'))
  end
  return (icons.get('table'))
end

local function is_view(tbl)
  return tbl.kind == 'view' or tbl.kind == 'materialized view'
end

--- Build relation entries, or column entries for a separate search.
---@param schema sqmeow.Schema
---@param columns boolean|nil
---@param selected sqmeow.SchemaTable|nil
---@return sqmeow.PickerItem[]
function M.build_items(schema, columns, selected)
  local sql_mod = require('sqmeow.core.sql')
  local items = {}
  for _, tbl in ipairs(selected and { selected } or schema.tables or {}) do
    local parts = templates.relation_parts(tbl.schema, tbl.relation)
    local label = (tbl.schema and tbl.schema ~= '' and tbl.schema ~= schema.schema)
        and (tbl.schema .. '.' .. tbl.relation)
      or tbl.relation
    if not columns then
      table.insert(items, {
        kind = is_view(tbl) and 'view' or 'table',
        text = ('%s %s'):format(label, tbl.schema or ''),
        label = label,
        qualified = sql_mod.qualify(schema.dialect, parts),
        sub = is_view(tbl) and 'view' or '',
        table = tbl,
      })
    else
      for _, col in ipairs(tbl.columns or {}) do
        local col_name = col.name or ''
        local qualified =
          sql_mod.qualify(schema.dialect, vim.list_extend(vim.deepcopy(parts), { col_name }))
        table.insert(items, {
          kind = 'column',
          text = ('%s.%s %s'):format(label, col_name, col.type_name or ''),
          label = selected and col_name or (label .. '.' .. col_name),
          qualified = qualified,
          sub = col.type_name or '',
          table = tbl,
          column = col,
        })
      end
    end
  end
  return items
end

-- Cache structures on the catalog entries, sharing in-flight requests between preview and actions.
local function structure_loader(schema)
  local pending = {}
  return function(tbl, done)
    if tbl.columns then
      return done(nil)
    end
    if pending[tbl] then
      table.insert(pending[tbl], done)
      return
    end
    pending[tbl] = { done }
    require('sqmeow.core.schema').load_structure(schema.conn_id, tbl, function(err)
      local callbacks = pending[tbl]
      pending[tbl] = nil
      vim.schedule(function()
        for _, callback in ipairs(callbacks) do
          callback(err)
        end
      end)
    end)
  end
end

--- Reuse an empty, matching SQL buffer or open a bound scratch buffer.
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

  if
    is_sql
    and opts.connection
    and vim.b[cur_buf].sqmeow_connection == opts.connection
    and vim.bo[cur_buf].modifiable
    and vim.bo[cur_buf].buftype ~= 'terminal'
    and vim.bo[cur_buf].buftype ~= 'prompt'
    and vim.iter(vim.api.nvim_buf_get_lines(cur_buf, 0, -1, false)):all(function(line)
      return vim.trim(line) == ''
    end)
  then
    vim.api.nvim_buf_set_lines(cur_buf, 0, -1, false, lines)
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
  local bufhidden = vim.bo[cur_buf].bufhidden
  if vim.bo[cur_buf].modified and bufhidden ~= 'hide' and (not vim.o.hidden or bufhidden ~= '') then
    vim.cmd('split')
    editing_win = vim.api.nvim_get_current_win()
  end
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
---@return table<string, fun(item: sqmeow.PickerItem|nil, replace_page?: function)>
local function make_actions(schema, find_opts, load, backend)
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
      local view = is_view(item.table)
      require('sqmeow.api.view').diagram({
        conn_id = schema.conn_id,
        schema = item.table.schema,
        relation = item.table.relation,
        include_views = view or nil,
        hops = view and 0 or nil,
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
      load(item.table, function(err)
        if err then
          return utils.notify(err, vim.log.levels.ERROR)
        end
        M.select_template(item.table, schema, backend)
      end)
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

-- Shared action names and keys, filtered to those available in the current picker.
local function mappings(actions)
  return vim.tbl_filter(function(entry)
    return actions[entry.action] ~= nil and #entry.lhs > 0
  end, require('sqmeow.keymap').resolve('picker'))
end

local function modes(lhs)
  -- Bare keys and Backspace are normal-mode shortcuts; preserve typing in the prompt.
  if lhs == '<BS>' or not lhs:match('^<.+>$') then
    return { 'n' }
  end
  return { 'i', 'n' }
end

local function display(item)
  local icon = item_icon(item.kind)
  return (icon ~= '' and icon .. ' ' or '')
    .. item.label
    .. (item.sub ~= '' and '  ' .. item.sub or '')
end

-- Only the latest preview may update its window. Delay requests while scrolling quickly.
local function previewer(load)
  local generation = 0
  return function(item, render)
    generation = generation + 1
    local current = generation
    if not item then
      return render({}, 'markdown')
    end
    if item.preview_lines then
      return render(item.preview_lines, 'sql')
    end
    local function ready(err)
      if current == generation then
        render(
          err and { 'Could not read structure', err } or templates.format_preview(item.table),
          'markdown'
        )
      end
    end
    if item.table.columns then
      return ready(nil)
    end
    render({ '# ' .. item.table.relation, '', 'Loading structure…' }, 'markdown')
    vim.defer_fn(function()
      if current == generation then
        load(item.table, ready)
      end
    end, 100)
  end
end

local function open_snacks(spec)
  local function wrap(fn)
    return function(picker, item)
      picker:close()
      vim.schedule(function()
        fn(item)
      end)
    end
  end
  local keys, actions = {}, {}
  for _, entry in ipairs(mappings(spec.actions)) do
    actions[entry.action] = wrap(spec.actions[entry.action])
    for _, lhs in ipairs(entry.lhs) do
      keys[lhs] = { entry.action, mode = modes(lhs), desc = entry.desc }
    end
  end
  require('snacks').picker({
    title = spec.title,
    items = spec.items,
    preview = function(ctx)
      spec.preview(ctx.item, function(lines, ft)
        if ctx.picker.closed or not vim.api.nvim_buf_is_valid(ctx.buf) then
          return
        end
        ctx.preview:set_lines(lines)
        ctx.preview:highlight({ ft = ft })
      end)
    end,
    format = function(item)
      return {
        { item_icon(item.kind) .. ' ', 'Special' },
        { item.label, 'Normal' },
        { item.sub ~= '' and '  ' .. item.sub or '', 'Comment' },
      }
    end,
    confirm = keys['<CR>'] and actions[keys['<CR>'][1]] or function() end,
    actions = actions,
    win = { input = { keys = keys }, list = { keys = keys } },
  })
end

local function open_telescope(spec)
  local pickers = require('telescope.pickers')
  local finders = require('telescope.finders')
  local conf = require('telescope.config').values
  local previewers = require('telescope.previewers')
  local t_actions = require('telescope.actions')
  local action_state = require('telescope.actions.state')

  local function run(prompt_bufnr, fn)
    local selection = action_state.get_selected_entry()
    t_actions.close(prompt_bufnr)
    vim.schedule(function()
      fn(selection and selection.value or nil)
    end)
  end

  pickers
    .new({}, {
      prompt_title = spec.title,
      finder = finders.new_table({
        results = spec.items,
        entry_maker = function(item)
          return { value = item, display = display(item), ordinal = item.text }
        end,
      }),
      sorter = conf.generic_sorter({}),
      previewer = previewers.new_buffer_previewer({
        title = spec.simple and 'SQL' or 'Structure',
        define_preview = function(self, entry)
          local buf = self.state.bufnr
          spec.preview(entry and entry.value, function(lines, ft)
            if vim.api.nvim_buf_is_valid(buf) then
              vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
              vim.bo[buf].filetype = ft
            end
          end)
        end,
      }),
      attach_mappings = function(prompt_bufnr, map)
        t_actions.select_default:replace(function() end)
        for _, entry in ipairs(mappings(spec.actions)) do
          for _, lhs in ipairs(entry.lhs) do
            for _, mode in ipairs(modes(lhs)) do
              map(mode, lhs, function()
                run(prompt_bufnr, spec.actions[entry.action])
              end)
            end
          end
        end
        return true
      end,
    })
    :find()
end

local function fzf_key(lhs)
  local modifier, key = lhs:lower():match('^<([cam])%-(.+)>$')
  if modifier then
    return (modifier == 'c' and 'ctrl-' or 'alt-') .. key
  end
  if lhs:lower() == '<cr>' then
    return 'enter'
  end
  if lhs:lower() == '<tab>' then
    return 'tab'
  end
  if lhs:lower() == '<s-tab>' then
    return 'shift-tab'
  end
end

local function open_fzf_lua(spec)
  local fzf = require('fzf-lua')
  local navigable = spec.actions.columns ~= nil or spec.actions.back ~= nil
  local items, ids = {}, {}
  local function lines()
    local result = {}
    for index, item in ipairs(spec.items) do
      local idx = index
      if navigable then
        local key = item.kind .. ':' .. item.qualified
        idx = ids[key] or (#items + 1)
        ids[key] = idx
      end
      items[idx] = item
      result[#result + 1] = ('%d\t%s'):format(idx, display(item))
    end
    return result
  end

  local function resolve_entry(entry_str)
    local idx = type(entry_str) == 'string' and tonumber(entry_str:match('^(%d+)\t'))
    return idx and items[idx] or nil
  end

  ---@type string[]|fun(emit: fun(line: string|nil))
  local contents = lines()
  local prompt = spec.title .. '> '
  local fzf_opts = { ['--delimiter'] = '\t', ['--with-nth'] = '2..' }
  local keymap
  local pending
  if navigable then
    -- Keep a single fzf process alive while replacing the relation or column list.
    local shell_ok, shell = pcall(require, 'fzf-lua.shell')
    local utils_ok, fzf_utils = pcall(require, 'fzf-lua.utils')
    local bin = vim.tbl_get(fzf, 'config', 'globals', 'fzf_bin') or 'fzf'
    local dynamic_prompt = shell_ok
      and type(shell.stringify_data) == 'function'
      and not vim.fs.basename(bin):match('^sk')
      and utils_ok
      and type(fzf_utils.fzf_version) == 'function'
      and type(fzf_utils.has) == 'function'
    if dynamic_prompt then
      local version = fzf_utils.fzf_version({ fzf_bin = vim.fn.expand(bin) })
      dynamic_prompt = fzf_utils.has({ __FZF_VERSION = version }, 'fzf', { 0, 45 })
    end
    if dynamic_prompt then
      local command = shell.stringify_data(function()
        return spec.title .. '> '
      end, {})
      keymap = { fzf = { load = 'transform-prompt:' .. command } }
    else
      prompt = 'Find> '
      fzf_opts['--header-lines'] = 1
    end
    contents = function(emit)
      local function render(next_spec)
        spec = next_spec or spec
        if not dynamic_prompt then
          emit('0\t' .. spec.title)
        end
        for _, line in ipairs(lines()) do
          emit(line)
        end
        emit(nil)
      end
      local navigate = pending
      pending = nil
      if navigate then
        navigate(render)
      else
        render()
      end
    end
  end

  local previewer_class
  local ok, builtin = pcall(require, 'fzf-lua.previewer.builtin')
  if ok and builtin and builtin.base then
    local Previewer = builtin.base:extend()
    function Previewer:populate_preview_buf(entry_str)
      local tmpbuf = self:get_tmp_buffer()
      self:set_preview_buf(tmpbuf)
      spec.preview(resolve_entry(entry_str), function(preview_lines, ft)
        if vim.api.nvim_buf_is_valid(tmpbuf) then
          vim.api.nvim_buf_set_lines(tmpbuf, 0, -1, false, preview_lines)
          vim.bo[tmpbuf].filetype = ft
        end
      end)
    end
    previewer_class = {
      _ctor = function()
        return Previewer
      end,
    }
  end

  local actions = { enter = { fn = function() end, header = false } }
  local action_keys = {}
  local available = navigable
      and vim.tbl_extend('keep', spec.actions, { columns = true, back = true })
    or spec.actions
  for _, entry in ipairs(mappings(available)) do
    for _, lhs in ipairs(entry.lhs) do
      local key = fzf_key(lhs)
      if key then
        action_keys[#action_keys + 1] = lhs
        local reload = navigable and (entry.action == 'columns' or entry.action == 'back')
        actions[key] = {
          desc = entry.desc,
          header = (entry.action == 'columns' or entry.action == 'back') and entry.desc or false,
          reload = reload or nil,
          postfix = reload and 'clear-query' or nil,
          fn = function(selected)
            local item = resolve_entry(selected and selected[1])
            local action = spec.actions[entry.action]
            if reload then
              if action then
                pending = function(render)
                  action(item, render)
                end
              end
              return
            end
            vim.schedule(function()
              action(item)
            end)
          end,
        }
      end
    end
  end
  local on_create = vim.tbl_get(fzf, 'config', 'globals', 'winopts', 'on_create')
  fzf.fzf_exec(contents, {
    prompt = prompt,
    fzf_opts = fzf_opts,
    keymap = keymap,
    previewer = previewer_class,
    actions = actions,
    winopts = {
      on_create = function(event)
        if type(on_create) == 'function' then
          on_create(event)
        end
        local buf = event and event.bufnr or vim.api.nvim_get_current_buf()
        -- Terminal mappings (including Neovim's default Alt-h) must not intercept fzf actions.
        for _, lhs in ipairs(action_keys) do
          vim.keymap.set('t', lhs, lhs, { buffer = buf, nowait = true, remap = false })
        end
      end,
    },
  })
end

local function open_select(spec)
  vim.ui.select(spec.items, { prompt = spec.title, format_item = display }, function(choice)
    if not choice then
      return
    end
    if spec.simple then
      return spec.actions.open_sql(choice)
    end
    local menu = {}
    for _, entry in ipairs(mappings(spec.actions)) do
      local label = choice.kind == 'column' and entry.action == 'open_sql' and 'Copy Column Name'
        or entry.desc
      table.insert(menu, { label = label, run = spec.actions[entry.action] })
    end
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

local function open_picker(backend, spec)
  local open = ({
    snacks = open_snacks,
    telescope = open_telescope,
    ['fzf-lua'] = open_fzf_lua,
    select = open_select,
  })[backend]
  open(spec)
end

local function backend_for(opts)
  local backend, notice = M.resolve_backend(opts and opts.picker)
  if notice then
    utils.notify(notice, vim.log.levels.WARN)
  end
  return backend
end

--- Open the template selector for a single loaded table.
---@param tbl sqmeow.SchemaTable
---@param schema sqmeow.Schema
---@param backend sqmeow.PickerBackend|nil
function M.select_template(tbl, schema, backend)
  local list = templates.build(tbl, schema.dialect)
  if #list == 0 then
    return utils.notify('no SQL templates available for ' .. (tbl.relation or 'this table'))
  end
  local items = vim.tbl_map(function(item)
    return {
      kind = 'template',
      id = item.id,
      label = item.name,
      text = item.name .. ' ' .. item.desc,
      sub = item.desc,
      sql = item.sql,
      preview_lines = vim.split(item.sql, '\n', { plain = true }),
    }
  end, list)
  open_picker(backend or backend_for(), {
    title = ('SQL Template [%s]'):format(tbl.relation),
    items = items,
    simple = true,
    preview = previewer(),
    actions = {
      open_sql = function(choice)
        if choice then
          M.insert_or_open_sql(choice.sql, {
            connection = schema.connection,
            dialect = schema.dialect,
            relation = tbl.relation,
            schema = tbl.schema,
            label = 'Template',
          })
        end
      end,
    },
  })
end

--- Fuzzy-search relations, with an optional separate search across schema columns.
---@param opts table|nil
---@return boolean started
---@return string|nil err
function M.open_find(opts)
  opts = opts or {}
  local backend = backend_for(opts)
  local schema_opts = {
    conn_id = opts.conn_id,
    connection = opts.connection,
    schema = opts.schema,
    relation = opts.relation,
    hops = opts.hops,
    include_views = true,
  }
  return require('sqmeow.core.schema').collect(schema_opts, function(schema, err)
    vim.schedule(function()
      if not schema then
        return utils.notify(err or 'could not read schema', vim.log.levels.ERROR)
      end
      local load = structure_loader(schema)
      local preview = previewer(load)
      local function show(columns, selected, replace)
        local items = M.build_items(schema, columns, selected)
        if #items == 0 then
          utils.notify(
            columns and 'no columns found' or 'no tables or views found',
            vim.log.levels.WARN
          )
          if selected then
            show(false, nil, replace)
          elseif replace then
            replace()
          end
          return
        end
        local actions = make_actions(schema, opts, load, backend)
        local title = ('Tables & Views [%s]'):format(schema.connection or 'db')
        if columns then
          title = ('Columns [%s]'):format(selected and selected.relation or schema.schema)
          actions.back = function(_, replace_page)
            show(false, nil, replace_page)
          end
          actions.open_sql = actions.yank_name
        else
          actions.columns = function(item, replace_page)
            if item then
              load(item.table, function(load_err)
                if load_err then
                  utils.notify(load_err, vim.log.levels.ERROR)
                  if replace_page then
                    replace_page()
                  end
                  return
                end
                show(true, item.table, replace_page)
              end)
            elseif replace_page then
              replace_page()
            end
          end
        end
        local spec = { title = title, items = items, actions = actions, preview = preview }
        if replace then
          replace(spec)
        else
          open_picker(backend, spec)
        end
      end
      show(opts.columns == true)
    end)
  end, not opts.columns)
end

--- Generate a schema-aware SQL template for a table in the active schema.
---@param opts table|nil
---@return boolean started
---@return string|nil err
function M.open_template(opts)
  opts = opts or {}
  local backend = backend_for(opts)
  local schema_opts = {
    conn_id = opts.conn_id,
    connection = opts.connection,
    schema = opts.schema,
    relation = opts.relation,
    hops = opts.relation and 0 or nil,
  }
  return require('sqmeow.core.schema').collect(schema_opts, function(schema, err)
    vim.schedule(function()
      if not schema then
        return utils.notify(err or 'could not read schema', vim.log.levels.ERROR)
      end
      local load = structure_loader(schema)
      local function choose(tbl)
        load(tbl, function(load_err)
          if load_err then
            return utils.notify(load_err, vim.log.levels.ERROR)
          end
          M.select_template(tbl, schema, backend)
        end)
      end
      if #schema.tables == 1 then
        return choose(schema.tables[1])
      end
      open_picker(backend, {
        title = ('Select Relation for SQL Template [%s]'):format(schema.connection or 'db'),
        items = M.build_items(schema),
        simple = true,
        preview = previewer(load),
        actions = {
          open_sql = function(item)
            if item then
              choose(item.table)
            end
          end,
        },
      })
    end)
  end, true)
end

return M
