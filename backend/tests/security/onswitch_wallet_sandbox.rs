//! Real OnSwitch sandbox wallet acceptance (custodial provisioning evidence).
//!
//! Ignored in ordinary CI. It runs only from the manually dispatched
//! "OnSwitch sandbox acceptance" workflow when its `wallet_lifecycle` input is
//! true, with the sandbox key from the protected `onswitch-sandbox`
//! environment. Without the key it fails instead of passing silently.
//!
//! It creates ONE empty sandbox wallet named `deypay-acceptance-<random>` and
//! then only reads: nothing is funded, transferred or signed. The private key
//! never leaves this process: it is checked against the addresses OnSwitch
//! reports and never printed. The printed summary is the recorded evidence;
//! it contains no key and no provider payload.
use deypay_custody::onswitch::{WalletApi, WalletApiConfig};
use deypay_custody::provisioning::key_controls;
use deypay_finops::withdrawals::service::TransferProvider;
use deypay_providers::onswitch::{OnSwitch, OnSwitchConfig, ServiceKey};
use deypay_shared::config::Environment;
use deypay_shared::types::wallet::ChainFamily;

fn random_hex() -> String {
    let mut bytes = [0u8; 8];
    getrandom::getrandom(&mut bytes).expect("operating-system randomness");
    hex::encode(bytes)
}

#[tokio::test]
#[ignore = "real OnSwitch sandbox: run by the OnSwitch sandbox acceptance workflow (wallet_lifecycle)"]
async fn onswitch_sandbox_wallet_lifecycle() {
    let key = std::env::var("ONSWITCH_SANDBOX_SERVICE_KEY")
        .expect("ONSWITCH_SANDBOX_SERVICE_KEY is required for sandbox acceptance");
    // Webhooks for this throwaway wallet go to a reserved domain, never to a
    // DEYPAY listener, unless the environment names an acceptance listener.
    let callback = std::env::var("ONSWITCH_SANDBOX_CALLBACK_URL")
        .unwrap_or_else(|_| "https://example.com/deypay-acceptance".into());
    let config = WalletApiConfig::read(Environment::Staging, |name| match name {
        "ONSWITCH_ENABLED" => Some("true".into()),
        "ONSWITCH_ENVIRONMENT" => Some("sandbox".into()),
        "ONSWITCH_SERVICE_KEY" => Some(key.clone()),
        "ONSWITCH_WALLET_CALLBACK_URL" => Some(callback.clone()),
        _ => None,
    })
    .expect("the sandbox wallet configuration is valid")
    .expect("the wallet client is enabled");
    let api = WalletApi::new(&config).expect("the OnSwitch wallet client is configured");
    let mut evidence = Vec::new();

    // POST /wallet/create: one wallet, its addresses and its key.
    let name = format!("deypay-acceptance-{}", random_hex());
    let created = api
        .create(&name)
        .await
        .expect("POST /wallet/create answers the authorized sandbox key");
    let id = created.wallet.id.clone();
    let networks: Vec<&str> = created
        .wallet
        .addresses
        .keys()
        .map(String::as_str)
        .collect();
    evidence.push(format!(
        "POST /wallet/create: created, addresses for {networks:?}"
    ));
    let polygon = created
        .wallet
        .addresses
        .get("POLYGON")
        .expect("a POLYGON address is reported")
        .clone();
    assert!(
        key_controls(ChainFamily::Evm, &polygon, &created.private_key),
        "the issued key must derive the POLYGON address (secp256k1)"
    );
    evidence.push("issued key derives the POLYGON address (secp256k1): yes".into());
    // Undocumented: whether the same key controls the Solana address. DEYPAY
    // binds Solana custody only when it does (KEY_DOES_NOT_CONTROL_ADDRESS otherwise).
    match created.wallet.addresses.get("SOLANA") {
        Some(address) => evidence.push(format!(
            "issued key derives the SOLANA address as an Ed25519 seed: {}",
            if key_controls(ChainFamily::Solana, address, &created.private_key) {
                "yes"
            } else {
                "NO (Solana custody stays fail-closed)"
            }
        )),
        None => evidence.push("no SOLANA address reported".into()),
    }

    // GET /wallet/{id} and GET /wallets?name=: the mapping DEYPAY verifies.
    let (read, _) = api.wallet(&id).await.expect("GET /wallet/{id}");
    assert_eq!(
        read.addresses, created.wallet.addresses,
        "GET /wallet/{{id}} reports the created addresses"
    );
    evidence.push("GET /wallet/{id}: same addresses as at creation".into());
    let named = api.wallets_named(&name).await.expect("GET /wallets?name=");
    assert_eq!(named.len(), 1, "exactly one wallet carries the new name");
    assert_eq!(named[0].id, id);
    evidence.push("GET /wallets?name=: exactly one match, the created wallet".into());

    // POST /wallet/export: the recovery path returns a key for the same wallet.
    let exported = api.export(&id).await.expect("POST /wallet/export");
    assert!(
        key_controls(ChainFamily::Evm, &polygon, &exported),
        "the exported key must derive the POLYGON address"
    );
    evidence.push("POST /wallet/export: key derives the POLYGON address".into());

    // Reads through the withdrawal adapter: no transfer is attempted.
    let provider = OnSwitch::new(&OnSwitchConfig::sandbox(
        ServiceKey::new(key).expect("the sandbox service key is well formed"),
    ))
    .expect("the OnSwitch client is configured");
    match provider.balance(&id).await {
        Ok(entries) => evidence.push(format!(
            "GET /wallet/{{id}}/balance: {} breakdown entries, all zero: {}",
            entries.len(),
            entries
                .iter()
                .all(|(_, amount)| amount.trim_start_matches(['0', '.']).is_empty())
        )),
        Err(error) => evidence.push(format!("GET /wallet/{{id}}/balance: {error}")),
    }
    match provider.history(&id, 1).await {
        Ok(page) => evidence.push(format!(
            "GET /wallet/{{id}}/transactions: {} entries, more pages: {}",
            page.value.0.len(),
            page.value.1
        )),
        Err(error) => evidence.push(format!("GET /wallet/{{id}}/transactions: {error}")),
    }
    for asset in ["polygon:usdc", "solana:usdc"] {
        match provider.fee_estimate(&id, asset, "1").await {
            Ok(fee) => evidence.push(format!(
                "POST /wallet/fee {asset} 1: estimated {} USD",
                fee.value
            )),
            Err(error) => evidence.push(format!("POST /wallet/fee {asset} 1: {error}")),
        }
    }

    println!("OnSwitch sandbox wallet acceptance evidence:");
    for line in evidence {
        println!("  {line}");
    }
}
