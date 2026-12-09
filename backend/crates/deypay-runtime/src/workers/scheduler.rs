//! One long-lived task per lane. PostgreSQL owns attempts, leases and recovery.
use std::{
    fmt::Debug,
    future::Future,
    sync::{
        Arc, Mutex,
        atomic::{AtomicU32, Ordering},
    },
    time::{Duration, Instant},
};
use tokio::{sync::watch, task::JoinSet};

/// After this many consecutive failed ticks a lane reports itself degraded
/// (readiness fails) until a tick succeeds again. It keeps retrying.
pub const DEGRADED_AFTER: u32 = 5;

/// Consecutive failures per lane, read by the readiness probe.
#[derive(Default)]
pub struct Health {
    lanes: Mutex<Vec<Arc<AtomicU32>>>,
}

impl Health {
    pub fn lane(&self) -> Arc<AtomicU32> {
        let counter = Arc::new(AtomicU32::new(0));
        self.lanes
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .push(counter.clone());
        counter
    }

    pub fn healthy(&self) -> bool {
        self.lanes
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .iter()
            .all(|failures| failures.load(Ordering::Acquire) < DEGRADED_AFTER)
    }
}

pub async fn run<E, F>(
    lane: &'static str,
    stop: watch::Receiver<bool>,
    idle: Duration,
    failures: Arc<AtomicU32>,
    mut tick: impl FnMut() -> F,
) where
    E: Debug,
    F: Future<Output = Result<bool, E>> + Send,
{
    let mut stop = stop;
    while !*stop.borrow() {
        let started = Instant::now();
        // Finish this tick (including its lease settlement) before observing stop.
        let outcome = tick().await;
        if outcome.is_ok() && failures.swap(0, Ordering::AcqRel) >= DEGRADED_AFTER {
            tracing::info!(lane, "Worker lane recovered");
        }
        let wait = match outcome {
            Ok(true) => {
                tracing::info!(
                    lane,
                    elapsed_ms = started.elapsed().as_millis() as u64,
                    "Worker tick completed"
                );
                Duration::ZERO
            }
            Ok(false) => idle,
            Err(error) => {
                let consecutive = failures.fetch_add(1, Ordering::AcqRel).saturating_add(1);
                tracing::error!(
                    lane,
                    consecutive,
                    error = ?error,
                    elapsed_ms = started.elapsed().as_millis() as u64,
                    "Worker tick failed"
                );
                if consecutive == DEGRADED_AFTER {
                    tracing::error!(
                        lane,
                        "Worker lane degraded: readiness fails until a tick succeeds"
                    );
                }
                // Back off further while failures repeat, up to 16 polls.
                idle * 2u32.saturating_pow(consecutive.min(4))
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
/// restores every configured lane. Other worker identities run independently.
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
                run(
                    "slow",
                    rx,
                    Duration::from_millis(1),
                    Default::default(),
                    || async {
                        ticks.fetch_add(1, Ordering::SeqCst);
                        entered.notify_one();
                        release.notified().await;
                        done.fetch_add(1, Ordering::SeqCst);
                        Ok::<_, ()>(true)
                    },
                )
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
                run(
                    "independent",
                    rx,
                    Duration::from_millis(1),
                    Default::default(),
                    || {
                        attempts += 1;
                        if attempts == 1 {
                            return std::future::ready(Err(()));
                        }
                        retried.notify_one();
                        std::future::ready(Ok(false))
                    },
                )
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
    async fn repeated_failures_degrade_the_lane_until_a_tick_succeeds() {
        let health = Health::default();
        let failures = health.lane();
        let (stop, rx) = watch::channel(false);
        let attempts = Arc::new(AtomicUsize::new(0));
        let recovered = Arc::new(Notify::new());
        let degraded_seen = Arc::new(AtomicUsize::new(0));
        let lane = {
            let (attempts, recovered, degraded_seen) =
                (attempts.clone(), recovered.clone(), degraded_seen.clone());
            let observed = failures.clone();
            tokio::spawn(async move {
                run(
                    "failing",
                    rx,
                    Duration::from_micros(10),
                    failures,
                    move || {
                        let n = attempts.fetch_add(1, Ordering::SeqCst);
                        if observed.load(Ordering::SeqCst) >= DEGRADED_AFTER {
                            degraded_seen.fetch_add(1, Ordering::SeqCst);
                        }
                        if n == DEGRADED_AFTER as usize {
                            recovered.notify_one();
                        }
                        std::future::ready(if n < DEGRADED_AFTER as usize {
                            Err("unavailable")
                        } else {
                            Ok(false)
                        })
                    },
                )
                .await;
            })
        };
        tokio::time::timeout(Duration::from_secs(2), recovered.notified())
            .await
            .unwrap();
        // The lane was degraded before the successful tick, and recovers after it.
        assert_eq!(degraded_seen.load(Ordering::SeqCst), 1);
        tokio::time::timeout(Duration::from_secs(2), async {
            while !health.healthy() {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
        stop.send_replace(true);
        lane.await.unwrap();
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
