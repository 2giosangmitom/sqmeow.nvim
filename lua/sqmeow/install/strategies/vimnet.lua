---@class sqmeow.install.strategies.VimnetStrategy : sqmeow.install.Strategy
local VimnetStrategy = {}
VimnetStrategy.__index = VimnetStrategy

function VimnetStrategy:new()
	return setmetatable({ name = "vimnet" }, self)
end

function VimnetStrategy:execute() end
