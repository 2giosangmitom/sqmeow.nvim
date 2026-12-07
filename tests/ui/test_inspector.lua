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

T['format_json pretty-prints and minifies without external CLI'] = function()
  local raw = '{"b":1,"a":[true,null,{"k":"v"},[],{}]}'
  local formatted, minified, valid = inspector.format_json(raw)
  eq(valid, true)
  eq(
    formatted,
    table.concat({
      '{',
      '  "b": 1,',
      '  "a": [',
      '    true,',
      '    null,',
      '    {',
      '      "k": "v"',
      '    },',
      '    [],',
      '    {}',
      '  ]',
      '}',
    }, '\n')
  )
  eq(minified, raw)
end

T['format_json preserves 64-bit integers and numeric literals verbatim'] = function()
  local raw = '{"id":9007199254740993,"price":1.00,"quoted":"a\\"b"}'
  local formatted, minified, valid = inspector.format_json(raw)
  eq(valid, true)
  eq(formatted:find('9007199254740993', 1, true) ~= nil, true)
  eq(formatted:find('1.00', 1, true) ~= nil, true)
  eq(minified, raw)
end

T['format_json falls back to raw text on invalid JSON'] = function()
  local formatted, minified, valid = inspector.format_json('{not json')
  eq(valid, false)
  eq(formatted, '{not json')
  eq(minified, '{not json')
end

T['format_xml indents nested elements, inline text, comments, and self-closing tags'] = function()
  local raw =
    '<?xml version="1.0"?><root><!-- note --><item id="1"><name>cat</name><empty/></item></root>'
  local formatted, minified = inspector.format_xml(raw)
  eq(
    formatted,
    table.concat({
      '<?xml version="1.0"?>',
      '<root>',
      '  <!-- note -->',
      '  <item id="1">',
      '    <name>cat</name>',
      '    <empty/>',
      '  </item>',
      '</root>',
    }, '\n')
  )
  eq(minified, raw)
end

T['format_xml preserves CDATA, mixed-content spacing, and quoted attribute >'] = function()
  local cdata = '<root><![CDATA[<a> <b>]]></root>'
  local c_fmt, c_min = inspector.format_xml(cdata)
  eq(c_fmt, cdata)
  eq(c_min, cdata)

  local mixed = '<doc><p>Hello <b>world</b> !</p></doc>'
  local m_fmt, m_min = inspector.format_xml(mixed)
  eq(m_fmt, '<doc>\n  <p>Hello <b>world</b> !</p>\n</doc>')
  eq(m_min, mixed)

  local attr = '<root a="x>y"><child/></root>'
  local a_fmt, a_min = inspector.format_xml(attr)
  eq(a_fmt, '<root a="x>y">\n  <child/>\n</root>')
  eq(a_min, attr)
end

local rpc = require('sqmeow.rpc.client')
local state = require('sqmeow.core.state')
local detail = require('sqmeow.ui.detail')
local original_request, original_call
local note_value = '  {\n\t"looks":"like json"\n}  \n'

T['popup'] = MiniTest.new_set({
  hooks = {
    pre_case = function()
      original_request, original_call = rpc.request, state.call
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
      rpc.request = function()
        return {
          { name = 'payload', declared_type = 'jsonb', value = '{"x":1,"y":[2,3]}' },
          { name = 'doc', declared_type = 'xml', value = '<root><a>1</a></root>' },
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
  eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), {
    '{',
    '  "x": 1,',
    '  "y": [',
    '    2,',
    '    3',
    '  ]',
    '}',
  })

  inspector.actions.yank()
  eq(vim.fn.getreg('"'), '{\n  "x": 1,\n  "y": [\n    2,\n    3\n  ]\n}')

  inspector.actions.yank_minified()
  eq(vim.json.decode(vim.fn.getreg('"')), { x = 1, y = { 2, 3 } })
end

T['popup']['opens XML popup for built-in xml column'] = function()
  local opened = inspector.open(0, 1)
  eq(opened, true)
  eq(vim.bo.filetype, 'xml')
  eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), {
    '<root>',
    '  <a>1</a>',
    '</root>',
  })
end

T['popup']['preserves plain text even when content looks like JSON'] = function()
  eq(inspector.open(0, 3), true)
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
  eq(vim.bo.filetype, '')
  eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { 'NULL' })
end

T['popup']['can inspect a JSON field from the row details popup'] = function()
  detail.open(0)
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  detail.actions.inspect_cell()
  eq(vim.bo.filetype, 'json')
  eq(vim.api.nvim_buf_get_lines(0, 0, -1, false)[1], '{')
end

T['popup']['can inspect a varchar field from the row details popup'] = function()
  detail.open(0)
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  detail.actions.inspect_cell()
  eq(vim.bo.filetype, '')
  eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { '  A title  ' })
end

return T
