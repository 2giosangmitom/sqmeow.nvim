--- The plugin's highlight groups.

local M = {}

--- Group name to the standard group it follows.
M.links = {
  SqmeowWinbar = 'Title',
  SqmeowHeader = 'Title',
  SqmeowTab = 'Comment',
  SqmeowTabActive = 'Title',
  SqmeowTabClose = 'Comment',
  SqmeowTabCloseHover = 'DiagnosticError',
  SqmeowTabPick = 'Special',
  -- Every line the grid draws itself.
  SqmeowRule = 'WinSeparator',
  SqmeowNull = 'Comment',
  SqmeowNumber = 'Number',
  SqmeowText = 'Normal',
  SqmeowTruncated = 'WarningMsg',
  SqmeowError = 'ErrorMsg',
  SqmeowMarker = 'Comment',

  -- The connection dialog.
  SqmeowFormLabel = 'Label',
  SqmeowFormValue = 'Normal',
  SqmeowFormEdit = 'Visual',

  -- Staged edits, drawn like a diff: a changed row, its changed cells, and the marker before a row.
  SqmeowChangedRow = 'DiffChange',
  SqmeowChanged = 'DiffText',
  SqmeowDeleted = 'DiffDelete',
  SqmeowInserted = 'DiffAdd',
  SqmeowSignChanged = 'Changed',
  SqmeowSignDeleted = 'Removed',
  SqmeowSignAdded = 'Added',
  SqmeowExpression = 'Special',
  SqmeowReadOnly = 'Comment',
  SqmeowWinbarChanges = 'DiagnosticWarn',

  -- The row detail: a column's name, then its type.
  SqmeowDetailName = 'Identifier',
  SqmeowDetailType = 'Type',

  -- The entity-relationship diagram.
  SqmeowErdBorder = 'FloatBorder',
  SqmeowErdTitle = 'Title',
  SqmeowErdKey = 'Identifier',
  SqmeowErdType = 'Comment',
  SqmeowErdMore = 'Comment',
  SqmeowErdEdge = 'NonText',
  SqmeowErdMarker = 'Operator',
  SqmeowErdFocus = 'Special',
  SqmeowErdEdgeActive = 'Function',
  -- A table's name in the overview; its rounded ends take this group's background.
  SqmeowErdLabel = 'PmenuSel',

  -- The visual execution plan viewer.
  SqmeowExplainTitle = 'Title',
  SqmeowExplainHot = 'DiagnosticError',
  SqmeowExplainWarn = 'DiagnosticWarn',
  SqmeowExplainOk = 'DiagnosticOk',
  SqmeowExplainInfo = 'DiagnosticInfo',
  SqmeowExplainFlag = 'DiagnosticError',
  SqmeowExplainDim = 'Comment',

  SqmeowIconConnection = 'Directory',
  SqmeowIconSchema = 'Directory',
  SqmeowIconTable = 'Type',
  SqmeowIconView = 'Special',
  SqmeowIconColumn = 'Identifier',
  SqmeowIconScratchpad = 'String',
  SqmeowIconElapsed = 'Special',
  SqmeowIconQuery = 'Function',
  SqmeowIconHistory = 'Statement',

  -- The dot beside a connection.
  SqmeowConnected = 'DiagnosticOk',
  SqmeowConnecting = 'DiagnosticWarn',
  SqmeowConnectionError = 'Error',
  SqmeowDisconnected = 'Normal',
  SqmeowIconFunction = 'Function',
  SqmeowIconProcedure = 'Macro',
  SqmeowIconPackage = 'Macro',

  -- The glyph before each column name in the result grid, and beside each column in the drawer.
  SqmeowIconTypeText = 'String',
  SqmeowIconTypeNumber = 'Number',
  SqmeowIconTypeBoolean = 'Boolean',
  SqmeowIconTypeTemporal = 'Constant',
  SqmeowIconTypeJson = 'Structure',
  SqmeowIconTypeUuid = 'Special',
  SqmeowIconTypeBinary = 'Comment',
  SqmeowIconTypeUnknown = 'Comment',
  SqmeowIconKeyPrimary = 'Identifier',
  SqmeowIconKeyForeign = 'Function',
  SqmeowIconPostgres = 'Constant',
  SqmeowIconMysql = 'Constant',
  SqmeowIconSqlite = 'Constant',
  SqmeowIconDuckdb = 'Constant',
  SqmeowIconRedis = 'Constant',
  SqmeowIconMongodb = 'String',
  SqmeowIconScylla = 'Constant',
  SqmeowIconSurrealdb = 'Constant',
  SqmeowIconClickhouse = 'Constant',
  SqmeowIconOracle = 'Constant',
  SqmeowIconMssql = 'Constant',
  SqmeowIconKey = 'Identifier',
}

--- Highlight groups defined by text attributes.
M.attributes = {
  SqmeowDeletedText = { strikethrough = true },
}

--- Define the groups, leaving any the user has already defined alone.
local function define()
  for group, target in pairs(M.links) do
    -- `default = true` is what makes a user's own definition win, whether it was set before or
    -- after this ran.
    vim.api.nvim_set_hl(0, group, { link = target, default = true })
  end
  for group, attributes in pairs(M.attributes) do
    vim.api.nvim_set_hl(0, group, vim.tbl_extend('force', attributes, { default = true }))
  end
  -- The ends of an overview label are drawn in the label's background colour.
  local label = vim.api.nvim_get_hl(0, { name = 'SqmeowErdLabel', link = false })
  vim.api.nvim_set_hl(0, 'SqmeowErdCap', { fg = label.bg, ctermfg = label.ctermbg, default = true })
end

--- Initialize colors independently of the optional plugin setup call.
function M.setup()
  define()
  vim.api.nvim_create_autocmd('ColorScheme', {
    group = vim.api.nvim_create_augroup('sqmeow.highlights', { clear = true }),
    desc = 'Redefine sqmeow highlight groups',
    callback = define,
  })
end

return M
