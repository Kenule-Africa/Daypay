//! Real-time wallet sync (DEC-061): `GET /api/v1/events`, a server-sent event
//! stream that tells the signed-in customer's app when its committed state
//! changed, so balances, statuses and history update without a page refresh.
//!
//! The database signals `deypay_customer_sync` with a customer id when a
//! transaction, an in-app notification or an incoming internal transfer is
//! recorded or changes (migration `202612180004`). PostgreSQL delivers it only
//! after the writing transaction commits, so nothing is announced before the
//! ledger posting behind it is durable. One `LISTEN` connection per API
//! process fans the ids out to that customer's open streams. An event carries
//! no data: the app re-reads through its authenticated endpoints, which stay
//! the only source of balances and statuses.
//!
//! A stream lasts at most [`STREAM_LIFETIME`]; the browser reconnects on its
//! own (`retry`), and a reconnect, a lagging subscriber or a lost database
//! connection is answered with a change event, because notifications sent in
//! between cannot be replayed.
use axum::{
    Router,
    extract::State,
    http::{HeaderMap, HeaderValue, header},
    response::{
        IntoResponse, Response,
        sse::{Event, KeepAlive, Sse},
    },
    routing::get,
};
use deypay_auth::authorization::browser::AuthenticatedCustomer;
use futures_util::stream;
use sqlx::PgPool;
use sqlx::postgres::PgListener;
use std::convert::Infallible;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::broadcast::{self, error::RecvError};
use tokio::time::{Instant, timeout_at};
use uuid::Uuid;

pub const EVENTS: &str = "/api/v1/events";
pub const CHANNEL: &str = "deypay_customer_sync";
/// How long one stream stays open before the browser reconnects.
pub const STREAM_LIFETIME: Duration = Duration::from_secs(300);
/// Comment lines that keep proxies (nginx reads for 65 s) from closing an idle stream.
pub const KEEP_ALIVE: Duration = Duration::from_secs(15);
/// The browser's reconnect delay.
const RETRY: Duration = Duration::from_secs(3);
/// Undelivered ids per subscriber before it is told to resynchronise.
const CAPACITY: usize = 1024;

/// What a stream is told.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Signal {
    /// One customer's committed state changed.
    Customer(Uuid),
    /// Notifications may have been missed (the listener reconnected): everyone re-reads.
    Everyone,
}

/// The process's fan-out of committed changes.
pub struct SyncHub {
    sender: broadcast::Sender<Signal>,
}

impl SyncHub {
    /// A hub fed by nothing (tests, or a process without the database).
    pub fn detached() -> Arc<Self> {
        let (sender, _) = broadcast::channel(CAPACITY);
        Arc::new(Self { sender })
    }

    /// Starts the listener: one dedicated connection with the API pool's
    /// login, re-established with a bounded back-off. LISTEN needs no grant.
    pub fn start(pool: PgPool) -> Arc<Self> {
        let hub = Self::detached();
        let sender = hub.sender.clone();
        tokio::spawn(async move {
            let mut delay = Duration::from_secs(1);
            loop {
                if let Ok(mut listener) = PgListener::connect_with(&pool).await
                    && listener.listen(CHANNEL).await.is_ok()
                {
                    delay = Duration::from_secs(1);
                    // Changes committed while disconnected are not replayed.
                    let _ = sender.send(Signal::Everyone);
                    loop {
                        match listener.try_recv().await {
                            Ok(Some(notification)) => {
                                if let Ok(id) = Uuid::try_parse(notification.payload()) {
                                    let _ = sender.send(Signal::Customer(id));
                                }
                            }
                            // The connection was lost and re-established.
                            Ok(None) => {
                                let _ = sender.send(Signal::Everyone);
                            }
                            Err(_) => break,
                        }
                    }
                }
                tracing::warn!(
                    event = "customer_sync_listener_unavailable",
                    "Real-time sync listener disconnected; retrying"
                );
                tokio::time::sleep(delay).await;
                delay = (delay * 2).min(Duration::from_secs(30));
            }
        });
        hub
    }

    pub fn publish(&self, signal: Signal) {
        let _ = self.sender.send(signal);
    }

    fn subscribe(&self) -> broadcast::Receiver<Signal> {
        self.sender.subscribe()
    }
}

pub fn routes(hub: Arc<SyncHub>) -> Router {
    Router::new().route(EVENTS, get(events)).with_state(hub)
}

/// What the next event on one stream is, or None when the stream ends.
pub async fn next_event(
    receiver: &mut broadcast::Receiver<Signal>,
    customer: Uuid,
    deadline: Instant,
) -> Option<&'static str> {
    loop {
        match timeout_at(deadline, receiver.recv()).await {
            Err(_) | Ok(Err(RecvError::Closed)) => return None,
            Ok(Ok(Signal::Customer(id))) if id != customer => continue,
            Ok(Ok(_)) => return Some("change"),
            // Ours may be among the dropped ones.
            Ok(Err(RecvError::Lagged(_))) => return Some("change"),
        }
    }
}

struct Stream {
    receiver: broadcast::Receiver<Signal>,
    customer: Uuid,
    deadline: Instant,
    sequence: u64,
    opened: bool,
    resumed: bool,
}

async fn events(
    State(hub): State<Arc<SyncHub>>,
    customer: AuthenticatedCustomer,
    headers: HeaderMap,
) -> Response {
    let state = Stream {
        receiver: hub.subscribe(),
        customer: customer.id(),
        deadline: Instant::now() + STREAM_LIFETIME,
        sequence: 0,
        opened: false,
        // A reconnect: whatever changed in between must be re-read.
        resumed: headers.contains_key("last-event-id"),
    };
    let events = stream::unfold(state, |mut state| async move {
        state.sequence += 1;
        let event = if state.opened {
            next_event(&mut state.receiver, state.customer, state.deadline).await?
        } else {
            state.opened = true;
            if state.resumed { "change" } else { "ready" }
        };
        let sse = Event::default()
            .event(event)
            .id(state.sequence.to_string())
            .retry(RETRY)
            .data("{}");
        Some((Ok::<Event, Infallible>(sse), state))
    });
    let mut response = Sse::new(events)
        .keep_alive(KeepAlive::new().interval(KEEP_ALIVE))
        .into_response();
    let headers = response.headers_mut();
    headers.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    // nginx must pass each event through instead of buffering the response.
    headers.insert("x-accel-buffering", HeaderValue::from_static("no"));
    response
}

/// Mounted instead of [`routes`] when customer authentication is disabled.
pub fn unavailable() -> Router {
    Router::new().route(
        EVENTS,
        get(|| async {
            crate::customers::routes::error(
                axum::http::StatusCode::SERVICE_UNAVAILABLE,
                "SERVICE_UNAVAILABLE",
                "This service is unavailable",
                serde_json::json!({}),
            )
        }),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn a_stream_hears_only_its_customer_and_every_resynchronisation() {
        let hub = SyncHub::detached();
        let alice = Uuid::from_u128(1);
        let bob = Uuid::from_u128(2);
        let mut receiver = hub.subscribe();
        let soon = || Instant::now() + Duration::from_millis(200);

        hub.publish(Signal::Customer(bob));
        hub.publish(Signal::Customer(alice));
        assert_eq!(
            next_event(&mut receiver, alice, soon()).await,
            Some("change")
        );
        // Bob's change was skipped, and nothing else is pending.
        assert_eq!(next_event(&mut receiver, alice, soon()).await, None);

        hub.publish(Signal::Everyone);
        assert_eq!(
            next_event(&mut receiver, alice, soon()).await,
            Some("change")
        );
    }

    #[tokio::test]
    async fn a_lagging_stream_is_told_to_re_read() {
        let hub = SyncHub::detached();
        let alice = Uuid::from_u128(1);
        let mut receiver = hub.subscribe();
        for n in 0..(CAPACITY as u128 + 10) {
            hub.publish(Signal::Customer(Uuid::from_u128(1000 + n)));
        }
        let soon = Instant::now() + Duration::from_millis(200);
        assert_eq!(next_event(&mut receiver, alice, soon).await, Some("change"));
    }
}
