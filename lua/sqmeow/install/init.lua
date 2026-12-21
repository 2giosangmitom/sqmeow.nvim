---@class sqmeow.install.Installer : sqmeow.install.Config
local Installer = {}
Installer.__index = Installer

local strategy_modules = {
	vimnet = "sqmeow.install.strategies.vimnet",
	cargo = "sqmeow.install.strategies.cargo",
}

--- The installer currently running, if any.
---@type sqmeow.install.Installer|nil
local active = nil

---@param opts sqmeow.install.Config
---@return sqmeow.install.Installer
function Installer:new(opts)
	if not (opts and opts.dest) then
		error("Installer:new requires `dest` in opts", 2)
	end
	return setmetatable({ dest = opts.dest, strategy = opts.strategy, version = opts.version }, self)
end

---@param name string
---@param version? string
---@return sqmeow.install.Strategy
local function resolve_strategy(name, version)
	-- Required lazily: strategies are independent of this module, but keeping
	-- the requires here avoids loading a strategy that will not run.
	local module = require(strategy_modules[name])
	if name == "vimnet" then
		return module:new(version)
	end
	return module:new()
end

--- Install the sqmeow-core binary into `self.dest`.
---
--- With no explicit strategy, vimnet (prebuilt download) is tried first and
--- cargo (build from source) is the fallback.
---@param on_done? fun(ok: boolean, err?: string)
function Installer:install(on_done)
	if active then
		local err = "an install is already running"
		vim.notify(err, vim.log.levels.ERROR)
		if on_done then
			on_done(false, err)
		end
		return
	end

	local names
	if self.strategy then
		if not strategy_modules[self.strategy] then
			local err = ("unknown install strategy %q; pick one of vimnet, cargo"):format(self.strategy)
			vim.notify(err, vim.log.levels.ERROR)
			if on_done then
				on_done(false, err)
			end
			return
		end
		names = { self.strategy }
	else
		names = { "vimnet", "cargo" }
	end

	active = self
	local errs = {}
	local index = 0

	local function attempt()
		index = index + 1
		local name = names[index]
		if not name then
			active = nil
			if on_done then
				on_done(false, table.concat(errs, "; "))
			end
			return
		end

		resolve_strategy(name, self.version):execute(self.dest, function(ok, err)
			if ok then
				active = nil
				if on_done then
					on_done(true)
				end
				return
			end
			table.insert(errs, ("%s: %s"):format(name, err or "install failed"))
			attempt()
		end)
	end

	attempt()
end

return Installer
