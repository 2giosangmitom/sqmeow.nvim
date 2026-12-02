local MiniTest = require('mini.test')
local eq = MiniTest.expect.equality
local state = require('sqmeow.core.state')

local events, autocmd

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      events = {}
      autocmd = vim.api.nvim_create_autocmd('User', {
        pattern = 'SqmeowConnectionChanged',
        callback = function(event)
          table.insert(events, event.data)
        end,
      })
    end,
    post_case = function()
      vim.api.nvim_del_autocmd(autocmd)
      state.reset()
    end,
  },
})

local function open(id, name, dialect)
  state.add_connection({
    id = id,
    name = name,
    url = 'sqlite::memory:',
    dialect = dialect or 'sqlite',
    state = 'connected',
  })
end

T['the first connection becomes active and says so'] = function()
  open(1, 'dev')
  open(2, 'prod')
  eq(events, { { connection = 'dev', dialect = 'sqlite' } })
end

T['switching the active connection fires once per change'] = function()
  open(1, 'dev')
  open(2, 'prod')
  events = {}

  state.set_current(2)
  state.set_current(2)
  eq(events, { { connection = 'prod', dialect = 'sqlite' } })
end

T['the active connection reports its own dialect when names repeat'] = function()
  open(1, 'dev')
  open(2, 'dev', 'duckdb')
  events = {}

  state.set_current(2)
  eq(events, { { connection = 'dev', dialect = 'duckdb' } })
end

T['closing the active connection moves on, then clears it'] = function()
  open(1, 'dev')
  open(2, 'prod')
  events = {}

  state.remove_connection(1)
  state.remove_connection(2)
  eq(events, { { connection = 'prod', dialect = 'sqlite' }, vim.empty_dict() })
end

T['pinning a buffer names the buffer'] = function()
  open(1, 'dev')
  local buf = vim.api.nvim_create_buf(false, true)
  MiniTest.finally(function()
    vim.api.nvim_buf_delete(buf, { force = true })
  end)
  events = {}

  state.bind(buf, 'dev')
  state.bind(buf, 'dev')
  state.bind(buf, 'closed')
  state.bind(buf, nil)
  eq(events, {
    { buf = buf, connection = 'dev', dialect = 'sqlite' },
    { buf = buf, connection = 'closed' },
    { buf = buf },
  })
end

return T
