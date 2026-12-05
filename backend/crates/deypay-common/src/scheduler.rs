//! One long-lived task per lane. PostgreSQL owns attempts, leases and recovery.
//! Shared by the standalone worker and the consolidated `deypay-core` process,
//! which supervises its HTTP listener the same way.
use std::{
    future::Future,
    time::{Duration, Instant},
};
use tokio::{sync::watch, task::JoinSet};

pub async fn run<E, F>(
    lane: &'static str,
    stop: watch::Receiver<bool>,
    idle: Duration,
    mut tick: impl FnMut() -> F,
) where
    F: Future<Output = Result<bool, E>> + Send,
{
    let mut stop = stop;
    while !*stop.borrow() {
        let started = Instant::now();
        // Finish this tick (including its lease settlement) before observing stop.
        let wait = match tick().await {
            Ok(true) => {
                tracing::info!(
                    lane,
                    elapsed_ms = started.elapsed().as_millis() as u64,
                    "Worker tick completed"
                );
                Duration::ZERO
            }
            Ok(false) => idle,
            Err(_) => {
                tracing::error!(
                    lane,
                    elapsed_ms = started.elapsed().as_millis() as u64,
                    "Worker tick failed"
                );
                idle * 2
            }
        };
        tokio::select! {
            biased;
            _ = stop.changed() => break,
            _ = tokio::time::sleep(wait) => {}
        }
    }
}

/// Unexpected task exits take the instance out of service so its restart policy
/// restores every configured lane (and, in `deypay-core`, the listener). Other
/// process identities run independently.
pub async fn supervise(
    mut tasks: JoinSet<()>,
    stop: watch::Sender<bool>,
    signal: impl Future<Output = ()>,
    grace: Duration,
) -> Result<(), &'static str> {
    let mut failed = tokio::select! {
        biased;
        _ = signal => false,
        _ = tasks.join_next(), if !tasks.is_empty() => true,
    };
    stop.send_replace(true);
    let drained = tokio::time::timeout(grace, async {
        while let Some(result) = tasks.join_next().await {
            failed |= result.is_err();
        }
    })
    .await;
    if drained.is_err() {
        tasks.shutdown().await;
        return Err("Worker drain deadline exceeded");
    }
    if failed {
        return Err("Worker task exited unexpectedly");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };
    use tokio::sync::{Notify, oneshot};

    #[tokio::test]
    async fn stalled_lane_does_not_delay_retry_and_shutdown_drains_in_flight_work() {
        let (stop, rx) = watch::channel(false);
        let mut tasks = JoinSet::new();
        let entered = Arc::new(Notify::new());
        let release = Arc::new(Notify::new());
        let ticks = Arc::new(AtomicUsize::new(0));
        let done = Arc::new(AtomicUsize::new(0));
        {
            let (entered, release, ticks, done) = (
                entered.clone(),
                release.clone(),
                ticks.clone(),
                done.clone(),
            );
            let rx = rx.clone();
            tasks.spawn(async move {
                run("slow", rx, Duration::from_millis(1), || async {
                    ticks.fetch_add(1, Ordering::SeqCst);
                    entered.notify_one();
                    release.notified().await;
                    done.fetch_add(1, Ordering::SeqCst);
                    Ok::<_, ()>(true)
                })
                .await;
            });
        }
        entered.notified().await;
        let retried = Arc::new(Notify::new());
        {
            let retried = retried.clone();
            let rx = rx.clone();
            tasks.spawn(async move {
                let mut attempts = 0;
                run("independent", rx, Duration::from_millis(1), || {
                    attempts += 1;
                    if attempts == 1 {
                        return std::future::ready(Err(()));
                    }
                    retried.notify_one();
                    std::future::ready(Ok(false))
                })
                .await;
            });
        }
        tokio::time::timeout(Duration::from_secs(2), retried.notified())
            .await
            .unwrap();
        let (signal, signalled) = oneshot::channel();
        let mut observed_stop = rx.clone();
        let supervisor = tokio::spawn(supervise(
            tasks,
            stop,
            async { signalled.await.unwrap() },
            Duration::from_secs(2),
        ));
        signal.send(()).unwrap();
        observed_stop.changed().await.unwrap();
        assert!(!supervisor.is_finished());
        release.notify_one();
        assert_eq!(supervisor.await.unwrap(), Ok(()));
        assert_eq!(ticks.load(Ordering::SeqCst), 1);
        assert_eq!(done.load(Ordering::SeqCst), 1);
    }

    #[tokio::test]
    async fn task_failure_and_drain_timeout_fail_the_instance() {
        let (stop, _) = watch::channel(false);
        let mut tasks = JoinSet::new();
        tasks.spawn(async { panic!("test lane stopped") });
        assert_eq!(
            supervise(tasks, stop, std::future::pending(), Duration::from_secs(1)).await,
            Err("Worker task exited unexpectedly")
        );
        let (stop, _) = watch::channel(false);
        let mut tasks = JoinSet::new();
        tasks.spawn(std::future::pending());
        assert_eq!(
            supervise(tasks, stop, async {}, Duration::from_millis(10)).await,
            Err("Worker drain deadline exceeded")
        );
    }
}
