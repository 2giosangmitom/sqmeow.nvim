local install_utils = require("sqmeow.install.utils")

---@class sqmeow.install.strategies.VimnetStrategy : sqmeow.install.Strategy
---@field version? string
local VimnetStrategy = {}
VimnetStrategy.__index = VimnetStrategy

---@param version? string Optional release version (X.Y.Z) to download. Defaults to the plugin version.
---@return sqmeow.install.strategies.VimnetStrategy
function VimnetStrategy:new(version)
	return setmetatable({ name = "vimnet", version = version }, self)
end

---@param ok boolean
---@param err? string
---@param on_done? fun(ok: boolean, err?: string)
local function finish(ok, err, on_done)
	if ok then
		vim.notify("downloaded and installed " .. install_utils.bin_name .. " via vimnet", vim.log.levels.INFO)
	else
		vim.notify(err or "vimnet install failed", vim.log.levels.ERROR)
	end

	if on_done then
		on_done(ok, err)
	end
end

--- Download `url` to `dest`. Must be called from a `vim.async` task;
--- raises an error on failure.
---@param url string
---@param dest string
local function download(url, dest)
	local err, res = vim.async.await(function(done)
		return vim.net.request(url, { outpath = dest }, done)
	end)
	if err then
		local status = res and res.status and res.status ~= 0 and (" (HTTP " .. res.status .. ")") or ""
		error(("failed to download %s%s: %s"):format(url, status, tostring(err)), 0)
	end
	if res and res.status and res.status >= 400 then
		error(("failed to download %s (HTTP %d)"):format(url, res.status), 0)
	end
end

--- Copy a binary over the installed one without writing through a running
--- executable: copy beside it, chmod, then rename over the destination.
---@param source string
---@param dest string Directory where the binary will be placed
---@return boolean ok
---@return string|nil err
local function install_binary(source, dest)
	local ok, err = pcall(vim.fs.mkdir, dest, { parents = true })
	if not ok then
		return false, ("failed to create destination directory '%s': %s"):format(dest, tostring(err))
	end

	local dst_bin = vim.fs.joinpath(dest, install_utils.bin_name)
	local temporary = ("%s.new.%d"):format(dst_bin, vim.uv.os_getpid())
	vim.fn.delete(temporary)

	local copied, copy_err = vim.uv.fs_copyfile(source, temporary)
	if not copied then
		vim.fn.delete(temporary)
		return false, ("failed to copy binary to '%s': %s"):format(dst_bin, tostring(copy_err))
	end

	if vim.fn.has("win32") ~= 1 then
		local chmod_ok, chmod_err = vim.uv.fs_chmod(temporary, 493) -- 0755
		if not chmod_ok then
			vim.fn.delete(temporary)
			return false, ("failed to chmod '%s': %s"):format(dst_bin, tostring(chmod_err))
		end
	end

	local renamed, rename_err = vim.uv.fs_rename(temporary, dst_bin)
	if not renamed then
		vim.fn.delete(temporary)
		return false, ("failed to rename '%s' to '%s': %s"):format(temporary, dst_bin, tostring(rename_err))
	end

	return true, nil
end

---@param dest string Directory where the downloaded binary will be placed
---@param on_done? fun(ok: boolean, err?: string)
function VimnetStrategy:execute(dest, on_done)
	if not (vim.async and vim.net and vim.net.request) then
		finish(false, "vim.async and vim.net.request are not available in this Neovim", on_done)
		return
	end

	local version = self.version or install_utils.get_version()
	if not version then
		finish(false, "could not determine the sqmeow-core version to download", on_done)
		return
	end

	local archive_info, url_err = install_utils.get_download_url(version)
	if not archive_info then
		finish(false, url_err or "could not determine the download url", on_done)
		return
	end

	local staging = vim.fn.tempname()
	local ok, err = pcall(vim.fn.mkdir, staging, "p")
	local stat = vim.uv.fs_stat(staging)
	if not ok or not stat or stat.type ~= "directory" then
		finish(false, ("failed to create staging directory '%s': %s"):format(staging, tostring(err)), on_done)
		return
	end

	local archive_name = archive_info.url:match("[^/]+$") or (install_utils.package_name .. ".tar.gz")
	local archive = vim.fs.joinpath(staging, archive_name)
	local sha_path = archive .. ".sha256"
	local extract_dir = vim.fs.joinpath(staging, "extract")

	vim.notify("downloading " .. install_utils.bin_name .. " via vimnet...", vim.log.levels.INFO)

	---@return boolean
	local function install_task()
		download(archive_info.url, archive)
		download(archive_info.sha256, sha_path)

		local read_ok, lines = pcall(vim.fn.readfile, sha_path)
		local expected = read_ok and lines[1] and lines[1]:match("^%S+") or nil
		if not expected then
			error("could not read checksum for " .. archive_name, 0)
		end

		local verified, verify_err = install_utils.verify_checksum(archive, expected)
		if not verified then
			error(verify_err, 0)
		end

		vim.fn.mkdir(extract_dir, "p")
		local extracted_ok, extract_err = vim.async.await(function(done)
			return install_utils.extract_archive(archive, extract_dir, done)
		end)
		if not extracted_ok then
			error(extract_err, 0)
		end

		local extracted = vim.fs.joinpath(extract_dir, install_utils.bin_name)
		if not vim.uv.fs_stat(extracted) then
			error("the archive did not contain " .. install_utils.bin_name, 0)
		end

		local installed, install_err = install_binary(extracted, dest)
		if not installed then
			error(install_err, 0)
		end

		return true
	end

	local task = vim.async.run(install_task)
	task:on_complete(function(task_err)
		vim.fn.delete(staging, "rf")
		finish(task_err == nil, task_err and tostring(task_err) or nil, on_done)
	end)
end

return VimnetStrategy
