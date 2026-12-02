--- Visual query execution plan viewer (`:Sqmeow explain`).
---
--- Renders native plans delivered by the engine without replacing the query result.

local M = {}

local notify = require('sqmeow.core.utils').notify

local ns = vim.api.nvim_create_namespace('sqmeow.explain')

---@class sqmeow.ExplainStats
---@field seq_scans integer
---@field mismatches integer
---@field shared_hit integer
---@field shared_read integer

---@class sqmeow.ExplainMeta
---@field total_time number
---@field excl_time number
---@field excl_cost number
---@field pct number
---@field flags string[]
---@field is_seq_scan boolean
---@field has_mismatch boolean
---@field collapsed boolean

---@class sqmeow.ExplainView
---@field buf integer
---@field win integer
---@field entry table
---@field root table
---@field raw string
---@field sql string
---@field is_analyze boolean
---@field connection string
---@field engine string
---@field metrics boolean
---@field stats sqmeow.ExplainStats
---@field line_to_node table<integer, table>

---@class sqmeow.ExplainPending
---@field conn_id integer
---@field connection string
---@field seq integer

---@type sqmeow.ExplainView|nil
local view = nil

---@type any|nil
local detail_popup = nil

--- In-flight silent EXPLAIN calls keyed by `call_id`.
---@type table<integer, sqmeow.ExplainPending>
local silent_calls = {}

--- Most recent active EXPLAIN call id, for cancellation via `api.query.cancel()`.
---@type integer|nil
local active_call_id = nil

--- Monotonic submission sequence for selecting the next active EXPLAIN call.
local call_seq = 0

--- Remove a finished EXPLAIN call and fall back to the most recent remaining pending call.
---@param call_id integer
local function finish_silent_call(call_id)
  silent_calls[call_id] = nil
  if active_call_id ~= call_id then
    return
  end
  local best_id, best_seq = nil, -1
  for id, entry in pairs(silent_calls) do
    if entry.seq > best_seq then
      best_id = id
      best_seq = entry.seq
    end
  end
  active_call_id = best_id
end

---@param n number|nil
---@return string
local function format_num(n)
  if type(n) ~= 'number' then
    return '-'
  end
  if n >= 1000000 then
    return string.format('%.1fM', n / 1000000)
  elseif n >= 1000 then
    return string.format('%.1fk', n / 1000)
  end
  return tostring(math.floor(n + 0.5))
end

---@param ms number|nil
---@return string
local function format_ms(ms)
  if type(ms) ~= 'number' then
    return '-'
  end
  if ms >= 1000 then
    return string.format('%.2fs', ms / 1000)
  elseif ms >= 10 then
    return string.format('%.1fms', ms)
  end
  return string.format('%.2fms', ms)
end

---@param pct number|nil
---@param width? integer
---@return string
local function cost_bar(pct, width)
  width = width or 10
  local clamped = math.max(0, math.min(100, pct or 0))
  local filled = math.floor((clamped / 100) * width + 0.5)
  return ('█'):rep(filled) .. ('░'):rep(width - filled)
end

--- Recursively enrich a PostgreSQL plan tree with exclusive time/cost, share %, and hotspot flags.
---@param node table
---@param root_time number
---@param root_cost number
---@param is_analyze boolean
---@param stats? sqmeow.ExplainStats
---@return sqmeow.ExplainStats
function M.enrich(node, root_time, root_cost, is_analyze, stats)
  local is_root = stats == nil
  stats = stats or { seq_scans = 0, mismatches = 0, shared_hit = 0, shared_read = 0 }
  local children = node.Plans or {}
  local child_time_sum = 0
  local child_cost_sum = 0

  for _, child in ipairs(children) do
    M.enrich(child, root_time, root_cost, is_analyze, stats)
    local loops = child['Actual Loops'] or 1
    child_time_sum = child_time_sum + ((child['Actual Total Time'] or 0) * loops)
    child_cost_sum = child_cost_sum + (child['Total Cost'] or 0)
  end

  local loops = node['Actual Loops'] or 1
  local total_time = (node['Actual Total Time'] or 0) * loops
  local excl_time = math.max(0, total_time - child_time_sum)
  local total_cost = node['Total Cost'] or 0
  local excl_cost = math.max(0, total_cost - child_cost_sum)

  local pct = 0
  if is_analyze and root_time > 0 then
    pct = (excl_time / root_time) * 100
  elseif root_cost > 0 then
    pct = (excl_cost / root_cost) * 100
  end

  local flags = {}
  local ntype = node['Node Type'] or 'Unknown'
  local is_seq_scan = ntype == 'Seq Scan'
  if is_seq_scan then
    stats.seq_scans = stats.seq_scans + 1
    table.insert(flags, 'FULL SCAN')
  end

  local plan_rows = node['Plan Rows'] or 0
  local actual_rows = node['Actual Rows']
  local has_mismatch = false
  if is_analyze and actual_rows ~= nil then
    local ratio = math.max((actual_rows + 1) / (plan_rows + 1), (plan_rows + 1) / (actual_rows + 1))
    if ratio >= 10 and math.abs(actual_rows - plan_rows) >= 50 then
      has_mismatch = true
      stats.mismatches = stats.mismatches + 1
      table.insert(flags, 'EST MISMATCH')
    end
  end

  -- PostgreSQL reports buffer counters inclusively on parent nodes; read from the root
  -- to avoid double-counting child buffers.
  if is_root then
    stats.shared_hit = node['Shared Hit Blocks'] or 0
    stats.shared_read = node['Shared Read Blocks'] or 0
  end

  node._meta = {
    total_time = total_time,
    excl_time = excl_time,
    excl_cost = excl_cost,
    pct = pct,
    flags = flags,
    is_seq_scan = is_seq_scan,
    has_mismatch = has_mismatch,
    collapsed = false,
  }
  return stats
end

---@param meta sqmeow.ExplainMeta
---@param node_type string|nil
---@return string
local function node_severity_hl(meta, node_type)
  if meta.pct >= 50 or (meta.is_seq_scan and (meta.pct >= 20 or (meta.total_time or 0) >= 5)) then
    return 'SqmeowExplainHot'
  elseif meta.pct >= 20 or meta.has_mismatch or meta.is_seq_scan then
    return 'SqmeowExplainWarn'
  elseif (node_type or ''):find('Index', 1, true) then
    return 'SqmeowExplainOk'
  end
  return 'SqmeowExplainInfo'
end

local function close_detail()
  if detail_popup then
    local p = detail_popup
    detail_popup = nil
    pcall(function()
      p:unmount()
    end)
  end
end

---@param node table
local function show_node_details(node)
  close_detail()
  local meta = node._meta or {}
  local title = ' '
    .. (node['Node Type'] or 'Operator')
    .. (node['Relation Name'] and (' on ' .. node['Relation Name']) or '')
    .. ' '

  local lines = {}
  local function add(label, val)
    if val ~= nil and val ~= '' and val ~= vim.NIL then
      local value = tostring(val):gsub('\n', '\\n')
      table.insert(lines, string.format('  %-22s %s', label .. ':', value))
    end
  end

  if node.properties then
    for _, key in ipairs(vim.fn.sort(vim.tbl_keys(node.properties))) do
      add(key, node.properties[key])
    end
  else
    add('Index Name', node['Index Name'])
    add('Alias', node['Alias'])
    add('Join Type', node['Join Type'])
    add('Exclusive Share', string.format('%.1f%%', meta.pct or 0))
    add('Exclusive Time', format_ms(meta.excl_time))
    add('Total Time', format_ms(meta.total_time))
    add(
      'Actual Rows',
      node['Actual Rows']
          and (format_num(node['Actual Rows']) .. ' (loops: ' .. tostring(node['Actual Loops'] or 1) .. ')')
        or nil
    )
    add('Estimated Rows', format_num(node['Plan Rows']))
    add(
      'Startup / Total Cost',
      string.format('%.2f .. %.2f', node['Startup Cost'] or 0, node['Total Cost'] or 0)
    )
    add('Filter', node['Filter'])
    add('Index Cond', node['Index Cond'])
    add('Hash Cond', node['Hash Cond'])
    add('Join Filter', node['Join Filter'])
    add('Recheck Cond', node['Recheck Cond'])
    add(
      'Sort Key',
      type(node['Sort Key']) == 'table' and table.concat(node['Sort Key'], ', ') or node['Sort Key']
    )
    add('Sort Method', node['Sort Method'])
    add(
      'Sort Space Used',
      node['Sort Space Used']
          and (tostring(node['Sort Space Used']) .. ' kB (' .. tostring(
            node['Sort Space Type'] or ''
          ) .. ')')
        or nil
    )
    add('Rows Removed by Filter', node['Rows Removed by Filter'])
    add('Shared Hit Blocks', node['Shared Hit Blocks'])
    add('Shared Read Blocks', node['Shared Read Blocks'])
    add(
      'Temp Read / Written',
      (node['Temp Read Blocks'] or node['Temp Written Blocks'])
          and (tostring(node['Temp Read Blocks'] or 0) .. ' / ' .. tostring(
            node['Temp Written Blocks'] or 0
          ))
        or nil
    )
  end

  if #lines == 0 then
    table.insert(lines, '  No additional operator properties.')
  end

  local width = math.min(82, math.max(48, math.floor(vim.o.columns * 0.7)))
  local height = math.min(#lines, math.max(4, math.floor(vim.o.lines * 0.65)))
  detail_popup = require('sqmeow.ui.popup').open({
    title = title,
    bottom = ' q / <Esc> close ',
    lines = lines,
    width = width,
    height = height,
    filetype = 'sqmeow-explain-detail',
    wrap = true,
    on_close = close_detail,
  })
end

--- The current explain view, if its buffer and window are still valid.
---@return sqmeow.ExplainView|nil
local function shown()
  if
    view
    and vim.api.nvim_buf_is_valid(view.buf)
    and vim.api.nvim_win_is_valid(view.win)
    and vim.api.nvim_win_get_buf(view.win) == view.buf
  then
    return view
  end
  return nil
end

---@param v sqmeow.ExplainView
local function draw(v)
  if not vim.api.nvim_buf_is_valid(v.buf) then
    return
  end

  v.line_to_node = {}
  local lines = {}
  local hls = {}

  local entry = v.entry
  local root = v.root
  local stats = v.stats
  local is_analyze = v.is_analyze
  local root_cost = root['Total Cost'] or 0

  local mode_str = is_analyze and 'ANALYZED' or 'ESTIMATED'
  local plan_ms = format_ms(entry['Planning Time'])
  local exec_ms = is_analyze and format_ms(entry['Execution Time'])
    or ('cost ' .. string.format('%.1f', root_cost))

  table.insert(
    lines,
    ('  %s Execution Plan  ·  %s  ·  %s'):format(v.engine, v.connection, mode_str)
  )
  table.insert(hls, { row = 0, sc = 0, ec = -1, hl = 'SqmeowExplainTitle' })

  local summary = ('  Plan: %s   Exec: %s   Buffers: %d hit / %d read'):format(
    plan_ms,
    exec_ms,
    stats.shared_hit,
    stats.shared_read
  )
  if stats.seq_scans > 0 then
    summary = summary
      .. ('   ⚠ %d Seq Scan%s'):format(stats.seq_scans, stats.seq_scans == 1 and '' or 's')
  end
  if stats.mismatches > 0 then
    summary = summary
      .. ('   ⚠ %d Est Mismatch%s'):format(stats.mismatches, stats.mismatches == 1 and '' or 'es')
  end
  table.insert(lines, v.metrics and summary or '  Native plan')
  table.insert(hls, {
    row = 1,
    sc = 0,
    ec = -1,
    hl = (stats.seq_scans > 0 or stats.mismatches > 0) and 'SqmeowExplainWarn' or 'SqmeowExplainOk',
  })

  local rule_w = math.max(
    60,
    (vim.api.nvim_win_is_valid(v.win) and vim.api.nvim_win_get_width(v.win) or 100) - 4
  )
  table.insert(lines, '  ' .. ('─'):rep(rule_w))
  table.insert(hls, { row = 2, sc = 0, ec = -1, hl = 'SqmeowRule' })
  table.insert(lines, '')

  local function walk(node, prefix, is_last, is_root)
    local meta = node._meta or {}
    local children = node.Plans or {}
    local connector = is_root and '  ' or (prefix .. (is_last and '└─ ' or '├─ '))
    local fold_glyph = (#children > 0) and (meta.collapsed and '▶ ' or '▼ ') or '• '

    local label = node['Node Type'] or 'Operator'
    if node['Relation Name'] then
      label = label .. ' on ' .. node['Relation Name']
    end
    if node['Index Name'] then
      label = label .. ' (' .. node['Index Name'] .. ')'
    end

    local left = connector .. fold_glyph .. label:gsub('\n', '\\n')
    local row_idx = #lines
    v.line_to_node[row_idx] = node
    if not v.metrics then
      table.insert(lines, left)
    else
      local left_target = 52
      local pad_n = math.max(2, left_target - vim.fn.strdisplaywidth(left))

      local bar = cost_bar(meta.pct, 10)
      local pct_str = string.format('%5.1f%%', meta.pct or 0)
      local time_str = is_analyze and string.format('%8s', format_ms(meta.excl_time))
        or string.format('%8.1f', meta.excl_cost or 0)
      local rows_str
      if is_analyze and node['Actual Rows'] ~= nil then
        rows_str = string.format(
          'rows: %-6s (est %s)',
          format_num(node['Actual Rows']),
          format_num(node['Plan Rows'])
        )
      else
        rows_str = string.format('est rows: %s', format_num(node['Plan Rows']))
      end
      local flags_str = (#(meta.flags or {}) > 0)
          and ('  [' .. table.concat(meta.flags, ', ') .. ']')
        or ''

      local line = left
        .. (' '):rep(pad_n)
        .. bar
        .. ' '
        .. pct_str
        .. '  '
        .. time_str
        .. '  '
        .. rows_str
        .. flags_str
      table.insert(lines, line)

      local sev_hl = node_severity_hl(meta, node['Node Type'])
      local bar_start = #left + pad_n
      table.insert(hls, { row = row_idx, sc = #connector, ec = #left, hl = sev_hl })
      table.insert(
        hls,
        { row = row_idx, sc = bar_start, ec = bar_start + #bar + 1 + #pct_str, hl = sev_hl }
      )
      if flags_str ~= '' then
        table.insert(
          hls,
          { row = row_idx, sc = #line - #flags_str, ec = #line, hl = 'SqmeowExplainFlag' }
        )
      end
    end

    if not meta.collapsed then
      local child_prefix = is_root and '  ' or (prefix .. (is_last and '   ' or '│  '))
      for index, child in ipairs(children) do
        walk(child, child_prefix, index == #children, false)
      end
    end
  end

  if entry.native_lines then
    for _, line in ipairs(entry.native_lines) do
      if line:find('%S') then
        v.line_to_node[#lines] = { ['Node Type'] = 'Plan line', properties = { Text = line } }
      end
      table.insert(lines, '  ' .. line)
    end
  else
    walk(root, '', true, true)
  end

  table.insert(lines, '')
  table.insert(lines, '  ── Query ──')
  table.insert(hls, { row = #lines - 1, sc = 0, ec = -1, hl = 'SqmeowExplainDim' })
  for _, sql_line in ipairs(vim.split(v.sql or '', '\n', { plain = true })) do
    table.insert(lines, '  ' .. sql_line)
    table.insert(hls, { row = #lines - 1, sc = 0, ec = -1, hl = 'SqmeowExplainDim' })
  end

  vim.api.nvim_buf_clear_namespace(v.buf, ns, 0, -1)
  require('sqmeow.ui.buffer').set_lines(v.buf, lines)

  for _, item in ipairs(hls) do
    local opts = { hl_group = item.hl }
    if item.ec and item.ec ~= -1 then
      opts.end_col = item.ec
    end
    pcall(vim.api.nvim_buf_set_extmark, v.buf, ns, item.row, item.sc, opts)
  end
end

---@param dir integer
local function jump_node(dir)
  local v = shown()
  if not v then
    return
  end
  local rows = vim.tbl_keys(v.line_to_node)
  table.sort(rows)
  if #rows == 0 then
    return
  end
  local cur = vim.api.nvim_win_get_cursor(v.win)[1] - 1
  local target = nil
  if dir > 0 then
    for _, row in ipairs(rows) do
      if row > cur then
        target = row
        break
      end
    end
  else
    for index = #rows, 1, -1 do
      if rows[index] < cur then
        target = rows[index]
        break
      end
    end
  end
  if target then
    vim.api.nvim_win_set_cursor(v.win, { target + 1, 0 })
  end
end

---@return table|nil
local function current_node()
  local v = shown()
  if not v then
    return nil
  end
  local cur = vim.api.nvim_win_get_cursor(v.win)[1] - 1
  return v.line_to_node[cur]
end

--- Close the explain plan window and any open operator details popup.
function M.close()
  close_detail()
  if not view then
    return
  end
  local win = view.win
  local buf = view.buf
  view = nil
  if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
    require('sqmeow.ui.layout').close_window(win)
  end
end

--- Actions bound in the explain plan buffer.
M.actions = {
  next_operator = function()
    jump_node(1)
  end,
  prev_operator = function()
    jump_node(-1)
  end,
  details = function()
    local node = current_node()
    if node then
      show_node_details(node)
    end
  end,
  toggle_fold = function()
    local v = shown()
    local node = current_node()
    if v and node and node.Plans and #node.Plans > 0 and node._meta then
      node._meta.collapsed = not node._meta.collapsed
      local cur = vim.api.nvim_win_get_cursor(v.win)
      draw(v)
      local count = vim.api.nvim_buf_line_count(v.buf)
      pcall(vim.api.nvim_win_set_cursor, v.win, { math.min(cur[1], count), 0 })
    end
  end,
  yank_json = function()
    local v = shown()
    if not v then
      return
    end
    vim.fn.setreg('"', v.raw)
    pcall(vim.fn.setreg, '+', v.raw)
    notify('copied the raw execution plan')
  end,
  help = function()
    require('sqmeow.ui.help').open('explain')
  end,
  close = M.close,
}

--- Open or reuse the explain buffer and render a plan.
---@param plan_doc table
---@param raw string
---@param sql_text string
---@param opts? { is_analyze?: boolean, connection?: string, engine?: string, metrics?: boolean }
---@return boolean rendered
function M.render(plan_doc, raw, sql_text, opts)
  opts = opts or {}
  local entry = (type(plan_doc) == 'table' and plan_doc[1]) or plan_doc
  local root = type(entry) == 'table' and entry.Plan or nil
  if not root then
    notify('could not read the execution plan', vim.log.levels.ERROR)
    return false
  end

  local is_analyze = opts.is_analyze == true
  local root_time = entry['Execution Time'] or root['Actual Total Time'] or 0
  local root_cost = root['Total Cost'] or 0
  local stats = M.enrich(root, root_time, root_cost, is_analyze)

  local existing = shown()
  local buf, win
  if existing then
    buf = existing.buf
    win = existing.win
    vim.api.nvim_set_current_win(win)
  else
    buf = require('sqmeow.ui.buffer').scratch('sqmeow://explain', 'sqmeow-explain')
    vim.cmd.split()
    win = vim.api.nvim_get_current_win()
    local layout = require('sqmeow.ui.layout')
    layout.set_buffer(win, buf, { release = true })
    local wo = vim.wo[win]
    wo.wrap = false
    wo.cursorline = true
    wo.number = false
    wo.relativenumber = false
    wo.signcolumn = 'no'
    wo.spell = false
    layout.fixbuf(win)
    require('sqmeow.keymap').apply('explain', buf, M.actions)
    local group = vim.api.nvim_create_augroup('sqmeow.explain', { clear = true })
    vim.api.nvim_create_autocmd('BufWipeout', {
      group = group,
      buffer = buf,
      desc = 'Forget the explain plan view',
      callback = function()
        if view and view.buf == buf then
          close_detail()
          view = nil
        end
      end,
    })
  end

  view = {
    buf = buf,
    win = win,
    entry = entry,
    root = root,
    raw = raw,
    sql = sql_text,
    is_analyze = is_analyze,
    connection = opts.connection or 'postgres',
    engine = opts.engine or 'PostgreSQL',
    metrics = opts.metrics ~= false,
    stats = stats,
    line_to_node = {},
  }

  draw(view)
  pcall(vim.api.nvim_win_set_cursor, win, { 5, 0 })
  return true
end

local function json_tree(value, label)
  if type(value) ~= 'table' then
    return { ['Node Type'] = label, properties = { Value = value } }
  end
  local name = value['Node Type'] or value.operator or value.stage or value.name
  local node = {
    ['Node Type'] = type(name) == 'string' and name or label,
    ['Relation Name'] = type(value.table_name) == 'string' and value.table_name or nil,
    properties = {},
    Plans = {},
  }
  if vim.islist(value) then
    for index, child in ipairs(value) do
      if type(child) == 'table' then
        table.insert(node.Plans, json_tree(child, tostring(index)))
      else
        node.properties[tostring(index)] = child
      end
    end
    return node
  end

  local keys = vim.tbl_keys(value)
  table.sort(keys)
  for _, key in ipairs(keys) do
    local child = value[key]
    if (key == 'children' or key == 'Plans') and type(child) == 'table' then
      for index, operator in ipairs(child) do
        table.insert(node.Plans, json_tree(operator, tostring(index)))
      end
    elseif type(child) == 'table' and next(child) then
      table.insert(node.Plans, json_tree(child, key))
    else
      node.properties[key] = child
    end
  end
  return node
end

local function sqlite_tree(rows)
  local root = { ['Node Type'] = 'Query Plan', properties = {}, Plans = {} }
  local nodes = {}
  for _, row in ipairs(rows) do
    nodes[row.id] = {
      ['Node Type'] = row.detail,
      properties = { ID = row.id, Parent = row.parent, Detail = row.detail },
      Plans = {},
    }
  end
  for _, row in ipairs(rows) do
    local parent = nodes[row.parent] or root
    table.insert(parent.Plans, nodes[row.id])
  end
  return root
end

local function read_plan(raw, format)
  if format == 'text' or format == 'xml' then
    local text = format == 'xml' and raw:gsub('>%s*<', '>\n<') or raw
    return { native_lines = vim.split(text, '\n', { plain = true }), Plan = {} }
  end
  local ok, decoded = pcall(vim.json.decode, raw)
  if not ok or type(decoded) ~= 'table' then
    return nil
  end
  if format == 'postgres' then
    return decoded
  end
  if format == 'sqlite' then
    return { Plan = sqlite_tree(decoded) }
  end
  return { Plan = json_tree(decoded, 'Query Plan') }
end

--- Finish an explain request without passing it through query results or history.
---@param payload table
function M.on_done(payload)
  local pending = silent_calls[payload.call_id]
  if not pending or pending.conn_id ~= payload.conn_id then
    return
  end
  finish_silent_call(payload.call_id)
  if payload.cancelled then
    return notify('explain cancelled', vim.log.levels.WARN)
  end
  if payload.error then
    return notify('explain failed: ' .. payload.error, vim.log.levels.ERROR)
  end
  if pending.seq < call_seq then
    return
  end
  local plan = read_plan(payload.raw, payload.format)
  if not plan then
    return notify('could not read the execution plan', vim.log.levels.ERROR)
  end
  M.render(plan, payload.raw, payload.sql, {
    is_analyze = payload.analyze,
    connection = pending.connection,
    engine = payload.engine,
    metrics = payload.format == 'postgres',
  })
end

--- Execute a silent EXPLAIN query against `connection` and open the plan viewer.
---@param connection table Active connection from `sqmeow.core.state`.
---@param sql string
---@param opts? { analyze?: boolean, line?: integer }
---@return integer|nil call_id
---@return string|nil err
function M.run(connection, sql, opts)
  opts = opts or {}
  require('sqmeow.rpc.events').ensure()
  local rpc = require('sqmeow.rpc.client')

  local supported, err = rpc.supports('explain')
  if not supported then
    notify(err or 'the engine does not support explain', vim.log.levels.ERROR)
    return nil, err
  end
  local call_id, req_err = rpc.request('explain', {
    conn_id = connection.id,
    sql = sql,
    line = opts.line,
    analyze = opts.analyze == true,
  })
  if not call_id then
    notify(req_err or 'explain query was refused', vim.log.levels.ERROR)
    return nil, req_err
  end

  call_seq = call_seq + 1
  active_call_id = call_id
  silent_calls[call_id] = {
    conn_id = connection.id,
    connection = connection.name or connection.dialect,
    seq = call_seq,
  }
  return call_id
end

--- The call id of an in-flight silent EXPLAIN run, if any.
---@return integer|nil
function M.active_call_id()
  return active_call_id
end

--- Clear pending silent calls on engine restart or stop.
function M.invalidate()
  silent_calls = {}
  active_call_id = nil
end

--- The explain view's state, for tests.
---@return sqmeow.ExplainView|nil
function M.state()
  return view
end

return M
