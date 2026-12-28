--- The result grid.

local M = {}

local utils = require('sqmeow.core.utils')
local icons = require('sqmeow.core.icons')
local Table = require('sqmeow.ui.table')

local win = nil
--- The float the grid is in, when it is not in its split.
local popup = nil
--- The sticky header window when scrolling down. It shows the grid's own buffer.
local sticky_win = nil
--- Table-info line highlights.
local info_ns = vim.api.nvim_create_namespace('sqmeow-info')

---@class sqmeow.TabView
---@field topline integer|nil
---@field lnum integer|nil

---@class sqmeow.ResultTab
---@field key string|nil
---@field title string|nil
---@field buf integer
---@field call sqmeow.CallSummary|nil
---@field page { offset: integer, rows: table[], indices: integer[] }
---@field content_widths table<integer, integer>
---@field has_grid boolean
---@field info_line boolean
---@field loaded integer|nil The call id whose page is currently loaded.
---@field view sqmeow.TabView|nil Saved window view when inactive.
---@field needs_render boolean|nil

--- Open result tabs, in creation order, and the active one.
---@type sqmeow.ResultTab[]
local tabs = {}
---@type sqmeow.ResultTab|nil
local current = nil
local tab_seq = 0

--- Letters the winbar shows while picking a tab, and what each letter selects.
local PICK_KEYS = 'abcdefghijklmnopqrstuvwxyz'
local pick_action = nil
local pick_targets = {}

local function blank_page()
  return { offset = 0, rows = {}, indices = {} }
end

--- How each result is shown, by call id.
local specs = {}
--- Previous free-form views awaiting asynchronous Polars validation, by call id.
local pending_views = {}
local view_summaries = {}
--- Page/cursor bookmarks awaiting local filtering after a refresh.
local resuming_views = {}
--- Calls this session has rendered, including ones whose tab was closed.
local seen_calls = {}

--- A view to put on the next result, and the call it is waiting for.
local carried, pending = nil, nil
--- Where the page and cursor were, for the next result to open at.
local resume = nil

--- How many lines the grid opens with before the first row: the column names, and the rule.
local HEADER_LINES = 2

--- Where the grid puts its highlights.
local NAMESPACE = vim.api.nvim_create_namespace('sqmeow')

--- The table grid, lazily created on the first draw.
local tbl = nil

-- Forward declarations used by autocommands.
local update_sticky, close_sticky
local clear_hover
local hover_close

---@return sqmeow.ResultTab
local function new_tab()
  tab_seq = tab_seq + 1
  local handle = require('sqmeow.ui.buffer').scratch('sqmeow://result/' .. tab_seq, 'sqmeow-result')
  local tab = {
    key = nil,
    title = 'Result',
    buf = handle,
    call = nil,
    page = blank_page(),
    content_widths = {},
    has_grid = false,
    info_line = false,
    loaded = nil,
    view = nil,
  }
  table.insert(tabs, tab)
  current = tab
  require('sqmeow.keymap').apply('result', handle, M.actions)

  local group = vim.api.nvim_create_augroup('sqmeow_result_' .. handle, { clear = true })
  vim.api.nvim_create_autocmd({ 'CursorMoved', 'CursorMovedI', 'BufEnter' }, {
    group = group,
    buffer = handle,
    callback = function()
      if current and current.buf == handle then
        M.update_winbar(require('sqmeow.core.state').call)
        update_sticky()
      end
    end,
  })
  vim.api.nvim_create_autocmd('WinScrolled', {
    group = group,
    callback = function()
      if win and current and utils.shows(win, current.buf) then
        update_sticky()
      end
    end,
  })
  vim.api.nvim_create_autocmd('VimResized', {
    group = group,
    callback = function()
      if win and current and utils.shows(win, current.buf) then
        update_sticky()
        M.update_winbar(require('sqmeow.core.state').call)
      end
    end,
  })
  vim.api.nvim_create_autocmd('WinClosed', {
    group = group,
    callback = function(args)
      if win and (tonumber(args.match) == win or args.match == tostring(win)) then
        close_sticky()
        clear_hover()
      end
    end,
  })
  vim.api.nvim_create_autocmd({ 'BufHidden', 'BufDelete', 'BufUnload' }, {
    group = group,
    buffer = handle,
    callback = close_sticky,
  })
  return tab
end

---@return sqmeow.ResultTab
local function ensure_tab()
  if current and current.buf and utils.buf_valid(current.buf) then
    return current
  end
  if current then
    for index, tab in ipairs(tabs) do
      if tab == current then
        table.remove(tabs, index)
        break
      end
    end
  end
  return new_tab()
end

local function default_title(summary)
  local sql = summary and (summary.statement or summary.sql)
  if sql and vim.trim(sql) ~= '' then
    local first = vim.trim(vim.split(sql, '\n', { plain = true })[1] or '') --[[@as string]]
    first = first:gsub('%s+', ' ')
    return utils.truncate(first, 32, '…')
  end
  return 'Result'
end

local function find_tab(key)
  for _, tab in ipairs(tabs) do
    if tab.key == key then
      return tab
    end
  end
end

local function find_tab_by_call(id)
  if not id then
    return nil
  end
  for _, tab in ipairs(tabs) do
    if tab.call and tab.call.call_id == id then
      return tab
    end
  end
end

--- Whether results keep separate tabs, or each replaces the one on screen.
---@return boolean
local function multiple_tabs()
  return require('sqmeow.config').get().ui.result.multiple_tabs ~= false
end

---@return sqmeow.ResultTab
local function tab_for(summary, opts)
  opts = opts or {}
  if not multiple_tabs() then
    return ensure_tab()
  end
  local key = opts.key or (summary and summary.tab_key)
  local title = opts.title or (summary and summary.tab_title)
  local id = summary and summary.call_id
  local found
  if key then
    found = find_tab(key)
  end
  if not found and id then
    found = find_tab_by_call(id)
  end
  if not found then
    if key then
      -- Adopt an empty scratch tab for the first keyed result.
      for _, tab in ipairs(tabs) do
        if not tab.key and not tab.call then
          found = tab
          found.key = key
          break
        end
      end
      if not found then
        found = new_tab()
        found.key = key
        found.title = title or default_title(summary)
      end
    else
      found = ensure_tab()
    end
  end
  if title and title ~= '' then
    found.title = title
  elseif not found.title or found.title == '' then
    found.title = default_title(summary)
  end
  return found
end

--- Save the active tab's window view before showing another one.
local function save_view(tab)
  if
    tab
    and win
    and vim.api.nvim_win_is_valid(win)
    and vim.api.nvim_win_get_buf(win) == tab.buf
  then
    tab.view = vim.api.nvim_win_call(win, vim.fn.winsaveview)
  end
end

local function activate_tab(tab)
  if not tab then
    return
  end
  if current ~= tab then
    require('sqmeow.ui.filter').close()
    save_view(current)
    close_sticky()
    current = tab
    require('sqmeow.core.state').call = tab.call
  end
  if win and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) ~= tab.buf then
    require('sqmeow.ui.layout').set_buffer(win, tab.buf)
  end
  if M.update_winbar then
    M.update_winbar(tab.call)
  end
end

--- Close the sticky header window and keep the shared grid buffer.
function close_sticky()
  if sticky_win and vim.api.nvim_win_is_valid(sticky_win) then
    pcall(vim.api.nvim_win_close, sticky_win, true)
  end
  sticky_win = nil
end

--- Open the header float over `grid`, or nil when Neovim refuses to place it.
---@return integer row
---@return integer height
local function sticky_geometry()
  local height = current and current.info_line and 2 or 1
  -- `row = 0` starts just below the winbar.
  return 0, height
end

local function open_sticky(grid, width, row, height)
  local handle = current and current.buf
  if not handle then
    return nil
  end
  local before = {}
  for _, id in ipairs(vim.api.nvim_list_wins()) do
    before[id] = true
  end
  -- Keep the result buffer current so switching buffers cannot restore its saved winbar.
  -- Set options below instead of using 'minimal', which can validate an inherited winbar
  -- before we clear it on Neovim 0.10.
  local ok, id = pcall(vim.api.nvim_win_call, grid, function()
    return vim.api.nvim_open_win(handle, false, {
      relative = 'win',
      win = grid,
      row = row,
      col = 0,
      width = width,
      height = height,
      focusable = false,
      -- Override 'winborder' so the header looks like part of the grid.
      border = 'none',
      noautocmd = true,
      zindex = 45,
    })
  end)
  if ok and type(id) == 'number' and vim.api.nvim_win_is_valid(id) then
    return id
  end
  -- Neovim can create the float before reporting an error. Recover a matching
  -- window created by this call and leave existing previews alone.
  for _, created in ipairs(vim.api.nvim_list_wins()) do
    if not before[created] and vim.api.nvim_win_is_valid(created) then
      local cfg = vim.api.nvim_win_get_config(created)
      if
        vim.api.nvim_win_get_buf(created) == handle
        and cfg.relative == 'win'
        and cfg.win == grid
        and cfg.row == row
        and cfg.col == 0
        and cfg.width == width
        and cfg.height == height
        and cfg.zindex == 45
        and cfg.focusable == false
      then
        pcall(vim.api.nvim_win_close, created, true)
      end
    end
  end
  return nil
end

--- Update or create the sticky header float once the column-name row scrolls out of view.
--- The separator line does not take part in that decision and does not occupy the float: it just
--- scrolls away like any other row.
function update_sticky()
  local config = require('sqmeow.config').get()
  if not (config.ui and config.ui.result and config.ui.result.sticky_header) then
    close_sticky()
    return
  end

  if not (current and current.has_grid and win and utils.shows(win, current.buf)) then
    close_sticky()
    return
  end

  local w0 = vim.api.nvim_win_call(win, function()
    return vim.fn.line('w0')
  end)

  -- Pin the info and header rows once scrolled away.
  if w0 <= 1 then
    close_sticky()
    return
  end

  local win_w = vim.api.nvim_win_get_width(win)
  local row, height = sticky_geometry()
  local view = vim.api.nvim_win_call(win, vim.fn.winsaveview)
  -- The header shares the grid buffer and highlights. Match the number, sign,
  -- and fold columns so the header stays aligned with the data.

  if not sticky_win or not vim.api.nvim_win_is_valid(sticky_win) then
    local id = open_sticky(win, win_w, row, height)
    if not id then
      return
    end
    sticky_win = id
    local wo = vim.wo[sticky_win]
    -- Match the grid's colours instead of NormalFloat's own shade.
    wo.winhighlight = 'NormalFloat:Normal'
    wo.winbar = ''
    wo.scrolloff = 0
    wo.sidescrolloff = 0
    -- The grid's cursor and its own decoration do not belong on the pinned header.
    wo.cursorline = false
    wo.cursorcolumn = false
    wo.colorcolumn = ''
    wo.spell = false
  else
    vim.api.nvim_win_set_config(sticky_win, {
      relative = 'win',
      win = win,
      row = row,
      col = 0,
      width = win_w,
      height = height,
    })
  end

  if sticky_win and vim.api.nvim_win_is_valid(sticky_win) then
    -- Match the grid's gutter and text rendering so columns line up.
    local src = vim.wo[win]
    local wo = vim.wo[sticky_win]
    wo.wrap = src.wrap
    wo.breakindent = src.breakindent
    wo.list = src.list
    wo.listchars = src.listchars
    wo.conceallevel = src.conceallevel
    wo.number = src.number
    wo.relativenumber = src.relativenumber
    wo.numberwidth = src.numberwidth
    wo.signcolumn = src.signcolumn
    wo.foldcolumn = src.foldcolumn
    wo.statuscolumn = src.statuscolumn
    -- A closed fold over the header would hide it and shift topline off the first rows.
    wo.foldenable = false

    -- Keep info and header rows visible, following horizontal scroll.
    pcall(vim.api.nvim_win_set_cursor, sticky_win, { 1, 0 })
    vim.api.nvim_win_call(sticky_win, function()
      vim.fn.winrestview({ topline = 1, leftcol = view.leftcol, skipcol = 0 })
    end)
  end
end

--- How many rows fit in one page.
---@return integer
local function page_size()
  return math.max(require('sqmeow.config').get().ui.result.page_size, 1)
end

--- A view that shows everything as the query returned it.
local function fresh()
  return {
    filters = {},
    sort = {},
    hidden = {},
    where = '',
    order_by = '',
    group_by = '',
    aggregates = '',
    having = '',
  }
end

--- How the current result is shown. `where` and `order_by` are run in its query, which `base`
--- holds as written once it has been filtered.
---@return { filters: table[], sort: table[], hidden: table<integer, boolean>, where: string, order_by: string, group_by: string, aggregates: string, having: string, base: string|nil }
function M.spec()
  local call = require('sqmeow.core.state').call
  local id = call and call.call_id
  if not id then
    return fresh()
  end
  specs[id] = specs[id] or fresh()
  return specs[id]
end

--- Forget everything kept by call id, for an engine that numbers its calls from one again.
function M.forget()
  specs, carried, pending, resume = {}, nil, nil, nil
  seen_calls = {}
  pending_views = {}
  view_summaries = {}
  resuming_views = {}
  close_sticky()
  clear_hover()
  for _, tab in ipairs(tabs) do
    if tab.buf and vim.api.nvim_buf_is_valid(tab.buf) then
      pcall(vim.api.nvim_buf_delete, tab.buf, { force = true })
    end
  end
  tabs, current = {}, nil
  pcall(require('sqmeow.ui.edit').forget)
  if win and vim.api.nvim_win_is_valid(win) then
    local tab = ensure_tab()
    pcall(vim.api.nvim_win_set_buf, win, tab.buf)
  end
end

--- Round a duration for display, keeping it short without lying about the magnitude.
---@param ms integer
---@return string
function M.format_duration(ms)
  if ms < 1000 then
    return ('%dms'):format(ms)
  end
  return ('%.2fs'):format(ms / 1000)
end

--- How many pages a result has, and which one is showing.
---@param summary sqmeow.CallSummary|nil
---@return integer page
---@return integer pages
function M.pages(summary)
  local rows = summary and (summary.view_rows or summary.rows) or 0
  local size = page_size()
  local pages = math.max(math.ceil(rows / size), 1)
  local offset = current and current.page.offset or 0
  return math.min(math.floor(offset / size) + 1, pages), pages
end

--- Describe a result for the winbar.
---@param summary sqmeow.CallSummary|nil
---@return string
---@param highlight boolean|nil Colour the icons with winbar markup, for drawing in a winbar.
function M.describe(summary, highlight)
  if not summary then
    return 'sqmeow'
  end

  if summary.state == 'executing' then
    return 'running…'
  end

  -- Which statement's result this is, when several returned rows.
  local position
  for index, entry in ipairs(summary.results or {}) do
    if entry.call_id == summary.call_id then
      position = ('result %d/%d'):format(index, #summary.results)
    end
  end
  if summary.state == 'error' then
    -- The result buffer below shows the full error.
    local message = vim.split(summary.error or 'unknown', '\n', { plain = true })[1]
    if highlight then
      message = message:gsub('%%', '%%%%')
    end
    return (position and position .. '  ' or '') .. 'error: ' .. message
  end
  if summary.state == 'cancelled' then
    return 'cancelled'
  end

  local parts = { position }
  if summary.aggregate_pending then
    table.insert(parts, 'aggregating…')
  end

  if summary.rows and summary.rows > 0 then
    table.insert(parts, ('%d row%s'):format(summary.rows, summary.rows == 1 and '' or 's'))
  elseif summary.affected then
    table.insert(
      parts,
      ('%d row%s affected'):format(summary.affected, summary.affected == 1 and '' or 's')
    )
  else
    table.insert(parts, 'no rows')
  end

  if summary.truncated then
    table.insert(parts, 'truncated')
  end
  if summary.aggregated then
    table.insert(
      parts,
      ('aggregate · read-only · %d source rows'):format(summary.source_rows or 0)
    )
  end
  if summary.view_rows then
    table.insert(parts, ('%d shown'):format(summary.view_rows))
  end

  local spec = summary.call_id and specs[summary.call_id]
  if spec then
    local function clause(label, text)
      if vim.fn.strchars(text) > 40 then
        text = vim.fn.strcharpart(text, 0, 39) .. '…'
      end
      -- A winbar reads `%` as the start of an item.
      table.insert(parts, label .. (highlight and text:gsub('%%', '%%%%') or text))
    end
    if (spec.where or '') ~= '' then
      clause('where ', spec.where)
    end
    if (spec.group_by or '') ~= '' then
      clause('group by ', spec.group_by)
    end
    if (spec.having or '') ~= '' then
      clause('having ', spec.having)
    end

    local keys = {}
    for _, key in ipairs(spec.sort) do
      local column = summary.columns and summary.columns[key.column + 1]
      table.insert(keys, (column and column.name or '?') .. (key.descending and '↓' or '↑'))
    end
    if (spec.order_by or '') ~= '' then
      clause('order by ', spec.order_by)
    elseif #keys > 0 then
      table.insert(parts, 'sorted by ' .. table.concat(keys, ', '))
    end
    local hidden = vim.tbl_count(spec.hidden)
    if hidden > 0 then
      table.insert(parts, ('%d hidden'):format(hidden))
    end
  end

  local changes = require('sqmeow.ui.edit').count(summary.call_id)
  if summary.call_id and require('sqmeow.ui.edit').applying() == summary.call_id then
    table.insert(parts, 'applying…')
  elseif changes > 0 then
    local text = ('%d change%s'):format(changes, changes == 1 and '' or 's')
    local review = require('sqmeow.keymap').lhs('result', 'review')
    if review then
      text = ('%s (%s review)'):format(text, highlight and review:gsub('%%', '%%%%') or review)
    end
    table.insert(parts, highlight and ('%%#SqmeowWinbarChanges#%s%%*'):format(text) or text)
  end

  local page_current, total = M.pages(summary)
  if total > 1 then
    table.insert(parts, ('page %d/%d'):format(page_current, total))
  end
  if summary.elapsed_ms then
    local elapsed = M.format_duration(summary.elapsed_ms)
    local icon, group = require('sqmeow.core.icons').get('elapsed')
    if icon ~= '' then
      icon = highlight and ('%%#%s#%s%%*'):format(group, icon) or icon
      elapsed = icon .. ' ' .. elapsed
    end
    table.insert(parts, elapsed)
  end
  -- Archived rows may differ from the current table.
  if summary.ran_at then
    table.insert(parts, 'ran ' .. require('sqmeow.ui.log').ago(summary.ran_at))
  end

  return table.concat(parts, '  ')
end

--- The buffer the active tab's grid is drawn into.
---@return integer
function M.buffer()
  return ensure_tab().buf
end

--- The key and title of the active result tab, when it has one.
---@return { key: string|nil, title: string|nil }|nil
function M.current_tab()
  if not current then
    return nil
  end
  return { key = current.key, title = current.title }
end

--- The tab key naming a relation's result, whichever surface opened it.
---@param conn_id integer
---@param label string Relation label, `schema.name` or just `name`.
---@return string
function M.table_tab_key(conn_id, label)
  return ('table:%s:%s'):format(conn_id, label)
end

--- Show a tab that is (or just became) current: render it when its page is
--- stale or unloaded, else restore its saved view. `M.update_winbar` also
--- redraws when the shared table still points at another tab's buffer.
---@param tab sqmeow.ResultTab
local function show_tab(tab)
  if tab.needs_render and tab.call then
    tab.needs_render = nil
    M.render(tab.call)
  elseif
    tab.call
    and tab.call.state == 'done'
    and tab.call.columns
    and #tab.call.columns > 0
    and tab.loaded ~= tab.call.call_id
  then
    M.render(tab.call)
  else
    if tab.view and win and vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_call, win, function()
        vim.fn.winrestview(tab.view)
      end)
    end
    M.update_winbar(tab.call)
    update_sticky()
  end
end

local function focus_tab_object(tab)
  if not tab then
    return false
  end
  M.open()
  if current ~= tab then
    activate_tab(tab)
    show_tab(tab)
  end
  if win and vim.api.nvim_win_is_valid(win) then
    vim.api.nvim_set_current_win(win)
  end
  return true
end

--- Focus an open result tab by key, opening the result window.
---@param key string
---@return boolean focused
function M.focus_tab(key)
  return focus_tab_object(find_tab(key))
end

--- The call summary held by the tab for `call_id`, if any.
---@param call_id integer|nil
---@return sqmeow.CallSummary|nil
function M.summary_for(call_id)
  local tab = find_tab_by_call(call_id)
  return tab and tab.call
end

--- Whether this session has rendered `call_id`, even if its tab is closed.
---@param call_id integer|nil
---@return boolean
function M.seen_call(call_id)
  return call_id ~= nil and seen_calls[call_id] == true
end

--- Focus the tab holding `call_id`, if one exists.
---@param call_id integer
---@return boolean focused
function M.focus_tab_by_call(call_id)
  return focus_tab_object(find_tab_by_call(call_id))
end

--- The call id held by the tab with `key`, if any.
---@param key string
---@return integer|nil
function M.call_id_for_key(key)
  local tab = find_tab(key)
  return tab and tab.call and tab.call.call_id or nil
end

--- Update a call that belongs to a background tab without stealing focus.
---@param summary sqmeow.CallSummary
function M.update_call(summary)
  local tab = find_tab_by_call(summary.call_id)
  if not tab then
    return
  end
  tab.call = summary
  if tab == current then
    require('sqmeow.core.state').call = summary
    M.render(summary)
  else
    tab.needs_render = true
  end
end

--- Move to the next or previous result tab.
---@param step integer
function M.switch_tab(step)
  if not multiple_tabs() or #tabs < 2 then
    return
  end
  local at = 1
  for index, tab in ipairs(tabs) do
    if tab == current then
      at = index
      break
    end
  end
  local target = tabs[(at - 1 + step) % #tabs + 1]
  if target and target ~= current then
    focus_tab_object(target)
  end
end

--- Focus a tab from a click on the winbar tab strip.
---@param index integer One-based tab number, passed through the winbar's `%N@` minwid.
function M.click_tab(index)
  focus_tab_object(tabs[tonumber(index) or 0])
end

-- -- drawing ---------------------------------------------------------------------------------

--- What a cell reads as in the grid.
---@param value any
---@param null_text string
---@return string text
---@return boolean is_null
local function cell_text(value, null_text)
  if value == nil or value == vim.NIL then
    return null_text, true
  end
  if type(value) == 'boolean' then
    return value and 'true' or 'false', false
  end
  if type(value) == 'table' and value.sql then
    value = '= ' .. value.sql
  end
  local text = tostring(value):gsub('\n', '\\n'):gsub('\r', '\\r'):gsub('\t', '\\t')
  return text, false
end

--- The highlight a value's kind gives its text, if any.
---@param value any
---@param is_null boolean
---@param numeric boolean|nil
---@return string|nil
local function type_group(value, is_null, numeric)
  if is_null then
    return 'SqmeowNull'
  end
  if type(value) == 'table' and value.sql then
    return 'SqmeowExpression'
  end
  if numeric then
    return 'SqmeowNumber'
  end
end

--- The characters the grid is drawn with.
local function glyphs()
  return require('sqmeow.config').get().icons.grid
end

--- What each shown column of a result is drawn as.
---@param columns table[] As the engine described them.
---@param hidden table<integer, boolean> Zero-based columns left out.
---@param tab sqmeow.ResultTab
---@return table[]
local function measure(columns, hidden, tab)
  local config = require('sqmeow.config').get()

  local cap = math.max(config.ui.result.max_column_width, 1)
  local null_text = config.ui.result.null_text

  local measured = {}
  for index, column in ipairs(columns) do
    if not hidden[index - 1] then
      -- The icon says what the column holds, or which key it is.
      local icon, icon_group
      if config.ui.result.column_icons then
        local glyph, group = icons.get(column.key or column.class or 'unknown')
        if glyph ~= ' ' then
          icon, icon_group = glyph, group
        end
      end

      local name = utils.truncate(column.name, cap, glyphs().ellipsis)
      local header = vim.api.nvim_strwidth(name)
      if icon then
        -- The text width cap does not include the header icon.
        header = header + vim.api.nvim_strwidth(icon) + 1
      end

      -- Measure the same text we draw, using Neovim's Unicode width rules.
      -- Keep widths from earlier pages so navigating back never shrinks columns.
      local content = tab.content_widths[index] or 0
      for _, row in ipairs(tab.page.rows) do
        local text, is_null = cell_text(row[index], null_text)
        if not is_null then
          content = math.max(content, vim.api.nvim_strwidth(text))
        end
      end
      tab.content_widths[index] = content
      if column.nulls then
        content = math.max(content, vim.api.nvim_strwidth(null_text))
      end

      table.insert(measured, {
        index = index,
        name = name,
        icon = icon,
        icon_group = icon_group,
        numeric = column.numeric == true,
        width = math.max(math.min(content, cap), header),
      })
    end
  end

  return measured
end

--- How a result that is a query plan reads as lines, or nil for any other result.
---@param call table
---@param tab sqmeow.ResultTab
---@return string[]|nil
local function plan_lines(call, tab)
  if not (call.sql and call.sql:match('^%s*[Ee][Xx][Pp][Ll][Aa][Ii][Nn]%s')) then
    return nil
  end
  local names = table.concat(
    vim.tbl_map(function(column)
      return column.name
    end, call.columns),
    ','
  )

  local lines = {}
  if names == 'id,parent,notused,detail' then
    local depth = {}
    for _, row in ipairs(tab.page.rows) do
      depth[row[1]] = (depth[row[2]] or -1) + 1
      table.insert(lines, ('  '):rep(depth[row[1]]) .. tostring(row[4]))
    end
    return lines
  end
  -- DuckDB puts its whole plan in the second column of one row.
  if names == 'explain_key,explain_value' then
    local row = require('sqmeow.rpc.client').request('row', { call_id = call.call_id, row = 0 })
    if row and row[2] and not row[2].is_null then
      return vim.split(row[2].value, '\n', { plain = true })
    end
  end
  if #call.columns ~= 1 then
    return nil
  end

  -- A plan in one value, such as MySQL's `FORMAT=TREE`, spans lines the grid's rows flatten.
  if call.rows == 1 then
    local row = require('sqmeow.rpc.client').request('row', { call_id = call.call_id, row = 0 })
    if row and row[1] and not row[1].is_null then
      return vim.split(row[1].value, '\n', { plain = true })
    end
  end
  for _, row in ipairs(tab.page.rows) do
    table.insert(lines, row[1] == vim.NIL and '' or tostring(row[1]))
  end
  return lines
end

--- Clear table state after non-grid content replaced the buffer.
local function reset_table_layout(tab, handle)
  tab.has_grid = false
  tab.info_line = false
  if tbl then
    tbl:set_buffer(handle)
  end
end

--- Draw the rows this window is showing, with the changes staged against them.
---@param summary sqmeow.CallSummary|nil
local function draw(summary)
  local tab = current or ensure_tab()
  local call = summary or tab.call or require('sqmeow.core.state').call
  local page = tab.page
  local edit = require('sqmeow.ui.edit')
  local handle = tab.buf

  vim.bo[handle].modifiable = true
  vim.api.nvim_buf_clear_namespace(handle, NAMESPACE, 0, -1)
  vim.api.nvim_buf_clear_namespace(handle, info_ns, 0, -1)

  -- A result the engine evicted is shown as stale until it is rerun or restored.
  if call and call.stale then
    reset_table_layout(tab, handle)
    local line = 'result is no longer held by the engine; rerun the query to refresh'
    vim.api.nvim_buf_set_lines(handle, 0, -1, false, { line })
    vim.api.nvim_buf_set_extmark(handle, NAMESPACE, 0, 0, {
      end_col = #line,
      hl_group = 'Comment',
    })
    vim.bo[handle].modifiable = false
    return
  end

  -- A failed query's error is shown here, where its rows would have been, and nowhere else.
  if call and call.state == 'error' then
    reset_table_layout(tab, handle)
    local lines = vim.split(call.error or 'the query failed', '\n')
    vim.api.nvim_buf_set_lines(handle, 0, -1, false, lines)
    for row, text in ipairs(lines) do
      vim.api.nvim_buf_set_extmark(handle, NAMESPACE, row - 1, 0, {
        end_col = #text,
        hl_group = 'SqmeowError',
      })
    end
    vim.bo[handle].modifiable = false
    return
  end

  if not (call and call.columns and #call.columns > 0) then
    reset_table_layout(tab, handle)
    if call and not require('sqmeow.config').winbar('result') then
      local line = M.describe(call, false)
      vim.api.nvim_buf_set_lines(handle, 0, -1, false, { line })
      local hl = call.state == 'executing' and 'Comment' or 'SqmeowSignAdded'
      vim.api.nvim_buf_set_extmark(handle, NAMESPACE, 0, 0, {
        end_col = #line,
        hl_group = hl,
      })
    else
      vim.api.nvim_buf_set_lines(handle, 0, -1, false, {})
    end
    vim.bo[handle].modifiable = false
    return
  end

  local plan = plan_lines(call, tab)
  if plan then
    reset_table_layout(tab, handle)
    vim.api.nvim_buf_set_lines(handle, 0, -1, false, plan)
    vim.bo[handle].modifiable = false
    return
  end

  local measured = measure(call.columns, M.spec().hidden, tab)
  local null_text = require('sqmeow.config').get().ui.result.null_text
  -- Read-only columns are dimmed only where others can be edited.
  local editable = vim.iter(call.columns):any(function(column)
    return column.editable
  end)

  local marks = require('sqmeow.config').get().icons.edit
  --- A configured marker, or a blank one when it would not fit the grid's one-column gutter.
  local function marker(name)
    local text = marks[name] or ''
    return vim.api.nvim_strwidth(text) == 1 and text or ' '
  end

  --- The marker and line highlight of a row with staged changes.
  ---@param row sqmeow.Table.Row
  ---@return sqmeow.Table.RowMark|nil
  local function row_mark(row)
    if row.index > #page.rows then
      return { mark = marker('added'), mark_hl = 'SqmeowSignAdded', line_hl = 'SqmeowInserted' }
    end
    local absolute = page.indices[row.index]
    if not absolute then
      return nil
    end
    if edit.deleted(absolute) then
      return {
        mark = marker('deleted'),
        mark_hl = 'SqmeowSignDeleted',
        line_hl = 'SqmeowDeleted',
      }
    end
    if edit.changed(absolute) then
      return {
        mark = marker('changed'),
        mark_hl = 'SqmeowSignChanged',
        line_hl = 'SqmeowChangedRow',
      }
    end
  end

  --- Build column definitions for the table module.
  ---@return table[]
  local function build_columns()
    local columns = {}
    for _, column in ipairs(measured) do
      -- The header includes the type/key icon when configured.
      local header_content = {}
      if column.icon then
        table.insert(header_content, { column.icon, column.icon_group })
        table.insert(header_content, { ' ' })
      end
      local described = call.columns[column.index]
      table.insert(header_content, {
        column.name,
        (editable and not (described and described.editable)) and 'SqmeowReadOnly'
          or 'SqmeowHeader',
      })

      -- Each column index is captured by the closures below.
      local col_index = column.index
      table.insert(columns, {
        id = tostring(col_index),
        header = header_content,
        width = column.width,
        align = column.numeric and 'right' or 'left',
        accessor_fn = function(row)
          return row[col_index]
        end,
        --- The cell callback resolves the edit state: deleted rows, staged changes,
        --- inserted rows, nulls, and the type highlight.
        cell = function(info)
          local row_pos = info.row.index
          local raw = info.row.original

          if row_pos <= #page.rows then
            local absolute = page.indices[row_pos]
            local value = raw[col_index]
            local staged = false
            if absolute then
              local changed, has = edit.staged(absolute, col_index - 1)
              if has then
                value, staged = changed, true
              end
            end

            local text, is_null = cell_text(value, null_text)
            if absolute ~= nil and edit.deleted(absolute) then
              return { text, 'SqmeowDeletedText' }
            end
            -- A marked row's line highlight shows through plain text.
            local plain = absolute ~= nil and edit.changed(absolute) and nil or 'SqmeowText'
            return {
              text,
              type_group(value, is_null, column.numeric) or plain,
              fill = staged and 'SqmeowChanged' or nil,
            }
          else
            -- Staged inserts sit below the page rows.
            local insert_pos = row_pos - #page.rows
            local values = edit.inserts()[insert_pos]
            local value = values and values[col_index - 1] or nil
            if value == nil then
              return ''
            end
            local text, is_null = cell_text(value, null_text)
            return { text, type_group(value, is_null, column.numeric) }
          end
        end,
      })
    end
    return columns
  end

  --- Assemble the data the table module draws: page rows followed by inserts.
  ---@return table[]
  local function build_data()
    local data = {}
    for i, row in ipairs(page.rows) do
      data[i] = row
    end
    for _, values in ipairs(edit.inserts()) do
      table.insert(data, values)
    end
    return data
  end

  local old_info = tab.info_line
  local want_info = multiple_tabs() and #tabs >= 2
  local top = want_info and 1 or 0
  local shown = win and vim.api.nvim_win_is_valid(win) and utils.shows(win, handle)
  local saved_view, saved_cursor
  if old_info ~= want_info and shown then
    saved_view = vim.api.nvim_win_call(win, vim.fn.winsaveview)
    saved_cursor = vim.api.nvim_win_get_cursor(win)
  end

  -- Clear any non-grid content (errors, plans, or winbar-disabled status lines) before rendering the table.
  if not tab.has_grid then
    vim.api.nvim_buf_set_lines(handle, 0, -1, false, {})
  end

  -- The table instance is created once and reconfigured per draw.
  if tbl and tbl.bufnr ~= handle then
    tbl:set_buffer(handle)
  end
  if not tbl then
    tbl = Table.new({
      bufnr = handle,
      ns_id = NAMESPACE,
      columns = build_columns(),
      data = build_data(),
      trim = true,
      row_mark = row_mark,
    })
  else
    tbl.trim = true
    tbl.row_mark = row_mark
    tbl:set_columns(build_columns())
    tbl:set_data(build_data())
  end

  -- Reserve the first line for table info with multiple tabs.
  if want_info and not old_info then
    if vim.api.nvim_buf_line_count(handle) == 0 then
      vim.api.nvim_buf_set_lines(handle, 0, -1, false, { '' })
    else
      vim.api.nvim_buf_set_lines(handle, 0, 1, false, { '' })
    end
  end

  tbl:set_top(top)
  tbl:render()
  tab.has_grid = true
  tab.info_line = want_info
  vim.bo[handle].modifiable = false

  if saved_view then
    local delta = top - (old_info and 1 or 0)
    saved_view.topline = math.max((saved_view.topline or 1) + delta, 1)
    if saved_view.lnum then
      saved_view.lnum = math.max(saved_view.lnum + delta, 1)
    end
    local view = tab.view
    if view then
      local topline = math.max((view.topline or 1) + delta, 1)
      local lnum = view.lnum
      if lnum then
        lnum = math.max(lnum + delta, 1)
      end
      view.topline = topline
      view.lnum = lnum
    end
    if win and vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_call(win, function()
        vim.fn.winrestview(saved_view)
        local count = vim.api.nvim_buf_line_count(handle)
        local line = math.min(math.max((saved_cursor[1] or 1) + delta, 1), count)
        vim.api.nvim_win_set_cursor(win, { line, saved_cursor[2] or 0 })
      end)
    end
  end
end

--- Draw the page on screen again, after something about how it is shown changed.
function M.redraw()
  draw(require('sqmeow.core.state').call)
  M.update_winbar(require('sqmeow.core.state').call)
  update_sticky()
end

--- Ask the engine for a slice of the current result and draw it.
---@param offset integer Where in the view the page should start.
---@return boolean drawn
function M.show_page(offset)
  local state = require('sqmeow.core.state')
  local call = state.call
  if not (call and call.call_id) then
    return false
  end

  local size = page_size()
  local total = call.view_rows or call.rows or 0
  -- Clamp navigation to the first or last page.
  local last = math.max(math.ceil(total / size) - 1, 0) * size
  offset = math.max(math.min(offset, last), 0)

  local reply, err = require('sqmeow.rpc.client').request('rows', {
    call_id = call.call_id,
    offset = offset,
    limit = size,
  })
  if err or type(reply) ~= 'table' then
    -- A result the engine evicted is read back from where it was saved.
    if
      err
      and err:find('no longer held', 1, true)
      and call.archive
      and vim.uv.fs_stat(call.archive)
    then
      local connection = state.connections[call.conn_id]
      require('sqmeow.api.view').restore({
        result = call.archive,
        statement = call.statement,
        connection = connection and connection.name or call.connection,
        dialect = connection and connection.dialect or call.dialect,
        at = call.ran_at,
      }, { reuse_tab = true })
      return false
    end
    if err and err:find('no longer held', 1, true) then
      call.stale = true
      M.redraw()
    end
    utils.notify(err or 'the engine sent no rows', vim.log.levels.WARN)
    return false
  end

  -- Show the engine's view count only when it differs from the retained row count.
  call.stale = nil
  call.view_rows = reply.total ~= call.rows and reply.total or nil
  local tab = current or ensure_tab()
  tab.page = { offset = offset, rows = reply.rows or {}, indices = reply.indices or {} }
  tab.loaded = call.call_id
  M.redraw()
  return true
end

--- Apply the current result's filter and sort specification in the engine.
---@return boolean sent
function M.send_view(opts)
  opts = opts or {}
  local call = require('sqmeow.core.state').call
  if not (call and call.call_id) then
    return false
  end

  local spec = M.spec()
  local rpc = require('sqmeow.rpc.client')
  if (spec.aggregates or '') ~= '' and require('sqmeow.ui.edit').count() > 0 then
    utils.notify(
      'discard or apply staged edits before aggregating the snapshot',
      vim.log.levels.WARN
    )
    return false
  end
  local source_id = call.call_id
  -- Only a new query replaces the result and drops staged changes. Ask the same Rust
  -- router before prompting; the actual request rechecks if the connection changed.
  if opts.refresh and require('sqmeow.ui.edit').count() > 0 then
    local requested = vim.deepcopy(spec)
    local route, route_err =
      rpc.request('result_view_route', { call_id = source_id, refresh = true })
    if not route then
      utils.notify(route_err or 'the result cannot be refreshed', vim.log.levels.WARN)
      return false
    end
    if
      route == 'query'
      and require('sqmeow.ui.edit').settle(function()
        specs[call.call_id] = requested
        M.send_view(opts)
      end)
    then
      return false
    end
  end
  local base = spec.base or call.sql
  local reply, err = rpc.request('result_view', {
    call_id = source_id,
    refresh = opts.refresh,
    conn_id = call.conn_id,
    sql = base,
    inserted = opts.keep,
    filters = spec.filters,
    sort = spec.sort,
    where = spec.where,
    order_by = spec.order_by,
    group_by = spec.group_by,
    aggregates = spec.aggregates,
    having = spec.having,
  })
  if err then
    utils.notify(err, vim.log.levels.WARN)
    return false
  end
  call.aggregate_pending = (spec.aggregates or '') ~= ''
  if reply.route == 'query' then
    spec.base = base
    carried = vim.deepcopy(spec)
    local tab = current
    resume = opts.keep
        and {
          offset = tab and tab.page.offset or 0,
          cursor = M.window() and vim.api.nvim_win_get_cursor(win),
        }
      or nil
    local state = require('sqmeow.core.state')
    state.call = {
      call_id = reply.call_id,
      conn_id = call.conn_id,
      state = 'executing',
      statement = base,
      history = false,
      tab_key = tab and tab.key or nil,
      tab_title = tab and tab.title or nil,
    }
    M.render(state.call)
  else
    M.update_winbar(call)
  end
  return true
end

---@class sqmeow.ViewReply
---@field call_id integer
---@field rows integer|nil
---@field error string|nil
---@field summary sqmeow.CallSummary|nil
---@field aggregated boolean|nil
---@field source_rows integer|nil
---@field original_columns sqmeow.ResultColumn[]|nil

--- Apply the displayed schema without changing the original snapshot.
---@param call sqmeow.CallSummary
---@param payload sqmeow.ViewReply
local function apply_view_summary(call, payload, tab)
  if not payload.summary then
    return
  end
  local schema_changed = not vim.deep_equal(call.columns, payload.summary.columns)
  call.original_columns = payload.aggregated and payload.original_columns or nil
  call.columns = payload.summary.columns
  call.source = payload.summary.source
  call.rows = payload.summary.rows
  call.truncated = payload.summary.truncated
  call.capabilities = payload.summary.capabilities
  call.aggregated = payload.aggregated
  call.source_rows = payload.source_rows
  call.view_rows = payload.rows ~= call.rows and payload.rows or nil
  if tab then
    tab.content_widths = {}
  end
  if schema_changed then
    M.spec().hidden = {}
  end
end

--- The engine finished building a view.
---@param payload sqmeow.ViewReply
function M.on_view(payload)
  local state = require('sqmeow.core.state')
  local active = state.call
  local active_match = active and active.call_id == payload.call_id
  local tab = find_tab_by_call(payload.call_id)
  if active_match then
    active.aggregate_pending = nil
  elseif tab and tab.call then
    tab.call.aggregate_pending = nil
  end
  local at = resuming_views[payload.call_id]
  resuming_views[payload.call_id] = nil
  if payload.error then
    if pending_views[payload.call_id] then
      specs[payload.call_id] = pending_views[payload.call_id]
      if active_match then
        M.update_winbar(active)
      end
    end
    pending_views[payload.call_id] = nil
    if at then
      -- A refreshed schema can invalidate the old filter. Show the new original rows instead.
      local spec = specs[payload.call_id]
      spec.where, spec.order_by, spec.filters, spec.sort = '', '', {}, {}
      spec.group_by, spec.aggregates, spec.having = '', '', ''
      if active_match then
        M.show_page(at.offset)
      elseif tab and tab.call then
        tab.needs_render = true
      end
    end
    return utils.notify(payload.error, vim.log.levels.WARN)
  end
  pending_views[payload.call_id] = nil
  local call = active_match and active or (tab and tab.call) or state.call
  if payload.summary then
    local source = call and call.call_id == payload.call_id and call or nil
    if not source then
      for _, summary in ipairs(state.calls) do
        if summary.call_id == payload.call_id then
          source = summary
          break
        end
      end
    end
    local previous = view_summaries[payload.call_id]
    payload.original_columns = (previous and previous.original_columns)
      or (source and (source.original_columns or source.columns))
    view_summaries[payload.call_id] = payload
  end
  if call and call.call_id == payload.call_id then
    local owner = find_tab_by_call(payload.call_id)
      or (current and current.call == call and current)
      or nil
    apply_view_summary(call, payload, owner)
    call.view_rows = payload.rows ~= call.rows and payload.rows or nil
    if active_match and call == state.call then
      M.show_page(at and at.offset or 0)
      if at and at.cursor and M.window() then
        pcall(vim.api.nvim_win_set_cursor, win, at.cursor)
      end
    elseif owner then
      owner.call = call
      owner.needs_render = true
    end
  end
end

--- Whether a retained result can be filtered locally, preserving capability/RPC errors.
---@param call sqmeow.CallSummary|nil
---@return boolean
---@return string|nil error
function M.filterable(call)
  if not (call and call.call_id) then
    return false, 'there is no result to filter'
  end
  local flags, err = require('sqmeow.rpc.client').request('result_capabilities', {
    call_id = call.call_id,
  })
  if not flags then
    return false, err or 'the result capabilities could not be read'
  end
  return flags.filter == true, flags.filter ~= true and 'this result cannot be filtered' or nil
end

--- Polars column names, with numeric suffixes for duplicates.
---@param call { columns: sqmeow.ResultColumn[]|nil }
---@return string[]
function M.filter_names(call)
  local taken, names = {}, {}
  for index, column in ipairs(call.columns or {}) do
    local candidate, count = column.name, 1
    while taken[candidate:lower()] do
      count = count + 1
      candidate = ('%s_%d'):format(column.name, count)
    end
    taken[candidate:lower()] = true
    names[index] = candidate
  end
  return names
end

--- The result's source dialect, retained after disconnecting.
---@param call sqmeow.CallSummary|nil
---@return string|nil
function M.dialect(call)
  local connection = call
    and call.conn_id
    and require('sqmeow.core.state').connections[call.conn_id]
  return connection and connection.dialect or (call and call.dialect)
end

--- An identifier quoted for Polars SQL, independently of the original database.
---@param name string
---@return string
function M.quote(name)
  return '"' .. (name:gsub('"', '""')) .. '"'
end

--- Run the current result's query again, changing the parts of its view `view` names.
---@param view table|nil Fields of the view to replace, such as `where` and `order_by`.
---@param keep boolean|nil Open the new result at the same page and cursor, with the rows inserts returned.
---@return boolean started
function M.rerun(view, keep)
  local call = require('sqmeow.core.state').call
  if not (call and call.call_id) then
    return false
  end
  local spec = M.spec()
  local before = vim.deepcopy(spec)
  specs[call.call_id] = vim.tbl_extend('force', vim.deepcopy(spec), view or {})
  if M.send_view({ keep = keep, refresh = true }) then
    return true
  end
  specs[call.call_id] = before
  return false
end

--- Narrow held rows with Polars SQL, restoring the previous view if validation fails.
---@return boolean sent
local function narrow(where, order_by, sort, grouping)
  local call = require('sqmeow.core.state').call
  local id = call and call.call_id
  if not id then
    return false
  end
  local spec = M.spec()
  local before = vim.deepcopy(spec)
  spec.where, spec.order_by, spec.sort = where, order_by, sort
  if grouping then
    spec.group_by, spec.aggregates, spec.having =
      grouping.group_by or '', grouping.aggregates or '', grouping.having or ''
  end
  if M.send_view() then
    local shown = require('sqmeow.core.state').call
    if shown and shown.call_id == id then
      pending_views[id] = before
    end
    return true
  end
  specs[id] = before
  return false
end

--- Group/aggregate retained snapshots with Polars; never execute database SQL.
--- Empty grouping fields restore an ordinary filtered view.
function M.aggregate(view)
  local call = require('sqmeow.core.state').call
  local allowed, err = M.filterable(call)
  if not allowed then
    utils.notify(err or 'there is no retained result to aggregate', vim.log.levels.WARN)
    return false
  end
  local requested = vim.deepcopy(view)
  if (requested.aggregates or '') ~= '' and require('sqmeow.ui.edit').count() > 0 then
    require('sqmeow.ui.edit').settle(function()
      if require('sqmeow.core.state').call == call then
        M.aggregate(requested)
      end
    end)
    return false
  end
  local spec = M.spec()
  return narrow(requested.where or spec.where, requested.order_by or '', {}, requested)
end

--- Filter and order retained rows with Polars SQL, never rerunning the database query.
---@param where string A WHERE condition, or empty for none.
---@param order_by string An ORDER BY list, or empty for none.
---@return boolean started
function M.filter(where, order_by)
  local call = require('sqmeow.core.state').call
  local allowed, err = M.filterable(call)
  if not allowed then
    utils.notify(err or 'this result cannot be filtered', vim.log.levels.WARN)
    return false
  end
  return narrow(where, order_by, {})
end

--- Draw a result from its beginning.
---@param summary sqmeow.CallSummary|nil
function M.render(summary)
  summary = summary or require('sqmeow.core.state').call
  local tab = tab_for(summary)
  local id = summary and summary.call_id
  if id then
    seen_calls[id] = true
  end
  local old_id = tab.call and tab.call.call_id

  if id and old_id and old_id ~= id then
    -- Keep the old title, but measure columns anew.
    tab.content_widths = {}
    if summary and not summary.tab_title then
      tab.title = default_title(summary)
    end
    -- Staged changes belonged to the replaced result.
    local dropped = require('sqmeow.ui.edit').reset(old_id)
    if dropped > 0 then
      utils.notify(
        ('%d unapplied change%s dropped: another result replaced the one they were made on'):format(
          dropped,
          dropped == 1 and ' was' or 's were'
        ),
        vim.log.levels.WARN
      )
    end
  end

  if summary then
    tab.call = summary
    if not tab.title or tab.title == '' then
      tab.title = default_title(summary)
    end
    require('sqmeow.core.state').call = summary
  end
  activate_tab(tab)
  tab.page = blank_page()
  tab.loaded = nil
  tab.needs_render = nil

  if summary and id and view_summaries[id] then
    apply_view_summary(summary, view_summaries[id], tab)
  end
  if carried and id then
    specs[id], pending = carried, id
  end
  carried = nil

  if
    not (summary and id and summary.state == 'done' and summary.columns and #summary.columns > 0)
  then
    draw(summary)
    M.update_winbar(summary)
    update_sticky()
    return
  end

  local at
  if pending == id then
    pending, at, resume = nil, resume, nil
    local spec = M.spec()
    if
      spec.where ~= ''
      or spec.order_by ~= ''
      or #spec.filters > 0
      or #spec.sort > 0
      or (spec.aggregates or '') ~= ''
    then
      resuming_views[id] = at or { offset = 0 }
      if M.send_view() then
        local shown = require('sqmeow.core.state').call
        draw(shown)
        M.update_winbar(shown)
        return
      end
      resuming_views[id] = nil
    end
  end
  M.show_page(at and at.offset or 0)
  if at and at.cursor and M.window() then
    pcall(vim.api.nvim_win_set_cursor, win, at.cursor)
  end
end

--- The row the page on screen starts at, counted in the view.
---@return integer
function M.offset()
  return current and current.page.offset or 0
end

--- The columns the grid shows, zero-based and in order, or nil when none is hidden.
---@return integer[]|nil
function M.visible_columns()
  local call = require('sqmeow.core.state').call
  local spec = M.spec()
  if not (call and call.columns) or vim.tbl_isempty(spec.hidden) then
    return nil
  end

  local shown = {}
  for index = 0, #call.columns - 1 do
    if not spec.hidden[index] then
      table.insert(shown, index)
    end
  end
  return shown
end

-- -- where the cursor is ---------------------------------------------------------------------

--- Which result column the cursor is in, wherever it is in the grid, header included.
---@param call? table Summary or state call.
---@return { column: integer, name: string, line: integer }|nil # `column` zero-based.
local function cursor_column(call)
  call = call or require('sqmeow.core.state').call
  local tab = current
  if not (win and tab and utils.shows(win, tab.buf) and call and call.columns and tbl) then
    return nil
  end

  local cell = tbl:get_cell(nil, win)
  if not cell then
    return nil
  end

  -- The column id is the 1-based engine index stored as a string.
  local col_index = tonumber(cell.column.id) or 1
  return {
    column = col_index - 1,
    name = call.columns[col_index] and call.columns[col_index].name or '',
    line = vim.api.nvim_win_get_cursor(win)[1],
  }
end

--- Which result column the cursor is in, with its schema metadata.
---@param summary? sqmeow.CallSummary
---@return { index: integer, total: integer, name: string, type_name: string, class: string, key: string|nil }|nil
function M.current_column(summary)
  local call = summary or require('sqmeow.core.state').call
  local found = cursor_column(call)
  if not found or not (call and call.columns) then
    return nil
  end
  local col = call.columns[found.column + 1]
  if not col then
    return nil
  end
  return {
    index = found.column + 1,
    total = #call.columns,
    name = col.name or '',
    type_name = col.type_name or '',
    class = col.class or 'unknown',
    key = col.key,
  }
end

--- Where the cursor is in the result, as a row and a column of the data.
---@return { row: integer|nil, insert: integer|nil, column: integer, name: string, value: any }|nil # Nil when the cursor is on the header rather than on a row.
function M.current_cell()
  local found = cursor_column()
  if not found then
    return nil
  end

  local offset = (current and current.info_line) and 1 or 0
  local position = found.line - HEADER_LINES - offset
  if position < 1 then
    return nil
  end
  local page = (current or ensure_tab()).page
  if position <= #page.rows then
    return {
      row = page.indices[position] or (page.offset + position - 1),
      column = found.column,
      name = found.name,
      value = page.rows[position][found.column + 1],
    }
  end

  local insert = position - #page.rows
  if require('sqmeow.ui.edit').inserts()[insert] then
    return { insert = insert, column = found.column, name = found.name }
  end
  return nil
end

--- Put the cursor on a column, keeping the row it is already on.
---@param index integer One-based column.
---@return boolean moved
function M.goto_column(index)
  if not (win and current and utils.shows(win, current.buf) and tbl) then
    return false
  end

  local cell = tbl:goto_column(index, win)
  if cell then
    vim.api.nvim_set_current_win(win)
    return true
  end
  return false
end

--- The page positions of the lines a visual selection covers, leaving visual mode.
---@return integer first
---@return integer last
local function visual_range()
  local first, last = vim.fn.line('v'), vim.fn.line('.')
  if first > last then
    first, last = last, first
  end
  vim.cmd.normal({ vim.keycode('<Esc>'), bang = true })
  -- Drop the info, header, and rule lines.
  local offset = (current and current.info_line) and 1 or 0
  return math.max(first - HEADER_LINES - offset, 1), last - HEADER_LINES - offset
end

--- The rows a visual selection covers, leaving visual mode.
---@return { row: integer|nil, insert: integer|nil }[]
local function selected()
  local first, last = visual_range()
  local inserts = require('sqmeow.ui.edit').inserts()
  local page = (current or ensure_tab()).page
  local targets = {}
  for position = first, last do
    if position <= #page.rows then
      table.insert(targets, { row = page.indices[position] or (page.offset + position - 1) })
    elseif inserts[position - #page.rows] then
      table.insert(targets, { insert = position - #page.rows })
    end
  end
  return targets
end

-- -- the float --------------------------------------------------------------------------------

--- Whether the grid is showing in its float.
---@return boolean
function M.is_float()
  return popup ~= nil and current ~= nil and utils.shows(win, current.buf)
end

--- Show the grid in a float, moving it out of its split.
---@return integer|nil win
function M.open_float()
  if win and M.is_float() then
    vim.api.nvim_set_current_win(win)
    return win
  end

  local parts, err = utils.nui({ 'popup' }, 'the result float')
  if not parts then
    utils.notify(err, vim.log.levels.ERROR)
    return nil
  end

  local layout = require('sqmeow.ui.layout')
  layout.remember()
  local tab = ensure_tab()
  local cursor
  if win and utils.shows(win, tab.buf) then
    cursor = vim.api.nvim_win_get_cursor(win)
    layout.close_window(win)
  end
  if popup then
    popup:unmount()
  end

  popup = parts.Popup({
    enter = true,
    focusable = true,
    relative = 'editor',
    position = '50%',
    size = { width = '90%', height = '80%' },
    zindex = 40,
    bufnr = tab.buf,
    border = {
      style = require('sqmeow.config').border(),
      -- A title, as every dialog has.
      text = { top = ' Result ', top_align = 'center' },
    },
    win_options = {
      number = false,
      relativenumber = false,
      signcolumn = 'no',
      wrap = false,
      cursorline = true,
    },
  })
  popup:mount()
  win = popup.winid
  layout.fixbuf(win, true)
  if cursor then
    pcall(vim.api.nvim_win_set_cursor, win, cursor)
  end
  M.update_winbar(require('sqmeow.core.state').call)
  update_sticky()
  return win
end

--- Move the grid between its split and its float.
function M.toggle_float()
  -- The bar is docked to the window the grid is leaving.
  require('sqmeow.ui.filter').close()
  if not M.is_float() then
    return M.open_float()
  end
  if not (popup and win) then
    popup, win = nil, nil
    return M.open()
  end

  local cursor = vim.api.nvim_win_get_cursor(win)
  local closing = popup
  popup, win = nil, nil
  closing:unmount()

  win = M.open()
  vim.api.nvim_set_current_win(win)
  pcall(vim.api.nvim_win_set_cursor, win, cursor)
end

--- Check whether the result can be edited and report the reason if it cannot.
---@return boolean
local function editing()
  local state = require('sqmeow.core.state')
  local call = state.call
  if call and (call.aggregated or call.aggregate_pending) then
    utils.notify(
      'aggregate results are read-only; reset the view to edit original rows',
      vim.log.levels.WARN
    )
    return false
  end
  local connection = call and call.conn_id and state.connections[call.conn_id]
  if connection and connection.read_only then
    utils.notify(
      ('`%s` is read-only, so its results cannot be edited'):format(connection.name),
      vim.log.levels.WARN
    )
    return false
  end
  if not (call and call.source) then
    utils.notify(
      'this result cannot be edited: its rows cannot be traced back to where they are stored',
      vim.log.levels.WARN
    )
    return false
  end
  return true
end

--- Order retained rows by a column, always using Polars SQL.
local function sort_by(column, add)
  local spec = M.spec()
  local sort = vim.deepcopy(spec.sort)
  local at
  for index, key in ipairs(sort) do
    if key.column == column then
      at = index
    end
  end
  local key = at and sort[at]

  if add then
    if not key then
      table.insert(sort, { column = column, descending = false })
    elseif not key.descending then
      key.descending = true
    else
      table.remove(sort, at)
    end
  elseif not key then
    sort = { { column = column, descending = false } }
  elseif not key.descending then
    sort = { { column = column, descending = true } }
  else
    sort = {}
  end

  local call = require('sqmeow.core.state').call
  if not (call and call.call_id) then
    return
  end
  local names = M.filter_names(call)
  local keys = {}
  for _, entry in ipairs(sort) do
    local name = M.quote(names[entry.column + 1] or '')
    table.insert(keys, name .. (entry.descending and ' DESC' or ' ASC') .. ' NULLS LAST')
  end
  local order_by = table.concat(keys, ', ')
  narrow(spec.where, order_by, sort)
end

-- -- actions --------------------------------------------------------------------------------

--- Actions the result window's keys are bound to.
M.actions = {}

for _, name in ipairs({ 'next_page', 'prev_page', 'first_page', 'last_page' }) do
  M.actions[name] = function()
    require('sqmeow.api.query')[name]()
  end
end

for _, name in ipairs({ 'next_column', 'prev_column' }) do
  M.actions[name] = function()
    if tbl and win and current and utils.shows(win, current.buf) then
      tbl[name](tbl, win)
    end
  end
end

--- Write the whole result to a file.
function M.actions.export()
  require('sqmeow.api.export').export()
end

--- Write the rows the visual selection covers to a file.
function M.actions.export_selection()
  local first, last = visual_range()
  local page = (current or ensure_tab()).page
  last = math.min(last, #page.rows)
  if last < first then
    return
  end
  require('sqmeow.api.export').export({ offset = page.offset + first - 1, limit = last - first + 1 })
end

--- Show the row under the cursor as a list of columns and values.
function M.actions.detail()
  local cell = M.current_cell()
  if not (cell and cell.row) then
    return
  end
  require('sqmeow.ui.detail').open(cell.row)
end

--- Inspect the full value of the cell under the cursor.
function M.actions.inspect_cell()
  local cell = M.current_cell()
  if not (cell and cell.row ~= nil) then
    return
  end
  require('sqmeow.ui.inspector').open(cell.row, cell.column)
end

function M.actions.toggle_float()
  M.toggle_float()
end

--- The relation a query reads from, as written: `FROM` for SQL, the collection of a MongoDB
--- command, the key of a Redis one.
---@param call sqmeow.CallSummary
---@return string|nil schema
---@return string|nil relation
function M.read_from(call)
  local sql = call.sql or call.statement or ''
  local dialect = M.dialect(call)
  if dialect == 'mongodb' then
    return '', sql:match('"find"%s*:%s*"([^"]+)"') or sql:match('"aggregate"%s*:%s*"([^"]+)"')
  end
  if dialect == 'redis' then
    return '', sql:match('^%s*%S+%s+"([^"]+)"') or sql:match('^%s*%S+%s+(%S+)')
  end
  local name = sql:match('[Ff][Rr][Oo][Mm]%s+([%w_%.`"%[%]]+)')
  if not name then
    return nil, nil
  end
  local parts = vim.split((name:gsub('[`"%[%]]', '')), '.', { plain = true })
  return #parts > 1 and parts[#parts - 1] or '', parts[#parts]
end

--- The result columns bound to one table of a SQL result.
---@param entry { schema: string|nil, name: string, columns: { index: integer, name: string }[]|nil }
---@return { schema: string, relation: string, columns: { index: integer, name: string }[] }
local function table_source(entry)
  return {
    schema = entry.schema or '',
    relation = entry.name,
    columns = entry.columns or {},
  }
end

--- The table a result column comes from, or nil when it is computed.
---
--- Use column provenance to resolve aliases and duplicate headers. If it is
--- unavailable, use the query's `FROM` table and the displayed column names.
---@param call sqmeow.CallSummary
---@param column integer|nil Zero-based result column; nil asks for the first table.
---@return { schema: string, relation: string, columns: { index: integer, name: string }[] }|nil
local function relation_for(call, column)
  local tables = call.source and call.source.tables
  if tables and #tables > 0 then
    if column == nil then
      return table_source(tables[1])
    end
    for _, candidate in ipairs(tables) do
      for _, entry in ipairs(candidate.columns or {}) do
        if entry.index == column then
          return table_source(candidate)
        end
      end
    end
    return nil
  end

  local schema, relation = M.read_from(call)
  if not relation then
    return nil
  end
  local columns = {}
  for index, meta in ipairs(call.columns or {}) do
    table.insert(columns, { index = index - 1, name = meta.name })
  end
  return { schema = schema or '', relation = relation, columns = columns }
end

--- Show the structure of the table the column under the cursor comes from.
local function show_table(surface)
  local call = require('sqmeow.core.state').call
  if not call then
    return
  end
  local here = cursor_column(call)
  local source = relation_for(call, here and here.column)
  if not source then
    if here then
      return utils.notify(
        ('`%s` does not come from a table'):format(here.name),
        vim.log.levels.WARN
      )
    end
    return utils.notify('this result names no table to show', vim.log.levels.WARN)
  end
  require('sqmeow.ui.' .. surface).open(call.conn_id, source.schema, source.relation)
end

function M.actions.structure()
  show_table('structure')
end

--- Use the same column provenance and query fallback as the structure action.
function M.actions.relationships()
  show_table('relationships')
end

--- Follow an outgoing (`gd`) or incoming (`gr`) foreign key for a specific cell and row.
---
--- Pass the column index. The engine builds the predicates from retained values.
--- Reject staged edits that the database does not have yet.
---@param direction 'outgoing'|'incoming'
---@param cell { column: integer, name: string, is_null?: boolean }|nil
---@param opts { row: integer|nil, retained?: boolean }|nil The retained row, and whether staged edits can be ignored.
function M.follow_cell(direction, cell, opts)
  local call = require('sqmeow.core.state').call
  if not call then
    return
  end
  if not (cell and cell.column ~= nil) or not (opts and opts.row ~= nil) then
    return utils.notify(
      'place the cursor on a result row to follow a relationship',
      vim.log.levels.WARN
    )
  end
  if call.aggregated then
    return utils.notify(
      'foreign keys cannot be followed from an aggregated result',
      vim.log.levels.WARN
    )
  end

  local source = relation_for(call, cell.column)
  local bound
  for _, entry in ipairs(source and source.columns or {}) do
    if entry.index == cell.column then
      bound = entry
      break
    end
  end
  if not (source and bound) then
    return utils.notify(('`%s` does not come from a table'):format(cell.name), vim.log.levels.WARN)
  end

  local staged = {}
  if not opts.retained then
    local edit = require('sqmeow.ui.edit')
    for _, entry in ipairs(source.columns) do
      local _, has = edit.staged(opts.row, entry.index)
      if has then
        staged[entry.index] = true
      end
    end
  end
  if staged[cell.column] then
    return utils.notify(
      ('apply the staged change to `%s` before following its foreign key'):format(bound.name),
      vim.log.levels.WARN
    )
  end
  if cell.is_null then
    return utils.notify(('`%s` is NULL'):format(bound.name), vim.log.levels.WARN)
  end

  if not (call.conn_id and call.call_id) then
    return utils.notify('this result names no table to follow', vim.log.levels.WARN)
  end

  require('sqmeow.ui.detail').close()
  require('sqmeow.ui.relationships').follow({
    conn_id = call.conn_id,
    schema = source.schema,
    relation = source.relation,
    direction = direction,
    column = bound.name,
    dialect = M.dialect(call),
    call_id = call.call_id,
    row = opts.row,
    columns = source.columns,
    staged = next(staged) and staged or nil,
  })
end

--- Follow an outgoing (`gd`) or incoming (`gr`) foreign key for the cell under the cursor.
---@param direction 'outgoing'|'incoming'
local function follow_relationship(direction)
  local cell = M.current_cell()
  M.follow_cell(direction, cell and {
    column = cell.column,
    name = cell.name,
    is_null = cell.value == nil or cell.value == vim.NIL,
  }, { row = cell and cell.row })
end

--- Follow an outgoing foreign key (`gd`) from the cell under the cursor to its parent row.
function M.actions.goto_definition()
  follow_relationship('outgoing')
end

--- Follow incoming foreign keys (`gr`) from the cell under the cursor to referencing child rows.
function M.actions.goto_references()
  follow_relationship('incoming')
end

--- Show another statement's result from the same run.
---@param step integer
local function switch(step)
  local state = require('sqmeow.core.state')
  local call = state.call
  local results = call and call.results
  if not (call and results and #results > 1) then
    return utils.notify('this query returned one result')
  end
  if require('sqmeow.ui.edit').settle(function()
    switch(step)
  end) then
    return
  end
  local at = 1
  for index, entry in ipairs(results) do
    if entry.call_id == call.call_id then
      at = index
    end
  end
  local shown = vim.tbl_extend(
    'force',
    { conn_id = call.conn_id, statement = call.statement, history = false },
    results[(at - 1 + step) % #results + 1],
    { results = results }
  )
  state.call = shown
  M.render(shown)
end

function M.actions.next_result()
  switch(1)
end

function M.actions.prev_result()
  switch(-1)
end

--- Show only the rows holding the value under the cursor in its column.
function M.actions.filter_cell()
  local cell = M.current_cell()
  if not (cell and cell.row) then
    return
  end

  local call = require('sqmeow.core.state').call
  if call and call.call_id then
    local condition, err = require('sqmeow.rpc.client').request('condition', {
      call_id = call.call_id,
      row = cell.row,
      column = cell.column,
    })
    if not condition then
      return utils.notify(err or 'the value could not be matched', vim.log.levels.WARN)
    end
    local spec = M.spec()
    if call.aggregated then
      local having = (spec.having or '') == '' and condition
        or ('(%s) AND %s'):format(spec.having, condition)
      narrow(
        spec.where,
        spec.order_by,
        spec.sort,
        { group_by = spec.group_by, aggregates = spec.aggregates, having = having }
      )
      return
    end
    local where = spec.where == '' and condition or ('(%s) AND %s'):format(spec.where, condition)
    narrow(where, spec.order_by, spec.sort)
    return
  end
end

-- Each opens the filter bar on its own field.
for field, name in ipairs({ 'filter', 'order', 'group' }) do
  M.actions[name] = function()
    require('sqmeow.ui.filter').open(field)
  end
end

for name, add in pairs({ sort = false, sort_add = true }) do
  M.actions[name] = function()
    local here = cursor_column()
    if here then
      sort_by(here.column, add)
    end
  end
end

function M.actions.hide_column()
  local call = require('sqmeow.core.state').call
  local here = cursor_column()
  if not (call and here) then
    return
  end
  local spec = M.spec()
  if #call.columns - vim.tbl_count(spec.hidden) <= 1 then
    return utils.notify('the last column cannot be hidden', vim.log.levels.WARN)
  end
  spec.hidden[here.column] = true
  M.redraw()
end

function M.actions.show_columns()
  M.spec().hidden = {}
  M.redraw()
end

--- Clear the filters, sort and hidden columns, and show every row again.
function M.actions.reset_view()
  local call = require('sqmeow.core.state').call
  if not (call and call.call_id) then
    return
  end
  local spec = M.spec()
  local before = spec
  specs[call.call_id] = fresh()
  specs[call.call_id].base = before.base
  pending_views[call.call_id] = vim.deepcopy(before)
  if not M.send_view() then
    specs[call.call_id] = before
    pending_views[call.call_id] = nil
  end
end

function M.actions.edit_cell()
  local cell = editing() and M.current_cell()
  if cell then
    require('sqmeow.ui.edit').edit_cell(cell)
  end
end

function M.actions.set_expression()
  local cell = editing() and M.current_cell()
  if not cell then
    return
  end
  local state = require('sqmeow.core.state')
  local dialect = (state.call and state.connections[state.call.conn_id] or {}).dialect
  if dialect == 'redis' or dialect == 'mongodb' then
    return utils.notify(('%s takes no SQL expression'):format(dialect), vim.log.levels.WARN)
  end
  require('sqmeow.ui.edit').edit_cell(cell, true)
end

function M.actions.set_null()
  local cell = editing() and M.current_cell()
  if not cell then
    return
  end
  local column = require('sqmeow.core.state').call.columns[cell.column + 1]
  if not (column and column.editable) then
    return utils.notify(('`%s` cannot be edited'):format(cell.name), vim.log.levels.WARN)
  end
  require('sqmeow.ui.edit').set(cell, cell.column, vim.NIL)
end

--- Whether rows can be added to a result, saying why not when they cannot.
---@param call sqmeow.CallSummary
---@return boolean
local function insertable(call)
  if call.source.insertable then
    return true
  end
  utils.notify(
    'a row cannot be added to a result that shows more than one table',
    vim.log.levels.WARN
  )
  return false
end

--- Stage a new row and put the cursor on it.
---@param values table|nil
local function add_row(values)
  require('sqmeow.ui.edit').add_row(values)
  if win then
    vim.api.nvim_win_set_cursor(win, { vim.api.nvim_buf_line_count(M.buffer()), 0 })
  end
end

--- Stage a copy of the row under the cursor as a new row, leaving out its primary key.
function M.actions.duplicate_row()
  local cell = editing() and M.current_cell()
  if not (cell and cell.row) then
    return
  end
  local call = require('sqmeow.core.state').call
  if not (call and call.source and call.columns) then
    return
  end
  if not insertable(call) then
    return
  end
  local row, err =
    require('sqmeow.rpc.client').request('row', { call_id = call.call_id, row = cell.row })
  if not row then
    return utils.notify(err or 'that row is not there', vim.log.levels.WARN)
  end

  local edit = require('sqmeow.ui.edit')
  local values = {}
  for index, column in ipairs(call.columns) do
    if column.editable and column.key ~= 'primary_key' then
      local staged, has = edit.staged(cell.row, index - 1)
      if has then
        values[index - 1] = staged
      elseif row[index] then
        values[index - 1] = row[index].is_null and vim.NIL or row[index].value
      end
    end
  end
  add_row(values)
end

function M.actions.add_row()
  if editing() and insertable(require('sqmeow.core.state').call) then
    add_row()
  end
end

function M.actions.delete_row()
  local cell = editing() and M.current_cell()
  if cell then
    require('sqmeow.ui.edit').toggle_delete({ cell })
  end
end

function M.actions.delete_selection()
  local targets = selected()
  if editing() and #targets > 0 then
    require('sqmeow.ui.edit').toggle_delete(targets)
  end
end

function M.actions.cancel()
  if not require('sqmeow.api.query').cancel() then
    utils.notify('there is nothing running to stop')
  end
end

function M.actions.undo()
  if editing() and not require('sqmeow.ui.edit').undo() then
    utils.notify('there is nothing to undo')
  end
end

function M.actions.discard()
  if not editing() then
    return
  end
  local dropped = require('sqmeow.ui.edit').reset()
  M.redraw()
  utils.notify(('discarded %d change%s'):format(dropped, dropped == 1 and '' or 's'))
end

function M.actions.review()
  if editing() then
    require('sqmeow.ui.edit').review()
  end
end

function M.actions.help()
  require('sqmeow.ui.help').open('result')
end

function M.actions.close()
  M.close()
end

function M.actions.next_tab()
  M.switch_tab(1)
end

function M.actions.prev_tab()
  M.switch_tab(-1)
end

local function close_tab_now(tab)
  local origin = vim.api.nvim_get_current_win()
  local index
  for i, entry in ipairs(tabs) do
    if entry == tab then
      index = i
      break
    end
  end
  if not index then
    return
  end
  table.remove(tabs, index)
  hover_close = nil
  local was_current = current == tab
  local next_tab
  if was_current then
    next_tab = tabs[index] or tabs[index - 1]
    current = nil
    if next_tab then
      require('sqmeow.ui.filter').close()
      close_sticky()
      current = next_tab
      require('sqmeow.core.state').call = next_tab.call
      if
        win
        and vim.api.nvim_win_is_valid(win)
        and vim.api.nvim_win_get_buf(win) ~= next_tab.buf
      then
        require('sqmeow.ui.layout').set_buffer(win, next_tab.buf)
      end
    else
      M.close()
    end
  end
  if tab.buf and vim.api.nvim_buf_is_valid(tab.buf) then
    pcall(vim.api.nvim_buf_delete, tab.buf, { force = true })
  end
  if was_current and current then
    show_tab(current)
    if origin == win and win and vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_set_current_win(win)
    end
  end
  if current then
    M.update_winbar(require('sqmeow.core.state').call)
  end
end

local function request_close_tab(tab)
  if not tab then
    return
  end
  local call_id = tab.call and tab.call.call_id
  if require('sqmeow.ui.edit').settle(function()
    close_tab_now(tab)
  end, call_id) then
    return
  end
  close_tab_now(tab)
end

function M.actions.close_tab()
  if not multiple_tabs() then
    M.close()
    return
  end
  request_close_tab(current)
end

--- Close a tab from its winbar close button.
---@param index integer One-based tab number.
function M.click_close_tab(index)
  request_close_tab(tabs[tonumber(index) or 0])
end

--- Label the visible result tabs and act on the letter the user presses.
---@param action 'switch'|'close'
---@return boolean
local function pick_tab(action)
  if not multiple_tabs() or pick_action then
    return false
  end
  if not (current and utils.shows(win, current.buf)) then
    require('sqmeow.core.utils').notify(
      'there is no result window to pick from',
      vim.log.levels.WARN
    )
    return false
  end
  pick_action = action
  pick_targets = {}
  local ok, char = pcall(function()
    M.update_winbar(current.call)
    vim.cmd('redraw')
    return vim.fn.getcharstr()
  end)
  local targets = pick_targets
  pick_action = nil
  pick_targets = {}
  if current and utils.shows(win, current.buf) then
    M.update_winbar(current.call)
  end
  if not ok then
    local message = tostring(char)
    if not message:find('Interrupt', 1, true) then
      require('sqmeow.core.utils').notify(
        ('tab pick failed: %s'):format(message),
        vim.log.levels.ERROR
      )
    end
    return false
  end
  local target = targets[char]
  if not target then
    return false
  end
  if action == 'close' then
    request_close_tab(target)
  else
    focus_tab_object(target)
  end
  return true
end

--- Pick a result tab from its winbar letter and show it.
---@return boolean
function M.actions.pick_tab()
  return pick_tab('switch')
end

--- Pick a result tab from its winbar letter and close it.
---@return boolean
function M.actions.pick_close_tab()
  return pick_tab('close')
end

-- -- the window -----------------------------------------------------------------------------

--- Show the result window, creating it if needed.
---@return integer win
function M.open()
  local tab = ensure_tab()
  if win and utils.shows(win, tab.buf) then
    M.update_winbar(require('sqmeow.core.state').call)
    return win
  end
  if popup then
    -- Closed some other way than through here, such as `:close`, which leaves nui a mount to undo.
    popup:unmount()
    popup = nil
  end

  local height = require('sqmeow.config').get().ui.result.height
  local previous = vim.api.nvim_get_current_win()
  -- Other splits must not squash the grid, which would silently hide columns.
  win =
    require('sqmeow.ui.layout').split(('botright %dsplit'):format(height), tab.buf, 'winfixheight')

  -- Opening a result should not steal the cursor from the query being written.
  if vim.api.nvim_win_is_valid(previous) then
    vim.api.nvim_set_current_win(previous)
  end
  M.update_winbar(require('sqmeow.core.state').call)
  update_sticky()
  return win
end

--- The window showing the grid, or nil.
---@return integer|nil
function M.window()
  return current and utils.shows(win, current.buf) and win or nil
end

--- The sticky header window when pinned, or nil.
---@return integer|nil
function M.sticky_window()
  return (sticky_win and vim.api.nvim_win_is_valid(sticky_win)) and sticky_win or nil
end

--- Whether the active result has a table-info row.
---@return boolean
function M.info_row()
  return current ~= nil and current.info_line == true
end

--- Hide the result window, keeping what it holds.
function M.close()
  close_sticky()
  require('sqmeow.ui.filter').close()
  if popup then
    local closing = popup
    popup = nil
    closing:unmount()
  elseif win and vim.api.nvim_win_is_valid(win) then
    require('sqmeow.ui.layout').close_window(win)
  end
  win = nil
  clear_hover()

  require('sqmeow.ui.detail').close()
  require('sqmeow.ui.layout').restore()
end

--- Whether the result window is showing, in its split or its float.
---@return boolean
function M.is_open()
  return current ~= nil and utils.shows(win, current.buf)
end

local owned_winbar = nil
local owned_winbar_window = nil

local function tab_icon(tab)
  local key = tab.key or ''
  local kind = key:match('^table:') and 'table'
    or key:match('^query:') and 'query'
    or key:match('^call:') and 'history'
  if not kind then
    return '', 'SqmeowText'
  end
  local glyph, group = icons.get(kind)
  if glyph == '' or glyph == ' ' then
    return '', 'SqmeowText'
  end
  return glyph, group
end

local function tab_entries(max_width)
  local labels = {}
  local picking = pick_action ~= nil
  for index, tab in ipairs(tabs) do
    local title = utils.truncate((tab.title or 'Result'):gsub('[%c]', ' '), 20, '…')
    local dirty = tab.call and require('sqmeow.ui.edit').count(tab.call.call_id) > 0 and ' ●'
      or ''
    local glyph, group = tab_icon(tab)
    local head = (' %d '):format(index)
    local tail = ('%s%s '):format(title, dirty)
    local text = glyph ~= '' and (head .. glyph .. ' ' .. tail) or (head .. tail)
    labels[#labels + 1] = {
      text = text,
      icon = glyph,
      icon_group = group,
      icon_at = glyph ~= '' and (#head + 1) or nil,
      close = picking and '' or '× ',
      index = index,
      active = tab == current,
    }
  end

  local active_at = 1
  for index, label in ipairs(labels) do
    if label.active then
      active_at = index
      break
    end
  end

  local first, last = 1, #labels
  local function width_of(left, right)
    local width = 0
    if left > 1 then
      width = width + 1
    end
    if right < #labels then
      width = width + 1
    end
    for index = left, right do
      if index > left then
        width = width + 1
      end
      width = width
        + vim.api.nvim_strwidth(labels[index].text)
        + (picking and 1 or 0)
        + vim.api.nvim_strwidth(labels[index].close)
    end
    return width
  end

  while first <= last and width_of(first, last) > max_width do
    if last > active_at then
      last = last - 1
    elseif first < active_at then
      first = first + 1
    else
      local reserve = (first > 1 and 1 or 0) + (last < #labels and 1 or 0)
      local close_width = vim.api.nvim_strwidth(labels[active_at].close)
      labels[active_at].text = utils.truncate(
        labels[active_at].text,
        math.max(max_width - reserve - close_width, 1),
        '…'
      )
      break
    end
  end
  if first > last then
    first, last = active_at, active_at
  end

  if picking then
    pick_targets = {}
    for index = first, last do
      local position = index - first + 1
      local letter = PICK_KEYS:sub(position, position)
      if letter ~= '' then
        labels[index].pick = letter
        pick_targets[letter] = tabs[index]
      end
    end
  end

  local entries = {}
  if first > 1 then
    entries[#entries + 1] = { text = '…' }
  end
  for index = first, last do
    if index > first then
      entries[#entries + 1] = { text = '│' }
    end
    entries[#entries + 1] = labels[index]
    if not picking then
      entries[#entries + 1] = {
        text = labels[index].close,
        close_index = index,
        active = labels[index].active,
      }
    end
  end
  if last < #labels then
    entries[#entries + 1] = { text = '…' }
  end
  return entries
end

local close_spans = {}

local function tab_label_markup(entry, group)
  local function escaped(value)
    return (value:gsub('%%', '%%%%'))
  end
  local icon = entry.icon
  local at = entry.icon_at
  if icon and icon ~= '' and at and entry.text:sub(at, at + #icon - 1) == icon then
    local before = escaped(entry.text:sub(1, at - 1))
    local after = escaped(entry.text:sub(at + #icon))
    return ('%%#%s#%s%%#%s#%s%%*%%#%s#%s%%*'):format(
      group,
      before,
      entry.icon_group,
      escaped(icon),
      group,
      after
    )
  end
  return ('%%#%s#%s%%*'):format(group, escaped(entry.text))
end

local function tab_winbar(width)
  local parts = {}
  close_spans = {}
  local column = 0
  for _, entry in ipairs(tab_entries(width)) do
    local entry_width = vim.api.nvim_strwidth(entry.text)
    if entry.close_index then
      local text = entry.text:gsub('%%', '%%%%')
      close_spans[#close_spans + 1] = {
        index = entry.close_index,
        start = column,
        finish = column + entry_width,
      }
      local group = entry.close_index == hover_close and 'SqmeowTabCloseHover' or 'SqmeowTabClose'
      parts[#parts + 1] = ("%%%d@v:lua.require'sqmeow.ui.result'.click_close_tab@%%#%s#%s%%*%%X"):format(
        entry.close_index,
        group,
        text
      )
    elseif entry.index then
      local pick = entry.pick and ('%%#SqmeowTabPick#%s%%*'):format(entry.pick) or ''
      if entry.active then
        parts[#parts + 1] = pick .. tab_label_markup(entry, 'SqmeowTabActive')
      else
        parts[#parts + 1] = ("%%%d@v:lua.require'sqmeow.ui.result'.click_tab@%s%%X"):format(
          entry.index,
          pick .. tab_label_markup(entry, 'SqmeowTab')
        )
      end
    else
      parts[#parts + 1] = ('%%#SqmeowTab#%s%%*'):format(entry.text:gsub('%%', '%%%%'))
    end
    column = column + entry_width
  end
  return table.concat(parts)
end

--- Apply the multi-tab winbar without rebuilding the table-info row.
local function apply_tab_winbar()
  if not (win and vim.api.nvim_win_is_valid(win)) then
    return
  end
  local width = math.max(vim.api.nvim_win_get_width(win), 1)
  local next_winbar = tab_winbar(width)
  vim.wo[win].winbar = next_winbar
  owned_winbar = next_winbar
  owned_winbar_window = win
end

local hover_installed = false
local hover_owned_option = false
local hover_prev_map = nil

local function close_at_mouse()
  if not (win and vim.api.nvim_win_is_valid(win) and current and utils.shows(win, current.buf)) then
    return nil
  end
  local mouse = vim.fn.getmousepos()
  if mouse.winid ~= win or mouse.line ~= 0 then
    return nil
  end
  local pos = vim.api.nvim_win_get_position(win)
  if mouse.screenrow ~= pos[1] + 1 then
    return nil
  end
  local column = mouse.screencol - pos[2] - 1
  for _, span in ipairs(close_spans) do
    if column >= span.start and column < span.finish then
      return span.index
    end
  end
  return nil
end

--- Run the `<MouseMove>` mapping this plugin's hover displaced, if any.
local function delegate_prev_move()
  local prev = hover_prev_map
  if not prev then
    return
  end
  if type(prev.callback) == 'function' then
    prev.callback()
  elseif type(prev.rhs) == 'string' and not prev.rhs:find('MouseMove', 1, true) then
    local keys = prev.rhs
    if prev.expr == 1 then
      local ok, evaluated = pcall(vim.api.nvim_eval, keys)
      if not ok or type(evaluated) ~= 'string' then
        return
      end
      keys = evaluated
    end
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), 'n', false)
  end
end

local function on_mouse_move()
  local index = close_at_mouse()
  if index == nil then
    delegate_prev_move()
  end
  if index == hover_close then
    return
  end
  hover_close = index
  if #tabs >= 2 then
    apply_tab_winbar()
  end
end

local function ensure_hover()
  if hover_installed then
    return
  end
  hover_installed = true
  if not vim.o.mousemoveevent then
    hover_owned_option = true
    vim.o.mousemoveevent = true
  end
  local previous = vim.fn.maparg('<MouseMove>', 'n', false, true)
  if type(previous) == 'table' and previous.lhs and previous.lhs ~= '' then
    hover_prev_map = previous
  end
  vim.keymap.set('n', '<MouseMove>', on_mouse_move, {
    desc = 'sqmeow result tab hover',
    silent = true,
  })
end

function clear_hover()
  hover_close = nil
  close_spans = {}
  if not hover_installed then
    return
  end
  hover_installed = false
  local current_map = vim.fn.maparg('<MouseMove>', 'n', false, true)
  if type(current_map) == 'table' and current_map.desc == 'sqmeow result tab hover' then
    if hover_prev_map then
      pcall(vim.fn.mapset, hover_prev_map)
    else
      pcall(vim.keymap.del, 'n', '<MouseMove>')
    end
  end
  hover_prev_map = nil
  if hover_owned_option and vim.o.mousemoveevent then
    vim.o.mousemoveevent = false
  end
  hover_owned_option = false
end

--- Turn winbar markup into a plain line and highlight spans.
local function parse_markup(markup)
  local chars, highlights = {}, {}
  local group, start = nil, 0
  local function set_group(next_group)
    if group and #chars > start then
      highlights[#highlights + 1] = {
        start = start,
        finish = #chars,
        group = group,
      }
    end
    group = next_group
    start = #chars
  end
  local i = 1
  while i <= #markup do
    local c = markup:sub(i, i)
    if c == '%' then
      local next_char = markup:sub(i + 1, i + 1)
      if next_char == '#' then
        local close = markup:find('#', i + 2, true)
        if close then
          set_group(markup:sub(i + 2, close - 1))
          i = close + 1
        else
          i = i + 1
        end
      elseif next_char == '*' then
        set_group(nil)
        i = i + 2
      elseif next_char == '%' then
        chars[#chars + 1] = '%'
        i = i + 2
      else
        i = i + 1
      end
    else
      chars[#chars + 1] = c
      i = i + 1
    end
  end
  set_group(nil)
  return table.concat(chars), highlights
end

--- Update the table-info line at the top of the result buffer.
local function update_info(markup)
  local tab = current
  if
    #tabs < 2
    or not (tab and tab.info_line)
    or not (win and vim.api.nvim_win_is_valid(win) and utils.shows(win, tab.buf))
  then
    return
  end

  local handle = tab.buf
  if not vim.api.nvim_buf_is_valid(handle) then
    return
  end
  local line, highlights = parse_markup(markup or '')
  local existing = vim.api.nvim_buf_get_lines(handle, 0, 1, false)[1]
  if existing ~= line then
    local modifiable = vim.bo[handle].modifiable
    vim.bo[handle].modifiable = true
    vim.api.nvim_buf_set_lines(handle, 0, 1, false, { line })
    vim.bo[handle].modifiable = modifiable
  end
  vim.api.nvim_buf_clear_namespace(handle, info_ns, 0, 1)
  for _, highlight in ipairs(highlights) do
    vim.api.nvim_buf_set_extmark(handle, info_ns, 0, highlight.start, {
      end_col = highlight.finish,
      hl_group = highlight.group,
    })
  end
end

local function status_markup(active)
  local cfg_mod = require('sqmeow.config')
  -- The connection the result came from, not the active one.
  local state = require('sqmeow.core.state')
  ---@type { name: string, dialect: string|nil }|nil
  local connection = active and active.conn_id and state.connections[active.conn_id]
  if not connection and active and active.connection then
    -- A result shown from the log names the database it came from, whether or not that is open.
    connection = { name = active.connection, dialect = active.dialect }
  end
  connection = connection or state.current_connection()
  local label = connection and state.label(connection) or 'not connected'

  -- Dynamic active column information
  local col_info = ''
  local config = cfg_mod.get()
  if config.ui.result.winbar_column_info then
    local cell = cursor_column(active)
    if cell and cell.name and cell.name ~= '' then
      local call = active or state.call
      local total = call and call.columns and #call.columns or 0
      local col_type = call
          and call.columns
          and call.columns[cell.column + 1]
          and call.columns[cell.column + 1].type_name
        or ''
      local icon = require('sqmeow.core.icons').get('column')
      local icon_str = (icon and icon ~= '') and (icon .. ' ') or '󰠵 '
      local name_escaped = cell.name:gsub('%%', '%%%%')
      col_info = ('  %%#SqmeowSignAdded#%s%s%%*'):format(icon_str, name_escaped)
      if col_type ~= '' then
        local type_escaped = col_type:gsub('%%', '%%%%')
        col_info = col_info .. (' %%#SqmeowNull#(%s)%%*'):format(type_escaped)
      end
      if total > 0 then
        col_info = col_info .. (' %%#SqmeowNull#[%d/%d]%%*'):format(cell.column + 1, total)
      end
    end
  end

  if cfg_mod.winbar('show_connection') then
    return ('%%#SqmeowWinbar# %s  %%*%s%s'):format(label, M.describe(active, true), col_info)
  end
  return (' %s%s'):format(M.describe(active, true), col_info)
end

--- Update the line above the grid.
---@param summary sqmeow.CallSummary|nil
function M.update_winbar(summary)
  local active = summary or (current and current.call) or require('sqmeow.core.state').call
  if active and active.state ~= 'error' and not (active.columns and #active.columns > 0) then
    draw(active)
  end
  if not (current and utils.shows(win, current.buf)) then
    clear_hover()
    return
  end

  local cfg_mod = require('sqmeow.config')
  local multi = multiple_tabs() and (#tabs >= 2 or pick_action ~= nil)
  -- Redraw when the info row toggles, or when the shared table still points
  -- at another tab's buffer (cell operations would silently miss this tab).
  if current.has_grid and (current.info_line ~= multi or not tbl or tbl.bufnr ~= current.buf) then
    draw(active)
  end
  if multi then
    ensure_hover()
    apply_tab_winbar()
    update_info(status_markup(active))
    return
  end

  clear_hover()
  if not cfg_mod.winbar('result') then
    if owned_winbar_window == win and vim.wo[win].winbar == owned_winbar then
      vim.wo[win].winbar = ''
    end
    owned_winbar = nil
    owned_winbar_window = nil
    return
  end

  local next_winbar = status_markup(active)
  vim.wo[win].winbar = next_winbar
  owned_winbar = next_winbar
  owned_winbar_window = win
end

return M
