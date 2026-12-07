//! Routes RPC methods to their handlers.
//!
//! [`Args`] decodes the request's named arguments. Short operations reply
//! immediately. Long operations register the work and queue the acceptance
//! reply before starting it, so Lua records the id before [`Nvim`] sends
//! completion events. Protocol failures return RPC errors. Failures after
//! acceptance are events.
//!
//! `result_view` filters, sorts, or aggregates retained rows without rerunning
//! the query and emits `call:view` for the same id. An explicit refresh emits
//! `call:state` for a new id. `rows` returns original retained-row `indices`.
//! `result_capabilities` reports support for live refresh and filtering.

pub mod archive;
pub mod args;
pub mod calls;
pub mod connections;
pub mod edits;
mod explain;
pub mod exports;
mod format_cell;
pub mod nvim;
pub mod params;
pub mod payload;
pub mod project;
pub mod relationships;
mod routines;
pub mod schema;
pub mod session;
pub mod summary;
pub mod template;
pub mod tunnel;

use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;

use crate::rpc::handler::{Handler, Reply};
use crate::server::nvim::Nvim;
use rmpv::Value;
use tokio::sync::Notify;

use crate::server::args::Args;
use crate::server::payload::{map, strings};
use crate::server::session::{OptionsPatch, Session};

/// Work a method leaves running after it has answered.
type Work = Pin<Box<dyn Future<Output = ()> + Send>>;

/// A method that answers at once and keeps working: its answer and the work, or why it refused.
type Started = Result<(Value, Work), String>;

/// RPC endpoint and database session for one editor process.
///
/// Shared by request tasks through `Arc`. It does not own editor buffers; all UI
/// updates are notifications sent to `nvim`. A new engine creates a fresh session
/// and fresh call ids, so ids from an earlier process must not be reused.
pub struct Core {
    nvim: Nvim,
    session: Session,
    shutdown: Arc<Notify>,
}

impl Core {
    pub fn new(nvim: Nvim) -> Self {
        Self {
            nvim,
            session: Session::default(),
            shutdown: Arc::new(Notify::new()),
        }
    }

    /// Resolves once a `shutdown` call has been handled.
    pub fn shutdown_signal(&self) -> Arc<Notify> {
        Arc::clone(&self.shutdown)
    }

    /// Report what this binary is and what it can do.
    fn handshake(&self, args: &Args) -> Result<Value, String> {
        let plugin_version = args.opt_string("plugin_version").unwrap_or_default();
        tracing::info!(%plugin_version, "handshake");

        Ok(map(vec![
            ("core_version", Value::from(env!("CARGO_PKG_VERSION"))),
            ("pid", Value::from(std::process::id())),
            ("adapters", strings(sqmeow_adapters::supported())),
            // Protocol behaviors a client may rely on. `request_id`: `introspect` and
            // `structure` echo the caller's request id in their completion events.
            (
                "features",
                strings(["request_id", "explain", "format_cell"]),
            ),
        ]))
    }

    /// Mirror the plugin's configuration into the engine.
    fn configure(&self, args: &Args) -> Result<Value, String> {
        let options = self.session.configure(OptionsPatch {
            max_rows: args.opt_usize("max_rows"),
            history_size: args.opt_usize("history_size"),
            timeout_ms: args.opt_usize("timeout_ms").map(|ms| ms as u64),
        });

        // Return the effective values after clamping.
        Ok(map(vec![
            ("max_rows", Value::from(options.max_rows as u64)),
            ("history_size", Value::from(options.history_size as u64)),
            ("timeout_ms", Value::from(options.timeout_ms)),
        ]))
    }

    /// Answer a short request without scheduling a separate completion task.
    ///
    /// Includes local parsing and result inspection as well as session access.
    /// Unknown method names return an RPC error.
    fn answer(&self, method: &str, args: &Args) -> Result<Value, String> {
        match method {
            "handshake" => self.handshake(args),
            "ping" => Ok(Value::from("pong")),
            "configure" => self.configure(args),
            "project_connections" => project::parse(&args.string("contents")?),
            "cancel" => self.cancel(args),
            "row" => self.row(args),
            "rows" => self.rows(args),
            "result_capabilities" => self.result_capabilities(args),
            "result_view_route" => self.result_view_route(args),
            "condition" => self.condition(args),
            "key_conditions" => self.key_conditions(args),
            "inspect" => self.inspect(args),
            "query_parameters" => self.query_parameters(args),
            "plan" => self.plan(args),
            "export_preview" => self.export_preview(args),
            "connections" => Ok(Value::Array(self.session.describe_connections())),
            "shutdown" => {
                self.shutdown.notify_waiters();
                Ok(Value::Nil)
            }
            other => Err(format!("unknown method `{other}`")),
        }
    }

    /// Send an event to the editor.
    fn emit(&self, event: &str, payload: Value) {
        let lost = connections::lost_connection(event, &payload);
        if let Err(error) = self.nvim.emit(event, payload) {
            tracing::warn!(%error, event, "could not send an event");
        }
        // Close a connection whose server is gone, after the event that found out.
        if let Some((id, error)) = lost {
            self.drop_lost(id, error);
        }
    }
}

impl Handler for Core {
    fn on_request(self: Arc<Self>, method: String, params: Vec<Value>, reply: Reply) {
        let args = match Args::from_params(&params) {
            Ok(args) => args,
            Err(error) => return reply.err(format!("{method}: {error}")),
        };

        let core = Arc::clone(&self);
        let started = match method.as_str() {
            "connect" => core.connect(&args),
            "disconnect" => core.disconnect(&args),
            "execute" => core.execute(&args),
            "explain" => core.explain(&args),
            "restore" => core.restore(&args),
            "format_cell" => core.format_cell(&args),
            "view" => core.view(&args),
            "result_view" => match args.opt_string("mode").as_deref() {
                None => core.result_view(&args),
                Some("memory") => core.view(&args),
                Some("query") => core.execute(&args),
                Some(other) => Err(format!("result_view: unknown mode `{other}`")),
            },
            "apply" => core.apply(&args),
            "introspect" => core.introspect(&args),
            "structure" => core.structure(&args),
            "routine_source" => core.routine_source(&args),
            "relationships" => core.relationships(&args),
            "export" => core.export(&args),
            _ => {
                return match self.answer(&method, &args) {
                    Ok(value) => reply.ok(value),
                    Err(error) => {
                        let error = format!("{method}: {error}");
                        tracing::warn!(%error, "request failed");
                        reply.err(error);
                    }
                };
            }
        };

        match started {
            // Queue the acceptance reply before the work can emit events.
            Ok((answer, work)) => {
                reply.ok(answer);
                tokio::spawn(work);
            }
            Err(error) => reply.err(error),
        }
    }
}
