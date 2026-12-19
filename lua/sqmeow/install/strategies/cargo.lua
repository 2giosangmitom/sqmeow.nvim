---@class sqmeow.install.strategies.CargoStrategy : sqmeow.install.Strategy
local CargoStrategy = {}
CargoStrategy.__index = CargoStrategy

function CargoStrategy:new()
	return setmetatable({ name = "cargo" }, self)
end

function CargoStrategy:execute() end
