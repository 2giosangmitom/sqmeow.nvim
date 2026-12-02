-- Visual execution plan viewer: query wrapping, tree enrichment, rendering,
-- folding, navigation, operator detail popup, and silent RPC execution.
---@diagnostic disable: duplicate-set-field
local MiniTest = require('mini.test')
local eq = MiniTest.expect.equality
local helpers = require('tests.ui.helpers')

local explain = require('sqmeow.ui.explain')
local rpc = require('sqmeow.rpc.client')
local state = require('sqmeow.core.state')
local result = require('sqmeow.ui.result')
local history = require('sqmeow.server.history')

local function sample_plan()
  return {
    {
      ['Planning Time'] = 0.42,
      ['Execution Time'] = 10.0,
      Plan = {
        ['Node Type'] = 'Hash Join',
        ['Join Type'] = 'Inner',
        ['Hash Cond'] = '(o.customer_id = c.id)',
        ['Startup Cost'] = 10.0,
        ['Total Cost'] = 100.0,
        ['Plan Rows'] = 500,
        ['Actual Rows'] = 500,
        ['Actual Loops'] = 1,
        ['Actual Total Time'] = 10.0,
        ['Shared Hit Blocks'] = 135,
        ['Shared Read Blocks'] = 7,
        Plans = {
          {
            ['Node Type'] = 'Seq Scan',
            ['Relation Name'] = 'orders',
            ['Alias'] = 'o',
            ['Filter'] = "(status = 'paid')",
            ['Startup Cost'] = 0.0,
            ['Total Cost'] = 70.0,
            ['Plan Rows'] = 10,
            ['Actual Rows'] = 500,
            ['Actual Loops'] = 1,
            ['Actual Total Time'] = 7.0,
            ['Shared Hit Blocks'] = 100,
            ['Shared Read Blocks'] = 5,
          },
          {
            ['Node Type'] = 'Index Scan',
            ['Relation Name'] = 'customers',
            ['Index Name'] = 'customers_pkey',
            ['Startup Cost'] = 0.15,
            ['Total Cost'] = 15.0,
            ['Plan Rows'] = 100,
            ['Actual Rows'] = 100,
            ['Actual Loops'] = 1,
            ['Actual Total Time'] = 1.0,
            ['Shared Hit Blocks'] = 15,
            ['Shared Read Blocks'] = 0,
          },
        },
      },
    },
  }
end

local T = MiniTest.new_set({
  hooks = {
    post_case = function()
      explain.close()
      explain.invalidate()
    end,
  },
})

T['enriches plan nodes with exclusive time, cost, buffers, and flags'] = function()
  local doc = sample_plan()
  local root = doc[1].Plan
  local stats = explain.enrich(root, 10.0, 100.0, true)

  eq(stats.seq_scans, 1)
  eq(stats.mismatches, 1)
  eq(stats.shared_hit, 135)
  eq(stats.shared_read, 7)

  -- Hash Join exclusive time: 10.0 - (7.0 + 1.0) = 2.0ms => 20%
  eq(math.floor(root._meta.excl_time + 0.5), 2)
  eq(math.floor(root._meta.pct + 0.5), 20)

  local seq = root.Plans[1]
  eq(seq._meta.is_seq_scan, true)
  eq(seq._meta.has_mismatch, true)
  eq(seq._meta.flags, { 'FULL SCAN', 'EST MISMATCH' })
end

T['renders operator tree, supports jump, fold, yank, and close'] = function()
  local doc = sample_plan()
  local raw = vim.json.encode(doc)
  local ok = explain.render(doc, raw, 'SELECT * FROM orders', {
    is_analyze = true,
    connection = 'demo',
  })
  eq(ok, true)

  local v = assert(explain.state())
  eq(vim.bo[v.buf].filetype, 'sqmeow-explain')
  eq(vim.bo[v.buf].modifiable, false)

  local lines = vim.api.nvim_buf_get_lines(v.buf, 0, -1, false)
  local joined = table.concat(lines, '\n')
  eq(joined:find('Hash Join', 1, true) ~= nil, true)
  eq(joined:find('Seq Scan on orders', 1, true) ~= nil, true)
  eq(joined:find('[FULL SCAN, EST MISMATCH]', 1, true) ~= nil, true)
  eq(joined:find('Index Scan on customers (customers_pkey)', 1, true) ~= nil, true)

  -- Cursor starts on root operator (line 5); next_operator moves to child on line 6
  eq(vim.api.nvim_win_get_cursor(v.win)[1], 5)
  explain.actions.next_operator()
  eq(vim.api.nvim_win_get_cursor(v.win)[1], 6)
  explain.actions.prev_operator()
  eq(vim.api.nvim_win_get_cursor(v.win)[1], 5)

  -- Folding root hides its children
  explain.actions.toggle_fold()
  local folded = table.concat(vim.api.nvim_buf_get_lines(v.buf, 0, -1, false), '\n')
  eq(folded:find('Seq Scan on orders', 1, true), nil)
  explain.actions.toggle_fold()
  local unfolded = table.concat(vim.api.nvim_buf_get_lines(v.buf, 0, -1, false), '\n')
  eq(unfolded:find('Seq Scan on orders', 1, true) ~= nil, true)

  -- Yank copies raw JSON to unnamed register
  explain.actions.yank_json()
  eq(vim.fn.getreg('"'), raw)

  -- Close cleans up state
  explain.actions.close()
  eq(explain.state(), nil)
end

T['uses a separate RPC and event without opening the grid or overwriting state.call'] = function()
  local doc = sample_plan()
  local raw = vim.json.encode(doc)
  local prev_call = { call_id = 99, state = 'done', sql = 'SELECT 42' }
  state.call = prev_call

  local result_rendered = false
  local history_appended = false
  local methods = {}

  helpers.stub(result, 'render', function()
    result_rendered = true
  end)
  helpers.stub(history, 'append', function()
    history_appended = true
  end)
  helpers.stub(rpc, 'request', function(method, args)
    table.insert(methods, { method = method, args = args })
    return 101, nil
  end)

  local cid = explain.run({ id = 1, name = 'pg', dialect = 'postgres' }, 'SELECT * FROM orders')
  eq(cid, 101)
  eq(methods, {
    { method = 'explain', args = { conn_id = 1, sql = 'SELECT * FROM orders', analyze = false } },
  })
  explain.on_done({
    call_id = 101,
    conn_id = 1,
    raw = raw,
    format = 'postgres',
    engine = 'PostgreSQL',
    sql = 'SELECT * FROM orders',
    analyze = false,
  })

  eq(result_rendered, false)
  eq(history_appended, false)
  eq(state.call, prev_call)
  eq(explain.state() ~= nil, true)
  eq(explain.active_call_id(), nil)
  eq(#methods, 1)
end

T['routes query.cancel() to an in-flight silent EXPLAIN and guards invalidate()'] = function()
  local cancelled_id = nil
  helpers.stub(rpc, 'request', function(method, args)
    if method == 'explain' then
      return 202, nil
    elseif method == 'cancel' then
      cancelled_id = args.call_id
      return true, nil
    end
    return nil, nil
  end)

  local cid = explain.run({ id = 1, name = 'pg', dialect = 'postgres' }, 'SELECT 1')
  eq(cid, 202)
  eq(explain.active_call_id(), 202)

  -- query.cancel() stops the active explain call without replacing state.call
  eq(require('sqmeow.api.query').cancel(), true)
  eq(cancelled_id, 202)

  explain.invalidate()
  explain.run({ id = 2, name = 'new engine', dialect = 'postgres' }, 'SELECT 2')
  explain.on_done({ call_id = 202, conn_id = 1, raw = '{}', format = 'json', sql = 'SELECT 1' })
  eq(explain.state(), nil)
  eq(explain.active_call_id(), 202)
  explain.on_done({ call_id = 202, conn_id = 2, cancelled = true })
  eq(explain.active_call_id(), nil)
end

T['keeps remaining EXPLAIN calls reachable by cancellation when a newer one completes'] = function()
  local next_id = 300
  local cancelled_id = nil

  helpers.stub(rpc, 'request', function(method, args)
    if method == 'explain' then
      next_id = next_id + 1
      return next_id, nil
    elseif method == 'cancel' then
      cancelled_id = args.call_id
      return true, nil
    end
    return nil, nil
  end)

  local first = explain.run({ id = 1, name = 'pg_a', dialect = 'postgres' }, 'SELECT 1')
  local second = explain.run({ id = 2, name = 'pg_b', dialect = 'postgres' }, 'SELECT 2')
  eq(first, 301)
  eq(second, 302)
  eq(explain.active_call_id(), 302)

  -- When the newer call finishes, active_call_id falls back to the still-pending first call
  explain.on_done({ call_id = 302, conn_id = 2, cancelled = true })
  eq(explain.active_call_id(), 301)
  eq(require('sqmeow.api.query').cancel(), true)
  eq(cancelled_id, 301)

  -- Clearing the last pending call sets active_call_id to nil
  explain.on_done({ call_id = 301, conn_id = 1, cancelled = true })
  eq(explain.active_call_id(), nil)
end

T['renders SQLite parent-child relationships even when a child row arrives first'] = function()
  helpers.stub(rpc, 'request', function()
    return 401, nil
  end)
  explain.run({ id = 1, name = 'local', dialect = 'sqlite' }, 'SELECT 1')
  explain.on_done({
    call_id = 401,
    conn_id = 1,
    raw = '[{"id":2,"parent":1,"detail":"SCAN child"},{"id":1,"parent":0,"detail":"parent"}]',
    format = 'sqlite',
    engine = 'SQLite',
    sql = 'SELECT 1',
  })
  local view = assert(explain.state())
  eq(view.root.Plans[1].Plans[1]['Node Type'], 'SCAN child')
  eq(view.metrics, false)
end

return T
