local M = {}

--- Set up sqmeow, merging `opts` over the default configuration.
---@param opts? sqmeow.Config
function M.setup(opts)
	require("sqmeow.config").setup(opts)
end

return M
