--- Scratchpad buffers.

--- The filetype for each extension a scratchpad can have.
local filetypes = { sql = 'sql', redis = 'redis', json = 'json', surql = 'surql' }

--- File operations scoped to one directory. Keep the root fixed while a prompt is open.
---@param resolve_directory fun(): string
local function store(resolve_directory)
  local M = {}

  --- Where scratchpads are kept.
  ---@return string
  function M.directory()
    return resolve_directory()
  end

  --- A path inside the scratch directory, relative to it with `/` separators.
  ---@param path string Absolute path.
  ---@return string rel `notes.sql`, or `reports/monthly.sql` for a nested scratchpad.
  function M.relative(path)
    local directory = vim.fs.normalize(M.directory())
    local absolute = vim.fs.normalize(path)
    if absolute:sub(1, #directory + 1) == directory .. '/' then
      return absolute:sub(#directory + 2)
    end
    return absolute
  end

  --- Turn a scratchpad name into something safe to use as a file name.
  ---@param name string
  ---@return string
  function M.slug(name)
    local slug = name:gsub('[^%w%-_%.]', '-'):gsub('%-+', '-'):gsub('^%-', ''):gsub('%-$', '')
    return slug == '' and 'scratch' or slug
  end

  --- The filetype a scratchpad file opens with, or nil for a file that is not one.
  ---@param path string
  ---@return string|nil
  function M.filetype(path)
    return filetypes[path:match('%.(%w+)$') or '']
  end

  --- Where a scratchpad of this name is kept.
  --- `name` is a raw filename (`report.sql`, `cache.redis`, `docs.json`); `/` separates
  --- folders, so `reports/monthly.sql` is kept in a `reports` folder. `.` and `..` segments
  --- are dropped, so a name can never escape the scratch directory.
  ---@param name string Raw name with extension, optionally with `/` folders.
  ---@return string
  function M.path(name)
    local full = M.directory()
    local parts = {}
    for segment in vim.gsplit(vim.trim(name or ''), '/', { plain = true }) do
      if segment ~= '' and segment ~= '.' and segment ~= '..' then
        table.insert(parts, M.slug(segment))
      end
    end
    if #parts == 0 then
      table.insert(parts, 'scratch')
    end
    for _, part in ipairs(parts) do
      full = vim.fs.joinpath(full, part)
    end
    return full
  end

  --- Whether a path is somewhere a scratchpad can be: the scratch directory itself or
  --- anything under it, so nested scratchpads count.
  ---@param path string Already normalised.
  ---@return boolean
  local function is_pad_path(path)
    local directory = vim.fs.normalize(M.directory())
    path = vim.fs.normalize(path)
    return path == directory or path:sub(1, #directory + 1) == directory .. '/'
  end

  --- Whether any component of `path` under the scratch directory is a symlink,
  --- checked without following links.
  ---@param path string Already normalised, and under the scratch directory.
  ---@return boolean
  local function has_symlink_component(path)
    local directory = vim.fs.normalize(M.directory())
    local current = directory
    for segment in path:sub(#directory + 2):gmatch('[^/]+') do
      current = vim.fs.joinpath(current, segment)
      local stat = vim.uv.fs_lstat(current)
      if stat and stat.type == 'link' then
        return true
      end
    end
    return false
  end

  --- Whether `path` stays inside the scratch directory once symlinks in existing
  --- components are resolved. A name that does not exist yet is judged at its
  --- nearest existing parent, since what does not exist yet cannot be a link.
  ---@param path string
  ---@return boolean
  local function is_real_pad_path(path)
    local directory = vim.uv.fs_realpath(M.directory())
    if not directory then
      return false
    end

    local existing = path
    while not vim.uv.fs_lstat(existing) do
      local parent = vim.fs.dirname(existing)
      if parent == existing then
        return false
      end
      existing = parent
    end

    local resolved = vim.uv.fs_realpath(existing)
    return resolved == directory
      or (resolved ~= nil and resolved:sub(1, #directory + 1) == directory .. '/')
  end

  --- Whether a path is a scratchpad folder: somewhere under the scratch directory,
  --- but not the directory itself, and with no symlink on the way there, so
  --- folder moves and deletions cannot reach outside the scratch directory
  --- through a caller-supplied path.
  ---@param path string Already normalised.
  ---@return boolean
  local function is_pad_dir(path)
    if not is_pad_path(path) or path == vim.fs.normalize(M.directory()) then
      return false
    end
    return not has_symlink_component(path)
  end

  --- Every loaded buffer holding a file at or under a path.
  ---@param dir string Already normalised.
  ---@return integer[]
  local function buffers_under(dir)
    local prefix = dir .. '/'
    return vim.tbl_filter(function(handle)
      if not vim.api.nvim_buf_is_valid(handle) then
        return false
      end
      local name = vim.fs.normalize(vim.api.nvim_buf_get_name(handle))
      return name == dir or name:sub(1, #prefix) == prefix
    end, vim.api.nvim_list_bufs())
  end

  --- Move a file or folder, carrying open buffers along.
  ---@param path string Already normalised.
  ---@param target string Already normalised.
  ---@return string|nil moved
  ---@return string|nil error
  local function move(path, target)
    vim.fn.mkdir(vim.fs.dirname(target), 'p')
    local ok, err = vim.uv.fs_rename(path, target)
    if not ok then
      return nil, ('could not rename %s: %s'):format(path, err)
    end

    for _, handle in ipairs(buffers_under(path)) do
      local suffix = vim.fs.normalize(vim.api.nvim_buf_get_name(handle)):sub(#path + 1)
      -- Otherwise `:w` writes the scratchpad back under its old name.
      vim.api.nvim_buf_set_name(handle, target .. suffix)
      vim.api.nvim_buf_call(handle, function()
        vim.cmd('silent! write!')
      end)
    end

    -- Renaming a buffer leaves an unlisted one behind under the old name.
    for _, stale in ipairs(buffers_under(path)) do
      pcall(vim.api.nvim_buf_delete, stale, { force = true })
    end
    return target
  end

  --- Delete a file, or a folder with `rf`, closing the buffers holding it.
  ---@param path string Already normalised.
  ---@param flags string|nil
  ---@return boolean removed
  ---@return string|nil error
  local function delete(path, flags)
    for _, handle in ipairs(buffers_under(path)) do
      vim.api.nvim_buf_delete(handle, { force = true })
    end
    local failed = flags and vim.fn.delete(path, flags) or vim.fn.delete(path)
    if failed ~= 0 then
      return false, ('could not delete %s'):format(path)
    end
    return true
  end

  --- Every file and folder under the scratch directory, depth-first.
  ---@return { name: string, path: string, kind: string }[] # `name` is the entry name.
  local function walk()
    local directory = M.directory()
    local found = {}

    local function scan(dir)
      local ok, iter = pcall(vim.fs.dir, dir)
      if not (ok and iter) then
        return
      end
      for entry, kind in iter do
        local full = vim.fs.joinpath(dir, entry)
        table.insert(found, { name = entry, path = full, kind = kind })
        if kind == 'directory' then
          scan(full)
        end
      end
    end

    scan(directory)
    return found
  end

  --- Every folder under the scratch directory, including empty ones, as paths relative
  --- to it (`reports`, `reports/2026`). Sorted.
  ---@return string[]
  function M.folders()
    local dirs = {}
    for _, found in ipairs(walk()) do
      if found.kind == 'directory' then
        table.insert(dirs, M.relative(found.path))
      end
    end
    table.sort(dirs)
    return dirs
  end

  --- Every scratchpad that has been saved, including nested ones.
  ---@return { name: string, path: string, modified: integer }[] # Most recently written first; `name` is the path relative to the scratch directory (`reports/monthly.sql`).
  function M.list()
    local pads = {}

    for _, found in ipairs(walk()) do
      if found.kind == 'file' and M.filetype(found.name) then
        local stat = vim.uv.fs_stat(found.path)
        table.insert(pads, {
          name = M.relative(found.path),
          path = found.path,
          modified = stat and stat.mtime.sec or 0,
        })
      end
    end

    table.sort(pads, function(left, right)
      if left.modified ~= right.modified then
        return left.modified > right.modified
      end
      return left.name < right.name
    end)
    return pads
  end

  --- Open a scratchpad by its path.
  ---@param path string
  ---@return integer buf
  function M.open_path(path)
    require('sqmeow.ui.layout').editing_window()
    vim.cmd.edit(vim.fn.fnameescape(path))

    local buf = vim.api.nvim_get_current_buf()
    vim.bo[buf].filetype = M.filetype(path) or 'sql'
    require('sqmeow.ui.editor').attach(buf, nil)
    return buf
  end

  --- Create a scratchpad and open it. `/` in the name makes folders (`reports/monthly.sql`);
  --- a trailing `/` (`reports/`) makes just the folder, opening nothing.
  ---@param name string Raw name with extension (e.g. `report.sql`, `cache.redis`), optionally with `/` folders.
  ---@return integer|nil buf Nil for a folder, which has nothing to open.
  ---@return string|nil error
  function M.create(name)
    if vim.trim(name or '') == '' then
      return nil, 'a scratchpad needs a name'
    end

    vim.fn.mkdir(M.directory(), 'p')
    local path = M.path(name)
    -- `M.path` only filters `.` and `..` lexically, so a symlink planted under
    -- the scratch directory could still point the write outside of it.
    if not is_real_pad_path(path) then
      return nil, ('could not create %s'):format(path)
    end

    if vim.trim(name):sub(-1) == '/' then
      vim.fn.mkdir(path, 'p')
      if not vim.uv.fs_stat(path) then
        return nil, ('could not create %s'):format(path)
      end
      return nil, nil
    end

    vim.fn.mkdir(vim.fs.dirname(path), 'p')
    if not vim.uv.fs_stat(path) and vim.fn.writefile({}, path) ~= 0 then
      return nil, ('could not create %s'):format(path)
    end
    return M.open_path(path)
  end

  --- Rename a scratchpad, moving it across folders when the new name holds `/`.
  ---@param path string
  ---@param name string The new relative name (`reports/monthly.sql`).
  ---@return string|nil renamed Where the scratchpad now is.
  ---@return string|nil error
  function M.rename(path, name)
    path = vim.fs.normalize(path)

    if not is_pad_path(path) or has_symlink_component(path) then
      return nil, ('%s is not a scratchpad'):format(path)
    end
    if not vim.uv.fs_stat(path) then
      return nil, ('there is no scratchpad at %s'):format(path)
    end

    local target = vim.fs.normalize(M.path(name))

    if target == path then
      return target
    end
    if not is_pad_path(target) or target == vim.fs.normalize(M.directory()) then
      return nil, ('`%s` is not a usable scratchpad name'):format(name)
    end
    if not is_real_pad_path(target) then
      return nil, ('`%s` is not a usable scratchpad name'):format(name)
    end
    if vim.uv.fs_stat(target) then
      return nil, ('there is already a scratchpad called %s'):format(M.relative(target))
    end
    return move(path, target)
  end

  --- Delete a scratchpad.
  ---@param path string
  ---@return boolean removed
  ---@return string|nil error
  function M.remove(path)
    path = vim.fs.normalize(path)

    if not is_pad_path(path) or has_symlink_component(path) then
      return false, ('%s is not a scratchpad'):format(path)
    end
    if not vim.uv.fs_stat(path) then
      return false, ('there is no scratchpad at %s'):format(path)
    end
    return delete(path)
  end

  --- Move a scratchpad folder to a new relative path under the scratch directory,
  --- carrying open buffers along.
  ---@param path string
  ---@param name string The new relative path (`archive/2026`).
  ---@return string|nil renamed Where the folder now is.
  ---@return string|nil error
  function M.rename_dir(path, name)
    path = vim.fs.normalize(path)

    if not is_pad_dir(path) then
      return nil, ('%s is not a scratchpad folder'):format(path)
    end
    if not vim.uv.fs_stat(path) then
      return nil, ('there is no scratchpad folder at %s'):format(path)
    end

    local target = vim.fs.normalize(M.path(name))
    if target == path then
      return target
    end
    if not is_pad_dir(target) then
      return nil, ('`%s` is not a usable folder name'):format(name)
    end
    if vim.uv.fs_stat(target) then
      return nil, ('there is already something called %s'):format(M.relative(target))
    end
    return move(path, target)
  end

  --- Delete a scratchpad folder and everything under it.
  ---@param path string
  ---@return boolean removed
  ---@return string|nil error
  function M.remove_dir(path)
    path = vim.fs.normalize(path)

    if not is_pad_dir(path) then
      return false, ('%s is not a scratchpad folder'):format(path)
    end
    if not vim.uv.fs_stat(path) then
      return false, ('there is no scratchpad folder at %s'):format(path)
    end
    return delete(path, 'rf')
  end

  return M
end

local M = store(function()
  return require('sqmeow.core.paths').scratch()
end)

--- Local scratchpad operations, or nil outside a project.
---@return table|nil
function M.project()
  local root = require('sqmeow.core.paths').project()
  if not root then
    return nil
  end
  return store(function()
    return vim.fs.joinpath(root, 'scratchpads')
  end)
end

--- Whether a buffer is a temporary editor created by the drawer.
---@param target integer|nil Defaults to the current buffer.
---@return boolean
function M.is_temporary(target)
  return vim.b[target or 0].sqmeow_temp_editor == true
end

--- A valid buffer to return to after closing a temporary editor.
---@param win integer
---@param buf integer
---@return integer|nil
local function return_buffer(win, buf)
  local origin = vim.w[win].sqmeow_return_buf
  if not origin and vim.api.nvim_buf_is_valid(buf) then
    origin = vim.b[buf].sqmeow_return_buf
  end
  if
    type(origin) == 'number'
    and vim.api.nvim_buf_is_valid(origin)
    and not M.is_temporary(origin)
  then
    return origin
  end
  return nil
end

--- Remember the buffer a temporary editor is replacing in this window.
---@param win integer
---@param target integer
function M.remember_return(win, target)
  local previous = vim.api.nvim_win_get_buf(win)
  if previous == target then
    return
  end
  local origin = previous
  if M.is_temporary(previous) then
    origin = return_buffer(win, previous)
  end
  if origin and vim.api.nvim_buf_is_valid(origin) and not M.is_temporary(origin) then
    vim.w[win].sqmeow_return_buf = origin
    vim.b[target].sqmeow_return_buf = origin
  else
    vim.w[win].sqmeow_return_buf = nil
    vim.b[target].sqmeow_return_buf = nil
  end
end

--- Close the current temporary editor, returning to the buffer it replaced.
---@return boolean closed
function M.close()
  local win = vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_win_get_buf(win)
  if not M.is_temporary(buf) then
    return false
  end

  local origin = return_buffer(win, buf)
  vim.w[win].sqmeow_return_buf = nil
  vim.b[buf].sqmeow_return_buf = nil
  if origin then
    require('sqmeow.ui.layout').set_buffer(win, origin)
  else
    require('sqmeow.ui.layout').close_window(win)
  end
  M.update_winbar()
  return true
end

--- Keep the last temporary editor window from exiting Neovim.
function M.setup()
  local group = vim.api.nvim_create_augroup('sqmeow.editor', { clear = true })
  vim.api.nvim_create_autocmd('QuitPre', {
    group = group,
    desc = 'Keep a window open when quitting the last temporary editor',
    callback = function()
      local win = vim.api.nvim_get_current_win()
      local buf = vim.api.nvim_win_get_buf(win)
      if not M.is_temporary(buf) then
        return
      end
      local tabpage = vim.api.nvim_win_get_tabpage(win)
      local others = vim.tbl_filter(function(other)
        return other ~= win and vim.api.nvim_win_get_config(other).relative == ''
      end, vim.api.nvim_tabpage_list_wins(tabpage))
      if #others > 0 or #vim.api.nvim_list_tabpages() > 1 then
        return
      end
      local origin = return_buffer(win, buf) or vim.api.nvim_create_buf(true, false)
      -- Do not enter the new split: `:q` should close the temporary editor instead.
      local ok = pcall(vim.api.nvim_open_win, origin, false, { split = 'right', win = win })
      if not ok then
        vim.cmd('noautocmd rightbelow vsplit')
        local fallback = vim.api.nvim_get_current_win()
        require('sqmeow.ui.layout').set_buffer(fallback, origin)
        if vim.api.nvim_win_is_valid(win) then
          vim.api.nvim_set_current_win(win)
        end
      end
    end,
  })
end

--- Actions the scratchpad's keys are bound to.
M.actions = {
  help = function()
    require('sqmeow.ui.help').open('editor')
  end,
  close = function()
    if not M.close() then
      vim.cmd('close')
    end
  end,
}
for _, name in ipairs({
  'execute_statement',
  'execute_selection',
  'execute_buffer',
  'explain_statement',
  'explain_selection',
  'cancel',
  'next_result',
  'prev_result',
}) do
  M.actions[name] = function()
    require('sqmeow.api.query')[name]()
  end
end

for _, name in ipairs({ 'next_tab', 'prev_tab', 'close_tab', 'pick_tab', 'pick_close_tab' }) do
  M.actions[name] = function()
    return require('sqmeow.ui.result').actions[name]()
  end
end

--- Bind the scratchpad's keys in a buffer.
---@param target integer
---@param connection string|nil The database this buffer runs against, whatever else is active.
function M.attach(target, connection)
  M.setup()
  require('sqmeow.keymap').apply('editor', target, M.actions)
  vim.b[target].sqmeow_editor = true
  require('sqmeow.core.state').bind(target, connection)
  M.update_winbar()
end

--- Re-bind a buffer to a connection and update the winbar.
---@param target integer
---@param connection string|nil The database this buffer runs against.
function M.rebind(target, connection)
  if not target or not vim.api.nvim_buf_is_valid(target) then
    return false
  end
  require('sqmeow.core.state').bind(target, connection)
  M.update_winbar()
  return true
end

--- Say which database the buffer under the cursor will run against.
function M.update_winbar()
  local cfg = require('sqmeow.config')
  local show = cfg.winbar('editor') and cfg.winbar('show_connection')

  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local buf = vim.api.nvim_win_get_buf(win)
    -- Scratchpads, and any other buffer someone has tied to a connection with `:Sqmeow bind`.
    if M.is_scratchpad(buf) or vim.b[buf].sqmeow_connection then
      if show then
        local connection, reason = require('sqmeow.api.connection').target(buf)
        local label = connection and require('sqmeow.core.state').label(connection) or reason

        vim.wo[win].winbar = ('%%#SqmeowWinbar# %s %%*'):format(label)
      elseif vim.wo[win].winbar:find('^%%#SqmeowWinbar#') then
        vim.wo[win].winbar = ''
      end
    elseif vim.wo[win].winbar:find('^%%#SqmeowWinbar#') then
      vim.wo[win].winbar = ''
    end
  end
end

--- Whether a buffer is one of ours.
---@param target integer|nil Defaults to the current buffer.
---@return boolean
function M.is_scratchpad(target)
  return vim.b[target or 0].sqmeow_editor == true
end

return M
