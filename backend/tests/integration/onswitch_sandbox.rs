//! Real OnSwitch sandbox acceptance (IMP-P8-013).
//!
//! Ignored in ordinary CI. It needs the rotated sandbox service key, which
//! only the protected `onswitch-sandbox` GitHub environment holds, and it runs
//! only through the manually dispatched "OnSwitch sandbox acceptance"
//! workflow. Without the key it fails instead of passing silently.
//!
//! Every request is a documented read: nothing is created, moved or signed.
//! The printed summary is the recorded evidence; it contains no key and no
//! provider payload, only documented identifiers and answer categories.
use deypay_providers::contracts::operations::{AssetCatalog, Observation, ProviderErrorKind};
use deypay_providers::contracts::payments::PaymentProvider;
use deypay_providers::onswitch::{OnSwitch, OnSwitchConfig, ServiceKey};

/// The documented assets DEYPAY plans to support first (`stablecoins.md`).
const PLANNED: [(&str, &str, &str); 4] = [
    (
        "solana:usdc",
        "USDC",
        "EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v",
    ),
    (
        "solana:usdt",
        "USDT",
        "Es9vMFrzaCERmJfrF4H2FYD4KCoNkY11McCe8BenwNYB",
    ),
    (
        "polygon:usdc",
        "USDC",
        "0x3c499c542cef5e3811e1192ce70d8cc03d5c3359",
    ),
    (
        "polygon:usdt",
        "USDT",
        "0xc2132d05d31c914a87c6611c10748aeb04b58e8f",
    ),
];

fn random_bytes() -> [u8; 16] {
    let mut bytes = [0u8; 16];
    getrandom::getrandom(&mut bytes).expect("operating-system randomness");
    bytes
}

fn sandbox() -> OnSwitch {
    let key = std::env::var("ONSWITCH_SANDBOX_SERVICE_KEY")
        .expect("ONSWITCH_SANDBOX_SERVICE_KEY is required for sandbox acceptance");
    let key = ServiceKey::new(key).expect("the sandbox service key is well formed");
    OnSwitch::new(&OnSwitchConfig::sandbox(key)).expect("the OnSwitch client is configured")
}

#[tokio::test]
#[ignore = "real OnSwitch sandbox: run by the OnSwitch sandbox acceptance workflow"]
async fn onswitch_sandbox_read_only_acceptance() {
    let client = sandbox();
    let mut evidence = Vec::new();

    // Authentication and the asset catalogue (GET /asset).
    let assets = client
        .supported_assets()
        .await
        .expect("GET /asset answers the authorized sandbox key");
    evidence.push(format!(
        "GET /asset: authenticated, {} assets listed",
        assets.len()
    ));
    for (id, symbol, contract) in PLANNED {
        match assets.iter().find(|asset| asset.provider_asset_id == id) {
            Some(asset) => {
                // A different contract or precision must never reach DEYPAY's registry.
                assert_eq!((asset.symbol.as_str(), asset.decimals), (symbol, 6), "{id}");
                assert!(
                    asset.token_contract.eq_ignore_ascii_case(contract),
                    "{id}: {}",
                    asset.token_contract
                );
                evidence.push(format!(
                    "{id}: listed, decimals {}, contract as documented, wallet {:?}, offramp {:?}, onramp {:?}",
                    asset.decimals, asset.wallet_supported, asset.offramp_supported, asset.onramp_supported
                ));
            }
            None => evidence.push(format!("{id}: NOT LISTED in the sandbox")),
        }
    }

    // An unknown payment reference (GET /payment/status): the answer is
    // undocumented, so it is recorded; it must never look final.
    let unknown = uuid::Builder::from_random_bytes(random_bytes()).into_uuid();
    match client.payment_status(unknown).await {
        Ok(report) => {
            assert!(
                !matches!(
                    report.observation,
                    Observation::Succeeded | Observation::Failed
                ),
                "an unknown reference must not look settled: {:?}",
                report.observation
            );
            evidence.push(format!(
                "unknown payment reference: answered {:?}",
                report.observation
            ));
        }
        Err(error) => evidence.push(format!(
            "unknown payment reference: {error} (delivery {:?})",
            error.delivery
        )),
    }

    // A wrong key is refused.
    let wrong_key = ServiceKey::new(format!("invalid-{}", hex::encode(random_bytes()))).unwrap();
    let error = OnSwitch::new(&OnSwitchConfig::sandbox(wrong_key))
        .unwrap()
        .supported_assets()
        .await
        .expect_err("an invalid service key must be refused");
    assert!(
        matches!(
            error.kind,
            ProviderErrorKind::Authentication
                | ProviderErrorKind::Authorization
                | ProviderErrorKind::InvalidRequest
                | ProviderErrorKind::Rejected
        ),
        "{error}"
    );
    evidence.push(format!("invalid service key: refused with {error}"));

    println!("OnSwitch sandbox acceptance evidence:");
    for line in evidence {
        println!("  {line}");
    }
}

/// The Nigerian institution directory (GET /institution?country=NG), a
/// documented read. Codes and names are public directory data; they are
/// printed so bank-logo assets can be named by the provider's exact codes
/// (frontend/lib/bank-logos.ts). Codes are strings: leading zeros are kept.
#[tokio::test]
#[ignore = "real OnSwitch sandbox: run by the OnSwitch sandbox acceptance workflow"]
async fn onswitch_sandbox_institution_directory() {
    let client = sandbox();
    let directory = client
        .institutions("NG")
        .await
        .expect("GET /institution?country=NG answers the authorized sandbox key")
        .value;
    assert!(
        !directory.is_empty(),
        "the Nigerian directory lists institutions"
    );
    for institution in &directory {
        assert!(
            !institution.code.is_empty()
                && institution.code.chars().all(|c| c.is_ascii_alphanumeric()),
            "institution code {:?}",
            institution.code
        );
    }
    println!(
        "OnSwitch NG institution directory ({} institutions):",
        directory.len()
    );
    for institution in directory {
        println!("INSTITUTION	{}	{}", institution.code, institution.name);
    }
}
