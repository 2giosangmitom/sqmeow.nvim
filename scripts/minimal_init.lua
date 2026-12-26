-- Add current directory and project dependencies to rtp
local root = vim.uv.cwd()
local rtp = vim.split(vim.o.rtp, ",")

table.insert(rtp, root)
table.insert(rtp, vim.fs.joinpath(root, "deps/mini.doc"))
table.insert(rtp, vim.fs.joinpath(root, "deps/mini.test"))

vim.o.rtp = table.concat(rtp, ",")

if not _G.MiniDoc then
	require("mini.doc").setup()
end

if not _G.MiniTest then
	require("mini.test").setup()
end
