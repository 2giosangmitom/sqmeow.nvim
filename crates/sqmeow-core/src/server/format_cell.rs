//! Format one retained cell with the server that supplied it.

use std::sync::Arc;

use rmpv::Value;
use sqmeow_db::adapter::Dialect;
use sqmeow_db::sql::parameters;
use tokio_util::sync::CancellationToken;

use super::args::Args;
use super::calls::Deadline;
use super::payload::map;
use super::{Core, Started};

/// The first column is the indented value. A second column, when available,
/// supplies the compact serialization. Every statement binds one text value.
fn statement(dialect: Dialect, kind: &str) -> Option<&'static str> {
    match (dialect, kind) {
        (Dialect::Postgres, "json") => Some("SELECT pg_catalog.jsonb_pretty($1::text::jsonb)"),
        (Dialect::Postgres, "xml") => {
            Some("SELECT XMLSERIALIZE(CONTENT $1::text::xml AS text INDENT)")
        }
        (Dialect::MySql, "json") => Some("SELECT JSON_PRETTY(?)"),
        (Dialect::Sqlite, "json") => Some("SELECT json_pretty(?1, '  '), json(?1)"),
        (Dialect::DuckDb, "json") => {
            Some("SELECT json_pretty($1::JSON)::VARCHAR, json($1::JSON)::VARCHAR")
        }
        (Dialect::Oracle, "json") => Some(
            "SELECT JSON_SERIALIZE(:1 RETURNING CLOB PRETTY), JSON_SERIALIZE(:1 RETURNING CLOB) FROM DUAL",
        ),
        (Dialect::Oracle, "xml") => Some(
            "SELECT XMLSERIALIZE(CONTENT doc AS CLOB INDENT), XMLSERIALIZE(CONTENT doc AS CLOB NO INDENT) \
             FROM (SELECT SYS.XMLTYPE(:1) AS doc FROM DUAL)",
        ),
        (Dialect::ClickHouse, "json") => Some("SELECT prettyPrintJSON({sqmeow_p1:String}, 2)"),
        _ => None,
    }
}

impl Core {
    pub(super) fn format_cell(self: Arc<Self>, args: &Args) -> Started {
        let call_id = args.call_id()?;
        let request_id = args.integer("request_id")?;
        let kind = args.string("kind")?;
        if !matches!(kind.as_str(), "json" | "xml") {
            return Err("expected a JSON or XML cell".into());
        }
        // Use the exact value the editor opened, even if the displayed result
        // changes while this request is in flight.
        let value = parameters::Value::Text(args.string("value")?);
        let connection = self
            .session
            .with_call(call_id, |call| call.conn_id)
            .and_then(|id| self.session.connection(id));
        let timeout = self.session.options().timeout_ms;

        let work = async move {
            let mut reply = vec![("request_id", Value::from(request_id))];
            if let Some(connection) = connection
                && let Some(sql) = statement(connection.backend.dialect(), &kind)
            {
                let cancel = CancellationToken::new();
                let _deadline = Deadline::start(cancel.clone(), timeout);
                let result = connection
                    .backend
                    .execute_bound(sql, &[value], 1, cancel)
                    .await;
                match result {
                    Ok(result) => {
                        for (index, field) in ["formatted", "compact"].into_iter().enumerate() {
                            if let Some(cell) = result.cell(0, index)
                                && !cell.is_null()
                            {
                                reply.push((field, Value::from(cell.text("").into_owned())));
                            }
                        }
                    }
                    Err(_) => reply.push((
                        "error",
                        Value::from("the database could not format this value"),
                    )),
                }
            }
            self.emit("cell:formatted", map(reply));
        };
        Ok((Value::from(true), Box::pin(work)))
    }
}
