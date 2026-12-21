---@meta

---@class sqmeow.install.Strategy
---@field name string
---@field execute fun(self: sqmeow.install.Strategy, dest: string, on_done?: fun(ok: boolean, err?: string))

---@class sqmeow.install.Config
---@field dest string
---@field strategy? "vimnet"|"cargo"
---@field version? string

---@class sqmeow.install.Installer : sqmeow.install.Config
