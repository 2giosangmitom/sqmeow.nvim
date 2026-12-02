-- Overrides also work without Docker. Only Oracle needs a healthy container to accept logins.
local M = {}
local servers = {
  mssql = 'mssql://sa:Sqmeow_Test123%21@127.0.0.1:51433/master?trust_server_certificate=true',
  postgres = 'postgres://sqmeow:sqmeow@127.0.0.1:55432/sqmeow',
  mysql = 'mysql://root:sqmeow@127.0.0.1:53306/sqmeow',
  mariadb = 'mysql://root:sqmeow@127.0.0.1:53307/sqmeow',
  clickhouse = 'clickhouse://sqmeow:sqmeow@127.0.0.1:58123/default',
  redis = 'redis://127.0.0.1:56379/0',
  dragonfly = 'redis://127.0.0.1:56380/0',
  mongodb = 'mongodb://127.0.0.1:57017/sqmeow',
  scylla = 'scylla://127.0.0.1:59042/',
  cassandra = 'cassandra://127.0.0.1:59043/',
  surrealdb = 'surrealdb://root:root@127.0.0.1:58000/sqmeow',
  oracle = 'oracle://sqmeow:sqmeow@127.0.0.1:51521/FREEPDB1',
  cockroach = 'postgres://root@127.0.0.1:56257/defaultdb',
}

local function compose(args)
  if vim.fn.executable('docker') == 0 then
    return ''
  end
  -- `--profile '*'` also finds services behind an inactive profile, such as MariaDB.
  local cmd = vim.list_extend({ 'docker', 'compose', '--profile', '*', 'ps' }, args)
  local root = require('tests.integration.helpers').root
  local result = vim.system(cmd, { cwd = root, text = true }):wait()
  return result.code == 0 and (result.stdout or '') or ''
end

function M.server_url(dialect)
  local url = assert(servers[dialect], 'no integration server for ' .. dialect)
  local override = vim.env['SQMEOW_TEST_' .. dialect:upper() .. '_URL']
  if override and override ~= '' then
    return override
  end
  if dialect == 'oracle' then
    return compose({ dialect }):find('(healthy)', 1, true) and url or nil
  end
  return vim.trim(compose({ '--status', 'running', '--quiet', dialect })) ~= '' and url or nil
end

return M
