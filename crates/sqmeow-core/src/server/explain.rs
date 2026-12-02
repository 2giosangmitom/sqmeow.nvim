//! Explain one native statement without publishing or retaining a query result.

use std::sync::Arc;

use rmpv::Value;
use sqmeow_db::{adapter::Dialect, error::Error, guard, sql};

use super::{
    Core, Started,
    args::Args,
    calls::{Deadline, chosen},
    payload::map,
};

impl Core {
    pub(super) fn explain(self: Arc<Self>, args: &Args) -> Started {
        let conn_id = args.conn_id("conn_id")?;
        let connection = self.connection(conn_id)?;
        let dialect = connection.backend.dialect();
        let source = args.string("sql")?;
        let statements = chosen(dialect, &source, args.opt_usize("line"))?;
        let [statement] = statements.as_slice() else {
            return Err("explain supports one statement at a time".into());
        };
        let target = match dialect {
            Dialect::Redis | Dialect::MongoDb | Dialect::SurrealDb | Dialect::Scylla => {
                statement.sql.as_str()
            }
            _ => sql::explain_target(dialect, &statement.sql)?,
        };
        let analyze = args.opt_bool("analyze").unwrap_or(false);
        if analyze && connection.read_only {
            // An adapter without server-side enforcement cannot prove that a
            // measured query will not write, even when it looks like a SELECT.
            if connection.backend.read_only_unenforced() || dialect == Dialect::DuckDb {
                return Err(
                    "executing a plan needs a server-enforced read-only session on this connection"
                        .into(),
                );
            }
            if guard::writes(dialect, target) {
                return Err(format!(
                    "`{}` is read-only, so it runs only statements that read",
                    connection.name
                ));
            }
        }
        let target = target.to_owned();
        let call_id = self.session.next_call_id();
        // Register before acknowledgment so immediate cancellation also works.
        let running = self.session.begin_call(call_id);
        Ok((
            Value::from(call_id),
            Box::pin(async move {
                let timeout = self.session.options().timeout_ms;
                let deadline = Deadline::start(running.token(), timeout);
                let outcome = connection
                    .backend
                    .explain(&target, analyze, running.token())
                    .await;
                drop(running);
                let mut payload = vec![
                    ("call_id", Value::from(call_id)),
                    ("conn_id", Value::from(conn_id)),
                ];
                match outcome {
                    Ok(plan) => payload.extend([
                        ("engine", Value::from(plan.engine)),
                        ("format", Value::from(plan.format)),
                        ("raw", Value::from(plan.raw)),
                        ("sql", Value::from(target)),
                        ("analyze", Value::from(analyze)),
                    ]),
                    Err(Error::Cancelled) if !deadline.passed() => {
                        payload.push(("cancelled", Value::from(true)));
                    }
                    Err(Error::Cancelled) => payload.push((
                        "error",
                        Value::from(format!("the plan ran past the {timeout} ms timeout")),
                    )),
                    Err(error) => {
                        if error.is_connection_lost() {
                            payload.push(("lost", Value::from(true)));
                        }
                        payload.push(("error", Value::from(error.to_string())));
                    }
                }
                self.emit("explain:done", map(payload));
            }),
        ))
    }
}
