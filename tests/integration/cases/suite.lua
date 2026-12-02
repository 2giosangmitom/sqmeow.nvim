local MiniTest = require('mini.test')
local db = require('tests.integration.helpers')
local M = {}

--- A suite shares a connection, except when each case needs a fresh in-memory database.
---@param url string|nil
---@param opts? { connect?: table, fresh?: boolean, setup?: fun() }
function M.new(url, opts)
  opts = opts or {}
  local ctx = { url = url }
  local T = MiniTest.new_set({
    hooks = {
      pre_once = function()
        if url and not opts.fresh then
          local connection = db.open(url, opts.connect)
          if opts.setup then
            opts.setup()
          end
          ctx.connection = connection
        end
      end,
      pre_case = function()
        if not url then
          MiniTest.skip('database unavailable; start it with mise run db:up')
        elseif opts.fresh then
          ctx.connection = db.open(url, opts.connect)
        elseif not ctx.connection then
          MiniTest.skip('database setup failed')
        end
      end,
      post_case = function()
        if opts.fresh then
          db.disconnect()
        end
      end,
      post_once = function()
        if url and not opts.fresh then
          db.disconnect()
        end
      end,
    },
  })
  return T, ctx
end

return M
