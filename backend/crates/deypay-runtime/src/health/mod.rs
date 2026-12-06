use deypay_shared::telemetry::{http, shutdown_signal};
use std::{io, time::Duration};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    net::{UnixListener, UnixStream},
    task::JoinSet,
};

async fn check(lane: String) -> bool {
    if lane == "custody" {
        return std::fs::metadata("/run/deypay/custody/ready")
            .and_then(|m| m.modified())
            .ok()
            .and_then(|t| t.elapsed().ok())
            .is_some_and(|age| age < Duration::from_secs(15));
    }
    let probe = async {
        let mut stream = UnixStream::connect(format!("/run/deypay/{lane}/http.sock")).await?;
        stream
            .write_all(b"GET /health/ready HTTP/1.0\r\nHost: localhost\r\n\r\n")
            .await?;
        let mut lines = BufReader::new(stream).lines();
        io::Result::Ok(
            lines
                .next_line()
                .await?
                .is_some_and(|s| s.starts_with("HTTP/1.0 200 ") || s.starts_with("HTTP/1.1 200 ")),
        )
    };
    matches!(
        tokio::time::timeout(Duration::from_secs(3), probe).await,
        Ok(Ok(true))
    )
}

#[tokio::main(flavor = "current_thread")]
pub async fn serve() -> Result<(), &'static str> {
    let lanes: Vec<_> = std::env::args().skip(2).collect();
    let listener = UnixListener::bind("/run/deypay/gateway/health.sock")
        .map_err(|_| "Cannot bind readiness socket")?;
    let permits = std::sync::Arc::new(tokio::sync::Semaphore::new(2));
    let routes = http::probes(move || {
        let lanes = lanes.clone();
        let permit = permits.clone().try_acquire_owned();
        async move {
            let Ok(_permit) = permit else { return false };
            let mut checks = JoinSet::new();
            for lane in lanes {
                checks.spawn(check(lane));
            }
            while let Some(result) = checks.join_next().await {
                if !matches!(result, Ok(true)) {
                    return false;
                }
            }
            true
        }
    });
    http::serve(
        listener,
        routes,
        shutdown_signal().map_err(|_| "Cannot watch shutdown")?,
        Duration::from_secs(5),
    )
    .await
    .map_err(|_| "Readiness server stopped")
}
