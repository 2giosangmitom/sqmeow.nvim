--- Buffer-local mappings per window, plus `<Plug>` actions for custom maps.
---
--- Override mappings in `setup()` by window and action (`string`, `string[]`, or
--- `false` to disable): >lua
---   require('sqmeow').setup({
---     keymaps = {
---       drawer = { close = { 'q', '<Esc>' } },
---       picker = { columns = '<C-l>' },
---       result = { next_page = '<C-n>', prev_page = '<C-p>' },
---       editor = { execute_buffer = '<leader>rr', cancel = false },
---     },
---   })
--- <
--- Press `?` in a sqmeow window to see its mappings. `:checkhealth sqmeow`
--- reports unknown action names. In row details (`K`), use `y` to yank,
--- `/` to search, `gd`/`gr` to follow foreign keys, and `q`/`<Esc>` to close.
---
--- `gi` opens a cell from the result grid or row details. When a live
--- connection can format JSON or XML, the inspector shows the database's
--- formatted value. Otherwise it shows the original value.
---
--- `<Plug>` mappings:
---   `<Plug>(sqmeow-toggle)`              Toggle drawer and result windows
---   `<Plug>(sqmeow-execute)`             Run current buffer
---   `<Plug>(sqmeow-execute-selection)`   Run selection (normal/visual)
---   `<Plug>(sqmeow-explain)`             Explain statement under cursor
---   `<Plug>(sqmeow-explain-selection)`   Explain selection
---   `<Plug>(sqmeow-result-float)`        Toggle result float
---   `<Plug>(sqmeow-cancel)`              Cancel running query
---   `<Plug>(sqmeow-add-connection)`      Add connection
---   `<Plug>(sqmeow-scratch)`             Create scratchpad
---@tag sqmeow-keymaps
---@toc_entry Keymaps

local M = {}

---@private
---@class sqmeow.Keymap
---@field action string The name the configuration overrides it by.
---@field lhs string|string[] One key, or several that do the same thing.
---@field mode string|string[]|nil Defaults to normal mode.
---@field desc string Shown by which-key, by `:map`, and in the cheatsheet.

---@private
---@class sqmeow.ResolvedKeymap
---@field action string
---@field lhs string[] Empty for an action the user turned off.
---@field mode string|string[]
---@field desc string

--- Built-in mappings, per surface.
---@eval return require('sqmeow.keymap').summary()
---@type table<string, sqmeow.Keymap[]>
M.defaults = {
  drawer = {
    { action = 'toggle', lhs = { '<CR>', 'o' }, desc = 'Expand or collapse the node' },
    { action = 'preview', lhs = 'p', desc = 'Show relation preview or reopen a recorded query' },
    {
      action = 'preview_editor',
      lhs = 'P',
      desc = 'Preview relation or recorded query in an editor',
    },
    { action = 'structure', lhs = 'K', desc = 'Show the structure of this table or key' },
    { action = 'relationships', lhs = 'gR', desc = 'Browse table relationships' },
    {
      action = 'diagram',
      lhs = 'gE',
      desc = "Show the schema's entity-relationship diagram, or this table's neighbourhood",
    },
    { action = 'filter_keys', lhs = 'f', desc = 'Show only the Redis keys matching a pattern' },
    { action = 'refresh', lhs = 'r', desc = 'Reload this subtree' },
    { action = 'yank_name', lhs = 'y', desc = 'Yank the qualified name or history command' },
    { action = 'yank_select', lhs = 's', desc = 'Yank a SELECT for this relation' },
    -- `r` refreshes on every surface.
    { action = 'rename', lhs = 'R', desc = 'Rename the connection or scratchpad under the cursor' },
    { action = 'use', lhs = 'u', desc = 'Run queries against this connection' },
    { action = 'add', lhs = 'A', desc = 'Add a connection' },
    {
      action = 'new_scratchpad',
      lhs = 'a',
      desc = 'Create a scratchpad',
    },
    {
      action = 'edit',
      lhs = 'e',
      desc = 'Edit the connection, table schema or routine under the cursor',
    },
    {
      action = 'disconnect',
      lhs = 'D',
      desc = 'Disconnect the connection without deleting it',
    },
    {
      action = 'delete',
      lhs = 'd',
      desc = 'Delete the connection or scratchpad, or empty the query log',
    },
    { action = 'help', lhs = '?', desc = 'Show these mappings' },
    { action = 'close', lhs = 'q', desc = 'Close the drawer' },
  },

  picker = {
    { action = 'open_sql', lhs = '<CR>', desc = 'Open SQL Preview' },
    { action = 'columns', lhs = '<C-l>', desc = 'Browse Columns' },
    { action = 'back', lhs = { '<BS>', '<M-h>' }, desc = 'Back to Relations' },
    { action = 'grid_peek', lhs = { '<M-p>', 'p' }, desc = 'Grid Peek' },
    { action = 'open_structure', lhs = { '<M-s>', 'K' }, desc = 'Table Structure' },
    { action = 'open_erd', lhs = { '<M-e>', 'e', 'gE' }, desc = 'Open ERD' },
    { action = 'open_templates', lhs = { '<M-t>', 't' }, desc = 'SQL Templates' },
    { action = 'yank_name', lhs = { '<M-y>', 'y' }, desc = 'Yank Qualified Name' },
    { action = 'refresh', lhs = { '<M-r>', 'r' }, desc = 'Refresh Schema' },
  },

  result = {
    {
      action = 'relationships',
      lhs = 'gR',
      desc = "Browse this column's table relationships",
    },
    {
      action = 'goto_definition',
      lhs = 'gd',
      desc = 'Query the parent row referenced by this foreign key cell',
    },
    {
      action = 'goto_references',
      lhs = 'gr',
      desc = 'Query child rows referencing this cell',
    },
    { action = 'next_page', lhs = 'L', desc = 'Next page' },
    { action = 'prev_page', lhs = 'H', desc = 'Previous page' },
    { action = 'first_page', lhs = '[H', desc = 'First page' },
    { action = 'last_page', lhs = ']H', desc = 'Last page' },
    { action = 'next_column', lhs = { '<Tab>', ']c' }, desc = 'Next column' },
    { action = 'prev_column', lhs = { '<S-Tab>', '[c' }, desc = 'Previous column' },
    { action = 'detail', lhs = 'K', desc = 'Show row details' },
    { action = 'inspect_cell', lhs = 'gi', desc = 'Inspect the cell under the cursor' },
    {
      action = 'structure',
      lhs = 'gK',
      desc = "Show this column's table structure",
    },
    { action = 'next_result', lhs = ']r', desc = "Show the next statement's result" },
    { action = 'prev_result', lhs = '[r', desc = "Show the previous statement's result" },
    { action = 'next_tab', lhs = ']t', desc = 'Show the next result tab' },
    { action = 'prev_tab', lhs = '[t', desc = 'Show the previous result tab' },
    { action = 'close_tab', lhs = 'T', desc = 'Close this result tab' },
    { action = 'pick_tab', lhs = 'gt', desc = 'Pick a result tab to show' },
    { action = 'pick_close_tab', lhs = 'gT', desc = 'Pick a result tab to close' },
    -- Keep `e` available for the word motion.
    { action = 'export', lhs = 'x', desc = 'Export the result to a file' },
    { action = 'export_selection', lhs = 'x', mode = 'x', desc = 'Export the selected rows' },
    -- How rows are shown.
    {
      action = 'filter_cell',
      lhs = '=',
      desc = 'Filter by this cell value',
    },
    { action = 'filter', lhs = 'gf', desc = 'Filter the rows with a WHERE condition' },
    { action = 'order', lhs = 'go', desc = 'Order the rows with an ORDER BY list' },
    { action = 'group', lhs = 'gG', desc = 'Group and aggregate retained rows with Polars' },
    { action = 'sort', lhs = 's', desc = 'Sort by this column: ascending, descending, off' },
    { action = 'sort_add', lhs = 'S', desc = 'Add this column to the sort' },
    { action = 'hide_column', lhs = '-', desc = 'Hide this column' },
    { action = 'show_columns', lhs = 'g-', desc = 'Show every hidden column' },
    {
      action = 'reset_view',
      lhs = 'R',
      desc = 'Clear filters, aggregation, sort and hidden columns',
    },
    {
      action = 'toggle_float',
      lhs = 'Z',
      desc = 'Toggle between a floating window and a split',
    },
    { action = 'edit_cell', lhs = { 'i', '<CR>' }, desc = 'Change this cell' },
    { action = 'set_null', lhs = 'X', desc = 'Set this cell to NULL' },
    {
      action = 'set_expression',
      lhs = 'g=',
      desc = 'Set this cell to a SQL expression, such as now()',
    },
    { action = 'add_row', lhs = 'o', desc = 'Add a row' },
    { action = 'duplicate_row', lhs = 'D', desc = 'Add a copy of this row' },
    { action = 'delete_row', lhs = 'dd', desc = 'Toggle row deletion' },
    { action = 'delete_selection', lhs = 'd', mode = 'x', desc = 'Delete the selected rows' },
    { action = 'undo', lhs = 'u', desc = 'Undo the last change' },
    {
      action = 'cancel',
      lhs = '<C-c>',
      desc = 'Cancel the query or edit batch',
    },
    { action = 'discard', lhs = 'U', desc = 'Discard every change' },
    {
      action = 'review',
      lhs = { 'gs', '<C-s>' },
      desc = 'Review edits; <C-s> in the review applies them',
    },
    { action = 'help', lhs = '?', desc = 'Show these mappings' },
    { action = 'close', lhs = 'q', desc = 'Close the result window' },
  },

  relationships = {
    { action = 'browse', lhs = '<CR>', desc = 'Browse the other table’s foreign keys' },
    { action = 'structure', lhs = 'K', desc = 'Show the other table’s structure' },
    { action = 'help', lhs = '?', desc = 'Show these mappings' },
    { action = 'close', lhs = { 'q', '<Esc>' }, desc = 'Close relationship browsing' },
  },

  -- The entity-relationship diagram.
  erd = {
    { action = 'next_table', lhs = { '<Tab>', ']]' }, desc = 'Next table' },
    { action = 'prev_table', lhs = { '<S-Tab>', '[[' }, desc = 'Previous table' },
    {
      action = 'goto_parent',
      lhs = 'gd',
      desc = 'Go to the table this foreign key or line references',
    },
    { action = 'goto_children', lhs = 'gr', desc = 'Go to a table referencing this one' },
    { action = 'focus', lhs = '<CR>', desc = 'Redraw around this table' },
    { action = 'back', lhs = '<BS>', desc = 'Return to the previous diagram' },
    { action = 'more_hops', lhs = '+', desc = 'Follow one more foreign key from the focus' },
    { action = 'fewer_hops', lhs = '-', desc = 'Follow one foreign key fewer' },
    { action = 'toggle_columns', lhs = 'za', desc = "Show or fold this table's columns" },
    { action = 'compact', lhs = 'C', desc = 'Show only key columns, or every column' },
    {
      action = 'overview',
      lhs = 'O',
      desc = 'Overview: every table of the schema by name, or back to columns',
    },
    { action = 'structure', lhs = 'K', desc = "Show this table's structure" },
    { action = 'relationships', lhs = 'gR', desc = "Browse this table's relationships" },
    { action = 'yank_name', lhs = 'y', desc = 'Yank the qualified table name' },
    { action = 'export', lhs = 'x', desc = 'Copy the diagram as Mermaid' },
    { action = 'refresh', lhs = 'r', desc = 'Read the schema again' },
    { action = 'help', lhs = '?', desc = 'Show these mappings' },
    { action = 'close', lhs = 'q', desc = 'Close the diagram' },
  },

  -- The row-details popup.
  detail = {
    { action = 'inspect_cell', lhs = 'gi', desc = 'Inspect the field under the cursor' },
    {
      action = 'goto_definition',
      lhs = 'gd',
      desc = 'Query the parent row referenced by this foreign key field',
    },
    {
      action = 'goto_references',
      lhs = 'gr',
      desc = 'Query child rows referencing this field',
    },
    { action = 'help', lhs = '?', desc = 'Show these mappings' },
    { action = 'close', lhs = { 'q', '<Esc>' }, desc = 'Close row details' },
  },

  -- The cell inspector popup.
  inspector = {
    { action = 'yank', lhs = 'y', desc = 'Yank the cell value' },
    { action = 'yank_minified', lhs = 'Y', desc = 'Yank the compact value, or the original' },
    { action = 'help', lhs = '?', desc = 'Show these mappings' },
    { action = 'close', lhs = { 'q', '<Esc>' }, desc = 'Close cell inspector' },
  },

  -- The WHERE and ORDER BY bar above the result.
  filter = {
    { action = 'apply', lhs = '<CR>', desc = 'Apply the filter and sort expressions' },
    {
      action = 'apply',
      lhs = '<CR>',
      mode = 'i',
      desc = 'Apply the filter and sort expressions',
    },
    { action = 'close', lhs = { 'q', '<Esc>' }, desc = 'Close the bar without filtering' },
    { action = 'older', lhs = '<C-p>', desc = 'Show the filter used before this one' },
    { action = 'newer', lhs = '<C-n>', desc = 'Show the filter used after this one' },
  },

  -- The visual execution plan viewer.
  explain = {
    { action = 'next_operator', lhs = { 'j', '<Tab>' }, desc = 'Next operator' },
    { action = 'prev_operator', lhs = { 'k', '<S-Tab>' }, desc = 'Previous operator' },
    { action = 'details', lhs = { '<CR>', 'K', 'l' }, desc = 'Show operator details' },
    { action = 'toggle_fold', lhs = { 'za', 'h' }, desc = 'Fold or unfold this subtree' },
    { action = 'yank_json', lhs = 'y', desc = 'Yank the raw execution plan' },
    { action = 'help', lhs = '?', desc = 'Show these mappings' },
    { action = 'close', lhs = { 'q', '<Esc>' }, desc = 'Close the execution plan' },
  },

  -- A scratchpad is an ordinary editing buffer.
  editor = {
    { action = 'execute_statement', lhs = '<CR>', desc = 'Run the statement under the cursor' },
    { action = 'execute_selection', lhs = '<CR>', mode = 'x', desc = 'Run the selection' },
    { action = 'execute_buffer', lhs = '<leader>E', desc = 'Run the whole buffer' },
    {
      action = 'explain_statement',
      lhs = '<leader>X',
      desc = 'Explain the statement under the cursor',
    },
    { action = 'explain_selection', lhs = '<leader>X', mode = 'x', desc = 'Explain the selection' },
    { action = 'cancel', lhs = '<C-c>', desc = 'Stop the running query' },
    { action = 'next_result', lhs = ']r', desc = "Show the next statement's result" },
    { action = 'prev_result', lhs = '[r', desc = "Show the previous statement's result" },
    { action = 'next_tab', lhs = ']t', desc = 'Show the next result tab' },
    { action = 'prev_tab', lhs = '[t', desc = 'Show the previous result tab' },
    { action = 'close_tab', lhs = 'T', desc = 'Close this result tab' },
    { action = 'pick_tab', lhs = 'gt', desc = 'Pick a result tab to show' },
    { action = 'pick_close_tab', lhs = 'gT', desc = 'Pick a result tab to close' },
    { action = 'close', lhs = '<leader>q', desc = 'Close this temporary editor or window' },
  },
}

---@private
---@type table<string, { desc: string, run: fun() }>
M.plug = {
  ['sqmeow-toggle'] = {
    desc = 'Open every sqmeow window, or close them',
    run = function()
      require('sqmeow.api.view').toggle()
    end,
  },
  ['sqmeow-execute'] = {
    desc = 'Run the current buffer',
    run = function()
      require('sqmeow.api.query').execute_buffer()
    end,
  },
  ['sqmeow-execute-selection'] = {
    desc = 'Run the selection',
    run = function()
      require('sqmeow.api.query').execute_selection()
    end,
  },
  ['sqmeow-explain'] = {
    desc = 'Explain the statement under the cursor',
    run = function()
      require('sqmeow.api.query').explain_statement()
    end,
  },
  ['sqmeow-explain-selection'] = {
    desc = 'Explain the selection',
    run = function()
      require('sqmeow.api.query').explain_selection()
    end,
  },
  ['sqmeow-result-float'] = {
    desc = 'Show the result in a float, or back in its split',
    run = function()
      require('sqmeow.api.view').toggle_float()
    end,
  },
  ['sqmeow-cancel'] = {
    desc = 'Stop the running query',
    run = function()
      require('sqmeow.api.query').cancel()
    end,
  },
  ['sqmeow-add-connection'] = {
    desc = 'Add a connection',
    run = function()
      require('sqmeow.ui.connection').create()
    end,
  },
  ['sqmeow-scratch'] = {
    desc = 'Create a scratchpad',
    run = function()
      require('sqmeow.api.view').scratchpad()
    end,
  },
}

local function as_list(value)
  if value == nil or value == false then
    return {}
  end
  if type(value) == 'string' then
    return { value }
  end
  return value
end

---@private
---@param surface string A key in `M.defaults`, such as `result` or `detail`.
---@return sqmeow.ResolvedKeymap[]
function M.resolve(surface)
  local overrides = (require('sqmeow.config').get().keymaps or {})[surface] or {}

  return vim.tbl_map(function(entry)
    -- Written out rather than as an `and`/`or` expression.
    local lhs = entry.lhs
    if overrides[entry.action] ~= nil then
      lhs = overrides[entry.action]
    end

    return {
      action = entry.action,
      lhs = as_list(lhs),
      mode = entry.mode or 'n',
      desc = entry.desc,
    }
  end, M.defaults[surface] or {})
end

---@private
---@param surface string
---@param action string
---@return string|nil
function M.lhs(surface, action)
  for _, entry in ipairs(M.resolve(surface)) do
    if entry.action == action and entry.lhs[1] then
      return entry.lhs[1]
    end
  end
end

--- Replacement mappings for removed actions.
local REMOVED = {
  yank_cell = 'yanking was replaced by exporting: `x`, or `x` on a visual selection',
  yank_row = 'yanking was replaced by exporting: `x`, or `x` on a visual selection',
  yank_page = 'yanking was replaced by exporting: `x`, or `x` on a visual selection',
}

---@private
---@return string[]
function M.problems()
  local problems = {}
  local configured = require('sqmeow.config').get().keymaps or {}

  for surface, overrides in pairs(configured) do
    local defaults = M.defaults[surface]
    if not defaults then
      table.insert(problems, ('there is no `%s` surface to map keys on'):format(surface))
    else
      local known = {}
      for _, entry in ipairs(defaults) do
        known[entry.action] = true
      end
      for action in pairs(overrides) do
        if not known[action] then
          local problem = ('`%s` has no action named `%s`'):format(surface, action)
          if REMOVED[action] then
            problem = problem .. '; ' .. REMOVED[action]
          end
          table.insert(problems, problem)
        end
      end
    end
  end

  table.sort(problems)
  return problems
end

---@private
---@param surface string
---@param buf integer
---@param actions table<string, fun()>
function M.apply(surface, buf, actions)
  for _, entry in ipairs(M.resolve(surface)) do
    local run = actions[entry.action]
    if run then
      for _, lhs in ipairs(entry.lhs) do
        vim.keymap.set(entry.mode, lhs, run, {
          buffer = buf,
          nowait = true,
          -- which-key and `:map` display this description.
          desc = 'sqmeow: ' .. entry.desc,
        })
      end
    end
  end
end

---@private
---@return string[]
function M.summary()
  local lines = {}

  for _, surface in ipairs({
    'drawer',
    'picker',
    'result',
    'detail',
    'inspector',
    'relationships',
    'erd',
    'filter',
    'editor',
  }) do
    table.insert(lines, surface)
    vim.list_extend(lines, require('sqmeow.ui.help').lines(surface))
    table.insert(lines, '')
  end

  -- The trailing blank would become an extra line in the help file.
  table.remove(lines)
  return lines
end

---@private
function M.register_plug()
  for name, entry in pairs(M.plug) do
    local mode = name == 'sqmeow-execute-selection' and { 'n', 'x' } or 'n'
    vim.keymap.set(mode, '<Plug>(' .. name .. ')', entry.run, {
      desc = 'sqmeow: ' .. entry.desc,
    })
  end
end

return M
