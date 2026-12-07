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
use tokio::sync::oneshot;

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

pub async fn serve<L>(
    listener: L,
    routes: Router,
    shutdown: impl Future<Output = ()>,
    grace: Duration,
) -> io::Result<()>
where
    L: axum::serve::Listener,
    L::Addr: std::fmt::Debug,
{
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

/// Release workloads use a private, gateway-group Unix socket. The TCP path
/// supports existing workstation and disposable integration harnesses.
pub async fn listen(
    address: std::net::SocketAddr,
    routes: Router,
    shutdown: impl Future<Output = ()>,
    grace: Duration,
) -> io::Result<()> {
    #[cfg(unix)]
    if let Some(path) = std::env::var_os("DEYPAY_INTERNAL_SOCKET") {
        use std::os::unix::fs::PermissionsExt;
        let listener = tokio::net::UnixListener::bind(&path)?;
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o660))?;
        return serve(listener, routes, shutdown, grace).await;
    }
    let listener = tokio::net::TcpListener::bind(address).await?;
    tracing::info!(address = %listener.local_addr()?, "API listening");
    serve(listener, routes, shutdown, grace).await
}

/// A disabled financial or credential boundary has no secrets or database pool.
pub async fn closed() -> io::Result<()> {
    let routes = probes(|| async { true }).fallback(|| async {
        health(
            StatusCode::SERVICE_UNAVAILABLE,
            r#"{"status":"unavailable"}"#,
        )
    });
    listen(
        ([127, 0, 0, 1], 0).into(),
        routes,
        super::shutdown_signal()?,
        Duration::from_secs(5),
    )
    .await
}
