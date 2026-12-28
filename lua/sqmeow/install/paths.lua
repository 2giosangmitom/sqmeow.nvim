--- Where engine binaries live, and how to find one to run.

local utils = require('sqmeow.install.utils')

local M = {}

--- Where a downloaded engine is kept.
---@return string
function M.managed_path()
  return vim.fs.joinpath(require('sqmeow.core.paths').bin(), utils.binary)
end

--- Where `cargo build` inside the plugin puts an engine, release before debug.
---@return string|nil
function M.dev_path()
  for _, profile in ipairs({ 'release', 'debug' }) do
    local path = vim.fs.joinpath(utils.root, 'target', profile, utils.binary)
    if vim.uv.fs_stat(path) then
      return path
    end
  end
  return nil
end

--- Find an engine to run.
---@return string|nil path Absolute path to the engine.
---@return string source One of 'managed', 'dev', or 'missing'.
function M.resolve()
  local managed = M.managed_path()
  if vim.uv.fs_stat(managed) then
    return managed, 'managed'
  end

  local dev = M.dev_path()
  if dev then
    return dev, 'dev'
  end

  return nil, 'missing'
end

--- Ask an engine binary what version it is.
---@param path string Absolute path to an engine.
---@return string|nil version
---@return string|nil error
function M.version(path)
  local ok, result = pcall(function()
    return vim.system({ path, '--version' }, { text = true }):wait(5000)
  end)

  if not ok then
    return nil, tostring(result)
  end
  if result.code ~= 0 then
    return nil, utils.stderr_text(result)
  end

  return (result.stdout or ''):match('([%d%.]+)')
end

return M
