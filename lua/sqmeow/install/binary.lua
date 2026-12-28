--- Installing an engine binary over an existing one.

local M = {}

--- Copy an engine over the installed one without writing through a running executable.
---
--- `fs_copyfile` straight onto a running engine fails with `ETXTBSY` on Linux. Copying
--- beside it and renaming over the destination swaps the directory entry atomically; a
--- process already running the old binary keeps its inode until the next restart.
---@param source string
---@param destination string
---@return boolean|nil ok
---@return string|nil err
function M.install_binary(source, destination)
  local directory = vim.fs.dirname(destination)
  vim.fn.mkdir(directory, 'p')
  local temporary = ('%s.new.%d'):format(destination, vim.uv.os_getpid())
  vim.fn.delete(temporary)

  local copied, copy_err = vim.uv.fs_copyfile(source, temporary)
  if not copied then
    vim.fn.delete(temporary)
    return nil, copy_err
  end

  local chmod_ok, chmod_err = vim.uv.fs_chmod(temporary, 493) -- 0755
  if not chmod_ok then
    vim.fn.delete(temporary)
    return nil, chmod_err
  end

  local renamed, rename_err = vim.uv.fs_rename(temporary, destination)
  if not renamed then
    vim.fn.delete(temporary)
    return nil, rename_err
  end

  return true
end

return M
