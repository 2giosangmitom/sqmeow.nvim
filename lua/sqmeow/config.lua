local M = {}

---@class sqmeow.Config
---@field core? { path?: string, log_level?: "error" | "warn" | "info" | "debug" | "trace" }
---@field icons? table<string, string>

---@type sqmeow.Config
M.defaults = {
	core = {
		path = vim.fs.joinpath(vim.fn.stdpath("data"), "sqmeow"),
		log_level = "info",
	},
}

---@type sqmeow.Config
M.config = vim.deepcopy(M.defaults)

--- Merge user options over the defaults and store the result in `M.config`.
---@param opts? sqmeow.Config
function M.setup(opts)
	M.config = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
end

return M
