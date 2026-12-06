//! Provider operation lifecycle and observations (IMP-P8-003).
//!
//! PostgreSQL enforces the same rules in `integrations.provider_transition_allowed`
//! and `integrations.provider_observation_decision`; a PostgreSQL test compares
//! both with this module over every pair.

/// The provider environment a deployment works against. Sandbox and
/// production use separate credentials, databases and webhook keys; nothing
/// converts one into the other.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ProviderEnvironment {
    Sandbox,
    Production,
}

impl ProviderEnvironment {
    pub const fn as_str(&self) -> &'static str {
        match self {
            Self::Sandbox => "sandbox",
            Self::Production => "production",
        }
    }

    pub fn parse(value: &str) -> Option<Self> {
        match value {
            "sandbox" => Some(Self::Sandbox),
            "production" => Some(Self::Production),
            _ => None,
        }
    }
}

/// Lifecycle of one DEYPAY operation at an external provider. Submission is
/// never settlement: only a provider observation moves an operation to a
/// final state, and an operation that may have reached the provider is never
/// submitted again.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum OperationState {
    /// Recorded with its DEYPAY identity and idempotency reference.
    Created,
    /// The request passed DEYPAY's validation.
    Validated,
    /// The owning workflow released it for submission.
    Ready,
    /// Claimed by one worker that may send it; recorded before any network I/O.
    Submitting,
    /// The provider acknowledged receipt; the outcome is not final.
    Submitted,
    /// The provider reports it in progress.
    Pending,
    /// It may have reached the provider. Resolved only by lookup.
    Unknown,
    /// The provider reports it executed.
    Confirmed,
    /// The provider reports a definitive failure after accepting it.
    Failed,
    /// Definitively not executed: cancelled, or refused before or at submission.
    Rejected,
}

impl OperationState {
    pub const ALL: [Self; 10] = [
        Self::Created,
        Self::Validated,
        Self::Ready,
        Self::Submitting,
        Self::Submitted,
        Self::Pending,
        Self::Unknown,
        Self::Confirmed,
        Self::Failed,
        Self::Rejected,
    ];

    pub const fn as_str(&self) -> &'static str {
        match self {
            Self::Created => "CREATED",
            Self::Validated => "VALIDATED",
            Self::Ready => "READY",
            Self::Submitting => "SUBMITTING",
            Self::Submitted => "SUBMITTED",
            Self::Pending => "PENDING",
            Self::Unknown => "UNKNOWN",
            Self::Confirmed => "CONFIRMED",
            Self::Failed => "FAILED",
            Self::Rejected => "REJECTED",
        }
    }

    pub fn parse(value: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|state| state.as_str() == value)
    }

    pub const fn is_terminal(&self) -> bool {
        matches!(self, Self::Confirmed | Self::Failed | Self::Rejected)
    }

    /// Whether the lifecycle allows moving from this state to `next`.
    /// `Submitting` returns to `Ready` only when the provider certainly did not
    /// receive the request; terminal states have no exit.
    pub const fn allows(&self, next: Self) -> bool {
        matches!(
            (*self, next),
            (Self::Created, Self::Validated)
                | (Self::Validated, Self::Ready | Self::Rejected)
                | (Self::Ready, Self::Submitting | Self::Rejected)
                | (
                    Self::Submitting,
                    Self::Ready
                        | Self::Submitted
                        | Self::Pending
                        | Self::Unknown
                        | Self::Confirmed
                        | Self::Failed
                        | Self::Rejected
                )
                | (
                    Self::Submitted,
                    Self::Pending | Self::Confirmed | Self::Failed
                )
                | (Self::Pending, Self::Confirmed | Self::Failed)
                | (
                    Self::Unknown,
                    Self::Submitted | Self::Pending | Self::Confirmed | Self::Failed
                )
        )
    }
}

/// What a provider reports about an operation, in DEYPAY terms.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Observation {
    /// Received and still in progress.
    InProgress,
    /// Definitively executed.
    Succeeded,
    /// Definitively failed.
    Failed,
    /// A completed operation was later reversed.
    Reversed,
    /// A provider state whose finality DEYPAY cannot establish (for example a
    /// compliance block, or a status the provider never documented).
    Indeterminate,
    /// The provider has no record. Weak evidence: never proof of non-execution.
    NotFound,
}

impl Observation {
    pub const ALL: [Self; 6] = [
        Self::InProgress,
        Self::Succeeded,
        Self::Failed,
        Self::Reversed,
        Self::Indeterminate,
        Self::NotFound,
    ];

    pub const fn as_str(&self) -> &'static str {
        match self {
            Self::InProgress => "IN_PROGRESS",
            Self::Succeeded => "SUCCEEDED",
            Self::Failed => "FAILED",
            Self::Reversed => "REVERSED",
            Self::Indeterminate => "INDETERMINATE",
            Self::NotFound => "NOT_FOUND",
        }
    }

    pub fn parse(value: &str) -> Option<Self> {
        Self::ALL
            .into_iter()
            .find(|observation| observation.as_str() == value)
    }
}

/// Why an operation needs an operator's review.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ReviewReason {
    /// The provider reports the opposite of a final state.
    Contradiction,
    /// The provider reports a reversal.
    Reversal,
    /// The provider reports a state whose finality is unknown.
    IndeterminateStatus,
    /// The provider reports on an operation DEYPAY never submitted.
    UnexpectedObservation,
    /// The provider's reference differs from the one recorded.
    ReferenceMismatch,
    /// Status checks were exhausted without a final answer.
    StatusUnresolved,
    /// No adapter can look the operation up.
    StatusLookupUnsupported,
}

impl ReviewReason {
    pub const fn as_str(&self) -> &'static str {
        match self {
            Self::Contradiction => "CONTRADICTION",
            Self::Reversal => "REVERSAL",
            Self::IndeterminateStatus => "INDETERMINATE_STATUS",
            Self::UnexpectedObservation => "UNEXPECTED_OBSERVATION",
            Self::ReferenceMismatch => "REFERENCE_MISMATCH",
            Self::StatusUnresolved => "STATUS_UNRESOLVED",
            Self::StatusLookupUnsupported => "STATUS_LOOKUP_UNSUPPORTED",
        }
    }
}

/// What an observation does to an operation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Decision {
    /// Move to this state.
    Transition(OperationState),
    /// Nothing changes: consistent, out of order or weaker information.
    Unchanged,
    /// The state stays and the operation is flagged for review.
    Review(ReviewReason),
    /// The operation is being submitted; observe it again later.
    Defer,
}

/// Applies an observation to an operation in `state`. Weaker or contradicting
/// information never replaces what is recorded: a contradiction flags the
/// operation for review and leaves its state alone.
pub const fn decide(state: OperationState, observation: Observation) -> Decision {
    match state {
        OperationState::Submitting => Decision::Defer,
        OperationState::Created | OperationState::Validated | OperationState::Ready => {
            match observation {
                Observation::NotFound => Decision::Unchanged,
                _ => Decision::Review(ReviewReason::UnexpectedObservation),
            }
        }
        OperationState::Submitted | OperationState::Pending | OperationState::Unknown => {
            match observation {
                Observation::InProgress => match state {
                    OperationState::Pending => Decision::Unchanged,
                    _ => Decision::Transition(OperationState::Pending),
                },
                Observation::Succeeded => Decision::Transition(OperationState::Confirmed),
                Observation::Failed => Decision::Transition(OperationState::Failed),
                Observation::Reversed => Decision::Review(ReviewReason::Reversal),
                Observation::Indeterminate => Decision::Review(ReviewReason::IndeterminateStatus),
                Observation::NotFound => Decision::Unchanged,
            }
        }
        OperationState::Confirmed => match observation {
            Observation::Failed => Decision::Review(ReviewReason::Contradiction),
            Observation::Reversed => Decision::Review(ReviewReason::Reversal),
            Observation::Indeterminate => Decision::Review(ReviewReason::IndeterminateStatus),
            Observation::InProgress | Observation::Succeeded | Observation::NotFound => {
                Decision::Unchanged
            }
        },
        OperationState::Failed => match observation {
            Observation::Succeeded => Decision::Review(ReviewReason::Contradiction),
            Observation::Reversed => Decision::Review(ReviewReason::Reversal),
            Observation::Indeterminate => Decision::Review(ReviewReason::IndeterminateStatus),
            Observation::InProgress | Observation::Failed | Observation::NotFound => {
                Decision::Unchanged
            }
        },
        OperationState::Rejected => match observation {
            Observation::NotFound => Decision::Unchanged,
            _ => Decision::Review(ReviewReason::Contradiction),
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_round_trip() {
        for state in OperationState::ALL {
            assert_eq!(OperationState::parse(state.as_str()), Some(state));
        }
        for observation in Observation::ALL {
            assert_eq!(Observation::parse(observation.as_str()), Some(observation));
        }
        assert_eq!(OperationState::parse("submitted"), None);
        assert_eq!(
            ProviderEnvironment::parse("production"),
            Some(ProviderEnvironment::Production)
        );
        assert_eq!(ProviderEnvironment::parse("live"), None);
    }

    #[test]
    fn terminal_states_have_no_exit_and_uncertainty_is_never_resubmitted() {
        for from in OperationState::ALL {
            for to in OperationState::ALL {
                if from.is_terminal() {
                    assert!(!from.allows(to), "{from:?} -> {to:?}");
                }
                // Only a claim that certainly never reached the provider goes back to Ready.
                if to == OperationState::Ready {
                    assert_eq!(
                        from.allows(to),
                        matches!(from, OperationState::Validated | OperationState::Submitting),
                        "{from:?} -> Ready"
                    );
                }
                if to == OperationState::Submitting {
                    assert_eq!(from.allows(to), from == OperationState::Ready, "{from:?}");
                }
            }
        }
        assert!(!OperationState::Unknown.allows(OperationState::Rejected));
        assert!(!OperationState::Submitted.allows(OperationState::Unknown));
    }

    #[test]
    fn observations_only_take_allowed_transitions_and_never_downgrade() {
        for state in OperationState::ALL {
            for observation in Observation::ALL {
                match decide(state, observation) {
                    Decision::Transition(next) => {
                        assert!(state.allows(next), "{state:?} + {observation:?}")
                    }
                    Decision::Defer => assert_eq!(state, OperationState::Submitting),
                    Decision::Unchanged | Decision::Review(_) => {}
                }
                if state.is_terminal() {
                    assert!(
                        !matches!(decide(state, observation), Decision::Transition(_)),
                        "{state:?} + {observation:?}"
                    );
                }
                if observation == Observation::NotFound {
                    assert!(
                        matches!(
                            decide(state, observation),
                            Decision::Unchanged | Decision::Defer
                        ),
                        "{state:?}: not found is never evidence"
                    );
                }
            }
        }
        assert_eq!(
            decide(OperationState::Confirmed, Observation::Failed),
            Decision::Review(ReviewReason::Contradiction)
        );
        assert_eq!(
            decide(OperationState::Confirmed, Observation::InProgress),
            Decision::Unchanged
        );
        assert_eq!(
            decide(OperationState::Unknown, Observation::Succeeded),
            Decision::Transition(OperationState::Confirmed)
        );
        assert_eq!(
            decide(OperationState::Ready, Observation::Succeeded),
            Decision::Review(ReviewReason::UnexpectedObservation)
        );
    }
}
