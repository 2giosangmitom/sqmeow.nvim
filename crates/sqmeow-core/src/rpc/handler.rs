//! Request/notification trait and single-use [`Reply`] guard.

use std::sync::Arc;

use rmpv::Value;

use crate::rpc::client::Client;

/// Represents a pending reply to a peer request.
///
/// Dropping an unanswered reply sends an error to unblock Neovim's
/// `rpcrequest`. `ok` and `err` consume the handle so each request gets one
/// reply. A queued reply may never reach a disconnected peer; log failures
/// to queue it.
pub struct Reply {
    inner: Option<(Client, u32)>,
}

impl Reply {
    /// Creates a pending reply for `msgid`.
    pub fn new(client: Client, msgid: u32) -> Self {
        Self {
            inner: Some((client, msgid)),
        }
    }

    /// Answers with a success value.
    pub fn ok(mut self, value: Value) {
        self.finish(Ok(value));
    }

    /// Answers with an error message.
    pub fn err(mut self, message: impl std::fmt::Display) {
        self.finish(Err(message.to_string()));
    }

    fn finish(&mut self, outcome: std::result::Result<Value, String>) {
        let Some((client, msgid)) = self.inner.take() else {
            return;
        };
        if let Err(error) = client.respond(msgid, outcome) {
            tracing::warn!(%error, msgid, "could not send a response");
        }
    }
}

impl Drop for Reply {
    fn drop(&mut self) {
        // Neovim blocks the editor inside `rpcrequest` until it gets an answer.
        self.finish(Err(
            "the handler dropped this request without answering".into()
        ));
    }
}

/// Dispatches peer calls to handler implementations.
///
/// Implementors receive requests via [`Handler::on_request`] and
/// notifications via [`Handler::on_notification`].
pub trait Handler: Send + Sync + 'static {
    /// Handles a call that expects an answer.
    ///
    /// Answer through `reply` and return promptly. For slow work, move the
    /// reply into a task or acknowledge the request and report completion by
    /// notification. Blocking here delays dispatch of other messages.
    fn on_request(self: Arc<Self>, method: String, params: Vec<Value>, reply: Reply);

    /// Handles a fire-and-forget notification.
    ///
    /// The default implementation ignores the notification and logs at
    /// `debug` level.
    fn on_notification(self: Arc<Self>, method: String, params: Vec<Value>) {
        tracing::debug!(%method, count = params.len(), "ignoring a notification");
    }
}
