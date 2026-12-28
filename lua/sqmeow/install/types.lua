---@meta
--- Types shared by the install modules. Annotations only; nothing to require.

---@alias sqmeow.install.Method 'curl'|'wget'|'powershell'|'cargo'
---@alias sqmeow.install.Step 'downloading'|'unpacking'|'building'

---@class sqmeow.install.Opts
---@field method? sqmeow.install.Method
---@field version? string
---@field callback? fun(path: string|nil, err: string|nil)
---@field timeout? integer
