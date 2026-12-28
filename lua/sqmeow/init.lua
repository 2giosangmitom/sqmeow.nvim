--- Browse databases, run queries, and edit results inside Neovim.
---
--- Lua draws the drawer, scratchpads, and result grid. A separate Rust engine
--- manages connections, queries, cancellation, and retained results.
--- For installation, see README.md. To run your first query, see
--- |sqmeow-quickstart|. For reference, see |sqmeow-commands|, |sqmeow-config|,
--- |sqmeow-keymaps|, and |sqmeow-api|.
---@tag sqmeow.nvim
---@toc_entry Introduction

--- Contents ~
---@toc

--- Quick start ~
---
--- 1. Run `:Sqmeow` to open the drawer and result window.
--- 2. Press `A` to add a connection, or set up |sqmeow-project|.
--- 3. Press `<CR>` on a connection to open it; press `u` to select it.
--- 4. Press `a` to create a scratchpad (e.g. `example.sql`).
--- 5. Write `SELECT 1;` and press `<CR>` to run the statement under the cursor.
---
--- In Visual mode, `<CR>` runs the selection. `<leader>E` runs the whole
--- buffer. In the result grid, `L`/`H` turn pages and `K` opens row details.
--- Press `?` in any sqmeow window to see its mappings. Connections stay open
--- when you close a window. To close a connection, run `:Sqmeow disconnect`.
---@tag sqmeow-quickstart
---@toc_entry Quick start

--- Commands ~
---
--- `:Sqmeow` opens the drawer and result window. Press `<Tab>` to complete
--- subcommands. Brackets mark optional arguments.
---
--- Connections:
---   :Sqmeow add                 Add a connection via input form.
---   :Sqmeow save [name url]     Save a connection URL (prompts if omitted).
---   :Sqmeow edit [name]         Edit a saved entry (prompts picker if omitted).
---   :Sqmeow remove {name}       Delete a saved entry and close its connection.
---   :Sqmeow use [name]          Set an open connection active (picker if omitted).
---   :Sqmeow bind [name|none]    Pin buffer to a connection, clear, or inspect.
---   :Sqmeow disconnect          Close the active connection and child databases.
---
--- Queries and results:
---   :Sqmeow scratch [name]      Create a scratchpad (prompts if omitted).
---   :Sqmeow execute [sql]       Run SQL, or the whole buffer if omitted.
---   :[range]Sqmeow execute      Run line range (e.g. `:2,5Sqmeow execute`).
---   :Sqmeow statement           Run the statement under the cursor.
---   :Sqmeow explain [--analyze] [sql]
---                               Explain statement (supports range or cursor).
---   :Sqmeow cancel              Cancel the active query or edit batch.
---   :Sqmeow next / prev         Next or previous result page.
---   :Sqmeow next_result / prev_result
---                               Next or previous statement result.
---   :Sqmeow review              Review and apply staged edits.
---   :Sqmeow export [fmt] [dest] Export as csv, json, or sql to path or clipboard.
---   :Sqmeow log [clear]         Reopen a past result, or clear saved history.
---
--- Windows and engine:
---   :Sqmeow toggle              Show or hide drawer and result windows.
---   :Sqmeow drawer              Open the drawer.
---   :Sqmeow open / close        Show or hide the result window.
---   :Sqmeow close_editor        Close the temporary editor and return to its buffer.
---   :Sqmeow float               Toggle result between split and float.
---   :Sqmeow diagram [tbl] [hops]
---                               Open schema or table ER diagram.
---   :Sqmeow install [method] [ver]
---                               Install engine by download or cargo build.
---   :Sqmeow start / stop / restart
---                               Manage the engine process.
---   :Sqmeow messages            Show recent engine logs.
---   :Sqmeow health              Run `:checkhealth sqmeow`.
---
--- Edit project connections in `.sqmeow/connections.toml`. For these
--- entries, `remove` closes the connection and leaves the file intact.
--- Stopping or restarting the engine closes connections and clears
--- in-memory results. Disk archives remain available in |sqmeow-history|.
---@tag sqmeow-commands
---@toc_entry Commands

--- Connections ~
---
--- Use `:Sqmeow add` or press `A` in the drawer to add a connection. Fill
--- in the fields or paste a URL under `Connection string`. Press `e` on a
--- saved entry to edit it. Reconnect to apply URL, read-only, or SSH changes.
---
--- Leave the database field empty to list databases on supported servers.
--- Open each database as `connection/database`. Switch between open
--- connections with `:Sqmeow use`. To open a saved entry from Lua, call
--- |sqmeow.api.connection.connect_named()|.
---
--- Common URL schemes: >text
---   postgres://user:password@localhost:5432/app
---   mysql://user:password@localhost:3306/app
---   mssql://sa:password@localhost:1433/master
---   sqlite:/absolute/path/app.db
---   duckdb:/absolute/path/app.duckdb
---   redis://localhost:6379/0
---   mongodb://localhost:27017/app
---   scylla://localhost:9042/keyspace
---   surrealdb://root:password@localhost:8000/namespace/database
---   clickhouse://localhost:8123/default
---   oracle://user:password@localhost:1521/FREEPDB1
--- <
--- Percent-encode special credential characters (e.g. `@` as `%40`) in manual
--- URLs; forms and TOML fields encode them for you. Use `redis+cluster://` or
--- `redis+sentinel://` URLs for Redis Cluster or Sentinel.
---@tag sqmeow-connecting
---@toc_entry Connections

--- Connection sources ~
---
--- Connections load from two sources without connecting to any database:
---   project   Nearest `.sqmeow/connections.toml`; see |sqmeow-project|.
---   file      JSON array in `core.path/connections.json`.
---
--- If both sources have the same name, sqmeow uses the project entry and
--- warns you. `:Sqmeow add` and `:Sqmeow save` write to `connections.json`.
--- Both sources support credential templates such as `{{ env "PGPASSWORD" }}`.
---
--- File format (`connections.json`): >json
---   [
---     {
---       "name": "dev",
---       "url": "postgres://app@localhost/dev",
---       "read_only": true,
---       "ssh": "user@bastion"
---     }
---   ]
--- <
--- Only `name` and `url` are required.
---@tag sqmeow-sources
---@toc_entry Connection sources

--- Project connections ~
---
--- sqmeow searches upward from `:pwd` (`:cd`, `:lcd`, `:tcd`) and uses the
--- first `.sqmeow/connections.toml` it finds. Each `[section]` takes either
--- `url` or `type` plus dialect fields. Quote names with dots, such as
--- `["app.dev"]`. >toml
---   [dev_db]
---   type = "postgres"
---   host = "localhost"
---   port = 5432
---   database = "my_app_dev"
---   user = "dev_user"
---   password = '{{ env "PGPASSWORD" }}'
---   read_only = true
---
---   [local_sqlite]
---   type = "sqlite"
---   path = ".sqmeow/test.db"
--- <
--- Known types: `postgres`, `mysql`, `mssql`, `sqlite`, `duckdb`, `redis`,
--- `mongodb`, `scylla`, `surrealdb`, `clickhouse`, `oracle`.
---
--- Fields:
---   host, database, user, password   Strings (`host` defaults to localhost).
---   port                             1..65535 (driver default if omitted).
---   read_only                        Boolean; blocks writes (default false).
---   ssh                              Tunnel host (`user@bastion` or alias).
---   options                          Extra URL query parameters.
---   tls                              TLS for Redis, SurrealDB, ClickHouse, Oracle.
---   srv                              MongoDB SRV mode (omit `port` when true).
---   namespace                        SurrealDB namespace.
---   path                             File path for SQLite/DuckDB (`:memory:` allowed).
---
--- Relative `path` values resolve from the directory containing `.sqmeow/`.
--- Put secrets in a `.env` file beside `.sqmeow/` or in the environment.
--- Environment variables take precedence. Keep `.env` out of Git and
--- reconnect after editing it. Project TOML supports `env` and `file`
--- templates. It rejects `exec` templates and skips the whole file if the
--- TOML is invalid.
---@tag sqmeow-project
---@toc_entry Project connections

--- Credentials and SSH ~
---
--- The engine expands templates once per connection, without URL encoding.
--- Expanded values stay in the engine. >text
---   {{ env "PGPASSWORD" }}           Environment variable (or .env for project)
---   {{ file "~/.secrets/database" }} UTF-8 file (trailing whitespace trimmed)
---   {{ exec "pass show db/dev" }}    Shell command (30s timeout, trimmed)
--- <
--- Restart the engine after changing Neovim's environment. `redact_urls` masks
--- passwords in displayed URLs only.
---
--- For SSH tunnels, set `ssh = "user@bastion"`, `user@bastion:2222`, or an
--- `~/.ssh/config` Host alias. SSH uses your local config, keys, and agent.
--- The bastion resolves the database hostname.
---@tag sqmeow-credentials
---@toc_entry Credentials and SSH

--- Target connection ~
---
--- `:Sqmeow use [name]` sets the active connection for unbound scratchpads.
--- `:Sqmeow bind [name|none]` pins the current buffer (`b:sqmeow_connection`).
--- Queries in a pinned buffer fail if its connection is closed.
--- See |sqmeow.api.connection.target()|.
---
--- *SqmeowConnectionChanged*
--- Fires as a `User` autocommand when the active connection or a buffer pin
--- changes (`data.buf`, `data.connection`, `data.dialect`; URL omitted): >lua
---   vim.api.nvim_create_autocmd('User', {
---     pattern = 'SqmeowConnectionChanged',
---     callback = function(event)
---       local buf, name = event.data.buf, event.data.connection
---     end,
---   })
--- <
---@tag sqmeow-active
---@toc_entry Target connection

--- Query and result workflow ~
---
--- Execution:
---   `:Sqmeow statement` (`<CR>`), `:Sqmeow execute` (`<leader>E`), or visual
---   `<CR>` run statements. `]r` / `[r` switch results in multi-statement runs.
---   `query.max_rows` caps retained rows (`truncated`), `ui.result.page_size`
---   sets page size, and `query.timeout_ms` sets a deadline. Use `<C-c>` or
---   `:Sqmeow cancel` to request cancellation. Already-sent writes to MySQL,
---   PostgreSQL, Oracle, or SurrealDB still finish. ScyllaDB and MongoDB stop
---   between writes.
---
--- Parameters:
---   Named placeholders like `:user_id` prompt once per run across SQL, CQL,
---   and SurrealDB (`PG` array subscripts need `items[(:index)]`). Integers,
---   finite floats, and booleans bind natively; quote `"42"` for text. Declare
---   fixed types (`text`, `int`, `float`, `bool`) or defaults in headers: >sql
---     -- @param user_id int = 42
---     -- @param status text = active
---     SELECT * FROM users WHERE id = :user_id AND status = :status;
--- <
---   `NULL` binds typed null (`"NULL"` for literal text). Do not put secrets in
---   defaults.
---   - MongoDB binds JSON scalar strings (`{"name":":name"}` or `{"$literal":":v"}`).
---   - Redis binds unquoted arguments (`HSET user:1 name :name`; no NULL type).
---
--- Filtering, sorting, and aggregation:
---   These commands use Polars SQL on retained rows and preserve staged edits
---   without rerunning the query:
---     gf   WHERE condition (`age >= 18 AND status = 'active'`)
---     go   ORDER BY list (`age DESC NULLS LAST, id ASC`)
---     gG   GROUP BY / AGGREGATE / HAVING (`COUNT(*) AS n, SUM(x) AS total`)
---     =    Filter by current cell (or HAVING in aggregate view)
---     s/S  Cycle column sort / add to multi-column sort
---     R    Reset filters, aggregation, sort, and hidden columns
---   Quote column names with `"..."` and strings with `'...'`. Cast Redis text
---   for numeric comparisons (`CAST(value AS DOUBLE)`). Aggregate views are
---   read-only until `R` restores the editable snapshot.
---
--- Inline editing:
---   Stage edits in the grid, review them with `gs` or `<C-s>`, then press
---   `<C-s>` in the review buffer to apply them. Use `i`/`<CR>` to edit a
---   cell, `X` to set NULL, `g=` to enter a SQL expression, `o` to add a row,
---   `D` to duplicate a row, and `dd` or Visual `d` to delete. Use `u` to
---   undo or `U` to discard all edits. Editing requires table-backed columns
---   and a full primary or unique key. Inserts require a single-table result.
---
--- Schema and routine editing (drawer):
---   `e` on a table opens generated `ALTER` placeholders in a bound scratch
---   buffer. `e` on a function or procedure (Postgres, MySQL/MariaDB, SQL
---   Server, Oracle, ClickHouse, SurrealDB) opens its stored DDL; `K` views it
---   read-only.
---
--- Exporting:
---   `x` (or visual `x`) opens the export dialog for CSV, JSON, or SQL over
---   kept rows, or run `:Sqmeow export [format] [path|clipboard]`.
---
--- Dialects:
---   Redis uses one command per line; MongoDB uses Extended JSON; ScyllaDB/
---   Cassandra use CQL; SurrealDB uses SurrealQL; SQL Server supports standalone
---   `GO` separators. `query.confirm_destructive` prompts before unguarded writes.
---@tag sqmeow-queries
---@toc_entry Query and result workflow

--- Query log and paths ~
---
--- `:Sqmeow log` (or the drawer `history` section) reopens retained or archived
--- results (`p`/`<CR>`) or loads the query text into an editor (`P`).
--- `query.history_size` limits in-memory results; `persist_history = true`
--- archives rows to disk; `:Sqmeow log clear` deletes history.
---
--- With `ui.persist_session = true`, Neovim saves open connection names and
--- expanded drawer nodes on exit and reconnects them on next drawer open.
---
--- Files under `core.path` (default `stdpath('data') .. '/sqmeow'`):
---   bin/                 Engine binary
---   connections.json     Saved connections
---   scratch/             Scratchpad buffers
---   history/log.jsonl    Query log metadata
---   history/results/     Archived result payloads
---   session.json         Saved session state
---@tag sqmeow-history
---@toc_entry Query log and paths

--- Completion ~
---
--- Supports `blink.cmp` and `nvim-cmp` for schemas, tables, views, and columns.
--- Run `:TSInstall sql` (via `nvim-treesitter`) for statement-aware column
--- completion across `SELECT`, `WHERE`, `JOIN`, `GROUP BY`, and `ORDER BY`.
---
--- `blink.cmp`: >lua
---   require('blink.cmp').setup({
---     sources = {
---       default = { 'lsp', 'path', 'buffer', 'sqmeow' },
---       providers = {
---         sqmeow = { name = 'Sqmeow', module = 'sqmeow.completion.blink' },
---       },
---     },
---   })
--- <
--- `nvim-cmp`: >lua
---   require('cmp').register_source('sqmeow', require('sqmeow.completion.cmp').new())
---   require('cmp').setup({
---     sources = { { name = 'sqmeow' } },
---   })
--- <
---@tag sqmeow-completion
---@toc_entry Completion

--- Troubleshooting ~
---
--- Engine missing or outdated:
---   Run `:Sqmeow health`, then `:Sqmeow install` (`:Sqmeow install cargo` on
---   master) and `:Sqmeow restart`.
--- Connection missing in drawer:
---   Check `:pwd` and source load errors via: >lua
---     vim.print(select(2, require('sqmeow.api.connection').available()))
--- <
--- Query hits the wrong database:
---   Check `:Sqmeow bind` before `:Sqmeow use`; buffer pins override active.
--- Result cannot be edited:
---   Check that the result has direct table columns and a full primary or
---   unique key, and that the connection allows writes.
--- E1513 when switching buffers in drawer or result (Neovim 0.11+):
---   Those windows set `'winfixbuf'`; move to an editing window before `:edit`.
--- Debug logs:
---   Set `core.log_level = 'debug'`, `:Sqmeow restart`, reproduce, then run
---   `:Sqmeow messages`.
---@tag sqmeow-troubleshooting
---@toc_entry Troubleshooting

local M = {}

---@private
---@type table|nil
M.user_config = nil

--- Configure sqmeow.nvim. Optional; partial tables merge into defaults.
---@param opts table|nil See |sqmeow-config|.
---@usage >lua
---   require('sqmeow').setup({
---     ui = { drawer = { width = 40 } },
---   })
--- <
function M.setup(opts)
  M.user_config = opts or {}

  local _, errors = require('sqmeow.config').apply(M.user_config)
  for _, err in ipairs(errors) do
    require('sqmeow.core.utils').notify(err, vim.log.levels.ERROR)
  end

  require('sqmeow.ui.highlights').setup()

  local session = vim.api.nvim_create_augroup('sqmeow.session', { clear = true })
  if require('sqmeow.config').get().ui.persist_session then
    vim.api.nvim_create_autocmd('VimLeavePre', {
      group = session,
      desc = 'Save the open sqmeow connections',
      callback = function()
        require('sqmeow.server.session').save()
      end,
    })
  end

  -- Apply the new settings to any running engine.
  require('sqmeow.rpc.client').configure()
end

--- Install the engine binary. Call this from your plugin manager's build hook: >lua
---   {
---     '2giosangmitom/sqmeow.nvim',
---     dependencies = { 'MunifTanjim/nui.nvim' },
---     build = function()
---       require('sqmeow').install()
---     end,
---     opts = {},
---   }
--- <
--- By default, try a release download first, then a Cargo build. Methods: `'cargo'`,
--- `'curl'`, `'wget'` and `'powershell'`: >lua
---   require('sqmeow').install('cargo')
---   require('sqmeow').install('wget')
---   require('sqmeow').install({ version = '1.0.2' })
--- <
--- Blocks until installation finishes unless you pass a `callback`.
---@param opts string|table|nil A method name, or a table of `method`, `version`, `callback` and
---  `timeout` in milliseconds.
---@return boolean|nil ok Whether an engine was installed, or nil when a `callback` was given.
---@return string|nil err
function M.install(opts)
  return require('sqmeow.server.install').install(opts)
end

--- Stop the engine. It restarts on the next call that needs it.
function M.stop()
  require('sqmeow.rpc.client').stop()
end

return M
