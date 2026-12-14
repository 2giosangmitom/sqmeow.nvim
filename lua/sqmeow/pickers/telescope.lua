local M = {}
local picker = require('sqmeow.ui.picker')

---@param opts sqmeow.FindOpts|nil
function M.find(opts)
  return picker.open('telescope', picker.find, opts)
end

---@param opts sqmeow.SchemaOpts|nil
function M.template(opts)
  return picker.open('telescope', picker.template, opts)
end

return M
