--- Download strategy: fetch a release archive, verify it, and install it.

local binary = require('sqmeow.install.binary')
local fetch = require('sqmeow.install.fetch')
local paths = require('sqmeow.install.paths')
local state = require('sqmeow.install.state')
local utils = require('sqmeow.install.utils')

local M = {}

--- Download the engine for this machine into the managed location.
---@param opts table|nil `version` to fetch a particular release, `method` to name a download tool.
---@param callback fun(path: string|nil, err: string|nil)
function M.download(opts, callback)
  opts = opts or {}

  if opts.method and vim.fn.executable(opts.method) ~= 1 then
    return callback(nil, ('%s is not installed'):format(opts.method))
  end

  local triple, err = utils.triple()
  if not triple then
    return callback(nil, err)
  end

  state.advance('downloading', 'downloading ' .. utils.binary)

  local url, version_err = utils.archive_url(opts.version, triple)
  if not url then
    return callback(nil, version_err)
  end
  local directory = vim.fs.dirname(paths.managed_path())
  vim.fn.mkdir(directory, 'p')

  local archive = vim.fs.joinpath(directory, utils.archive_name(triple))
  fetch.fetch(url, archive, { method = opts.method }, function(ok, fetch_err)
    if not ok then
      return callback(nil, fetch_err)
    end

    -- Verify against the .sha256 sidecar published alongside the archive.
    local sha_path = vim.fn.tempname()
    fetch.fetch(url .. '.sha256', sha_path, { method = opts.method }, function(sha_ok, sha_err)
      if not sha_ok then
        vim.fn.delete(archive)
        vim.fn.delete(sha_path)
        return callback(nil, sha_err)
      end

      local ok_read, lines = pcall(vim.fn.readfile, sha_path)
      vim.fn.delete(sha_path)
      if not ok_read or not lines[1] then
        vim.fn.delete(archive)
        return callback(nil, 'could not read checksum for ' .. utils.archive_name(triple))
      end

      local expected = lines[1]:match('^%S+'):lower()
      local digest = utils.checksum(archive)
      if digest ~= expected then
        vim.fn.delete(archive)
        return callback(
          nil,
          ('the download does not match its checksum (%s)'):format(digest or 'unreadable')
        )
      end

      state.advance('unpacking', 'unpacking ' .. utils.binary)

      -- Extract to a temporary directory without writing to the running engine's binary.
      local staging = vim.fn.tempname()
      vim.fn.mkdir(staging, 'p')
      fetch.unpack(archive, staging, function(unpacked, unpack_err)
        vim.fn.delete(archive)
        if not unpacked then
          vim.fn.delete(staging, 'rf')
          return callback(nil, unpack_err)
        end

        local extracted = vim.fs.joinpath(staging, utils.binary)
        if not vim.uv.fs_stat(extracted) then
          vim.fn.delete(staging, 'rf')
          return callback(nil, ('the archive did not contain %s'):format(utils.binary))
        end

        local path = paths.managed_path()
        local installed, install_err = binary.install_binary(extracted, path)
        vim.fn.delete(staging, 'rf')
        if not installed then
          return callback(
            nil,
            ('could not install the download: %s'):format(install_err or 'unknown error')
          )
        end

        callback(path)
      end)
    end)
  end)
end

return M
