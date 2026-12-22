local root = vim.fs.root(debug.getinfo(1, "S").source:gsub("^@", ""), "Cargo.toml")

vim.o.runtimepath = vim.o.runtimepath .. "," .. root .. "," .. root .. "/deps/mini.doc"
package.path = package.path .. ";" .. root .. "/deps/luaunit/?.lua"

if not _G.MiniDoc then
	require("mini.doc").setup()
end
