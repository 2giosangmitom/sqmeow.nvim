--- Cargo strategy: build the engine from the checkout.

local binary = require('sqmeow.install.binary')
local paths = require('sqmeow.install.paths')
local state = require('sqmeow.install.state')
local utils = require('sqmeow.install.utils')

local M = {}

--- Build the engine from the checkout with cargo.
---@param callback fun(path: string|nil, err: string|nil)
function M.build(callback)
  if vim.fn.executable('cargo') ~= 1 then
    return callback(nil, 'cargo is not installed, so the engine cannot be built from source')
  end

  state.advance(
    'building',
    ('building %s with cargo, which takes a few minutes'):format(utils.binary)
  )

  utils.spawn({ 'cargo', 'build', '--release' }, { cwd = utils.root, text = true }, function(result)
    if result.code ~= 0 then
      return callback(nil, ('cargo build failed: %s'):format(utils.stderr_text(result)))
    end

    local built = vim.fs.joinpath(utils.root, 'target', 'release', utils.binary)
    if not vim.uv.fs_stat(built) then
      return callback(nil, ('cargo reported success but %s is not there'):format(built))
    end

    local destination = paths.managed_path()
    local installed, install_err = binary.install_binary(built, destination)
    if not installed then
      return callback(
        nil,
        ('could not install the build: %s'):format(install_err or 'unknown error')
      )
    end

    callback(destination)
  end)
end

return M
