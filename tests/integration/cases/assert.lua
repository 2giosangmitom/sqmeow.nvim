local expect = require('mini.test').expect
local M = {}

function M.eq(actual, expected, message)
  return expect.equality(actual, expected, { fail_reason = message })
end

--- Assert one cell's engine type and text, using Lua's one-based positions.
function M.cell_is(result, row, column, type_name, value, message)
  local found = (result.cells[row] or {})[column]
  local position = ('cell %d,%d'):format(row, column)
  if not found then
    error(('no %s in %s'):format(position, vim.inspect(result)), 2)
  end
  M.eq(
    { type = found.type, value = found.value },
    { type = type_name, value = value },
    message or position
  )
end

function M.is_null(result, row, column)
  M.cell_is(result, row, column, 'null', vim.NIL)
end

function M.contains(text, needle, opts)
  local haystack = tostring(text or '')
  local target = needle
  if (opts or {}).caseless then
    haystack, target = haystack:lower(), needle:lower()
  end
  assert(haystack:find(target, 1, true), ('expected %q to contain %q'):format(haystack, needle))
end

function M.refused_by_driver(connection)
  M.eq(connection.state, 'error', vim.inspect(connection))
  assert(connection.error and connection.error ~= '', 'the failure should say why')
  assert(
    not connection.error:find('unsupported database URL', 1, true),
    'a known scheme should reach its driver: ' .. connection.error
  )
end

function M.read_only(result, what)
  what = what or result.sql
  M.eq(result.state, 'done', result.error)
  M.eq(result.source, nil, what .. ' should not be editable')
end

return M
