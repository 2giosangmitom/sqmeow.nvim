//! SQLite connections live exclusively on dedicated native worker threads.

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, Ordering};

use sqmeow_db::adapter::{Adapter, Dialect};
use sqmeow_db::error::{Error, Result};
use sqmeow_db::node::*;
use sqmeow_db::result::ResultSet;
use sqmeow_db::sql::parameters::Value;
use sqmeow_db::types::ForeignKey;
use tokio_util::sync::CancellationToken;

mod worker;
use worker::{Options, OwnedRow, Worker};

#[derive(Debug)]
pub struct SqliteAdapter {
    execution: Worker,
    metadata: Option<Worker>,
    // Conservatively preserve session visibility after ATTACH, temporary DDL or BEGIN.
    session_metadata: AtomicBool,
}

impl SqliteAdapter {
    pub async fn connect(url: &str, read_only: bool) -> Result<Self> {
        let options = Options::parse(url, read_only)?;
        let execution = Worker::open(options.clone()).await?;
        let metadata = if options.memory {
            None
        } else {
            Some(Worker::open(options).await?)
        };
        Ok(Self {
            execution,
            metadata,
            session_metadata: AtomicBool::new(false),
        })
    }

    fn meta(&self) -> &Worker {
        if self.session_metadata.load(Ordering::Acquire) {
            &self.execution
        } else {
            self.metadata.as_ref().unwrap_or(&self.execution)
        }
    }

    fn note_session(&self, sql: &str) {
        if sqmeow_db::sql::split(sql, Dialect::Sqlite)
            .iter()
            .any(|statement| {
                matches!(
                    sqmeow_db::sql::first_word(&statement.sql).as_str(),
                    "begin" | "savepoint" | "attach" | "detach"
                )
            })
            || sql.to_ascii_lowercase().contains("temp")
        {
            self.session_metadata.store(true, Ordering::Release);
        }
    }

    async fn fetch(&self, sql: impl Into<String>) -> Result<Vec<OwnedRow>> {
        self.meta().fetch(sql.into(), Vec::new()).await
    }

    /// A table's primary key columns in key order: what `REFERENCES parent` without
    /// columns points at.
    async fn primary_key(&self, schema: &str, table: &str) -> Result<Vec<String>> {
        let mut rows = self
            .fetch(format!(
                "pragma {}.table_info({})",
                self.quote_ident(schema),
                self.quote_ident(table)
            ))
            .await?;
        rows.retain(|r| r.int("pk") > 0);
        rows.sort_by_key(|r| r.int("pk"));
        rows.iter().map(|r| r.required("name")).collect()
    }

    /// The declared spelling of a table a foreign key names in any letter case.
    async fn declared_table(&self, schema: &str, table: &str) -> Result<String> {
        Ok(self
            .fetch(format!(
                "select name from {}.sqlite_master where type = 'table'",
                self.quote_ident(schema)
            ))
            .await?
            .iter()
            .filter_map(|r| r.text("name"))
            .find(|name| name.eq_ignore_ascii_case(table))
            .unwrap_or_else(|| table.to_owned()))
    }

    async fn run(
        &self,
        sql: &str,
        origin: &str,
        values: &[Value],
        max_rows: usize,
        cancel: CancellationToken,
    ) -> Result<ResultSet> {
        self.note_session(sql);
        self.execution
            .run(
                sql.to_owned(),
                origin.to_owned(),
                values.to_vec(),
                max_rows,
                cancel,
            )
            .await
    }
}

#[async_trait::async_trait]
impl Adapter for SqliteAdapter {
    fn dialect(&self) -> Dialect {
        Dialect::Sqlite
    }

    async fn explain(
        &self,
        statement: &str,
        analyze: bool,
        cancel: CancellationToken,
    ) -> Result<sqmeow_db::adapter::ExplainPlan> {
        use crate::explain::{PLAN_ROWS, QUERIES_AND_DML, estimated_only, query_body};
        estimated_only(analyze, "SQLite")?;
        query_body(statement, QUERIES_AND_DML)?;
        let result = self
            .execute(
                &format!("EXPLAIN QUERY PLAN {statement}"),
                PLAN_ROWS,
                cancel,
            )
            .await?;
        if result.is_truncated() {
            return Err(Error::driver(format!("the plan exceeds {PLAN_ROWS} rows")));
        }
        let rows = (0..result.row_count())
            .map(|row| {
                let id = result.cell(row, 0)?.text("").parse::<i64>().ok()?;
                let parent = result.cell(row, 1)?.text("").parse::<i64>().ok()?;
                let detail = result.cell(row, 3)?.text("").into_owned();
                Some(serde_json::json!({ "id": id, "parent": parent, "detail": detail }))
            })
            .collect::<Option<Vec<_>>>()
            .ok_or_else(|| Error::driver("SQLite returned an invalid plan row"))?;
        Ok(sqmeow_db::adapter::ExplainPlan {
            engine: "SQLite",
            format: "sqlite",
            raw: serde_json::to_string_pretty(&rows).map_err(Error::driver)?,
        })
    }

    async fn execute(
        &self,
        statement: &str,
        max_rows: usize,
        cancel: CancellationToken,
    ) -> Result<ResultSet> {
        self.run(statement, statement, &[], max_rows, cancel).await
    }

    async fn execute_bound(
        &self,
        statement: &str,
        values: &[Value],
        max_rows: usize,
        cancel: CancellationToken,
    ) -> Result<ResultSet> {
        self.run(statement, statement, values, max_rows, cancel)
            .await
    }

    async fn execute_wrapped(
        &self,
        statement: &str,
        origin: &str,
        max_rows: usize,
        cancel: CancellationToken,
    ) -> Result<ResultSet> {
        self.run(statement, origin, &[], max_rows, cancel).await
    }

    async fn apply(
        &self,
        statements: &[String],
        cancel: CancellationToken,
    ) -> Result<Vec<ResultSet>> {
        for sql in statements {
            self.note_session(sql);
        }
        self.execution.apply(statements.to_vec(), cancel).await
    }

    async fn schemas(&self) -> Result<Vec<SchemaNode>> {
        Ok(self
            .execution
            .fetch("pragma database_list".into(), vec![])
            .await?
            .iter()
            .filter_map(|row| row.text("name"))
            .map(|name| SchemaNode {
                is_default: name == "main",
                name,
            })
            .collect())
    }

    async fn relations(&self, schema: &str) -> Result<Vec<RelationNode>> {
        let sql = format!(
            "select name, type from {}.sqlite_master where type in ('table', 'view') and name not like 'sqlite_%' order by name",
            self.quote_ident(schema)
        );
        let worker = if schema.eq_ignore_ascii_case("temp") {
            &self.execution
        } else {
            self.meta()
        };
        Ok(worker
            .fetch(sql, vec![])
            .await?
            .iter()
            .filter_map(|row| {
                Some(RelationNode {
                    name: row.text("name")?,
                    kind: match row.text("type")?.as_str() {
                        "view" => RelationKind::View,
                        "table" => RelationKind::Table,
                        _ => RelationKind::Other,
                    },
                })
            })
            .collect())
    }

    async fn routines(&self, _schema: &str) -> Result<Vec<RoutineNode>> {
        Ok(Vec::new())
    }

    async fn columns(&self, schema: &str, relation: &str) -> Result<Vec<ColumnNode>> {
        let rows = self
            .execution
            .fetch(
                format!(
                    "pragma {}.table_info({})",
                    self.quote_ident(schema),
                    self.quote_ident(relation)
                ),
                vec![],
            )
            .await?;
        let keys = self
            .execution
            .fetch(
                format!(
                    "pragma {}.foreign_key_list({})",
                    self.quote_ident(schema),
                    self.quote_ident(relation)
                ),
                vec![],
            )
            .await
            .unwrap_or_default();
        let mut references: HashMap<String, ForeignKey> = HashMap::new();
        for row in &keys {
            let (Some(from), Some(table)) = (row.text("from"), row.text("table")) else {
                continue;
            };
            // `REFERENCES parent` without columns points at the parent's primary key, by
            // position; a rowid table's key is its rowid.
            let column = match row.text("to") {
                Some(column) => column,
                None => self
                    .primary_key(schema, &table)
                    .await
                    .unwrap_or_default()
                    .into_iter()
                    .nth(usize::try_from(row.int("seq")).unwrap_or(0))
                    .unwrap_or_else(|| "rowid".into()),
            };
            references.insert(from, ForeignKey { table, column });
        }
        Ok(rows
            .iter()
            .filter_map(|row| {
                let name = row.text("name")?;
                Some(ColumnNode {
                    foreign_key: references.get(&name).cloned(),
                    name,
                    type_name: match row.text("type")? {
                        t if t.is_empty() => "any".into(),
                        t => t,
                    },
                    nullable: row.int("notnull") == 0,
                    primary_key: row.int("pk") > 0,
                    generated: false,
                    default: row.text("dflt_value"),
                })
            })
            .collect())
    }

    async fn indexes(&self, schema: &str, relation: &str) -> Result<Vec<IndexNode>> {
        let rows = self
            .fetch(format!(
                "pragma {}.index_list({})",
                self.quote_ident(schema),
                self.quote_ident(relation)
            ))
            .await?;
        let mut indexes = Vec::new();
        for row in rows {
            let name = row.required("name")?;
            let mut keys = self
                .fetch(format!(
                    "pragma {}.index_xinfo({})",
                    self.quote_ident(schema),
                    self.quote_ident(&name)
                ))
                .await?;
            // `index_xinfo` also lists the rowid and other auxiliary columns after the key.
            keys.retain(|r| r.int("key") == 1);
            keys.sort_by_key(|r| r.int("seqno"));
            indexes.push(IndexNode {
                name,
                columns: keys
                    .iter()
                    .map(|r| r.text("name").unwrap_or_else(|| "(expression)".into()))
                    .collect(),
                unique: row.int("unique") == 1,
                primary: row.text("origin").is_some_and(|v| v == "pk"),
                partial: row.int("partial") == 1,
                collations: keys
                    .iter()
                    // Collation names are case-insensitive; SQLite reports them as written.
                    .map(|r| {
                        r.text("coll")
                            .map_or_else(|| "BINARY".into(), |c| c.to_ascii_uppercase())
                    })
                    .collect(),
            });
        }
        indexes.sort_by(|a, b| a.name.cmp(&b.name));
        Ok(indexes)
    }

    async fn relationships(&self, schema: &str, relation: &str) -> Result<Vec<RelationshipNode>> {
        let schemas = self.schemas().await?;
        let schema = schemas
            .into_iter()
            .find(|s| s.name.eq_ignore_ascii_case(schema))
            .ok_or_else(|| Error::driver(format!("unknown SQLite database: {schema}")))?
            .name;
        let tables: Vec<String> = self
            .fetch(format!(
                "select name from {}.sqlite_master where type = 'table' order by name",
                self.quote_ident(&schema)
            ))
            .await?
            .iter()
            .map(|r| r.required("name"))
            .collect::<Result<_>>()?;
        let mut nodes = Vec::new();
        for table in &tables {
            let mut rows = self
                .fetch(format!(
                    "pragma {}.foreign_key_list({})",
                    self.quote_ident(&schema),
                    self.quote_ident(table)
                ))
                .await?;
            rows.sort_by_key(|r| (r.int("id"), r.int("seq")));
            let mut keys: Vec<(i64, RelationshipNode)> = Vec::new();
            for row in rows {
                let id = row.int("id");
                let target = row.required("table")?;
                let target = tables
                    .iter()
                    .find(|t| t.eq_ignore_ascii_case(&target))
                    .cloned()
                    .unwrap_or(target);
                if !table.eq_ignore_ascii_case(relation) && !target.eq_ignore_ascii_case(relation) {
                    continue;
                }
                if keys.last().is_none_or(|(known, _)| *known != id) {
                    keys.push((
                        id,
                        RelationshipNode {
                            name: format!("fk_{id}"),
                            source_schema: schema.clone(),
                            source_relation: table.clone(),
                            columns: vec![],
                            target_schema: schema.clone(),
                            target_relation: target,
                            referenced: vec![],
                        },
                    ));
                }
                let key = &mut keys.last_mut().expect("inserted above").1;
                key.columns.push(row.required("from")?);
                if let Some(column) = row.text("to") {
                    key.referenced.push(column);
                }
            }
            for (_, mut key) in keys {
                if key.referenced.is_empty() {
                    let mut primary = self
                        .fetch(format!(
                            "pragma {}.table_info({})",
                            self.quote_ident(&schema),
                            self.quote_ident(&key.target_relation)
                        ))
                        .await?;
                    primary.retain(|r| r.int("pk") > 0);
                    primary.sort_by_key(|r| r.int("pk"));
                    key.referenced = primary
                        .iter()
                        .map(|r| r.required("name"))
                        .collect::<Result<_>>()?;
                }
                if key.columns.len() != key.referenced.len() {
                    return Err(Error::driver(format!(
                        "cannot resolve referenced columns for {} on {}",
                        key.name, key.source_relation
                    )));
                }
                nodes.push(key);
            }
        }
        Ok(nodes)
    }

    async fn details(&self, schema: &str, relation: &str) -> Result<Details> {
        let master = format!("{}.sqlite_master", self.quote_ident(schema));
        let values = vec![Value::Text(relation.into())];
        let definition = self
            .meta()
            .fetch(
                format!("select sql from {master} where name = ? and type in ('table', 'view')"),
                values.clone(),
            )
            .await?
            .first()
            .and_then(|r| r.text("sql"));
        let triggers = self.meta().fetch(format!("select name, sql from {master} where type = 'trigger' and tbl_name = ? order by name"), values).await?.iter().map(|r| Ok((r.required("name")?, r.text("sql").as_deref().map(trigger_event).unwrap_or_default()))).collect::<Result<_>>()?;
        let mut rows = self
            .fetch(format!(
                "pragma {}.foreign_key_list({})",
                self.quote_ident(schema),
                self.quote_ident(relation)
            ))
            .await?;
        rows.sort_by_key(|r| (r.int("id"), r.int("seq")));
        let mut keys: Vec<(i64, ForeignKeyNode)> = Vec::new();
        for row in rows {
            let id = row.int("id");
            if keys.last().is_none_or(|(known, _)| *known != id) {
                keys.push((
                    id,
                    ForeignKeyNode {
                        target: row.required("table")?,
                        ..ForeignKeyNode::default()
                    },
                ));
            }
            let key = &mut keys.last_mut().expect("inserted above").1;
            key.columns.push(row.required("from")?);
            key.referenced.extend(row.text("to"));
        }
        for (_, key) in &mut keys {
            key.target_schema = schema.to_owned();
            key.target_relation = self.declared_table(schema, &key.target).await?;
            // `REFERENCES parent` without columns points at the parent's primary key.
            if key.referenced.is_empty() {
                key.referenced = self.primary_key(schema, &key.target_relation).await?;
            }
        }
        Ok(Details {
            definition,
            triggers,
            foreign_keys: keys.into_iter().map(|(_, k)| k).collect(),
            ..Details::default()
        })
    }

    async fn close(&self) {
        if let Some(meta) = &self.metadata {
            meta.close().await;
        }
        self.execution.close().await;
    }
}

fn trigger_event(sql: &str) -> String {
    let lower = sql.to_ascii_lowercase();
    ["before", "after", "instead of"]
        .iter()
        .find_map(|timing| {
            let at = lower.find(&format!(" {timing} "))? + 1;
            let end = lower[at..].find(" on ")?;
            Some(
                sql[at..at + end]
                    .split_whitespace()
                    .collect::<Vec<_>>()
                    .join(" ")
                    .to_uppercase(),
            )
        })
        .unwrap_or_default()
}

#[cfg(test)]
mod tests;
