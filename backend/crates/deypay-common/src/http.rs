//! Shared internal probes and bounded HTTP drain for network listeners.
use axum::{
    Router,
    http::{StatusCode, header},
    routing::get,
};
use std::{
    future::{Future, IntoFuture},
    io,
    time::Duration,
};
use tokio::{net::TcpListener, sync::oneshot};

fn health(
    status: StatusCode,
    body: &'static str,
) -> (
    StatusCode,
    [(header::HeaderName, &'static str); 2],
    &'static str,
) {
    (
        status,
        [
            (header::CONTENT_TYPE, "application/json"),
            (header::CACHE_CONTROL, "no-store"),
        ],
        body,
    )
}

pub fn probes<F, Fut>(ready: F) -> Router
where
    F: Fn() -> Fut + Clone + Send + Sync + 'static,
    Fut: Future<Output = bool> + Send + 'static,
{
    Router::new()
        .route(
            "/health/live",
            get(|| async { health(StatusCode::OK, r#"{"status":"live"}"#) }),
        )
        .route(
            "/health/ready",
            get(move || {
                let result = ready();
                async move {
                    if result.await {
                        health(StatusCode::OK, r#"{"status":"ready"}"#)
                    } else {
                        health(
                            StatusCode::SERVICE_UNAVAILABLE,
                            r#"{"status":"unavailable"}"#,
                        )
                    }
                }
            }),
        )
}

pub async fn serve(
    listener: TcpListener,
    routes: Router,
    shutdown: impl Future<Output = ()>,
    grace: Duration,
) -> io::Result<()> {
    let (stop, stopped) = oneshot::channel::<()>();
    let server = axum::serve(listener, routes)
        .with_graceful_shutdown(async {
            let _ = stopped.await;
        })
        .into_future();
    tokio::pin!(server);
    tokio::select! {
        result = &mut server => return result,
        _ = shutdown => {}
    }
    let _ = stop.send(());
    tokio::time::timeout(grace, server)
        .await
        .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "HTTP drain deadline exceeded"))?
}
