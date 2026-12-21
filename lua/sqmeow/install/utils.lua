local M = {}

M.repo = "2giosangmitom/sqmeow.nvim"
M.package_name = "sqmeow-core"
M.bin_name = vim.fn.has("win32") == 1 and "sqmeow-core.exe" or "sqmeow-core"
M.source = vim.fs.root(vim.fs.dirname(vim.fs.abspath(debug.getinfo(1, "S").source:sub(2))), "Cargo.toml")

local TARGET_SUFFIXES = {
	Linux = "unknown-linux-musl.tar.gz",
	Darwin = "apple-darwin.tar.gz",
	Windows_NT = "pc-windows-msvc.zip",
}

local ARCH_MAP = {
	x86_64 = "x86_64",
	amd64 = "x86_64",
	aarch64 = "aarch64",
	arm64 = "aarch64",
}

--- Read a file's SHA-256 checksum.
---@param path string
---@return string|nil digest
---@return string|nil error
function M.checksum(path)
	local file, err = io.open(path, "rb")
	if not file then
		return nil, ("failed to open '%s': %s"):format(path, err or "unknown error")
	end

	local content = file:read("*a")
	file:close()

	if not content then
		return nil, ("failed to read '%s'"):format(path)
	end

	return vim.fn.sha256(content), nil
end

---@param archive string
---@param expected string
---@return boolean ok
---@return string|nil err
function M.verify_checksum(archive, expected)
	local actual, err = M.checksum(archive)
	if not actual then
		return false, err
	end

	if actual:lower() ~= expected:lower() then
		return false, ("checksum mismatch: expected %s, got %s"):format(expected, actual)
	end

	return true, nil
end

--- Read the plugin version from Cargo.toml.
---@return string|nil version
---@return string|nil error
function M.get_version()
	if not M.source then
		return nil, "Cargo.toml not found in plugin directory or its parents"
	end

	local manifest = vim.fs.joinpath(M.source, "Cargo.toml")
	local file, err = io.open(manifest, "r")
	if not file then
		return nil, ("failed to open '%s': %s"):format(manifest, err or "unknown error")
	end

	local in_workspace_package = false

	for line in file:lines() do
		local section = line:match("^%s*%[([^%]]+)%]")
		if section then
			in_workspace_package = section == "workspace.package"
		elseif in_workspace_package then
			local version = line:match('^%s*version%s*=%s*"([^"]+)"')
			if version then
				file:close()
				return version, nil
			end
		end
	end

	file:close()

	return nil, "version not found in [workspace.package]"
end

--- Calculate download and checksum URLs for the current system.
---@param version string Version of sqmeow-core.
---@return { url: string, sha256: string }|nil archive
---@return string|nil error
function M.get_download_url(version)
	local uname = vim.uv.os_uname()
	if not uname then
		return nil, "unable to detect operating system"
	end

	local system = uname.sysname
	local machine = uname.machine:lower()

	local suffix = TARGET_SUFFIXES[system]
	if not suffix then
		return nil, ("unsupported operating system: '%s'"):format(system)
	end

	local arch = ARCH_MAP[machine]
	if not arch then
		return nil, ("unsupported architecture: '%s' on '%s'"):format(machine, system)
	end

	local url = ("https://github.com/%s/releases/download/%s/%s-%s-%s"):format(
		M.repo,
		version,
		M.package_name,
		arch,
		suffix
	)

	return {
		url = url,
		sha256 = url .. ".sha256",
	}, nil
end

---@param archive string
---@param dest string
---@param callback fun(ok: boolean, err?: string)
function M.extract_archive(archive, dest, callback)
	local ok, err = pcall(
		vim.system,
		{ "tar", "-xf", archive, "-C", dest },
		{ text = true },
		vim.schedule_wrap(function(result)
			if result.code ~= 0 then
				local detail = result.stderr ~= "" and result.stderr
					or result.stdout ~= "" and result.stdout
					or ("exit code " .. tostring(result.code))

				callback(false, "failed to extract archive: " .. vim.trim(detail))
				return
			end

			callback(true, nil)
		end)
	)

	if not ok then
		callback(false, "failed to start archive extraction: " .. tostring(err))
	end
end

return M
