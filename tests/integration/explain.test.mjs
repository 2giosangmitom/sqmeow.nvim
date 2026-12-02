import assert from 'node:assert/strict';
import { it } from 'node:test';
import { suite } from './cases/suite.mjs';
import { serverUrl } from './servers.mjs';

function explain(db, sql, opts = {}) {
  return db.lua(
    `
    local sql, opts = ...
    local id, err = require('sqmeow.api.query').explain(sql, opts)
    if not id then
      return { error = err }
    end
    local result
    it.wait('explain ' .. id, function()
      for _, event in ipairs(it.events['explain:done']) do
        if event.call_id == id then
          result = event
          return true
        end
      end
    end)
    local viewer = require('sqmeow.ui.explain')
    local view = viewer.state()
    if view then
      result.viewer = vim.bo[view.buf].filetype
      result.display = table.concat(vim.api.nvim_buf_get_lines(view.buf, 0, -1, false), '\\n')
      viewer.close()
    end
    return result
    `,
    [sql, { conn_id: db.conn, ...opts }],
  );
}

suite('explain safety on PostgreSQL', serverUrl('postgres'), (ctx) => {
  it('does not execute an estimate or a second statement and preserves the displayed result', async () => {
    const { db } = ctx;
    await db.run('CREATE TEMPORARY TABLE explain_rows (n int)');
    await db.run('CREATE TEMPORARY SEQUENCE explain_sequence');
    const query = "SELECT nextval('explain_sequence')";
    const historySize = await db.lua("return require('sqmeow.config').get().query.history_size");
    await db.configure({ history_size: 1 });
    const held = await db.run('SELECT 42');
    try {
      for (const source of [
        query,
        `/* outer /* inner */ comment */ EXPLAIN (ANALYZE, BUFFERS) ${query}; -- trailing`,
        'WITH a AS (SELECT 1 AS price$usd$), b AS (INSERT INTO explain_rows VALUES (1) RETURNING *) SELECT * FROM b',
      ]) {
        const estimate = await explain(db, source);
        assert.equal(estimate.error, undefined, estimate.error);
        assert.equal(estimate.analyze, false);
        assert.equal(JSON.parse(estimate.raw)[0]['Execution Time'], undefined);
        assert.equal(estimate.viewer, 'sqmeow-explain');
        assert.equal(await db.lua("return require('sqmeow.core.state').call.call_id"), held.call_id);
      }
      const batch = await explain(db, 'SELECT 1 AS price$usd$; INSERT INTO explain_rows VALUES (1);');
      assert.match(batch.error, /one statement/);
      const stillHeld = await db.request('rows', { call_id: held.call_id, offset: 0, limit: 1 });
      assert.deepEqual(stillHeld.value.rows, [[42]]);
      assert.equal((await db.run('SELECT * FROM explain_rows')).count, 0);
      assert.deepEqual((await db.run('SELECT is_called FROM explain_sequence')).rows, [[false]]);

      const measured = await explain(db, query, { analyze: true });
      assert.equal(measured.error, undefined, measured.error);
      assert.equal(typeof JSON.parse(measured.raw)[0]['Execution Time'], 'number');
      assert.deepEqual((await db.run('SELECT is_called FROM explain_sequence')).rows, [[true]]);
    } finally {
      await db.configure({ history_size: historySize });
    }
  });

  it('permits DML estimates but refuses DML analysis on a read-only connection', async () => {
    const { db } = ctx;
    const writer = db.conn;
    await db.run('CREATE TABLE IF NOT EXISTS sqmeow_explain_readonly (n int)');
    const reader = await db.open(ctx.url, { keep: false, read_only: true });
    const statement = 'UPDATE sqmeow_explain_readonly SET n = 1';
    try {
      const estimate = await explain(db, statement, { conn_id: reader.id });
      assert.equal(estimate.error, undefined, estimate.error);
      assert.equal(JSON.parse(estimate.raw)[0].Plan.Operation, 'Update');
      assert.match((await explain(db, statement, { conn_id: reader.id, analyze: true })).error, /read-only/);
    } finally {
      await db.disconnect(reader.id);
      await db.run('DROP TABLE sqmeow_explain_readonly', { conn_id: writer });
    }
  });

  it('selects the cursor statement with the engine lexer', async () => {
    const result = await explain(ctx.db, "SELECT 'it; stays together' AS label;\nSELECT 2;", { line: 1 });
    assert.equal(result.error, undefined, result.error);
    assert.equal(result.sql, 'SELECT 2');
  });

  it('cancels an accepted analysis without replacing the current result', async () => {
    const { db } = ctx;
    const held = await db.run('SELECT 42');
    const outcome = await db.lua(
      `
      local query = require('sqmeow.api.query')
      local id = assert(query.explain('SELECT pg_sleep(10)', { conn_id = ..., analyze = true }))
      assert(query.cancel())
      local outcome
      it.wait('cancelled explain', function()
        for _, event in ipairs(it.events['explain:done']) do
          if event.call_id == id then
            outcome = event
            return true
          end
        end
      end)
      return outcome
      `,
      [db.conn],
    );
    assert.equal(outcome.cancelled, true, outcome.error);
    assert.equal(await db.lua("return require('sqmeow.core.state').call.call_id"), held.call_id);
  });
});

for (const [dialect, url, engine, sql, pattern] of [
  ['cockroach', serverUrl('cockroach'), 'CockroachDB', 'SELECT 1', /values/i],
  ['mysql', serverUrl('mysql'), 'MySQL', 'SELECT 1', /query_block/],
  ['mariadb', serverUrl('mariadb'), 'MariaDB', 'SELECT 1', /query_block/],
  ['sqlite', 'sqlite::memory:', 'SQLite', 'SELECT 1', /SCAN CONSTANT ROW/],
  ['duckdb', 'duckdb::memory:', 'DuckDB', 'SELECT 1', /DUMMY_SCAN/],
  ['mssql', serverUrl('mssql'), 'SQL Server', 'SELECT 1', /ShowPlanXML/],
  ['oracle', serverUrl('oracle'), 'Oracle', 'SELECT 1 FROM dual', /FAST DUAL/],
  ['clickhouse', serverUrl('clickhouse'), 'ClickHouse', 'SELECT 1', /Expression/],
  ['mongodb', serverUrl('mongodb'), 'MongoDB', '{"find":"explain_probe"}', /queryPlanner/],
  ['surrealdb', serverUrl('surrealdb'), 'SurrealDB', "SELECT * FROM [{name: 'probe'}]", /SelectProject/],
]) {
  suite(`explain on ${dialect}`, url, (ctx) => {
    it('opens the native estimated plan', async () => {
      const result = await explain(ctx.db, sql);
      assert.equal(result.error, undefined, result.error);
      assert.equal(result.engine, engine);
      assert.equal(result.viewer, 'sqmeow-explain');
      assert.match(result.raw, pattern);
      assert.match(result.display, /ESTIMATED/);
      if (dialect === 'mssql') assert.equal((await ctx.db.run('SELECT 1')).count, 1);
    });
    if (dialect === 'mssql') {
      it('rejects a batch instead of entering Showplan mode for multiple statements', async () => {
        const result = await explain(ctx.db, 'SELECT 1; SELECT 2;');
        assert.match(result.error, /one SELECT or DML statement/);
        assert.equal((await ctx.db.run('SELECT 1')).count, 1);
      });
    }
    if (['cockroach', 'mysql', 'mariadb', 'duckdb', 'mongodb', 'surrealdb'].includes(dialect)) {
      it('returns runtime statistics on explicit opt-in', async () => {
        const result = await explain(ctx.db, sql, { analyze: true });
        assert.equal(result.error, undefined, result.error);
        assert.equal(result.analyze, true);
        assert.equal(result.viewer, 'sqmeow-explain');
        assert.match(result.display, /ANALYZED/);
      });
    }
  });
}

suite('explain on Redis Search', serverUrl('redis'), (ctx) => {
  it('explains a search predicate and reports unsupported plain commands', async (test) => {
    const { db } = ctx;
    const created = await db.query('FT.CREATE sqmeow_explain_search ON HASH PREFIX 1 exp: SCHEMA text TEXT');
    if (created.error?.includes('unknown command')) return test.skip('Redis Search is not installed');
    assert.equal(created.state, 'done', created.error);
    try {
      const result = await explain(db, 'FT.SEARCH sqmeow_explain_search "hello" DIALECT 2');
      assert.equal(result.error, undefined, result.error);
      assert.equal(result.engine, 'Redis Search');
      assert.equal(result.viewer, 'sqmeow-explain');
      assert.match(result.raw, /hello/);
      assert.match((await explain(db, 'GET key')).error, /FT.SEARCH/);
    } finally {
      await db.run('FT.DROPINDEX sqmeow_explain_search');
    }
  });
});
