# Contributing to sqmeow.nvim

## Development setup

Install [mise](https://mise.jdx.dev/getting-started.html) and the SQLite development headers (`libsqlite3-dev` on Debian/Ubuntu, `sqlite` on Arch/Homebrew). [`mise.toml`](mise.toml) supplies the rest of the toolchain.

```sh
mise install
mise run docs:check   # fetch plugins for LuaLS and check generated help
mise run build:debug
```

Set `SQMEOW_CARGO_FLAGS='-j 1'` on low-memory machines. Development builds use shared SQLite and DuckDB libraries. Run Neovim in the mise environment or install a compatible system `libduckdb`. Use `mise run dist-build <target>` for bundled release builds.

## Testing

Run `mise run lint` and the suites that cover your change:

- `mise run test:rust` runs Rust unit tests without a database.
- `mise run test:ui` runs UI and Lua tests in headless Neovim.
- `mise run test:integration [dialect] [case]` tests against real databases. Omit the arguments to run the whole suite.

SQLite and DuckDB need no Docker services. Start the other test databases with `mise run db:up` (MariaDB: `docker compose --profile mariadb up -d --wait mariadb`). The suite skips unavailable servers. Set `SQMEOW_TEST_<DIALECT>_URL` to use an external server. `mise run db:down` stops the services and removes their data.

Use `mise tasks` to list commands or `mise run ci` to run the full set of checks.

## Documentation

Edit the help annotations in `lua/sqmeow/{init,config,keymap}.lua` or `lua/sqmeow/api/*.lua`. Run `mise run docs` and include the regenerated `doc/sqmeow.txt`.

## Pull requests and bug reports

- [Open an issue](https://github.com/2giosangmitom/sqmeow.nvim/issues/new/choose) for bugs or to discuss large changes. For bugs, include the database type and steps to reproduce. Remove credentials and personal data before posting.
- Use [Conventional Commits](https://www.conventionalcommits.org/) for PR titles. Update tests and docs when behavior changes, and list the checks you ran or skipped.
- AI-assisted PRs are welcome if you understand the code, run the checks, and can explain the changes.

For an overview of the architecture, see [DeepWiki](https://deepwiki.com/2giosangmitom/sqmeow.nvim).
