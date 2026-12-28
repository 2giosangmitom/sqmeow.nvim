--- The install now running, if there is one, and its progress line.

local M = {}

---@type { step: sqmeow.install.Step }|nil
local running = nil

--- Show installation progress on the message line without adding notification history.
---@param message string|nil nil clears the line.
local function progress(message)
  if not message then
    return vim.api.nvim_echo({}, false, {})
  end
  vim.api.nvim_echo({ { 'sqmeow: ' .. message, 'MoreMsg' } }, false, {})
end

--- Mark an install as running, at the given step.
---@param step sqmeow.install.Step
function M.begin(step)
  running = { step = step }
end

--- Whether an install is under way.
---@return boolean
function M.is_running()
  return running ~= nil
end

--- The step of the running install, or nil when idle.
---@return sqmeow.install.Step|nil
function M.current()
  return running and running.step or nil
end

--- Record what the running install is doing, and say so.
---@param step sqmeow.install.Step
---@param message string
function M.advance(step, message)
  if running then
    running.step = step
  end
  progress(message)
end

--- Forget the running install and clear the progress line.
function M.clear()
  running = nil
  progress(nil)
end

return M
