//! Stablecoin deposit lifecycle (ledger spec §25.2, API §38.3;
//! IMP-P9-003/004/008). It mirrors `deposits.guard_deposit` in migration
//! `202612021001_stablecoin_deposits.sql`, which stays authoritative; a
//! PostgreSQL test compares the two over every pair of states.

/// Internal deposit state. Only `Credited` (and the review states that follow
/// it) carries a ledger credit.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DepositStatus {
    /// Observed; no chain evidence yet.
    Detected,
    /// Included on chain; not yet final under the network's policy.
    Confirming,
    /// Final; waiting for a compliance decision and crediting.
    Screening,
    /// Credited to the customer's available balance exactly once.
    Credited,
    /// Held for an operator: an anomaly, a customer restriction or a refused posting.
    UnderReview,
    /// Screening rejected it; never credited.
    Rejected,
    /// The chain shows the transfer did not happen; never credited.
    Failed,
    /// Credited, then contradicted by chain evidence.
    ReorgReview,
    /// Its credit was reversed by an approved compensating journal.
    Reversed,
}

impl DepositStatus {
    pub const ALL: [Self; 9] = [
        Self::Detected,
        Self::Confirming,
        Self::Screening,
        Self::Credited,
        Self::UnderReview,
        Self::Rejected,
        Self::Failed,
        Self::ReorgReview,
        Self::Reversed,
    ];

    pub fn parse(value: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|status| status.as_db() == value)
    }

    pub const fn as_db(self) -> &'static str {
        match self {
            Self::Detected => "DETECTED",
            Self::Confirming => "CONFIRMING",
            Self::Screening => "SCREENING",
            Self::Credited => "CREDITED",
            Self::UnderReview => "UNDER_REVIEW",
            Self::Rejected => "REJECTED",
            Self::Failed => "FAILED",
            Self::ReorgReview => "REORG_REVIEW",
            Self::Reversed => "REVERSED",
        }
    }

    /// The public transaction status (API §38.3).
    pub const fn public_status(self) -> &'static str {
        match self {
            Self::Detected | Self::Confirming | Self::Screening => "pending",
            Self::Credited => "completed",
            Self::Rejected | Self::Failed => "failed",
            Self::UnderReview | Self::ReorgReview => "under_review",
            Self::Reversed => "reversed",
        }
    }

    /// The progress step a customer sees. Review and rejection reasons are
    /// never exposed: screening outcomes must not be disclosed to customers.
    pub const fn stage(self) -> &'static str {
        match self {
            Self::Detected => "detected",
            Self::Confirming => "confirming",
            Self::Screening => "checking",
            Self::Credited => "credited",
            Self::UnderReview | Self::ReorgReview => "under_review",
            Self::Rejected | Self::Failed => "failed",
            Self::Reversed => "reversed",
        }
    }

    /// No further change is possible.
    pub const fn is_terminal(self) -> bool {
        matches!(self, Self::Rejected | Self::Failed | Self::Reversed)
    }

    /// Allowed status changes.
    pub const fn can_become(self, next: Self) -> bool {
        use DepositStatus::*;
        matches!(
            (self, next),
            (
                Detected,
                Confirming | Screening | UnderReview | Rejected | Failed
            ) | (Confirming, Screening | UnderReview | Rejected | Failed)
                | (Screening, Credited | UnderReview | Rejected)
                | (
                    UnderReview,
                    Detected | Confirming | Screening | Rejected | Failed
                )
                | (Credited, ReorgReview)
                | (ReorgReview, Credited | Reversed)
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn statuses_round_trip_and_map_to_public_states() {
        for status in DepositStatus::ALL {
            assert_eq!(DepositStatus::parse(status.as_db()), Some(status));
        }
        assert_eq!(DepositStatus::parse("credited"), None);
        assert_eq!(DepositStatus::Detected.public_status(), "pending");
        assert_eq!(DepositStatus::Screening.public_status(), "pending");
        assert_eq!(DepositStatus::Credited.public_status(), "completed");
        assert_eq!(DepositStatus::Rejected.public_status(), "failed");
        assert_eq!(DepositStatus::ReorgReview.public_status(), "under_review");
        assert_eq!(DepositStatus::Reversed.public_status(), "reversed");
        // A screening rejection looks like any other failure to the customer.
        assert_eq!(
            DepositStatus::Rejected.stage(),
            DepositStatus::Failed.stage()
        );
        assert_eq!(
            DepositStatus::ReorgReview.stage(),
            DepositStatus::UnderReview.stage()
        );
    }

    #[test]
    fn only_screened_final_deposits_reach_credit_and_terminal_states_stay() {
        use DepositStatus::*;
        let into_credit: Vec<_> = DepositStatus::ALL
            .into_iter()
            .filter(|from| from.can_become(Credited))
            .collect();
        assert_eq!(into_credit, vec![Screening, ReorgReview]);
        for terminal in DepositStatus::ALL.into_iter().filter(|s| s.is_terminal()) {
            for next in DepositStatus::ALL {
                assert!(!terminal.can_become(next), "{terminal:?} → {next:?}");
            }
        }
        assert!(
            !Credited.can_become(Reversed),
            "a reversal follows reorg review"
        );
        assert!(!Detected.can_become(Credited));
        assert!(!Confirming.can_become(Credited));
    }
}
