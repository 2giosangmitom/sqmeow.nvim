//! Holds state for one editor session.
//!
//! Connections and completed results are shared through `Arc` so asynchronous work can outlive
//! the RPC handler that started it. Mutex-protected collections own session membership; cloned
//! handles remain valid after eviction or disconnect, but are no longer discoverable by id.

use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use rmpv::Value;
use sqmeow_adapters::Backend;
use sqmeow_db::adapter::Dialect;
use sqmeow_db::result::ResultSet;
use tokio_util::sync::CancellationToken;

/// The id the plugin gave a connection.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct ConnId(pub i64);

/// The id of one run of statements, and of the result it keeps.
///
/// Allocated by the engine and meaningful only within this process. A run that
/// produces multiple results can retain several call ids as one history group.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct CallId(pub u64);

impl std::fmt::Display for ConnId {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        self.0.fmt(f)
    }
}

impl std::fmt::Display for CallId {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        self.0.fmt(f)
    }
}

impl From<ConnId> for Value {
    fn from(id: ConnId) -> Self {
        Value::from(id.0)
    }
}

impl From<CallId> for Value {
    fn from(id: CallId) -> Self {
        Value::from(id.0)
    }
}

/// Engine-side settings, mirrored from the plugin's configuration.
#[derive(Debug, Clone)]
pub struct Options {
    /// Maximum retained rows per result. `update` maps the wire value 0 to
    /// `usize::MAX`; adapters receive the normalized limit, not a zero sentinel.
    pub max_rows: usize,
    /// Maximum retained query-run groups, clamped to at least one by `update`.
    pub history_size: usize,
    /// Milliseconds a call may run before it is cancelled, or 0 for no limit.
    pub timeout_ms: u64,
}

impl Default for Options {
    fn default() -> Self {
        Self {
            max_rows: 100_000,
            history_size: 32,
            timeout_ms: 0,
        }
    }
}

impl Options {
    /// Apply the subset of settings the plugin sent, leaving the rest alone.
    pub fn update(&mut self, other: OptionsPatch) {
        if let Some(value) = other.max_rows {
            // Zero is no cap.
            self.max_rows = if value == 0 { usize::MAX } else { value };
        }
        if let Some(value) = other.history_size {
            self.history_size = value.max(1);
        }
        if let Some(value) = other.timeout_ms {
            self.timeout_ms = value;
        }
    }
}

/// The settings one `configure` call carries. Absent fields are left unchanged.
#[derive(Debug, Default)]
pub struct OptionsPatch {
    pub max_rows: Option<usize>,
    pub history_size: Option<usize>,
    pub timeout_ms: Option<u64>,
}

/// One open connection.
#[derive(Debug)]
pub struct Connection {
    pub id: ConnId,
    pub name: String,
    pub backend: Backend,
    /// Runs only statements that read, and takes no edits.
    pub read_only: bool,
    /// The SSH tunnel the connection goes through, held so it closes with the connection.
    pub _tunnel: Option<crate::server::tunnel::Tunnel>,
}

/// A finished result, kept so its rows can be read and reopened.
///
/// The result data is immutable after insertion. Filtering/sorting replaces the
/// row-index or aggregate-frame view under a short lock instead of mutating
/// source cells. Existing readers may keep an `Arc` to an older view safely.
#[derive(Debug)]
pub struct Call {
    pub id: CallId,
    pub conn_id: ConnId,
    /// The source dialect also survives a closed connection for local-view capabilities.
    pub dialect: Option<Dialect>,
    pub result: ResultSet,
    /// Bound inputs stay in memory, never in summaries or result archives.
    pub parameters: QueryParameters,
    /// The displayed row selection or read-only native aggregate result.
    pub view: Mutex<Option<View>>,
    /// Orders view requests independently of their computation/completion order.
    view_generation: Mutex<u64>,
}

#[derive(Debug, Clone)]
pub enum View {
    Rows(Arc<Vec<usize>>),
    Aggregate(Arc<ResultSet>),
}

impl Call {
    pub fn new(id: CallId, conn_id: ConnId, result: ResultSet) -> Self {
        // Transfer adapter ingestion buffers into the shared retained frame
        // before publishing this immutable result to paging/view/export readers.
        result.frame();
        Self {
            id,
            conn_id,
            dialect: None,
            result,
            parameters: QueryParameters::default(),
            view: Mutex::default(),
            view_generation: Mutex::default(),
        }
    }

    pub fn with_dialect(mut self, dialect: Option<Dialect>) -> Self {
        self.dialect = dialect;
        self
    }

    pub fn with_parameters(mut self, parameters: QueryParameters) -> Self {
        self.parameters = parameters;
        self
    }

    /// Snapshot schema/data/row selection under one lock, then release it.
    pub fn display(&self) -> (Option<Arc<ResultSet>>, Option<Arc<Vec<usize>>>) {
        match self.view.lock().expect("view poisoned").as_ref() {
            Some(View::Rows(rows)) => (None, Some(Arc::clone(rows))),
            Some(View::Aggregate(result)) => (Some(Arc::clone(result)), None),
            None => (None, None),
        }
    }

    pub fn aggregated(&self) -> bool {
        matches!(
            *self.view.lock().expect("view poisoned"),
            Some(View::Aggregate(_))
        )
    }

    pub fn begin_view(&self) -> u64 {
        let mut generation = self
            .view_generation
            .lock()
            .expect("view generation poisoned");
        *generation += 1;
        *generation
    }

    /// Commit and notify together, excluding newer requests until both are finished.
    /// Stale successes and errors must not change the view or its Lua specification.
    pub fn finish_view(&self, generation: u64, finish: impl FnOnce()) {
        let current = self
            .view_generation
            .lock()
            .expect("view generation poisoned");
        if *current == generation {
            finish();
        }
    }
}

#[derive(Debug, Clone, Default)]
pub struct QueryParameters {
    pub definitions: Vec<sqmeow_db::sql::parameters::Parameter>,
    pub values: HashMap<String, String>,
}

/// The state one editor session owns.
///
/// Connection ids come from Lua; call ids are allocated here. Running work is
/// tracked separately from retained history so cancellation does not depend on
/// the result cache. Do not hold collection locks across database I/O or awaits;
/// clone the shared connection/result handle and release the lock first.
#[derive(Default)]
pub struct Session {
    connections: Mutex<HashMap<ConnId, Arc<Connection>>>,
    calls: Mutex<History>,
    running: Arc<Mutex<HashMap<CallId, CancellationToken>>>,
    options: Mutex<Options>,
    next_call_id: AtomicU64,
    /// The rows the last applied inserts returned, by connection.
    inserted: Mutex<HashMap<ConnId, Vec<ResultSet>>>,
}

#[derive(Default)]
struct History {
    /// Shared, so a result can be saved to disk without holding the lock for as long as that takes.
    calls: HashMap<CallId, Arc<Call>>,
    /// The calls of each run, oldest run first, which is the order they are evicted in.
    order: VecDeque<Vec<CallId>>,
}

/// A call registered as running, which stops being cancellable when dropped.
pub struct RunningCall {
    running: Arc<Mutex<HashMap<CallId, CancellationToken>>>,
    id: CallId,
    token: CancellationToken,
}

impl RunningCall {
    /// The token a cancel trips.
    pub fn token(&self) -> CancellationToken {
        self.token.clone()
    }
}

impl Drop for RunningCall {
    fn drop(&mut self) {
        if let Ok(mut running) = self.running.lock() {
            running.remove(&self.id);
        }
    }
}

impl Session {
    /// The current options.
    pub fn options(&self) -> Options {
        self.options.lock().expect("options poisoned").clone()
    }

    /// Apply a settings patch from the plugin.
    pub fn configure(&self, patch: OptionsPatch) -> Options {
        let mut options = self.options.lock().expect("options poisoned");
        options.update(patch);
        options.clone()
    }

    /// Register an open connection, replacing any connection with the same id.
    pub fn insert_connection(&self, connection: Connection) {
        self.connections
            .lock()
            .expect("connections poisoned")
            .insert(connection.id, Arc::new(connection));
    }

    /// Look up a connection.
    pub fn connection(&self, id: ConnId) -> Option<Arc<Connection>> {
        self.connections
            .lock()
            .expect("connections poisoned")
            .get(&id)
            .cloned()
    }

    /// Forget a connection, returning it so the caller can close its pool.
    pub fn remove_connection(&self, id: ConnId) -> Option<Arc<Connection>> {
        self.connections
            .lock()
            .expect("connections poisoned")
            .remove(&id)
    }

    /// Every open connection, by ascending id, as the editor sees them.
    pub fn describe_connections(&self) -> Vec<Value> {
        let mut connections: Vec<Arc<Connection>> = self
            .connections
            .lock()
            .expect("connections poisoned")
            .values()
            .cloned()
            .collect();
        connections.sort_unstable_by_key(|connection| connection.id);

        connections
            .iter()
            .map(|connection| {
                crate::server::payload::map(vec![
                    ("id", Value::from(connection.id)),
                    ("name", Value::from(connection.name.as_str())),
                    ("dialect", Value::from(connection.backend.dialect().name())),
                    ("read_only", Value::from(connection.read_only)),
                ])
            })
            .collect()
    }

    /// Reserve the next call id.
    pub fn next_call_id(&self) -> CallId {
        CallId(self.next_call_id.fetch_add(1, Ordering::Relaxed) + 1)
    }

    /// Register a call that is about to run, until the returned guard drops.
    pub fn begin_call(&self, id: CallId) -> RunningCall {
        let token = CancellationToken::new();
        self.running
            .lock()
            .expect("running poisoned")
            .insert(id, token.clone());
        RunningCall {
            running: Arc::clone(&self.running),
            id,
            token,
        }
    }

    /// Cancel a running call. Returns whether there was one to cancel.
    pub fn cancel(&self, id: CallId) -> bool {
        match self.running.lock().expect("running poisoned").remove(&id) {
            Some(token) => {
                token.cancel();
                true
            }
            None => false,
        }
    }

    /// Store a finished result, evicting the oldest runs once the history is full.
    #[cfg(test)]
    pub fn store_call(&self, call: Call) -> Arc<Call> {
        self.store_run(vec![call])
            .pop()
            .expect("the call was stored")
    }

    /// Store the results of one run, which count as one against the history and go together.
    ///
    /// A multi-statement run can contribute several calls but consumes one history slot. Eviction
    /// removes all ids in the oldest run; callers holding an `Arc` may continue using that result.
    pub fn store_run(&self, calls: Vec<Call>) -> Vec<Arc<Call>> {
        let limit = self.options().history_size.max(1);
        let mut history = self.calls.lock().expect("calls poisoned");

        let calls: Vec<Arc<Call>> = calls.into_iter().map(Arc::new).collect();
        history
            .order
            .push_back(calls.iter().map(|call| call.id).collect());
        for call in &calls {
            history.calls.insert(call.id, Arc::clone(call));
        }

        while history.order.len() > limit {
            for evicted in history.order.pop_front().unwrap_or_default() {
                history.calls.remove(&evicted);
            }
        }
        calls
    }

    /// Keep the rows applied inserts returned, for the connection's next run of its query.
    pub fn stash_inserted(&self, conn_id: ConnId, rows: Vec<ResultSet>) {
        self.inserted
            .lock()
            .expect("inserted poisoned")
            .insert(conn_id, rows);
    }

    /// Take the rows kept for a connection.
    pub fn take_inserted(&self, conn_id: ConnId) -> Vec<ResultSet> {
        self.inserted
            .lock()
            .expect("inserted poisoned")
            .remove(&conn_id)
            .unwrap_or_default()
    }

    /// Read a stored result.
    pub fn with_call<T>(&self, id: CallId, read: impl FnOnce(&Call) -> T) -> Option<T> {
        self.call(id).map(|call| read(&call))
    }

    /// Retain a handle without holding the history lock while reading or building a view.
    pub fn call(&self, id: CallId) -> Option<Arc<Call>> {
        self.calls
            .lock()
            .expect("calls poisoned")
            .calls
            .get(&id)
            .cloned()
    }
}

#[cfg(test)]
mod tests {
    use sqmeow_db::result::Column;
    use sqmeow_db::value::Cell;

    use super::*;

    fn call(id: u64, rows: usize) -> Call {
        let mut result = ResultSet::new("select n", vec![Column::new("n", "INTEGER")]);
        for n in 0..rows {
            result.push_row(vec![Cell::Int(n as i64)]);
        }
        Call::new(CallId(id), ConnId(1), result)
    }

    #[test]
    fn call_ids_start_at_one_and_do_not_repeat() {
        let session = Session::default();
        assert_eq!(session.next_call_id(), CallId(1));
        assert_eq!(session.next_call_id(), CallId(2));
    }

    #[test]
    fn a_reset_supersedes_an_older_view_and_its_notification() {
        let call = call(1, 3);
        let old = call.begin_view();
        let reset = call.begin_view();
        call.finish_view(reset, || *call.view.lock().unwrap() = None);
        let mut notified = false;
        call.finish_view(old, || {
            *call.view.lock().unwrap() = Some(View::Rows(Arc::new(vec![2])));
            notified = true;
        });
        assert!(call.display().1.is_none());
        assert!(!notified);
        // Errors from the older computation are discarded by the same completion gate.
        call.finish_view(old, || notified = true);
        assert!(!notified);
    }

    #[test]
    fn configure_changes_only_what_it_names() {
        let session = Session::default();
        let options = session.configure(OptionsPatch {
            history_size: Some(8),
            ..OptionsPatch::default()
        });

        assert_eq!(options.history_size, 8);
        assert_eq!(options.max_rows, Options::default().max_rows);

        let options = session.configure(OptionsPatch {
            history_size: Some(0),
            ..OptionsPatch::default()
        });

        // Clamped rather than rejected, which is why `configure` echoes what it applied.
        assert_eq!(options.history_size, 1);
    }

    #[test]
    fn cancelling_an_unknown_call_says_so() {
        let session = Session::default();
        assert!(!session.cancel(CallId(42)));
    }

    #[test]
    fn cancelling_a_running_call_trips_its_token() {
        let session = Session::default();
        let running = session.begin_call(CallId(1));
        assert!(session.cancel(CallId(1)));
        assert!(running.token().is_cancelled());
        // A call can only be cancelled once.
        assert!(!session.cancel(CallId(1)));
    }

    #[test]
    fn a_finished_call_can_no_longer_be_cancelled() {
        let session = Session::default();
        drop(session.begin_call(CallId(1)));
        assert!(!session.cancel(CallId(1)));
    }

    #[test]
    fn the_history_evicts_the_oldest_call() {
        let session = Session::default();
        session.configure(OptionsPatch {
            history_size: Some(2),
            ..OptionsPatch::default()
        });

        session.store_call(call(1, 1));
        session.store_call(call(2, 1));
        session.store_call(call(3, 1));

        assert!(session.with_call(CallId(1), |_| ()).is_none());
        assert!(session.with_call(CallId(2), |_| ()).is_some());
        assert!(session.with_call(CallId(3), |_| ()).is_some());
    }

    #[test]
    fn evicted_calls_and_row_views_drop_after_the_last_reader() {
        let session = Session::default();
        session.configure(OptionsPatch {
            history_size: Some(1),
            ..OptionsPatch::default()
        });
        let first = session.store_call(call(1, 250));
        let rows = Arc::new(vec![249, 0]);
        let weak_rows = Arc::downgrade(&rows);
        *first.view.lock().unwrap() = Some(View::Rows(rows));
        let weak_call = Arc::downgrade(&first);
        let (_, displayed) = first.display();

        session.store_call(call(2, 1));
        assert!(session.call(CallId(1)).is_none());
        assert_eq!(first.result.row_count(), 250);
        drop(first);
        assert!(weak_call.upgrade().is_none());
        assert!(
            weak_rows.upgrade().is_some(),
            "an active page still owns its selection"
        );
        drop(displayed);
        assert!(weak_rows.upgrade().is_none());
    }

    #[test]
    fn reset_and_eviction_release_aggregate_frames_after_the_last_reader() {
        let session = Session::default();
        session.configure(OptionsPatch {
            history_size: Some(1),
            ..OptionsPatch::default()
        });
        let first = session.store_call(call(1, 250));
        let derived = Arc::new(call(9, 2).result);
        let weak_derived = Arc::downgrade(&derived);
        *first.view.lock().unwrap() = Some(View::Aggregate(derived));
        let (displayed, _) = first.display();
        *first.view.lock().unwrap() = None;
        assert!(weak_derived.upgrade().is_some());
        drop(displayed);
        assert!(weak_derived.upgrade().is_none());

        let derived = Arc::new(call(10, 2).result);
        let weak_derived = Arc::downgrade(&derived);
        *first.view.lock().unwrap() = Some(View::Aggregate(derived));
        drop(first);
        session.store_call(call(2, 1));
        assert!(weak_derived.upgrade().is_none());
    }

    #[test]
    fn a_stored_result_keeps_every_row_for_the_editor_to_ask_for() {
        let session = Session::default();
        session.store_call(call(1, 250));

        assert_eq!(
            session.with_call(CallId(1), |call| call.result.row_count()),
            Some(250)
        );
    }

    #[test]
    fn an_empty_session_has_no_connections() {
        let session = Session::default();
        assert!(session.connection(ConnId(1)).is_none());
        assert!(session.describe_connections().is_empty());
        assert!(session.remove_connection(ConnId(1)).is_none());
    }

    #[test]
    fn a_run_is_evicted_whole() {
        let session = Session::default();
        session.configure(OptionsPatch {
            history_size: Some(1),
            ..OptionsPatch::default()
        });
        session.store_run(vec![call(1, 1), call(2, 1)]);
        assert!(session.with_call(CallId(1), |_| ()).is_some());

        session.store_call(call(3, 1));
        assert!(session.with_call(CallId(1), |_| ()).is_none());
        assert!(session.with_call(CallId(2), |_| ()).is_none());
        assert!(session.with_call(CallId(3), |_| ()).is_some());
    }

    #[test]
    fn a_row_cap_of_zero_keeps_every_row() {
        let session = Session::default();
        let options = session.configure(OptionsPatch {
            max_rows: Some(0),
            ..OptionsPatch::default()
        });
        assert_eq!(options.max_rows, usize::MAX);
    }
}
