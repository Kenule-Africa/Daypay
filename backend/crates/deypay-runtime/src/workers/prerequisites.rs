//! Financial lanes act only against a database whose provider environment is
//! declared and matches the lane's provider configuration. When it does not,
//! the lane reports why (readiness fails, one actionable log line at a time)
//! and claims no work: nothing reaches a function that would refuse with
//! PV001, and nothing is declared or changed on the operator's behalf.
use deypay_shared::database::DatabasePool;
use std::{
    future::Future,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};
use tokio::sync::watch;

/// What a lane requires of its database.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Expectation {
    /// The provider environment of the lane's key, when it holds one.
    pub provider: Option<&'static str>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Blocker {
    Unreachable,
    Undeclared,
    Mismatch {
        declared: String,
        expected: &'static str,
    },
}

impl Blocker {
    /// What the operator does about it. Never includes a secret.
    pub fn action(&self) -> &'static str {
        match self {
            Self::Unreachable => {
                "the provider environment could not be read; check the lane's database login and grants"
            }
            Self::Undeclared => {
                "declare this database's provider environment once: `dp provider-env sandbox` for local development, or the production DBA declaration (RUNTIME.md); the declaration is permanent"
            }
            Self::Mismatch { .. } => {
                "this database is declared for a different provider environment than ONSWITCH_ENVIRONMENT; use the configuration that belongs to this database (a declaration is never changed)"
            }
        }
    }
}

/// The decision, separate from I/O so it is tested exhaustively.
pub fn evaluate(declared: Option<&str>, expected: Expectation) -> Option<Blocker> {
    let Some(declared) = declared else {
        return Some(Blocker::Undeclared);
    };
    if let Some(provider) = expected.provider.filter(|provider| *provider != declared) {
        return Some(Blocker::Mismatch {
            declared: declared.to_owned(),
            expected: provider,
        });
    }
    None
}

async fn inspect(pool: &DatabasePool, expected: Expectation) -> Option<Blocker> {
    let read = sqlx::query_scalar::<_, Option<String>>("SELECT integrations.environment_status()")
        .fetch_one(pool);
    match tokio::time::timeout(Duration::from_secs(2), read).await {
        Ok(Ok(declared)) => evaluate(declared.as_deref(), expected),
        _ => Some(Blocker::Unreachable),
    }
}

/// Shared by the lane's ticks and its readiness probe.
pub struct Gate {
    open: AtomicBool,
}

impl Gate {
    /// For lanes without financial prerequisites.
    pub fn open() -> Self {
        Self {
            open: AtomicBool::new(true),
        }
    }

    pub fn is_open(&self) -> bool {
        self.open.load(Ordering::Acquire)
    }

    /// Runs `tick` only while the prerequisites hold; otherwise reports idle.
    pub async fn run<E, F: Future<Output = Result<bool, E>>>(&self, tick: F) -> Result<bool, E> {
        if self.is_open() {
            tick.await
        } else {
            Ok(false)
        }
    }
}

const RECHECK: Duration = Duration::from_secs(30);
const REMIND: Duration = Duration::from_secs(300);

/// Checks once now, then keeps checking until stop. A lane that becomes
/// blocked stops claiming work; one that becomes satisfied resumes.
pub async fn start(
    lane: &'static str,
    pool: DatabasePool,
    expected: Expectation,
    mut stop: watch::Receiver<bool>,
) -> (Arc<Gate>, impl Future<Output = ()> + Send + 'static) {
    let first = inspect(&pool, expected).await;
    report(lane, None, first.as_ref());
    let gate = Arc::new(Gate {
        open: AtomicBool::new(first.is_none()),
    });
    let watcher = {
        let gate = gate.clone();
        async move {
            let mut last = first;
            let mut reminded = Instant::now();
            loop {
                tokio::select! {
                    biased;
                    _ = stop.changed() => break,
                    _ = tokio::time::sleep(RECHECK) => {}
                }
                let now = inspect(&pool, expected).await;
                gate.open.store(now.is_none(), Ordering::Release);
                if now != last || (now.is_some() && reminded.elapsed() >= REMIND) {
                    report(lane, last.as_ref(), now.as_ref());
                    reminded = Instant::now();
                }
                last = now;
            }
        }
    };
    (gate, watcher)
}

fn report(lane: &'static str, before: Option<&Blocker>, now: Option<&Blocker>) {
    match (before, now) {
        (_, Some(Blocker::Mismatch { declared, expected })) => tracing::error!(
            lane,
            declared = declared.as_str(),
            expected,
            action = now.map(Blocker::action),
            "Financial lane blocked: provider environment mismatch"
        ),
        (_, Some(blocker)) => tracing::error!(
            lane,
            blocker = ?blocker,
            action = blocker.action(),
            "Financial lane blocked until its prerequisites are met"
        ),
        (Some(_), None) => tracing::info!(lane, "Financial lane prerequisites met; resuming"),
        (None, None) => {}
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SANDBOX: Expectation = Expectation {
        provider: Some("sandbox"),
    };
    const PRODUCTION: Expectation = Expectation {
        provider: Some("production"),
    };
    const CHAIN: Expectation = Expectation { provider: None };

    #[test]
    fn an_undeclared_database_blocks_every_financial_lane() {
        for expected in [SANDBOX, PRODUCTION, CHAIN] {
            assert_eq!(evaluate(None, expected), Some(Blocker::Undeclared));
        }
        assert!(Blocker::Undeclared.action().contains("dp provider-env"));
    }

    #[test]
    fn a_key_never_serves_a_database_declared_for_the_other_environment() {
        assert_eq!(
            evaluate(Some("production"), SANDBOX),
            Some(Blocker::Mismatch {
                declared: "production".into(),
                expected: "sandbox"
            })
        );
        assert!(matches!(
            evaluate(Some("sandbox"), PRODUCTION),
            Some(Blocker::Mismatch { .. })
        ));
        assert_eq!(evaluate(Some("sandbox"), SANDBOX), None);
        assert_eq!(evaluate(Some("production"), PRODUCTION), None);
        // Lanes without a provider key only need a declaration.
        assert_eq!(evaluate(Some("sandbox"), CHAIN), None);
        assert_eq!(evaluate(Some("production"), CHAIN), None);
    }

    #[tokio::test]
    async fn a_closed_gate_claims_no_work() {
        let gate = Gate {
            open: AtomicBool::new(false),
        };
        let ran = AtomicBool::new(false);
        let result: Result<bool, ()> = gate
            .run(async {
                ran.store(true, Ordering::SeqCst);
                Ok(true)
            })
            .await;
        assert_eq!(result, Ok(false));
        assert!(!ran.load(Ordering::SeqCst));
        gate.open.store(true, Ordering::SeqCst);
        assert_eq!(gate.run(async { Ok::<_, ()>(true) }).await, Ok(true));
    }
}
