# AGENTS.md

sqmeow.nvim uses MessagePack-RPC over stdio. Lua owns editor state and buffers. Rust owns database connections, queries, cancellation, and retained results.

## Workflow

Run `mise install` and `mise run docs:check` on a fresh checkout. The docs task fetches the plugins LuaLS needs in `.tests/`. `mise run test:ui` installs the SQL parser.

```sh
mise run build:debug
mise run fmt
mise run lint
mise run test:rust
mise run test:ui
mise run test:integration [dialect] [case]
```

- Run lint and the suites that cover your change. `mise run ci` runs all checks.
- Use `SQMEOW_CARGO_FLAGS='-j 1'` on low-memory machines. Reserve `bundled` for distribution builds.
- `mise run build` builds the release engine. Lookup order: `core.path/bin`, `target/release`, `target/debug`. Run `:Sqmeow restart` after manual rebuilds.
- See [CONTRIBUTING.md](CONTRIBUTING.md) for Docker test services and `SQMEOW_TEST_<DIALECT>_URL`.

## Repository map

- `lua/sqmeow/`: Public API in `api/`, engine client and events in `rpc/`, Neovim views in `ui/`, install in `install/`, and session and history in `server/`.
- `crates/sqmeow-core/`: Engine and RPC handlers. `crates/sqmeow-db/`: Shared database types, parsing, and result operations. `crates/sqmeow-adapters/`: Dialect implementations.
- `tests/ui/`: UI and Lua tests. `tests/integration/`: Connectivity, CRUD, and dialect regressions. Both use `mini.test`. Rust tests are database-free; use `rstest` for multiple inputs. Prefer targeted tests.

## Invariants

- Keep database drivers in Rust and buffer changes in Lua. Stdout is for RPC frames; log to stderr via `tracing` (`SQMEOW_LOG`, `:Sqmeow messages`).
- Update RPC changes in core dispatch (`src/server/mod.rs`), the handler, Lua's `rpc/{client,events}.lua`, and API callers. Queue acceptance before async work. Report later failures as events.
- Filter, sort, and aggregate retained results. Only an explicit refresh reruns the query. Preserve original row indices and key columns for staged edits.
- Edit help in the Lua inputs listed in `scripts/minidoc.lua`, then run `mise run docs`. Never edit `doc/sqmeow.txt` by hand.
- For a new dialect, add an adapter and wire up `Backend`, `supported()`, and `Dialect::from_url`. Add `tests/integration/test_<dialect>.lua`, a service in `compose.yaml`, and a discovery entry in `tests/integration/servers.lua`.
