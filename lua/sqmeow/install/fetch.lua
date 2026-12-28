--- Downloading and unpacking release archives with external tools.

local utils = require('sqmeow.install.utils')

local M = {}

--- Download something, with whichever tool this machine has.
---@param url string
---@param destination string
---@param opts table|nil `method` names the download tool.
---@param callback fun(ok: boolean, err: string|nil)
function M.fetch(url, destination, opts, callback)
  opts = opts or {}

  -- Keep downloads quiet, just like cargo builds, while retaining errors.
  local attempts = {
    {
      'curl',
      '--fail',
      '--location',
      '--show-error',
      '--silent',
      '--output',
      destination,
      url,
    },
    { 'wget', '--quiet', '--output-document', destination, url },
    {
      'powershell',
      '-NoProfile',
      '-Command',
      ("$ProgressPreference = 'SilentlyContinue'; Invoke-WebRequest -Uri '%s' -OutFile '%s'"):format(
        url:gsub("'", "''"),
        destination:gsub("'", "''")
      ),
    },
  }

  if opts.method then
    attempts = vim.tbl_filter(function(command)
      return command[1] == opts.method
    end, attempts)
  end

  local index = 0
  local last = opts.method and ('%s is not installed'):format(opts.method)
    or 'no download tool was found; install curl or wget'

  local function attempt()
    index = index + 1
    local command = attempts[index]
    if not command then
      return callback(false, last)
    end
    if vim.fn.executable(command[1]) ~= 1 then
      return attempt()
    end

    utils.spawn(command, { text = true }, function(result)
      if result.code == 0 then
        return callback(true)
      end
      last = ('%s failed: %s'):format(command[1], utils.stderr_text(result))
      attempt()
    end)
  end

  attempt()
end

--- Unpack an archive next to itself.
---@param archive string
---@param directory string
---@param callback fun(ok: boolean, err: string|nil)
function M.unpack(archive, directory, callback)
  local command = archive:sub(-4) == '.zip' and { 'unzip', '-o', archive, '-d', directory }
    or { 'tar', '-xzf', archive, '-C', directory }

  if vim.fn.executable(command[1]) ~= 1 then
    return callback(false, ('%s is needed to unpack %s'):format(command[1], archive))
  end

  utils.spawn(command, { text = true }, function(result)
    if result.code ~= 0 then
      return callback(false, ('could not unpack %s: %s'):format(archive, utils.stderr_text(result)))
    end
    callback(true)
  end)
end

return M
