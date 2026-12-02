-- Subcommands for one domain; required directly by sqmeow.commands.
-- No re-export.

local M = {}

local notify = require('sqmeow.core.utils').notify

--- Discard a return value.
local function void(_) end

M.subcommands = {
  execute = {
    desc = 'Run the current buffer, the selection, or the given SQL',
    run = function(args, opts)
      if #args > 0 then
        return void(require('sqmeow.api.query').execute(table.concat(args, ' ')))
      end
      if opts.range and opts.range > 0 then
        return void(require('sqmeow.api.query').execute_range(opts.line1, opts.line2))
      end
      void(require('sqmeow.api.query').execute_buffer())
    end,
  },
  statement = {
    desc = 'Run the statement the cursor is in',
    run = function()
      void(require('sqmeow.api.query').execute_statement())
    end,
  },
  explain = {
    desc = 'Explain the statement under the cursor, the selection, or the given SQL',
    run = function(_, opts)
      local query = require('sqmeow.api.query')
      local sql = opts.args:match('^%s*%S+%s+(.*)$') or ''
      local analyze = sql == '--analyze' or sql:match('^%-%-analyze%s') ~= nil
      local settings = { analyze = analyze }
      if analyze then
        sql = vim.trim(sql:sub(#'--analyze' + 1))
      end
      if sql ~= '' then
        return void(query.explain(sql, settings))
      end
      if opts.range and opts.range > 0 then
        return void(query.explain_range(opts.line1, opts.line2, settings))
      end
      void(query.explain_statement(settings))
    end,
  },
  cancel = {
    desc = 'Stop the running query',
    run = function()
      if not require('sqmeow.api.query').cancel() then
        notify('there is no query running')
      end
    end,
  },
  next = {
    desc = 'Show the next page of results',
    run = function()
      require('sqmeow.api.query').next_page()
    end,
  },
  prev = {
    desc = 'Show the previous page of results',
    run = function()
      require('sqmeow.api.query').prev_page()
    end,
  },
  next_result = {
    desc = "Show the next statement's result",
    run = function()
      require('sqmeow.api.query').next_result()
    end,
  },
  prev_result = {
    desc = "Show the previous statement's result",
    run = function()
      require('sqmeow.api.query').prev_result()
    end,
  },
}

return M
