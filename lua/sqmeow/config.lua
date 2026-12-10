--- Pass the settings you want to change to |sqmeow.setup()|. Nested tables
--- merge with the defaults. See |sqmeow-sources|, |sqmeow-keymaps|, and
--- |sqmeow-history| for related details.
---@tag sqmeow-config
---@toc_entry Configuration

local M = {}

--- Default configuration table.
---@eval return MiniDoc.afterlines_to_code(MiniDoc.current.eval_section)
M.defaults = {
  core = {
    -- Directory for the engine and sqmeow data.
    path = vim.fs.joinpath(vim.fn.stdpath('data'), 'sqmeow'),
    -- One of 'error', 'warn', 'info', 'debug', 'trace'.
    log_level = 'warn',
  },

  ui = {
    drawer = {
      -- Where the drawer is anchored: 'left' or 'right'.
      position = 'left',
      width = 36,
    },
    result = {
      height = 16,
      page_size = 100,
      max_column_width = 48,
      -- Show type and key icons in column headers.
      column_icons = true,
      -- Label for SQL `NULL`. An empty string leaves the cell blank.
      null_text = 'NULL',
      -- Pin the column-name row once it scrolls out of view.
      sticky_header = true,
      -- Display active column name and type in the winbar.
      winbar_column_info = true,
    },
    -- The entity-relationship diagram (`gE` in the drawer).
    erd = {
      -- Foreign-key hops from the starting table.
      hops = 1,
      -- Columns shown before folding. Key columns always show; 0 shows all columns.
      max_rows = 12,
      -- Maximum display width of a column name or type.
      max_column_width = 32,
      -- Limit for full-schema diagrams. Open larger schemas from a table. 0 disables the limit.
      max_tables = 200,
      -- Start with only key columns shown.
      compact = false,
      -- Show only keys at or above this table count. 0 disables the threshold.
      compact_from = 30,
      -- Show only table names at or above this count. 0 disables the threshold.
      overview_from = 60,
      -- Draw foreign keys outside the child's primary key dashed, as Mermaid does.
      dashed = false,
    },
    -- Border style for dialogs.
    border = 'default',
    -- Picker for object search and SQL templates: `'auto'`, `'snacks'`, `'telescope'`, `'fzf-lua'`, or `'select'`.
    picker = 'auto',
    -- Boolean, or `{ editor = true, result = true, show_connection = true }`.
    winbar = true,
    -- Reopen saved connections and expanded drawer nodes on next drawer open.
    persist_session = false,
  },

  query = {
    -- Maximum retained rows per result. 0 keeps all rows.
    max_rows = 100000,
    -- Milliseconds before a query is cancelled. 0 disables the timeout.
    timeout_ms = 0,
    -- Query runs kept in memory. Evicted archives reload from disk on reopen.
    history_size = 32,
    -- Save the queries you run, and the rows they returned, under `core.path`.
    persist_history = true,
    -- Queries shown in the log. Prune the oldest entries beyond twice this limit.
    history_limit = 500,
    -- Ask before a DELETE or UPDATE without WHERE, a DROP, a TRUNCATE, or emptying a database.
    confirm_destructive = true,
  },

  -- Icons and drawing characters.
  --minidoc_replace_start icons = { ... }, -- Nerd Font glyphs and grid characters (see lua/sqmeow/config.lua)
  icons = {
    -- Drawer node icons.
    connection = '󰆼',
    database = '󰆼',
    schema = '󰙅',
    table = '󰓫',
    view = '󰈈',
    ['materialized view'] = '󰈈',
    relation = '󰓫',
    column = '󰠵',
    scratchpads = '󰉋',
    scratchpad = '󰈙',
    query = '󰐊',
    history = '󰋚',
    -- Icon before the elapsed time in the result winbar. An empty string hides it.
    elapsed = '󱎫',

    -- Connection state markers.
    connected = '●',
    connecting = '●',
    error = '●',
    disconnected = '●',
    ['function'] = '󰊕',
    procedure = '󰡱',
    package = '󰏓',
    key = '',
    sequence = '󰎠',
    role = '󰀄',

    -- Schema section icons.
    tables = '󰓫',
    views = '󰈈',
    functions = '󰊕',
    procedures = '󰡱',
    packages = '󰏓',
    sequences = '󰎠',
    roles = '󰀄',
    -- Shared icon for Redis key groups.
    keys = '',

    -- Database dialect icons.
    postgres = '',
    mysql = '',
    sqlite = '',
    duckdb = '󰇥',
    redis = '',
    mongodb = '',
    scylla = '󰆼',
    surrealdb = '',
    clickhouse = '',
    oracle = '',
    mssql = '',

    -- Tree expansion markers. Leaves have no children.
    markers = { open = '', closed = '', leaf = ' ' },

    -- Result grid characters.
    grid = { vertical = '│', horizontal = '─', cross = '┼', ellipsis = '…' },

    -- Ends of a diagram's foreign keys, crow's foot notation. Each is one column wide.
    -- `cap_left` and `cap_right` round off a table's name in the overview; '' leaves them out.
    erd = {
      one = '┼',
      zero = '○',
      many = '<',
      many_reversed = '>',
      cap_left = '',
      cap_right = '',
    },

    -- Before a result row with staged changes. Each is one column wide.
    edit = { changed = '~', deleted = '-', added = '+' },

    -- Column type and key icons, in the grid header and the drawer.
    types = {
      text = '󰀬',
      number = '󰎠',
      boolean = '󰔡',
      temporal = '󰃭',
      json = '󰘦',
      uuid = '󰯮',
      binary = '󰈔',
      unknown = '󰠵',
      primary_key = '󰌆',
      foreign_key = '󰌋',
    },

    -- Icons by database type name. Override the icon for the type's class.
    type_names = {},
  },
  --minidoc_replace_end

  -- Merged by action name over the built-in mappings. Set an action to `false` to drop it.
  keymaps = {},

  -- Mask the password in every URL the plugin displays.
  redact_urls = true,
}
--minidoc_afterlines_end

---@private
M.current = vim.deepcopy(M.defaults)

-- User-defined mappings: validate the table type, not its keys.
local freeform = {
  ['keymaps'] = true,
  -- Accept type names from any database.
  ['icons.type_names'] = true,
}

local winbar_defaults = {
  editor = true,
  result = true,
  show_connection = true,
}

local function join(path, key)
  return path == '' and key or (path .. '.' .. key)
end

local function validate(user, defaults, path, errors)
  if type(user) ~= 'table' then
    table.insert(errors, ('`%s` must be a table, got %s'):format(path, type(user)))
    return
  end

  for key, value in pairs(user) do
    local where = join(path, key)
    local default = defaults[key]

    if default == nil then
      table.insert(errors, ('unknown option `%s`'):format(where))
    elseif freeform[where] then
      if type(value) ~= 'table' then
        table.insert(errors, ('`%s` must be a table, got %s'):format(where, type(value)))
      end
    elseif where == 'ui.winbar' then
      if type(value) == 'table' and not vim.islist(value) then
        validate(value, winbar_defaults, where, errors)
      elseif type(value) ~= 'boolean' then
        table.insert(errors, ('`%s` must be a boolean or table, got %s'):format(where, type(value)))
      end
    elseif type(default) == 'table' and not vim.islist(default) then
      validate(value, default, where, errors)
    elseif type(value) ~= type(default) then
      table.insert(errors, ('`%s` must be a %s, got %s'):format(where, type(default), type(value)))
    elseif where == 'ui.drawer.position' and value ~= 'left' and value ~= 'right' then
      table.insert(errors, "`ui.drawer.position` must be 'left' or 'right'")
    elseif
      where == 'ui.picker'
      and value ~= 'auto'
      and value ~= 'snacks'
      and value ~= 'telescope'
      and value ~= 'fzf-lua'
      and value ~= 'select'
    then
      table.insert(
        errors,
        "`ui.picker` must be 'auto', 'snacks', 'telescope', 'fzf-lua', or 'select'"
      )
    end
  end
end

---@private
---@param opts table Configuration as passed to `setup()`.
---@return string[]
function M.validate(opts)
  local errors = {}
  validate(opts, M.defaults, '', errors)

  table.sort(errors)
  return errors
end

---@private
---@param opts table|nil Configuration as passed to `setup()`.
---@return table config
---@return string[] errors
function M.apply(opts)
  opts = opts or {}
  local errors = M.validate(opts)
  M.current = vim.tbl_deep_extend('force', vim.deepcopy(M.defaults), opts)
  if type(M.current.ui.winbar) == 'table' then
    M.current.ui.winbar =
      vim.tbl_extend('force', vim.deepcopy(winbar_defaults), M.current.ui.winbar)
  end
  return M.current, errors
end

---@private
---@return table config
function M.get()
  return M.current
end

---@private
---@param part string One of `'editor'`, `'result'`, or `'show_connection'`.
---@return boolean
function M.winbar(part)
  local winbar = M.get().ui.winbar
  if type(winbar) == 'boolean' then
    return winbar
  end
  if type(winbar) == 'table' then
    if winbar[part] == nil then
      return true
    end
    return winbar[part] == true
  end
  return true
end

---@private
---@return string|string[] style
function M.border()
  local style = M.get().ui.border
  if style ~= 'default' then
    return style
  end

  local winborder = vim.fn.exists('+winborder') == 1 and vim.o.winborder or ''
  if winborder == '' then
    return 'default'
  end
  if winborder:find(',', 1, true) then
    return vim.split(winborder, ',', { plain = true })
  end
  return winborder
end

return M
