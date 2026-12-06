//! Custody rules (secure custody foundation). They mirror the PostgreSQL
//! constraints in migration `202612020001_secure_custody.sql`, which remain
//! authoritative; these give the custody signer the same answers early.

use deypay_shared::types::wallet::ChainFamily;
use uuid::Uuid;

macro_rules! identity {
    ($(#[$doc:meta])* $name:ident) => {
        $(#[$doc])*
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
        pub struct $name(Uuid);

        impl $name {
            pub const fn new(id: Uuid) -> Self {
                Self(id)
            }

            pub const fn get(self) -> Uuid {
                self.0
            }
        }
    };
}

identity!(
    /// The sealed key of one on-chain address on one network.
    WalletKeyId
);
identity!(
    /// A root-key reference: the key itself stays in its protector.
    RootKeyId
);
identity!(
    /// A transaction-bound, single-use permission to sign.
    SigningAuthorizationId
);
identity!(
    /// A dual-controlled custody request.
    CustodyApprovalId
);
identity!(
    /// The customer a key, authorization or freeze belongs to.
    CustomerId
);
identity!(
    /// A blockchain network in the wallet registry.
    NetworkId
);

/// The signature scheme of a wallet key. Each chain family has exactly one;
/// a key for one family is never assumed to serve another.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KeyAlgorithm {
    /// Solana accounts.
    Ed25519,
    /// EVM accounts.
    Secp256k1,
}

impl KeyAlgorithm {
    pub const fn for_family(family: ChainFamily) -> Self {
        match family {
            ChainFamily::Solana => Self::Ed25519,
            ChainFamily::Evm => Self::Secp256k1,
        }
    }

    /// The only family whose accounts this algorithm controls.
    pub const fn family(self) -> ChainFamily {
        match self {
            Self::Ed25519 => ChainFamily::Solana,
            Self::Secp256k1 => ChainFamily::Evm,
        }
    }

    pub fn parse(value: &str) -> Option<Self> {
        match value {
            "ED25519" => Some(Self::Ed25519),
            "SECP256K1" => Some(Self::Secp256k1),
            _ => None,
        }
    }

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Ed25519 => "ED25519",
            Self::Secp256k1 => "SECP256K1",
        }
    }
}

/// Where a wallet key stands. Only `Active` signs; `Compromised` is final.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KeyLifecycle {
    PendingImport,
    ImportedEncrypted,
    Active,
    SigningSuspended,
    RotationPending,
    RecoveryRequired,
    Retired,
    Compromised,
}

impl KeyLifecycle {
    pub const ALL: [Self; 8] = [
        Self::PendingImport,
        Self::ImportedEncrypted,
        Self::Active,
        Self::SigningSuspended,
        Self::RotationPending,
        Self::RecoveryRequired,
        Self::Retired,
        Self::Compromised,
    ];

    pub fn parse(value: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|state| state.as_str() == value)
    }

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::PendingImport => "PENDING_IMPORT",
            Self::ImportedEncrypted => "IMPORTED_ENCRYPTED",
            Self::Active => "ACTIVE",
            Self::SigningSuspended => "SIGNING_SUSPENDED",
            Self::RotationPending => "ROTATION_PENDING",
            Self::RecoveryRequired => "RECOVERY_REQUIRED",
            Self::Retired => "RETIRED",
            Self::Compromised => "COMPROMISED",
        }
    }

    pub const fn can_sign(self) -> bool {
        matches!(self, Self::Active)
    }

    /// Whether sealed key material exists in this state (a retired or
    /// compromised record may have been abandoned before import).
    pub const fn holds_key_material(self) -> bool {
        matches!(
            self,
            Self::ImportedEncrypted
                | Self::Active
                | Self::SigningSuspended
                | Self::RotationPending
                | Self::RecoveryRequired
        )
    }

    /// The allowed lifecycle changes; mirrors `custody.key_transition_allowed`.
    /// An import never activates itself and a compromised key never returns.
    pub const fn allows(self, next: Self) -> bool {
        use KeyLifecycle::*;
        matches!(
            (self, next),
            (PendingImport, ImportedEncrypted | Retired)
                | (
                    ImportedEncrypted,
                    Active | RecoveryRequired | Retired | Compromised
                )
                | (
                    Active,
                    SigningSuspended | RotationPending | RecoveryRequired | Retired | Compromised
                )
                | (
                    SigningSuspended,
                    Active | RotationPending | RecoveryRequired | Retired | Compromised
                )
                | (RotationPending, RecoveryRequired | Retired | Compromised)
                | (RecoveryRequired, ImportedEncrypted | Retired | Compromised)
                | (Retired, Compromised)
        )
    }
}

/// The scope of an emergency freeze. A freeze never lifts itself.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FreezeScope {
    Global,
    Customer,
    WalletKey,
    Network,
    AssetNetwork,
}

impl FreezeScope {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Global => "GLOBAL",
            Self::Customer => "CUSTOMER",
            Self::WalletKey => "WALLET_KEY",
            Self::Network => "NETWORK",
            Self::AssetNetwork => "ASSET_NETWORK",
        }
    }
}

/// A dual-controlled custody action.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CustodyAction {
    ActivateKey,
    ResumeKey,
    BeginKeyRotation,
    RetireKey,
    MarkCompromised,
    LiftFreeze,
    RotateDataKey,
    RewrapRootKey,
    VerifyRecovery,
}

impl CustodyAction {
    pub const ALL: [Self; 9] = [
        Self::ActivateKey,
        Self::ResumeKey,
        Self::BeginKeyRotation,
        Self::RetireKey,
        Self::MarkCompromised,
        Self::LiftFreeze,
        Self::RotateDataKey,
        Self::RewrapRootKey,
        Self::VerifyRecovery,
    ];

    pub fn parse(value: &str) -> Option<Self> {
        Self::ALL
            .into_iter()
            .find(|action| action.as_str() == value)
    }

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::ActivateKey => "ACTIVATE_KEY",
            Self::ResumeKey => "RESUME_KEY",
            Self::BeginKeyRotation => "BEGIN_KEY_ROTATION",
            Self::RetireKey => "RETIRE_KEY",
            Self::MarkCompromised => "MARK_COMPROMISED",
            Self::LiftFreeze => "LIFT_FREEZE",
            Self::RotateDataKey => "ROTATE_DATA_KEY",
            Self::RewrapRootKey => "REWRAP_ROOT_KEY",
            Self::VerifyRecovery => "VERIFY_RECOVERY",
        }
    }

    /// Actions the custody signer carries out after approval, because they
    /// need the root key; the others take effect when approved.
    pub const fn executed_by_signer(self) -> bool {
        matches!(
            self,
            Self::RotateDataKey | Self::RewrapRootKey | Self::VerifyRecovery
        )
    }
}

/// The custody signer's decision on one authorization.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SigningDecision {
    /// Every check passed in this transaction: sign and record.
    Sign,
    /// Blocked for now (freeze, suspension, restriction, no activation).
    Defer,
    /// Refused for good and recorded.
    Refused,
    /// Expired and recorded.
    Expired,
    /// Unknown, already decided, or being decided by another signer.
    Unavailable,
}

impl SigningDecision {
    pub fn parse(value: &str) -> Option<Self> {
        match value {
            "SIGN" => Some(Self::Sign),
            "DEFER" => Some(Self::Defer),
            "REFUSED" => Some(Self::Refused),
            "EXPIRED" => Some(Self::Expired),
            "UNAVAILABLE" => Some(Self::Unavailable),
            _ => None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SQL_TRANSITIONS: [(&str, &str); 23] = [
        ("PENDING_IMPORT", "IMPORTED_ENCRYPTED"),
        ("PENDING_IMPORT", "RETIRED"),
        ("IMPORTED_ENCRYPTED", "ACTIVE"),
        ("IMPORTED_ENCRYPTED", "RECOVERY_REQUIRED"),
        ("IMPORTED_ENCRYPTED", "RETIRED"),
        ("IMPORTED_ENCRYPTED", "COMPROMISED"),
        ("ACTIVE", "SIGNING_SUSPENDED"),
        ("ACTIVE", "ROTATION_PENDING"),
        ("ACTIVE", "RECOVERY_REQUIRED"),
        ("ACTIVE", "RETIRED"),
        ("ACTIVE", "COMPROMISED"),
        ("SIGNING_SUSPENDED", "ACTIVE"),
        ("SIGNING_SUSPENDED", "ROTATION_PENDING"),
        ("SIGNING_SUSPENDED", "RECOVERY_REQUIRED"),
        ("SIGNING_SUSPENDED", "RETIRED"),
        ("SIGNING_SUSPENDED", "COMPROMISED"),
        ("ROTATION_PENDING", "RECOVERY_REQUIRED"),
        ("ROTATION_PENDING", "RETIRED"),
        ("ROTATION_PENDING", "COMPROMISED"),
        ("RECOVERY_REQUIRED", "IMPORTED_ENCRYPTED"),
        ("RECOVERY_REQUIRED", "RETIRED"),
        ("RECOVERY_REQUIRED", "COMPROMISED"),
        ("RETIRED", "COMPROMISED"),
    ];

    #[test]
    fn the_lifecycle_matches_the_database_table_exactly() {
        for from in KeyLifecycle::ALL {
            for to in KeyLifecycle::ALL {
                let listed = SQL_TRANSITIONS.contains(&(from.as_str(), to.as_str()));
                assert_eq!(
                    from.allows(to),
                    listed,
                    "{} → {}",
                    from.as_str(),
                    to.as_str()
                );
            }
        }
    }

    #[test]
    fn an_import_never_activates_itself_and_a_compromise_is_final() {
        assert!(!KeyLifecycle::PendingImport.allows(KeyLifecycle::Active));
        assert!(KeyLifecycle::PendingImport.allows(KeyLifecycle::ImportedEncrypted));
        for next in KeyLifecycle::ALL {
            assert!(!KeyLifecycle::Compromised.allows(next), "{}", next.as_str());
        }
        assert!(!KeyLifecycle::RecoveryRequired.allows(KeyLifecycle::Active));
        assert!(!KeyLifecycle::Retired.allows(KeyLifecycle::Active));
    }

    #[test]
    fn only_an_active_key_signs() {
        let signing: Vec<_> = KeyLifecycle::ALL
            .into_iter()
            .filter(|state| state.can_sign())
            .collect();
        assert_eq!(signing, [KeyLifecycle::Active]);
    }

    #[test]
    fn names_round_trip() {
        for state in KeyLifecycle::ALL {
            assert_eq!(KeyLifecycle::parse(state.as_str()), Some(state));
        }
        for action in CustodyAction::ALL {
            assert_eq!(CustodyAction::parse(action.as_str()), Some(action));
        }
        for algorithm in [KeyAlgorithm::Ed25519, KeyAlgorithm::Secp256k1] {
            assert_eq!(KeyAlgorithm::parse(algorithm.as_str()), Some(algorithm));
        }
        assert_eq!(KeyLifecycle::parse("active"), None);
        assert_eq!(SigningDecision::parse("SIGN"), Some(SigningDecision::Sign));
        assert_eq!(SigningDecision::parse("sign"), None);
    }

    #[test]
    fn each_family_has_its_own_algorithm() {
        for family in [ChainFamily::Solana, ChainFamily::Evm] {
            assert_eq!(KeyAlgorithm::for_family(family).family(), family);
        }
        assert_eq!(
            KeyAlgorithm::for_family(ChainFamily::Solana),
            KeyAlgorithm::Ed25519
        );
        assert_eq!(
            KeyAlgorithm::for_family(ChainFamily::Evm),
            KeyAlgorithm::Secp256k1
        );
    }

    #[test]
    fn only_root_key_work_waits_for_the_signer() {
        let deferred: Vec<_> = CustodyAction::ALL
            .into_iter()
            .filter(|action| action.executed_by_signer())
            .collect();
        assert_eq!(
            deferred,
            [
                CustodyAction::RotateDataKey,
                CustodyAction::RewrapRootKey,
                CustodyAction::VerifyRecovery
            ]
        );
    }
}
