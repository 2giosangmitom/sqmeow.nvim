--- Constants and small helpers shared by the install modules.

local M = {}

--- Where releases are published.
M.repository = '2giosangmitom/sqmeow.nvim'

--- Name of the engine executable on this platform.
M.binary = vim.fn.has('win32') == 1 and 'sqmeow-core.exe' or 'sqmeow-core'

--- The plugin checkout root.
M.root = vim.fs.normalize(
  vim.fs.dirname(
    vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(debug.getinfo(1, 'S').source:sub(2))))
  )
)

--- A finished program's error output, without trailing whitespace.
---@param result table
---@return string
function M.stderr_text(result)
  return ((result.stderr or ''):gsub('%s+$', ''))
end

--- Start a program asynchronously and call back when it exits.
---@param command string[]
---@param opts table
---@param callback fun(result: table)
function M.spawn(command, opts, callback)
  local ok, err = pcall(vim.system, command, opts, vim.schedule_wrap(callback))
  if not ok then
    -- `vim.system` throws when the program cannot be started at all.
    vim.schedule(function()
      callback({ code = -1, stderr = tostring(err) })
    end)
  end
end

--- The SHA-256 of a file, as lowercase hex.
---@param path string
---@return string|nil digest
---@return string|nil error
function M.checksum(path)
  local file = io.open(path, 'rb')
  if not file then
    return nil, 'could not read ' .. path
  end

  local contents = file:read('*a')
  file:close()

  return vim.fn.sha256(contents)
end

--- The Rust target triple for this machine, or nil when no prebuilt engine
--- ships for it (Intel Macs build from source instead).
---@return string|nil triple
---@return string|nil error
function M.triple()
  local uname = vim.uv.os_uname()
  local machine = uname.machine

  local architectures = {
    x86_64 = 'x86_64',
    amd64 = 'x86_64',
    arm64 = 'aarch64',
    aarch64 = 'aarch64',
  }
  local systems = {
    Linux = 'unknown-linux-musl',
    Darwin = 'apple-darwin',
    Windows_NT = 'pc-windows-msvc',
  }

  local architecture = architectures[machine]
  local system = systems[uname.sysname]

  if not (architecture and system) or (uname.sysname == 'Darwin' and architecture == 'x86_64') then
    return nil, ('no prebuilt engine for %s %s'):format(uname.sysname, machine)
  end
  return ('%s-%s'):format(architecture, system)
end

--- Name of the archive that holds the engine for a target.
---@param triple string Rust target triple.
---@return string
function M.archive_name(triple)
  local extension = triple:find('windows', 1, true) and '.zip' or '.tar.gz'
  return 'sqmeow-core-' .. triple .. extension
end

--- Where the archive for a release lives.
---@param version string|nil Defaults to the release version in this checkout.
---@param triple string Rust target triple.
---@return string|nil url
---@return string|nil error
function M.archive_url(version, triple)
  if not version then
    -- A plugin manager can update the checkout while Lua modules still hold the old version.
    -- Read the manifest again in case an update changed the version.
    local path = vim.fs.joinpath(M.root, '.release-please-manifest.json')
    local ok, manifest = pcall(function()
      return vim.json.decode(table.concat(vim.fn.readfile(path), '\n'))
    end)
    if
      not ok
      or type(manifest) ~= 'table'
      or type(manifest['.']) ~= 'string'
      or manifest['.'] == ''
    then
      return nil, ('could not read a release version from the release manifest: %s'):format(path)
    end
    version = manifest['.']
  end

  version = version:gsub('^v', '')
  return ('https://github.com/%s/releases/download/v%s/%s'):format(
    M.repository,
    version,
    M.archive_name(triple)
  )
end

return M
