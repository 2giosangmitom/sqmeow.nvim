-- Popup tests temporarily replace RPC to avoid needing an engine.
---@diagnostic disable: duplicate-set-field
local MiniTest = require('mini.test')

local eq = MiniTest.expect.equality
local inspector = require('sqmeow.ui.inspector')

local T = MiniTest.new_set({
  hooks = {
    pre_once = function()
      require('sqmeow').setup()
    end,
  },
})

T['detect_kind recognizes built-in JSON and XML database types only'] = function()
  eq(inspector.detect_kind({ declared_type = 'json' }), 'json')
  eq(inspector.detect_kind({ declared_type = 'jsonb' }), 'json')
  eq(inspector.detect_kind({ type_name = 'JSON' }), 'json')
  eq(inspector.detect_kind({ declared_type = 'jsonb[]' }), 'json')
  eq(inspector.detect_kind({ declared_type = 'object', class = 'json' }), 'json')

  eq(inspector.detect_kind({ declared_type = 'xml' }), 'xml')
  eq(inspector.detect_kind({ type_name = 'XML' }), 'xml')
  eq(inspector.detect_kind({ declared_type = 'xmltype' }), 'xml')
  eq(inspector.detect_kind({ declared_type = 'SYS.XMLTYPE' }), 'xml')

  eq(inspector.detect_kind({ declared_type = 'text', class = 'text' }), nil)
  eq(inspector.detect_kind({ declared_type = 'jsonpath', class = 'text' }), nil)
  eq(inspector.detect_kind({ declared_type = 'varchar(255)', class = 'text' }), nil)
  eq(inspector.detect_kind({ declared_type = 'integer', class = 'number' }), nil)
  eq(inspector.detect_kind({ declared_type = 'bytea', class = 'binary' }), nil)
  eq(inspector.detect_kind({}), nil)
end

local rpc = require('sqmeow.rpc.client')
local state = require('sqmeow.core.state')
local detail = require('sqmeow.ui.detail')
local original_request, original_call
local format_request
local json_value = '{ "x": 1, "y": [2, 3] }'
local xml_value = '<root><a>1</a></root>'
local note_value = '  {\n\t"looks":"like json"\n}  \n'

T['popup'] = MiniTest.new_set({
  hooks = {
    pre_case = function()
      original_request, original_call = rpc.request, state.call
      format_request = nil
      state.call = {
        call_id = 1,
        state = 'done',
        columns = {
          { name = 'payload', type_name = 'jsonb', class = 'json', nulls = false, numeric = false },
          { name = 'doc', type_name = 'xml', class = 'text', nulls = false, numeric = false },
          { name = 'title', type_name = 'varchar', class = 'text', nulls = false, numeric = false },
          { name = 'note', type_name = 'text', class = 'text', nulls = false, numeric = false },
        },
      }
      rpc.request = function(method, args)
        if method == 'format_cell' then
          format_request = args
          return true
        end
        eq(method, 'row')
        return {
          { name = 'payload', declared_type = 'jsonb', value = json_value },
          { name = 'doc', declared_type = 'xml', value = xml_value },
          { name = 'title', declared_type = 'varchar', value = '  A title  ' },
          { name = 'note', declared_type = 'text', value = note_value },
        }
      end
    end,
    post_case = function()
      inspector.close()
      detail.close()
      rpc.request, state.call = original_request, original_call
    end,
  },
})

T['popup']['opens foldable read-only JSON popup and supports yanking'] = function()
  local opened = inspector.open(0, 0)
  eq(opened, true)
  eq(vim.bo.filetype, 'json')
  eq(vim.bo.modifiable, false)
  eq(vim.wo.foldenable, true)
  eq(vim.wo.foldlevel, 99)
  eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { json_value })
  eq(format_request.kind, 'json')
  eq(format_request.value, json_value)
  eq(format_request.call_id, 1)

  local formatted = '{\n  "x": 1,\n  "y": [\n    2,\n    3\n  ]\n}'
  local compact = '{"x":1,"y":[2,3]}'
  rpc.dispatch('cell:formatted', {
    request_id = format_request.request_id,
    formatted = formatted,
    compact = compact,
  })
  eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), vim.split(formatted, '\n'))
  eq(vim.bo.modifiable, false)

  inspector.actions.yank()
  eq(vim.fn.getreg('"'), formatted)
  inspector.actions.yank_minified()
  eq(vim.fn.getreg('"'), compact)
end

T['popup']['shows original XML when no formatter is available'] = function()
  local opened = inspector.open(0, 1)
  eq(opened, true)
  eq(vim.bo.filetype, 'xml')
  eq(format_request.kind, 'xml')
  eq(format_request.value, xml_value)
  rpc.dispatch('cell:formatted', {
    request_id = format_request.request_id,
    error = 'the database could not format this value',
  })
  eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { xml_value })
  inspector.actions.yank_minified()
  eq(vim.fn.getreg('"'), xml_value)
end

T['popup']['ignores responses belonging to a previous cell'] = function()
  eq(inspector.open(0, 0), true)
  local stale_request = format_request.request_id
  eq(inspector.open(0, 1), true)
  rpc.dispatch('cell:formatted', { request_id = stale_request, formatted = 'old value' })
  eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { xml_value })
  local formatted = '<root>\n  <a>1</a>\n</root>'
  rpc.dispatch('cell:formatted', { request_id = format_request.request_id, formatted = formatted })
  eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), vim.split(formatted, '\n'))
  inspector.actions.yank_minified()
  eq(vim.fn.getreg('"'), xml_value)
end

T['popup']['preserves plain text even when content looks like JSON'] = function()
  eq(inspector.open(0, 3), true)
  eq(format_request, nil)
  eq(vim.bo.filetype, '')
  eq(vim.bo.modifiable, false)
  eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { '  {', '\t"looks":"like json"', '}  ', '' })

  inspector.actions.yank()
  eq(vim.fn.getreg('"'), note_value)
  inspector.actions.yank_minified()
  eq(vim.fn.getreg('"'), note_value)
end

T['popup']['shows SQL NULL without JSON formatting'] = function()
  local opened = inspector.open_cell({
    name = 'payload',
    declared_type = 'jsonb',
    is_null = true,
    value = '',
  })
  eq(opened, true)
  eq(format_request, nil)
  eq(vim.bo.filetype, '')
  eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { 'NULL' })
end

T['popup']['can inspect a JSON field from the row details popup'] = function()
  detail.open(0)
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  detail.actions.inspect_cell()
  eq(vim.bo.filetype, 'json')
  eq(format_request.call_id, 1)
  eq(format_request.value, json_value)
  eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { json_value })
end

T['popup']['can inspect a varchar field from the row details popup'] = function()
  detail.open(0)
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  detail.actions.inspect_cell()
  eq(vim.bo.filetype, '')
  eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { '  A title  ' })
end

return T
