//! The DuckDB adapter.

use std::sync::{Arc, Mutex};
use std::time::Instant;

use chrono::{NaiveDate, NaiveDateTime, NaiveTime};
use duckdb::types::{Value, ValueRef};
use duckdb::{Connection, InterruptHandle, Row, Statement};
use sqmeow_db::adapter::Adapter;
use sqmeow_db::adapter::Dialect;
use sqmeow_db::edit::Source;
use sqmeow_db::edit::TableBinder;
use sqmeow_db::edit::TableName;
use sqmeow_db::error::Error;
use sqmeow_db::error::Result;
use sqmeow_db::node::ColumnNode;
use sqmeow_db::node::RelationKind;
use sqmeow_db::node::RelationNode;
use sqmeow_db::node::RoutineNode;
use sqmeow_db::node::SchemaNode;
use sqmeow_db::result::Column;
use sqmeow_db::result::ResultSet;
use sqmeow_db::sql::parameters::Value as ParameterValue;
use sqmeow_db::types::ForeignKey;
use sqmeow_db::types::KeyKind;
use sqmeow_db::value::Cell;
use tokio_util::sync::CancellationToken;

use crate::stream::{check_affected, rolled_back};

/// One DuckDB database, driven from blocking threads since the driver is synchronous.
pub struct DuckDbAdapter {
    connection: Arc<Mutex<Connection>>,
    /// A connection of its own to the same database for the drawer, which a long query does not
    /// hold up.
    meta: Arc<Mutex<Connection>>,
    interrupt: Arc<InterruptHandle>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Phase {
    Queued,
    Running,
    Committing,
    Finishing,
    Finished,
}

struct Request {
    cancel: CancellationToken,
    finished: CancellationToken,
    phase: Mutex<Phase>,
}

impl Request {
    fn check(&self) -> Result<()> {
        if self.cancel.is_cancelled() {
            Err(Error::Cancelled)
        } else {
            Ok(())
        }
    }

    fn commit(&self) -> Result<()> {
        let mut phase = self.phase.lock().expect("DuckDB request poisoned");
        let ready = self.check();
        *phase = if ready.is_ok() {
            Phase::Committing
        } else {
            Phase::Finishing
        };
        ready
    }

    fn statement(&self, sql: &str) -> Result<()> {
        if matches!(sqmeow_db::sql::first_word(sql).as_str(), "commit" | "end") {
            self.commit()
        } else {
            self.check()
        }
    }
}

// Dropping an async request cancels its blocking work, not a later request.
struct CancelOnDrop(CancellationToken);
impl Drop for CancelOnDrop {
    fn drop(&mut self) {
        self.0.cancel();
    }
}

// Also stop the watcher on unwinding, before the connection lock is released.
struct FinishOnDrop<'a>(&'a Request);
impl Drop for FinishOnDrop<'_> {
    fn drop(&mut self) {
        *self
            .0
            .phase
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Phase::Finished;
        self.0.finished.cancel();
    }
}

// Stop interrupts before a transaction's destructor rolls it back on errors.
struct CleanupFence<'a>(&'a Request);
impl Drop for CleanupFence<'_> {
    fn drop(&mut self) {
        let mut phase = self.0.phase.lock().expect("DuckDB request poisoned");
        if *phase != Phase::Committing {
            *phase = Phase::Finishing;
        }
    }
}

impl std::fmt::Debug for DuckDbAdapter {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("DuckDbAdapter").finish_non_exhaustive()
    }
}

impl DuckDbAdapter {
    /// Open a database file, or an in-memory one for `duckdb::memory:`.
    pub async fn connect(url: &str, read_only: bool) -> Result<Self> {
        let path = database_path(url);
        let connection = tokio::task::spawn_blocking(move || match path {
            // Apply the read-only open flag only to file-backed databases.
            Some(path) if read_only => duckdb::Config::default()
                .access_mode(duckdb::AccessMode::ReadOnly)
                .and_then(|config| Connection::open_with_flags(path, config)),
            Some(path) => Connection::open(path),
            None => Connection::open_in_memory(),
        })
        .await
        .map_err(Error::driver)?
        .map_err(Error::driver)?;

        let meta = connection.try_clone().map_err(Error::driver)?;
        Ok(Self {
            interrupt: connection.interrupt_handle(),
            connection: Arc::new(Mutex::new(connection)),
            meta: Arc::new(Mutex::new(meta)),
        })
    }

    /// Run `work` against the drawer's connection on a blocking thread.
    async fn run_meta<T, F>(&self, work: F) -> Result<T>
    where
        T: Send + 'static,
        F: FnOnce(&Connection) -> Result<T> + Send + 'static,
    {
        Self::on(Arc::clone(&self.meta), work).await
    }

    /// Only interrupt work that owns the connection. Queued cancellations never
    /// reach SQL, and commit/rollback are fenced through their actual outcome.
    async fn cancellable<T, F>(&self, cancel: &CancellationToken, work: F) -> Result<T>
    where
        T: Send + 'static,
        F: FnOnce(&Connection, &Request) -> Result<T> + Send + 'static,
    {
        if cancel.is_cancelled() {
            return Err(Error::Cancelled);
        }
        let request = Arc::new(Request {
            cancel: cancel.child_token(),
            finished: CancellationToken::new(),
            phase: Mutex::new(Phase::Queued),
        });
        let _cancel = CancelOnDrop(request.cancel.clone());
        let watching = Arc::clone(&request);
        let interrupt = Arc::clone(&self.interrupt);
        tokio::spawn(async move {
            tokio::select! {
                biased;
                () = watching.finished.cancelled() => return,
                () = watching.cancel.cancelled() => {}
            }
            loop {
                {
                    let phase = watching.phase.lock().expect("DuckDB request poisoned");
                    if *phase == Phase::Finished {
                        return;
                    }
                    if *phase == Phase::Running {
                        interrupt.interrupt();
                    }
                }
                tokio::select! {
                    () = watching.finished.cancelled() => return,
                    () = tokio::time::sleep(std::time::Duration::from_millis(10)) => {}
                }
            }
        });
        let connection = Arc::clone(&self.connection);
        let executing = Arc::clone(&request);
        let mut job = tokio::task::spawn_blocking(move || {
            let outcome = match connection.lock() {
                Ok(connection) => {
                    let _finished = FinishOnDrop(&executing);
                    let ready = {
                        let mut phase = executing.phase.lock().expect("DuckDB request poisoned");
                        let ready = executing.check();
                        if ready.is_ok() {
                            *phase = Phase::Running;
                        }
                        ready
                    };
                    let outcome = ready.and_then(|()| work(&connection, &executing));
                    // Finish before releasing the connection: no late interrupt
                    // from this request may hit the next owner.
                    let mut phase = executing.phase.lock().expect("DuckDB request poisoned");
                    let outcome = if outcome.is_err()
                        && matches!(*phase, Phase::Running | Phase::Finishing)
                        && executing.cancel.is_cancelled()
                    {
                        Err(Error::Cancelled)
                    } else {
                        outcome
                    };
                    *phase = Phase::Finished;
                    outcome
                }
                Err(error) => Err(Error::driver(error)),
            };
            executing.finished.cancel();
            outcome
        });
        tokio::select! {
            biased;
            outcome = &mut job => outcome.map_err(Error::driver)?,
            () = request.cancel.cancelled() => {
                if *request.phase.lock().expect("DuckDB request poisoned") == Phase::Queued {
                    return Err(Error::Cancelled);
                }
                job.await.map_err(Error::driver)?
            }
        }
    }

    async fn on<T, F>(connection: Arc<Mutex<Connection>>, work: F) -> Result<T>
    where
        T: Send + 'static,
        F: FnOnce(&Connection) -> Result<T> + Send + 'static,
    {
        tokio::task::spawn_blocking(move || {
            let connection = connection.lock().map_err(Error::driver)?;
            work(&connection)
        })
        .await
        .map_err(Error::driver)?
    }
}

#[async_trait::async_trait]
impl Adapter for DuckDbAdapter {
    async fn explain(
        &self,
        statement: &str,
        analyze: bool,
        cancel: CancellationToken,
    ) -> Result<sqmeow_db::adapter::ExplainPlan> {
        use crate::explain::{PLAN_ROWS, QUERIES_AND_DML, column, query_body};
        query_body(statement, QUERIES_AND_DML)?;
        let (prefix, format) = if analyze {
            ("EXPLAIN ANALYZE", "text")
        } else {
            ("EXPLAIN (FORMAT JSON)", "json")
        };
        let result = self
            .execute(&format!("{prefix} {statement}"), PLAN_ROWS, cancel)
            .await?;
        column("DuckDB", format, &result, 1)
    }

    fn dialect(&self) -> Dialect {
        Dialect::DuckDb
    }

    async fn apply(
        &self,
        statements: &[String],
        cancel: CancellationToken,
    ) -> Result<Vec<ResultSet>> {
        let statements = statements.to_vec();
        self.cancellable(&cancel, move |connection, request| {
            request.check()?;
            let transaction = connection.unchecked_transaction().map_err(Error::driver)?;
            let _cleanup = CleanupFence(request);
            let failed = |statement: &str, error: duckdb::Error| {
                rolled_back(format!("{error}\nin: {statement}"))
            };
            let mut returned = Vec::new();
            for statement in &statements {
                request.check()?;
                if !statement.ends_with(" RETURNING *") {
                    let affected = transaction
                        .execute(statement, [])
                        .map_err(|error| failed(statement, error))?;
                    check_affected(statement, affected as u64).map_err(rolled_back)?;
                    continue;
                }
                let mut prepared = transaction
                    .prepare(statement)
                    .map_err(|error| failed(statement, error))?;
                let mut rows = prepared
                    .query([])
                    .map_err(|error| failed(statement, error))?;
                let columns = rows.as_ref().map(result_columns).unwrap_or_default();
                let uuids: Vec<bool> = columns.iter().map(|c| c.type_name == "UUID").collect();
                let mut result = ResultSet::new(statement.as_str(), columns);
                while let Some(row) = rows.next().map_err(Error::driver)? {
                    let cells = uuids
                        .iter()
                        .enumerate()
                        .map(|(index, &uuid)| match decode_cell(row, index) {
                            Cell::Text(text) if uuid => Cell::Uuid(text),
                            cell => cell,
                        })
                        .collect();
                    result.push_row(cells);
                }
                returned.push(result);
            }
            request.commit()?;
            transaction.commit().map_err(Error::driver)?;
            Ok(returned)
        })
        .await
    }

    async fn execute(
        &self,
        statement: &str,
        max_rows: usize,
        cancel: CancellationToken,
    ) -> Result<ResultSet> {
        self.execute_wrapped(statement, statement, max_rows, cancel)
            .await
    }

    async fn execute_wrapped(
        &self,
        statement: &str,
        origin: &str,
        max_rows: usize,
        cancel: CancellationToken,
    ) -> Result<ResultSet> {
        let (statement, origin) = (statement.to_owned(), origin.to_owned());
        self.cancellable(&cancel, move |connection, request| {
            request.statement(&statement)?;
            read(connection, &statement, &origin, &[], max_rows)
        })
        .await
    }

    async fn execute_bound(
        &self,
        statement: &str,
        values: &[ParameterValue],
        max_rows: usize,
        cancel: CancellationToken,
    ) -> Result<ResultSet> {
        let statement = statement.to_owned();
        let values: Vec<Value> = values
            .iter()
            .map(|value| match value {
                ParameterValue::Null(_) => Value::Null,
                ParameterValue::Text(value) => Value::Text(value.clone()),
                ParameterValue::Int(value) => Value::BigInt(*value),
                ParameterValue::Float(value) => Value::Double(*value),
                ParameterValue::Bool(value) => Value::Boolean(*value),
            })
            .collect();
        self.cancellable(&cancel, move |connection, request| {
            request.statement(&statement)?;
            read(connection, &statement, &statement, &values, max_rows)
        })
        .await
    }

    async fn schemas(&self) -> Result<Vec<SchemaNode>> {
        self.run_meta(|connection| {
            rows(
                connection,
                "select schema_name, schema_name = current_schema() from duckdb_schemas()
                 where database_name = current_database()
                   and schema_name not in ('information_schema', 'pg_catalog')
                 order by schema_name",
                [],
                |row| {
                    Ok(SchemaNode {
                        name: row.get(0)?,
                        is_default: row.get(1)?,
                    })
                },
            )
        })
        .await
    }

    async fn relations(&self, schema: &str) -> Result<Vec<RelationNode>> {
        let schema = schema.to_owned();
        self.run_meta(move |connection| {
            rows(
                connection,
                "select table_name, table_type from information_schema.tables
                 where table_catalog = current_database() and table_schema = ?
                 union all
                 select sequence_name, 'SEQUENCE' from duckdb_sequences()
                 where database_name = current_database() and schema_name = ?
                 order by 1",
                [schema.as_str(), schema.as_str()],
                |row| {
                    let kind = match row.get::<_, String>(1)?.as_str() {
                        "BASE TABLE" => RelationKind::Table,
                        "VIEW" => RelationKind::View,
                        "SEQUENCE" => RelationKind::Sequence,
                        _ => RelationKind::Other,
                    };
                    Ok(RelationNode {
                        name: row.get(0)?,
                        kind,
                    })
                },
            )
        })
        .await
    }

    /// DuckDB's macros, which are the closest thing it has to stored functions.
    async fn routines(&self, schema: &str) -> Result<Vec<RoutineNode>> {
        let schema = schema.to_owned();
        self.run_meta(move |connection| {
            rows(
                connection,
                "select distinct function_name from duckdb_functions()
                 where database_name = current_database() and schema_name = ? and not internal
                 order by function_name",
                [schema],
                |row| Ok(crate::routine_node(row.get(0)?, "function")),
            )
        })
        .await
    }

    async fn columns(&self, schema: &str, relation: &str) -> Result<Vec<ColumnNode>> {
        let params = [schema.to_owned(), relation.to_owned()];
        self.run_meta(move |connection| {
            rows(
                connection,
                "select c.column_name, c.data_type, c.is_nullable,
                        coalesce(list_contains(p.constraint_column_names, c.column_name), false),
                        f.referenced_table,
                        f.referenced_column_names[list_position(f.constraint_column_names, c.column_name)],
                        c.column_default
                 from duckdb_columns() c
                 left join duckdb_constraints() p
                   on p.table_oid = c.table_oid and p.constraint_type = 'PRIMARY KEY'
                 left join duckdb_constraints() f
                   on f.table_oid = c.table_oid and f.constraint_type = 'FOREIGN KEY'
                  and list_contains(f.constraint_column_names, c.column_name)
                 where c.database_name = current_database() and c.schema_name = ? and c.table_name = ?
                 order by c.column_index",
                params,
                |row| {
                    let table: Option<String> = row.get(4)?;
                    let column: Option<String> = row.get(5)?;
                    Ok(ColumnNode {
                        name: row.get(0)?,
                        type_name: row.get(1)?,
                        nullable: row.get(2)?,
                        primary_key: row.get(3)?,
                        generated: false,
                        foreign_key: table.zip(column).map(|(table, column)| ForeignKey { table, column }),
                        default: row.get(6)?,
                    })
                },
            )
        })
        .await
    }

    async fn indexes(
        &self,
        schema: &str,
        relation: &str,
    ) -> Result<Vec<sqmeow_db::node::IndexNode>> {
        let params = [schema, relation, schema, relation].map(str::to_owned);
        self.run_meta(move |connection| {
            rows(
                connection,
                "select * from (
                     select constraint_name, to_json(constraint_column_names)::varchar,
                            true, constraint_type = 'PRIMARY KEY'
                     from duckdb_constraints()
                     where constraint_type in ('PRIMARY KEY', 'UNIQUE')
                       and database_name = current_database() and schema_name = ? and table_name = ?
                     union all
                     select index_name, expressions, is_unique, is_primary
                     from duckdb_indexes()
                     where database_name = current_database() and schema_name = ? and table_name = ?
                 ) order by 1",
                params,
                |row| {
                    Ok(sqmeow_db::node::IndexNode {
                        name: row.get(0)?,
                        columns: list_names(&row.get::<_, String>(1)?),
                        unique: row.get(2)?,
                        primary: row.get(3)?,
                        ..Default::default()
                    })
                },
            )
        })
        .await
    }

    async fn relationships(
        &self,
        schema: &str,
        relation: &str,
    ) -> Result<Vec<sqmeow_db::node::RelationshipNode>> {
        let params = [schema, relation, schema, relation].map(str::to_owned);
        self.run_meta(move |connection| {
            // DuckDB only supports references within the source table's schema.
            rows(
                connection,
                "select constraint_name, schema_name, table_name,
                        to_json(constraint_column_names)::varchar, schema_name,
                        referenced_table, to_json(referenced_column_names)::varchar
                 from duckdb_constraints()
                 where database_name = current_database() and constraint_type = 'FOREIGN KEY'
                   and ((schema_name = ? and table_name = ?)
                     or (schema_name = ? and referenced_table = ?))
                 order by schema_name, table_name, constraint_index",
                params,
                |row| {
                    Ok(sqmeow_db::node::RelationshipNode {
                        name: row.get(0)?,
                        source_schema: row.get(1)?,
                        source_relation: row.get(2)?,
                        columns: list_names(&row.get::<_, String>(3)?),
                        target_schema: row.get(4)?,
                        target_relation: row.get(5)?,
                        referenced: list_names(&row.get::<_, String>(6)?),
                    })
                },
            )
        })
        .await
    }

    async fn details(&self, schema: &str, relation: &str) -> Result<sqmeow_db::node::Details> {
        let (schema, relation) = (schema.to_owned(), relation.to_owned());
        self.run_meta(move |connection| {
            let named = [schema.as_str(), relation.as_str()];
            let (comment, definition) = rows(
                connection,
                "select comment, sql from duckdb_tables()
                 where database_name = current_database() and schema_name = ? and table_name = ?
                 union all
                 select comment, sql from duckdb_views()
                 where database_name = current_database() and schema_name = ? and view_name = ?",
                [
                    schema.as_str(),
                    relation.as_str(),
                    schema.as_str(),
                    relation.as_str(),
                ],
                |row| {
                    Ok((
                        row.get::<_, Option<String>>(0)?,
                        row.get::<_, Option<String>>(1)?,
                    ))
                },
            )?
            .into_iter()
            .next()
            .unwrap_or_default();
            let column_comments = rows(
                connection,
                "select column_name, comment from duckdb_columns()
                 where database_name = current_database() and schema_name = ? and table_name = ?
                   and comment is not null
                 order by column_index",
                named,
                |row| Ok((row.get(0)?, row.get(1)?)),
            )?;
            let foreign_keys = rows(
                connection,
                "select constraint_name, to_json(constraint_column_names)::varchar,
                        referenced_table, to_json(referenced_column_names)::varchar
                 from duckdb_constraints()
                 where database_name = current_database() and schema_name = ? and table_name = ?
                   and constraint_type = 'FOREIGN KEY'
                 order by constraint_name",
                named,
                |row| {
                    Ok(sqmeow_db::node::ForeignKeyNode {
                        name: row.get(0)?,
                        columns: list_names(&row.get::<_, String>(1)?),
                        target: row.get(2)?,
                        // DuckDB keys reference a table of the same schema.
                        target_schema: schema.clone(),
                        target_relation: row.get(2)?,
                        referenced: list_names(&row.get::<_, String>(3)?),
                    })
                },
            )?;
            let checks = rows(
                connection,
                "select constraint_name, expression from duckdb_constraints()
                 where database_name = current_database() and schema_name = ? and table_name = ?
                   and constraint_type = 'CHECK'
                 order by constraint_name",
                named,
                |row| Ok((row.get(0)?, row.get(1)?)),
            )?;
            Ok(sqmeow_db::node::Details {
                properties: comment
                    .map(|comment| ("comment".to_owned(), comment))
                    .into_iter()
                    .collect(),
                column_comments,
                foreign_keys,
                checks,
                // DuckDB has no triggers.
                triggers: Vec::new(),
                definition,
            })
        })
        .await
    }

    async fn close(&self) {
        self.interrupt.interrupt();
    }
}

/// The file a `duckdb:` URL names, or `None` for an in-memory database.
fn database_path(url: &str) -> Option<String> {
    let rest = url.split_once(':').map_or("", |(_, rest)| rest);
    let rest = rest.strip_prefix("//").unwrap_or(rest);
    let path = rest.split_once('?').map_or(rest, |(path, _)| path);
    (!path.is_empty() && path != ":memory:").then(|| path.to_owned())
}

/// Run a metadata query and read each row with `read`.
fn rows<T, P: duckdb::Params>(
    connection: &Connection,
    sql: &str,
    params: P,
    read: impl FnMut(&Row<'_>) -> duckdb::Result<T>,
) -> Result<Vec<T>> {
    let mut statement = connection.prepare(sql).map_err(Error::driver)?;
    statement
        .query_map(params, read)
        .and_then(Iterator::collect)
        .map_err(Error::driver)
}

/// Run one statement and read up to `max_rows` of its rows, describing it through `origin`.
fn read(
    connection: &Connection,
    sql: &str,
    origin: &str,
    values: &[Value],
    max_rows: usize,
) -> Result<ResultSet> {
    let started = Instant::now();
    // Before the query, since another query on the connection would end its stream of rows.
    let described = describe(connection, origin);
    let mut statement = connection.prepare(sql).map_err(Error::driver)?;
    let mut rows = statement
        .query(duckdb::params_from_iter(values))
        .map_err(Error::driver)?;
    let mut columns = rows.as_ref().map(result_columns).unwrap_or_default();
    let source = described
        .filter(|described| described.origins.len() == columns.len())
        .and_then(|described| described.bind(&mut columns));
    let uuids: Vec<bool> = columns.iter().map(|c| c.type_name == "UUID").collect();
    let mut result = ResultSet::new(sql, columns);
    result.set_source(source);

    while let Some(row) = rows.next().map_err(Error::driver)? {
        if result.row_count() >= max_rows {
            result.mark_truncated();
            break;
        }
        let cells = uuids
            .iter()
            .enumerate()
            .map(|(index, &uuid)| match decode_cell(row, index) {
                Cell::Text(text) if uuid => Cell::Uuid(text),
                cell => cell,
            })
            .collect();
        result.push_row(cells);
    }

    result.set_elapsed(started.elapsed());
    Ok(result)
}

/// A table a `SELECT` reads, as the catalog describes it.
struct Catalog {
    table: TableName,
    /// Each column, with the key it is part of.
    columns: Vec<(String, Option<KeyKind>)>,
    /// The columns of each unique constraint or index.
    unique: Vec<Vec<String>>,
    /// Read more than once, as in a self-join. A column's source is ambiguous.
    repeated: bool,
}

/// Where the result columns of a `SELECT` came from, read with DuckDB's own parser, which is what
/// the database driver reports for the other dialects.
struct Described {
    tables: Vec<Catalog>,
    /// For each result column, the table it came from and its name there.
    origins: Vec<Option<(usize, String)>>,
}

impl Described {
    /// Mark the key columns and bind the result to its tables.
    fn bind(self, columns: &mut [Column]) -> Option<Source> {
        // Grouped, distinct and combined queries are never described.
        let mut binder = TableBinder::default().every_column(true);
        for (index, (column, origin)) in columns.iter_mut().zip(&self.origins).enumerate() {
            let Some((table, name)) = origin else {
                continue;
            };
            let catalog = &self.tables[*table];
            column.key = catalog
                .columns
                .iter()
                .find(|(known, _)| known == name)
                .and_then(|(_, kind)| *kind)
                .unwrap_or_default();
            binder.bind(index, catalog.table.clone(), name.clone());
        }
        binder.build(|table| {
            self.tables
                .iter()
                .find(|catalog| catalog.table == *table)
                .map_or_else(Vec::new, |catalog| {
                    let primary = catalog
                        .columns
                        .iter()
                        .filter(|(_, kind)| *kind == Some(KeyKind::Primary))
                        .map(|(name, _)| name.clone())
                        .collect();
                    std::iter::once(primary)
                        .chain(catalog.unique.iter().cloned())
                        .collect()
                })
        })
    }
}

/// Trace the result columns of a `SELECT` whose rows are table rows: from base tables and their
/// joins, without grouping, `DISTINCT`, set operations or common table expressions.
fn describe(connection: &Connection, sql: &str) -> Option<Described> {
    use serde_json::Value as Json;

    let tree: String = connection
        .query_row("select json_serialize_sql(?::varchar)", [sql], |row| {
            row.get(0)
        })
        .ok()?;
    let tree: Json = serde_json::from_str(&tree).ok()?;
    let [statement] = tree["statements"].as_array()?.as_slice() else {
        return None;
    };
    let node = &statement["node"];
    let empty = |value: &Json| value.as_array().is_some_and(Vec::is_empty);
    let plain = node["type"] == "SELECT_NODE"
        && empty(&node["group_expressions"])
        && node["having"].is_null()
        && node["modifiers"]
            .as_array()?
            .iter()
            .all(|modifier| modifier["type"] != "DISTINCT_MODIFIER");
    if !plain {
        return None;
    }

    // Each table in `FROM` as written, with the index of its catalog entry.
    let mut written = Vec::new();
    from_tables(&node["from_table"], &mut written)?;
    let ctes: Vec<&str> = node["cte_map"]["map"]
        .as_array()?
        .iter()
        .filter_map(|entry| entry["key"].as_str())
        .collect();
    let mut tables: Vec<Catalog> = Vec::new();
    let mut scopes: Vec<(&str, &str, usize)> = Vec::new();
    for (alias, database, schema, name) in written {
        // Rows from a common table expression are not table rows.
        if database.is_empty()
            && schema.is_empty()
            && ctes.iter().any(|cte| cte.eq_ignore_ascii_case(name))
        {
            return None;
        }
        // If `db.table` matches no schema, try `db` as an attached database.
        let catalog = table_catalog(connection, database, schema, name).or_else(|| {
            (database.is_empty() && !schema.is_empty())
                .then(|| table_catalog(connection, schema, "", name))
                .flatten()
        })?;
        let index = match tables.iter().position(|known| known.table == catalog.table) {
            Some(index) => {
                tables[index].repeated = true;
                index
            }
            None => {
                tables.push(catalog);
                tables.len() - 1
            }
        };
        scopes.push((alias, name, index));
    }

    let named = |relation: &str| -> Option<usize> {
        let mut matching = scopes.iter().filter(|(alias, name, _)| {
            relation.eq_ignore_ascii_case(alias) || relation.eq_ignore_ascii_case(name)
        });
        let (.., table) = matching.next()?;
        matching.next().is_none().then_some(*table)
    };
    let origin = |table: usize, column: &str| -> Option<(usize, String)> {
        let catalog = &tables[table];
        if catalog.repeated {
            return None;
        }
        catalog
            .columns
            .iter()
            .find(|(name, _)| name.eq_ignore_ascii_case(column))
            .map(|(name, _)| (table, name.clone()))
    };

    let mut origins = Vec::new();
    for item in node["select_list"].as_array()? {
        match item["class"].as_str()? {
            "STAR" => {
                let relation = item["relation_name"].as_str()?;
                let bare = item["columns"] == false
                    && item["expr"].is_null()
                    && empty(&item["qualified_exclude_list"]);
                if !bare {
                    return None;
                }
                // A replaced column is computed; a renamed one is still its table's column.
                let replaced: Vec<&str> = item["replace_list"]
                    .as_array()?
                    .iter()
                    .filter_map(|entry| entry["key"].as_str())
                    .collect();
                let excluded: Vec<&str> = item["exclude_list"]
                    .as_array()?
                    .iter()
                    .filter_map(Json::as_str)
                    .collect();
                let expanded: Vec<usize> = if relation.is_empty() {
                    scopes.iter().map(|(.., table)| *table).collect()
                } else {
                    vec![named(relation)?]
                };
                for table in expanded {
                    for (name, _) in &tables[table].columns {
                        if excluded.iter().any(|e| e.eq_ignore_ascii_case(name)) {
                            continue;
                        }
                        let computed = replaced.iter().any(|r| r.eq_ignore_ascii_case(name));
                        origins.push(if computed { None } else { origin(table, name) });
                    }
                }
            }
            "COLUMN_REF" => {
                let parts: Vec<&str> = item["column_names"]
                    .as_array()?
                    .iter()
                    .filter_map(Json::as_str)
                    .collect();
                origins.push(match parts.as_slice() {
                    [name] => {
                        // An unqualified column is only pinned down when one table has it.
                        let mut having = scopes
                            .iter()
                            .filter(|(.., table)| origin(*table, name).is_some());
                        match (having.next(), having.next()) {
                            (Some((.., table)), None) => origin(*table, name),
                            _ => None,
                        }
                    }
                    [relation, name] => named(relation).and_then(|table| origin(table, name)),
                    _ => None,
                });
            }
            _ => origins.push(None),
        }
    }
    Some(Described { tables, origins })
}

/// The base tables a `FROM` joins, as `(alias, database, schema, table)`, or `None` for any other
/// source.
fn from_tables<'a>(
    from: &'a serde_json::Value,
    found: &mut Vec<(&'a str, &'a str, &'a str, &'a str)>,
) -> Option<()> {
    match from["type"].as_str()? {
        "JOIN" => {
            from_tables(&from["left"], found)?;
            from_tables(&from["right"], found)
        }
        "BASE_TABLE" if from["at_clause"].is_null() => {
            found.push((
                from["alias"].as_str()?,
                from["catalog_name"].as_str()?,
                from["schema_name"].as_str()?,
                from["table_name"].as_str()?,
            ));
            Some(())
        }
        _ => None,
    }
}

/// A table's columns and keys, or `None` when the catalog has no such table. An empty database or
/// schema is the current one.
fn table_catalog(
    connection: &Connection,
    database: &str,
    schema: &str,
    table: &str,
) -> Option<Catalog> {
    let columns: Vec<(String, String, String, Option<KeyKind>)> = rows(
        connection,
        "select c.schema_name, c.table_name, c.column_name,
                case
                  when list_contains(p.constraint_column_names, c.column_name) then 'primary_key'
                  when exists (select 1 from duckdb_constraints() f
                               where f.table_oid = c.table_oid and f.constraint_type = 'FOREIGN KEY'
                                 and list_contains(f.constraint_column_names, c.column_name))
                    then 'foreign_key'
                  else ''
                end
         from duckdb_columns() c
         left join duckdb_constraints() p
           on p.table_oid = c.table_oid and p.constraint_type = 'PRIMARY KEY'
         where c.database_name = coalesce(nullif(?, ''), current_database())
           -- A view cannot be written to.
           and exists (select 1 from duckdb_tables() t where t.table_oid = c.table_oid)
           and lower(c.schema_name) = lower(coalesce(nullif(?, ''), current_schema()))
           and lower(c.table_name) = lower(?)
         order by c.column_index",
        [database, schema, table],
        |row| {
            let kind: String = row.get(3)?;
            Ok((
                row.get(0)?,
                row.get(1)?,
                row.get(2)?,
                KeyKind::from_name(&kind),
            ))
        },
    )
    .ok()?;

    let (schema, table, ..) = columns.first()?;
    let names: Vec<String> = columns.iter().map(|(.., name, _)| name.clone()).collect();
    // Another database's tables are named through it, which quoting keeps apart.
    let qualified = if database.is_empty() {
        schema.clone()
    } else {
        format!("{database}.{schema}")
    };
    Some(Catalog {
        table: TableName::new(Some(&qualified), table),
        unique: unique_keys(connection, database, schema, table, &names),
        columns: columns
            .iter()
            .map(|(.., name, kind)| (name.clone(), *kind))
            .collect(),
        repeated: false,
    })
}

/// The columns of each unique constraint and unique index on a table.
fn unique_keys(
    connection: &Connection,
    database: &str,
    schema: &str,
    table: &str,
    names: &[String],
) -> Vec<Vec<String>> {
    let lists = rows(
        connection,
        "select to_json(constraint_column_names)::varchar from duckdb_constraints()
         where constraint_type = 'UNIQUE'
           and database_name = coalesce(nullif(?, ''), current_database())
           and schema_name = ? and table_name = ?
         union all
         select expressions from duckdb_indexes()
         where is_unique and not is_primary
           and database_name = coalesce(nullif(?, ''), current_database())
           and schema_name = ? and table_name = ?",
        [database, schema, table, database, schema, table],
        |row| row.get::<_, String>(0),
    )
    .unwrap_or_default();

    lists
        .iter()
        .filter_map(|list| {
            // An index on an expression names no column.
            list_names(list)
                .iter()
                .map(|part| {
                    names
                        .iter()
                        .find(|name| name.eq_ignore_ascii_case(part))
                        .cloned()
                })
                .collect::<Option<Vec<_>>>()
        })
        .collect()
}

/// The names in a constraint's JSON list, or in an index's expressions written as `[a, b]`.
fn list_names(list: &str) -> Vec<String> {
    serde_json::from_str(list).unwrap_or_else(|_| {
        list.trim_matches(['[', ']'])
            .split(", ")
            .map(|part| part.trim_matches(['\'', '"']).to_owned())
            .collect()
    })
}

fn result_columns(statement: &Statement<'_>) -> Vec<Column> {
    (0..statement.column_count())
        .map(|index| {
            let name = statement.column_name(index).cloned().unwrap_or_default();
            let logical_type = statement.column_logical_type(index);
            let type_name = if logical_type
                .get_alias()
                .is_some_and(|alias| alias.eq_ignore_ascii_case("JSON"))
            {
                "JSON".to_owned()
            } else {
                logical_type.try_id().map_or_else(
                    |_| "UNKNOWN".to_owned(),
                    |id| format!("{id:?}").to_ascii_uppercase(),
                )
            };
            Column::new(name, type_name)
        })
        .collect()
}

fn decode_cell(row: &Row<'_>, index: usize) -> Cell {
    let Ok(value) = row.get_ref(index) else {
        return Cell::Null;
    };
    let temporal = |text: std::result::Result<String, duckdb::Error>, wrap: fn(String) -> Cell| {
        text.map_or_else(|error| unsupported(value, error), wrap)
    };

    match value {
        ValueRef::Null => Cell::Null,
        ValueRef::Boolean(v) => Cell::Bool(v),
        ValueRef::TinyInt(v) => Cell::Int(v.into()),
        ValueRef::SmallInt(v) => Cell::Int(v.into()),
        ValueRef::Int(v) => Cell::Int(v.into()),
        ValueRef::BigInt(v) => Cell::Int(v),
        ValueRef::UTinyInt(v) => Cell::Int(v.into()),
        ValueRef::USmallInt(v) => Cell::Int(v.into()),
        ValueRef::UInt(v) => Cell::Int(v.into()),
        ValueRef::UBigInt(v) => {
            i64::try_from(v).map_or_else(|_| Cell::Decimal(v.to_string()), Cell::Int)
        }
        ValueRef::HugeInt(v) => Cell::Decimal(v.to_string()),
        ValueRef::UHugeInt(v) => Cell::Decimal(v.to_string()),
        ValueRef::Float(v) => Cell::Float(v.into()),
        ValueRef::Double(v) => Cell::Float(v),
        ValueRef::Decimal(v) => Cell::Decimal(v.to_string()),
        ValueRef::Text(_) | ValueRef::Enum(..) => value.as_str().map_or_else(
            |error| unsupported(value, error),
            |text| Cell::Text(text.to_owned()),
        ),
        ValueRef::Blob(bytes) | ValueRef::Geometry(bytes) => Cell::bytes(bytes),
        ValueRef::Date32(_) => temporal(
            row.get::<_, NaiveDate>(index).map(|v| v.to_string()),
            Cell::Date,
        ),
        ValueRef::Timestamp(..) => temporal(
            row.get::<_, NaiveDateTime>(index).map(|v| v.to_string()),
            Cell::Timestamp,
        ),
        ValueRef::Time64(..) => temporal(
            row.get::<_, NaiveTime>(index).map(|v| v.to_string()),
            Cell::Time,
        ),
        ValueRef::Interval {
            months,
            days,
            nanos,
        } => Cell::Text(format!("{months} months {days} days {nanos} ns")),
        _ => Cell::Json(json(value.to_owned()).to_string()),
    }
}

fn unsupported(value: ValueRef<'_>, error: impl std::fmt::Display) -> Cell {
    Cell::Unsupported {
        type_name: format!("{:?}", value.data_type()),
        raw: error.to_string(),
    }
}

/// A list, struct, map or union as JSON.
fn json(value: Value) -> serde_json::Value {
    use serde_json::Value as Json;

    match value {
        Value::Null => Json::Null,
        Value::Boolean(v) => v.into(),
        Value::TinyInt(v) => v.into(),
        Value::SmallInt(v) => v.into(),
        Value::Int(v) => v.into(),
        Value::BigInt(v) => v.into(),
        Value::UTinyInt(v) => v.into(),
        Value::USmallInt(v) => v.into(),
        Value::UInt(v) => v.into(),
        Value::UBigInt(v) => v.into(),
        Value::Float(v) => f64::from(v).into(),
        Value::Double(v) => v.into(),
        Value::HugeInt(v) => v.to_string().into(),
        Value::UHugeInt(v) => v.to_string().into(),
        Value::Decimal(v) => v.to_string().into(),
        Value::Text(v) | Value::Enum(v) => v.into(),
        Value::List(items) | Value::Array(items) => items.into_iter().map(json).collect(),
        Value::Struct(fields) => fields
            .iter()
            .map(|(name, v)| (name.clone(), json(v.clone())))
            .collect(),
        Value::Map(entries) => entries
            .iter()
            .map(|(key, v)| {
                let key = match json(key.clone()) {
                    Json::String(text) => text,
                    other => other.to_string(),
                };
                (key, json(v.clone()))
            })
            .collect(),
        Value::Union(v) => json(*v),
        other => format!("{other:?}").into(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test(flavor = "current_thread")]
    async fn completed_writes_keep_their_actual_outcome_after_late_cancel() {
        let adapter = DuckDbAdapter::connect("duckdb::memory:", false)
            .await
            .unwrap();
        adapter
            .execute("SET threads=1", usize::MAX, CancellationToken::new())
            .await
            .unwrap();
        adapter
            .execute(
                "CREATE TABLE writes(id INTEGER)",
                usize::MAX,
                CancellationToken::new(),
            )
            .await
            .unwrap();
        for committing in [false, true] {
            adapter
                .cancellable(&CancellationToken::new(), move |connection, request| {
                    if committing {
                        let transaction =
                            connection.unchecked_transaction().map_err(Error::driver)?;
                        let _cleanup = CleanupFence(request);
                        transaction
                            .execute("INSERT INTO writes VALUES (1)", [])
                            .map_err(Error::driver)?;
                        request.commit()?;
                        request.cancel.cancel();
                        transaction.commit().map_err(Error::driver)?;
                    } else {
                        connection
                            .execute("INSERT INTO writes VALUES (1)", [])
                            .map_err(Error::driver)?;
                        request.cancel.cancel();
                    }
                    Ok(())
                })
                .await
                .unwrap();
        }
        let rows = adapter
            .execute(
                "SELECT COUNT(*) FROM writes",
                usize::MAX,
                CancellationToken::new(),
            )
            .await
            .unwrap();
        assert_eq!(rows.cell(0, 0).as_deref(), Some(&Cell::Int(2)));
    }

    #[test]
    fn reads_the_file_from_each_url_spelling() {
        assert_eq!(database_path("duckdb:app.db").as_deref(), Some("app.db"));
        assert_eq!(database_path("duckdb://app.db").as_deref(), Some("app.db"));
        assert_eq!(
            database_path("duckdb:///var/app.db").as_deref(),
            Some("/var/app.db")
        );
        assert_eq!(
            database_path("duckdb:app.db?x=1").as_deref(),
            Some("app.db")
        );
        assert_eq!(database_path("duckdb::memory:"), None);
        assert_eq!(database_path("duckdb:"), None);
    }
}
