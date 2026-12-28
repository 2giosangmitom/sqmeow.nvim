--- Locate, download, or build the engine binary.

local binary = require('sqmeow.install.binary')
local cargo = require('sqmeow.install.strategies.cargo')
local download = require('sqmeow.install.strategies.download')
local fetch = require('sqmeow.install.fetch')
local paths = require('sqmeow.install.paths')
local state = require('sqmeow.install.state')
local utils = require('sqmeow.install.utils')

local M = {}

--- Where releases are published.
M.repository = utils.repository

--- Name of the engine executable on this platform.
M.binary = utils.binary

--- Installation methods accepted by |sqmeow.install()|.
M.methods = { 'curl', 'wget', 'powershell', 'cargo' }

--- Timeout in milliseconds for |sqmeow.install()| calls without a callback.
M.timeout = 10 * 60 * 1000

local notify = require('sqmeow.core.utils').notify

M.managed_path = paths.managed_path
M.dev_path = paths.dev_path
M.resolve = paths.resolve
M.version = paths.version
M.install_binary = binary.install_binary
M.fetch = fetch.fetch
M.unpack = fetch.unpack
M.checksum = utils.checksum
M.triple = utils.triple
M.archive_name = utils.archive_name
M.archive_url = utils.archive_url
M.download = download.download
M.build = cargo.build

--- Whether an install is under way, and what it is doing.
---@return string|nil step One of 'downloading', 'unpacking' or 'building', or nil when idle.
function M.installing()
  return state.current()
end

--- Install the engine. See |sqmeow.install()|.
---@param opts string|table|nil A method name, or `method`, `version`, `callback` and `timeout`.
---@return boolean|nil ok Whether an engine was installed, or nil when a `callback` was given.
---@return string|nil err
function M.install(opts)
  opts = type(opts) == 'string' and { method = opts } or opts or {}
  ---@cast opts table

  --- Refuse to start, through the callback when there is one.
  local function refuse(err, loud)
    if opts.callback then
      opts.callback(nil, err)
      return
    end
    if loud then
      notify(err, vim.log.levels.ERROR)
    end
    return false, err
  end

  if opts.method and not vim.tbl_contains(M.methods, opts.method) then
    return refuse(
      ('`%s` is not a way to install the engine; pick one of %s'):format(
        opts.method,
        table.concat(M.methods, ', ')
      ),
      true
    )
  end
  if state.is_running() then
    return refuse(('an engine is already being installed (%s)'):format(state.current()))
  end
  state.begin(opts.method == 'cargo' and 'building' or 'downloading')

  local function finish(path, err)
    state.clear()
    if path then
      notify(('%s installed to %s'):format(M.binary, path))
    else
      notify(err or ('%s could not be installed'):format(M.binary), vim.log.levels.ERROR)
    end
    if opts.callback then
      opts.callback(path, err)
    end
  end

  local done, installed, failure = false, nil, nil
  local function settle(path, err)
    finish(path, err)
    done, installed, failure = true, path, err
  end

  if opts.method == 'cargo' then
    M.build(settle)
  elseif opts.method then
    M.download(opts, settle)
  else
    M.download(opts, function(path, download_err)
      if path then
        return settle(path)
      end
      M.build(function(built, build_err)
        if built then
          return settle(built)
        end
        settle(nil, ('%s; %s'):format(download_err, build_err))
      end)
    end)
  end

  if opts.callback then
    return
  end

  if not vim.wait(opts.timeout or M.timeout, function()
    return done
  end, 100) then
    -- The guard comes back down even though whatever was started may still be out there.
    state.clear()
    local err = ('installing %s timed out'):format(M.binary)
    notify(err, vim.log.levels.ERROR)
    return false, err
  end

  return installed ~= nil, failure
end

return M
