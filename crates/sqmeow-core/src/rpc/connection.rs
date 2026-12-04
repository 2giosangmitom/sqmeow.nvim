//! Live MessagePack-RPC session loop dispatching incoming frames to a [`Handler`].

use std::sync::Arc;

use tokio::sync::mpsc::UnboundedReceiver;

use crate::rpc::client::Client;
use crate::rpc::handler::{Handler, Reply};
use crate::rpc::message::Message;
use crate::rpc::transport::{self, Transport};

/// A live MessagePack-RPC session with one peer.
///
/// Owns the inbound frame queue and a [`Client`] for outbound messages. Call
/// [`Connection::serve`] to dispatch frames until the peer hangs up.
pub struct Connection {
    client: Client,
    incoming: UnboundedReceiver<Message>,
}

impl Connection {
    /// Creates a connection over an existing transport.
    pub fn new(transport: Transport) -> Self {
        let Transport { incoming, outgoing } = transport;
        Self {
            client: Client::new(outgoing),
            incoming,
        }
    }

    /// Creates a connection over this process's stdin and stdout.
    pub fn stdio() -> Self {
        Self::new(transport::stdio())
    }

    /// Returns a handle for sending replies and notifications.
    ///
    /// The handle can be cloned and shares the underlying channel.
    pub fn client(&self) -> Client {
        self.client.clone()
    }

    /// Dispatches frames until the peer hangs up.
    ///
    /// Routes requests and notifications to `handler`. The engine initiates
    /// no requests, so it logs any incoming responses.
    pub async fn serve<H: Handler>(mut self, handler: Arc<H>) {
        while let Some(message) = self.incoming.recv().await {
            match message {
                Message::Response { msgid, .. } => {
                    tracing::warn!(msgid, "response with no waiter, ignoring");
                }
                Message::Request {
                    msgid,
                    method,
                    params,
                } => {
                    let reply = Reply::new(self.client.clone(), msgid);
                    Arc::clone(&handler).on_request(method, params, reply);
                }
                Message::Notification { method, params } => {
                    Arc::clone(&handler).on_notification(method, params);
                }
            }
        }

        tracing::debug!("peer hung up");
    }
}
