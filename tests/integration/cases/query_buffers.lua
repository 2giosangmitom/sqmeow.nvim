-- Buffer statement boundaries through every backend: a whole buffer runs each statement, a line
-- picks the one it sits in, and the row cap holds per request.

local MiniTest = require('mini.test')
local db = require('tests.integration.helpers')
local eq = require('tests.integration.cases.assert').eq
local contains = require('tests.integration.cases.assert').contains

--- `query.max_rows` as the plugin ships it.
local DEFAULT_MAX_ROWS = 100000

local function query_buffers(T, url, opts)
  local source = opts.source
  local lines = opts.lines
  local markers = opts.markers
  local cap = opts.cap
  local unenforced = opts.unenforced
  local connect = opts.connect or {}

  T['buffer statements keep their boundaries'] = function()
    local whole = db.run(source)
    local results = whole.results or { whole }
    eq(
      #results,
      #lines,
      vim.inspect(vim.tbl_map(function(r)
        return r.sql
      end, results))
    )
    for _, result in ipairs(results) do
      eq(result.state, 'done', result.error)
      assert(result.count > 0, result.sql .. ' should return rows')
    end
    for index, line in ipairs(lines) do
      local one = db.run(source, { line = line })
      eq(one.results, nil, 'line ' .. line .. ' picks one statement')
      assert(one.count > 0, one.sql .. ' should return rows')
      if markers[index] then
        contains(one.sql, markers[index])
      end
      for other_index, other in ipairs(markers) do
        if other_index ~= index and other then
          assert(not one.sql:find(other, 1, true), 'line ' .. line .. ' ran ' .. one.sql)
        end
      end
    end
    if cap then
      db.configure({ max_rows = 1 })
      MiniTest.finally(function()
        db.configure({ max_rows = DEFAULT_MAX_ROWS })
      end)
      local capped = db.run(cap)
      eq(capped.count, 1)
      eq(capped.truncated, true)
      -- A prior request's cap must not leak into the next one's text.
      local first = db.run(source, { line = lines[1] })
      if markers[1] then
        contains(first.sql, markers[1])
      end
      eq(first.results, nil)
    end
    if unenforced then
      local guarded =
        db.connect(url, vim.tbl_extend('force', connect, { read_only = true, keep = false }))
      eq(guarded.state, 'connected', guarded.error)
      contains(guarded.notice, 'no read-only sessions')
      db.disconnect(guarded.id)
    end
  end
end

return {
  DEFAULT_MAX_ROWS = DEFAULT_MAX_ROWS,
  add = query_buffers,
}
