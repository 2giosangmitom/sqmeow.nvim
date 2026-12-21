local install_utils = require("sqmeow.install.utils")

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
		vim.notify("built and installed " .. install_utils.bin_name .. " via cargo", vim.log.levels.INFO)
	else
		vim.notify(err or "cargo install failed", vim.log.levels.ERROR)
	end

	if on_done then
		on_done(ok, err)
	end
end

---@param src string
---@param dest string
---@return boolean ok
---@return string|nil err
local function install_binary(src, dest)
	local ok, err = pcall(vim.fs.mkdir, dest, { parents = true })
	local stat = vim.uv.fs_stat(dest)
	if not ok or not stat or stat.type ~= "directory" then
		local reason = err and (": " .. tostring(err)) or ""
		return false, ("failed to create destination directory '%s'%s"):format(dest, reason)
	end

	local dst_bin = vim.fs.joinpath(dest, install_utils.bin_name)
	local copied, copy_err = vim.uv.fs_copyfile(src, dst_bin)

	if not copied then
		return false, ("failed to copy binary to '%s': %s"):format(dst_bin, tostring(copy_err))
	end

	return true, nil
end

---@param result vim.SystemCompleted
---@return string|nil
local function get_build_error(result)
	if result.code == 0 then
		return nil
	end

	local detail = result.stderr ~= "" and result.stderr
		or result.stdout ~= "" and result.stdout
		or ("exit code " .. tostring(result.code))

	return "cargo build failed: " .. vim.trim(detail)
end

---@param dest string Directory where the built binary will be placed
---@param on_done? fun(ok: boolean, err?: string)
function CargoStrategy:execute(dest, on_done)
	if vim.fn.executable("cargo") ~= 1 then
		finish(false, "cargo executable not found in PATH", on_done)
		return
	end

	local manifest = vim.fs.joinpath(install_utils.source, "Cargo.toml")
	if not vim.uv.fs_access(manifest, 0) then
		finish(false, "Cargo.toml not found in " .. install_utils.source, on_done)
		return
	end

	vim.notify("building " .. install_utils.package_name .. " with cargo...", vim.log.levels.INFO)

	local ok, err = pcall(
		vim.system,
		{
			"cargo",
			"build",
			"--release",
			"--package",
			install_utils.package_name,
		},
		{
			cwd = install_utils.source,
			text = true,
		},
		vim.schedule_wrap(function(result)
			local build_err = get_build_error(result)
			if build_err then
				finish(false, build_err, on_done)
				return
			end

			local src_bin = vim.fs.joinpath(install_utils.source, "target", "release", install_utils.bin_name)

			if not vim.uv.fs_access(src_bin, 0) then
				finish(false, "built binary not found at " .. src_bin, on_done)
				return
			end

			local installed, install_err = install_binary(src_bin, dest)
			if not installed then
				finish(false, install_err, on_done)
				return
			end

			finish(true, nil, on_done)
		end)
	)

	if not ok then
		finish(false, "failed to start cargo build: " .. tostring(err), on_done)
	end
end

return CargoStrategy
