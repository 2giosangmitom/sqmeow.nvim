local BIN_NAME = vim.fn.has("win32") == 1 and "sqmeow-core.exe" or "sqmeow-core"
local PACKAGE_NAME = "sqmeow-core"

---@class sqmeow.install.strategies.CargoStrategy : sqmeow.install.Strategy
local CargoStrategy = {}
CargoStrategy.__index = CargoStrategy

---@return sqmeow.install.strategies.CargoStrategy
function CargoStrategy:new()
	return setmetatable({ name = "cargo" }, self)
end

---@param ok boolean
---@param err? string
---@param on_done? fun(ok: boolean, err?: string)
local function finish(ok, err, on_done)
	if ok then
		vim.notify("sqmeow: built and installed " .. BIN_NAME .. " via cargo", vim.log.levels.INFO)
	else
		vim.notify("sqmeow: " .. (err or "cargo install failed"), vim.log.levels.ERROR)
	end
	if on_done then
		on_done(ok, err)
	end
end

---@param source string Path to the sqmeow.nvim repository root containing Cargo.toml
---@param dest string Directory where the built binary will be placed
---@param on_done? fun(ok: boolean, err?: string)
function CargoStrategy:execute(source, dest, on_done)
	if vim.fn.executable("cargo") ~= 1 then
		finish(false, "cargo executable not found in PATH", on_done)
		return
	end

	local manifest = vim.fs.joinpath(source, "Cargo.toml")
	if vim.fn.filereadable(manifest) ~= 1 then
		finish(false, "Cargo.toml not found in " .. source, on_done)
		return
	end

	vim.notify("sqmeow: building " .. PACKAGE_NAME .. " with cargo...", vim.log.levels.INFO)

	vim.system(
		{ "cargo", "build", "--release", "--package", PACKAGE_NAME },
		{ cwd = source, text = true },
		vim.schedule_wrap(function(result)
			if result.code ~= 0 then
				local detail = (result.stderr and result.stderr ~= "") and result.stderr
					or (result.stdout and result.stdout ~= "") and result.stdout
					or ("exit code " .. tostring(result.code))
				finish(false, "cargo build failed: " .. vim.trim(detail), on_done)
				return
			end

			local src_bin = vim.fs.joinpath(source, "target", "release", BIN_NAME)
			if vim.fn.filereadable(src_bin) ~= 1 then
				finish(false, "built binary not found at " .. src_bin, on_done)
				return
			end

			local mkdir_ok, mkdir_err = pcall(vim.fs.mkdir, dest, { parents = true })
			local stat = vim.uv.fs_stat(dest)
			if not mkdir_ok or not stat or stat.type ~= "directory" then
				local reason = mkdir_err and (": " .. tostring(mkdir_err)) or ""
				finish(false, "failed to create destination directory " .. dest .. reason, on_done)
				return
			end

			local dst_bin = vim.fs.joinpath(dest, BIN_NAME)
			local copied, copy_err = vim.uv.fs_copyfile(src_bin, dst_bin)
			if not copied then
				finish(false, "failed to copy binary: " .. tostring(copy_err), on_done)
				return
			end

			finish(true, nil, on_done)
		end)
	)
end

return CargoStrategy
