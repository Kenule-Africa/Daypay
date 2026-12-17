use std::{
    collections::BTreeMap,
    env, fs, io,
    os::unix::fs::{PermissionsExt, chown},
    path::{Path, PathBuf},
    process::{Command, Stdio},
};
use url::Url;
pub mod relay;

pub const ROOT: &str = "/run/deypay";
pub const GATEWAY: u32 = 10108;
/// Mount point of the local email outbox volume (local and test only).
pub const OUTBOX: &str = "/var/lib/deypay/outbox";
pub struct Lane {
    pub name: &'static str,
    pub uid: u32,
    pub binary: &'static str,
    pub keys: &'static [&'static str],
    pub pool: u32,
}
const CORE_KEYS: &[&str] = &[
    "DEYPAY_LOGIN_MODE",
    "DEYPAY_LOGIN_ORIGIN",
    "DEYPAY_AUTH_RELEASE",
    "DEYPAY_REGISTRATION_MODE",
    "DEYPAY_REGISTRATION_ATTEMPTS_PER_MINUTE",
    "DEYPAY_SCREENING_FILE",
    "DEYPAY_SCREENING_SHA256",
    "DEYPAY_SCREENING_VALID_UNTIL_UNIX",
    "DEYPAY_ARGON2_MEMORY_KIB",
    "DEYPAY_ARGON2_ITERATIONS",
    "DEYPAY_ARGON2_LANES",
    "DEYPAY_HASH_CONCURRENCY",
    "EMAIL_VERIFICATION_ENABLED",
    "EMAIL_VERIFY_MAX_GUESSES",
    "EMAIL_VERIFY_REQUESTS_PER_MINUTE",
    "EMAIL_RESEND_COOLDOWN_SECONDS",
    "EMAIL_RESEND_LIMIT_PER_HOUR",
];
const AUTH_KEYS: &[&str] = &[
    "DEYPAY_LOGIN_MODE",
    "DEYPAY_AUTH_RELEASE",
    "DEYPAY_AUTH_SIGNING_KEY_FILE",
    "DEYPAY_SCREENING_FILE",
    "DEYPAY_SCREENING_SHA256",
    "DEYPAY_SCREENING_VALID_UNTIL_UNIX",
    "PASSWORD_RECOVERY_ENABLED",
    "PASSWORD_RESET_COOLDOWN_SECONDS",
    "PASSWORD_RESET_LIMIT_PER_HOUR",
    "PASSWORD_RESET_MAX_GUESSES",
];
const MAIL_KEYS: &[&str] = &[
    "EMAIL_PROVIDER",
    "EMAIL_FROM",
    "EMAIL_VERIFY_TOKEN_KEY",
    "EMAIL_VERIFY_BASE_URL",
    "EMAIL_VERIFY_TTL_SECONDS",
    "EMAIL_RETRY_BASE_SECONDS",
    "EMAIL_VERIFICATION_ENABLED",
    "EMAIL_TIMEOUT_SECONDS",
    "EMAIL_MAX_ATTEMPTS",
    "EMAIL_LEASE_SECONDS",
    "PASSWORD_RECOVERY_ENABLED",
    "PASSWORD_RESET_BASE_URL",
    "PASSWORD_RESET_TOKEN_KEY",
    "PASSWORD_RESET_TTL_SECONDS",
    "RESEND_API_KEY",
    "BREVO_API_KEY",
    "BREVO_SECURITY_SENDER",
    "BREVO_TRANSACTION_SENDER",
    "BREVO_SENDER_NAME",
    "EMAIL_NOTIFICATIONS_ENABLED",
    "EMAIL_NOTIFICATION_BATCH",
    "NOTIFICATION_APP_BASE_URL",
    "NOTIFICATION_ADMIN_BASE_URL",
    "WORKER_POLL_MS",
];
pub const LANES: &[Lane] = &[
    Lane {
        name: "core",
        uid: 10101,
        binary: "deypay-core",
        keys: CORE_KEYS,
        pool: 5,
    },
    Lane {
        name: "auth",
        uid: 10102,
        binary: "deypay-auth",
        keys: AUTH_KEYS,
        pool: 4,
    },
    Lane {
        name: "webhooks",
        uid: 10103,
        binary: "deypay-finops",
        keys: &[
            "ONSWITCH_ENABLED",
            "ONSWITCH_ENVIRONMENT",
            "ONSWITCH_SERVICE_KEY",
            "ONSWITCH_TIMEOUT_SECONDS",
            "BREVO_WEBHOOK_TOKEN",
            "DIDIT_WEBHOOK_SECRET",
        ],
        pool: 2,
    },
    Lane {
        name: "email",
        uid: 10104,
        binary: "deypay-worker",
        keys: MAIL_KEYS,
        pool: 3,
    },
    Lane {
        name: "provider",
        uid: 10105,
        binary: "deypay-worker",
        keys: &[
            "ONSWITCH_ENABLED",
            "ONSWITCH_ENVIRONMENT",
            "ONSWITCH_SERVICE_KEY",
            "ONSWITCH_TIMEOUT_SECONDS",
            "PROVIDER_WORKER_CONCURRENCY",
            "PROVIDER_JOB_LEASE_SECONDS",
            "WORKER_POLL_MS",
        ],
        pool: 3,
    },
    Lane {
        name: "deposits",
        uid: 10107,
        binary: "deypay-worker",
        keys: &[
            "DEPOSIT_CREDITING_ENABLED",
            "DEPOSIT_CREDITING_BATCH",
            "WORKER_POLL_MS",
        ],
        pool: 2,
    },
    Lane {
        name: "withdrawals",
        uid: 10109,
        binary: "deypay-worker",
        keys: &[
            "WITHDRAWAL_EXECUTION_ENABLED",
            "WITHDRAWAL_EXECUTION_BATCH",
            "ONSWITCH_ENABLED",
            "ONSWITCH_ENVIRONMENT",
            "ONSWITCH_SERVICE_KEY",
            "ONSWITCH_TIMEOUT_SECONDS",
            // DEC-059: DEYPAY's verified webhook, sent with each initiation.
            "ONSWITCH_PAYMENT_CALLBACK_URL",
            "WORKER_POLL_MS",
        ],
        pool: 2,
    },
    Lane {
        name: "chain",
        uid: 10110,
        binary: "deypay-worker",
        keys: &[
            "CHAIN_OBSERVER_ENABLED",
            "CHAIN_OBSERVER_BATCH",
            "CHAIN_RPC_TIMEOUT_SECONDS",
            // DEC-061: independent deposit discovery (on unless disabled).
            "DEPOSIT_DISCOVERY_ENABLED",
            "DEPOSIT_DISCOVERY_INTERVAL_SECONDS",
            "DEPOSIT_DISCOVERY_LOOKBACK_BLOCKS",
            "DEPOSIT_DISCOVERY_RANGE_BLOCKS",
            "DEPOSIT_DISCOVERY_ACCOUNT_REFRESH_SECONDS",
            "POLYGON_RPC_URL",
            "SOLANA_RPC_URL",
            "WORKER_POLL_MS",
        ],
        pool: 2,
    },
    Lane {
        name: "custody",
        uid: 10111,
        binary: "deypay-custody-signer",
        keys: &[
            "CUSTODY_KEK_FILE",
            "CUSTODY_KEY_PROTECTOR",
            "CUSTODY_POLL_SECONDS",
            "CUSTODY_PROVISIONING_ENABLED",
            "ONSWITCH_ENABLED",
            "ONSWITCH_ENVIRONMENT",
            "ONSWITCH_SERVICE_KEY",
            "ONSWITCH_WALLET_CALLBACK_URL",
            "ONSWITCH_TIMEOUT_SECONDS",
        ],
        pool: 2,
    },
    // Identity verification (Batch 3): the only lane holding DIDIT_API_KEY.
    Lane {
        name: "kyc",
        uid: 10112,
        binary: "deypay-worker",
        keys: &[
            "DIDIT_API_KEY",
            "DIDIT_WORKFLOW_ID",
            "DIDIT_ENVIRONMENT",
            "DIDIT_CALLBACK_URL",
            "DIDIT_TIMEOUT_SECONDS",
            "WORKER_POLL_MS",
        ],
        pool: 2,
    },
    // Administrative API (Batch 5): the only lane holding the MFA sealing
    // key; its login is a member of deypay_admin_gateway alone.
    Lane {
        name: "admin",
        uid: 10115,
        binary: "deypay-admin",
        keys: &[
            "ADMIN_ORIGIN",
            "ADMIN_RECONCILIATION_ENABLED",
            "ADMIN_RECONCILIATION_POLL_SECONDS",
            "ADMIN_ALERTS_ENABLED",
            "ADMIN_ALERTS_POLL_SECONDS",
            "DEYPAY_RELEASE_REVISION",
        ],
        pool: 3,
    },
];

pub type Settings = BTreeMap<String, BTreeMap<String, String>>;

pub fn settings() -> Result<Settings, &'static str> {
    let mut selected = std::collections::BTreeSet::from(["core".to_string()]);
    let requested = env::var("DEYPAY_LANES").unwrap_or_default();
    if !requested.is_empty() {
        for name in requested.split(',') {
            if !LANES.iter().any(|l| l.name == name) || !selected.insert(name.to_owned()) {
                return Err("Unknown or duplicate runtime lane");
            }
        }
    }
    let mut settings = Settings::new();
    for lane in LANES.iter().filter(|l| selected.contains(l.name)) {
        let prefix = format!("{}_", lane.name.to_ascii_uppercase());
        let mut values = BTreeMap::new();
        for key in lane
            .keys
            .iter()
            .copied()
            .chain(["DATABASE_URL", "DB_MAX_CONNECTIONS"])
        {
            if let Ok(value) = env::var(format!("{prefix}{key}")) {
                values.insert(key.to_owned(), value);
            }
        }
        settings.insert(lane.name.to_owned(), values);
    }
    Ok(settings)
}

pub fn connections(lane: &Lane, values: &BTreeMap<String, String>) -> Result<u32, &'static str> {
    values
        .get("DB_MAX_CONNECTIONS")
        .map(|s| {
            s.parse::<u32>()
                .ok()
                .filter(|n| (1..=100).contains(n))
                .ok_or("Invalid lane connection limit")
        })
        .unwrap_or(Ok(lane.pool))
}

pub fn db_target(dsn: &str) -> Result<(String, String), &'static str> {
    let u = Url::parse(dsn).map_err(|_| "Invalid workload database URL")?;
    if !matches!(u.scheme(), "postgres" | "postgresql")
        || u.username().is_empty()
        || u.path().len() < 2
        || u.path()[1..].contains('/')
        || u.fragment().is_some()
        || u.host_str().is_none()
        || u.query_pairs().any(|(k, v)| {
            !matches!(&*k, "sslmode" | "sslrootcert") || (k == "sslmode" && v != "verify-full")
        })
    {
        return Err("Database target must be an explicit PostgreSQL host, login and database");
    }
    Ok((
        format!(
            "{}:{}{}",
            u.host_str().unwrap(),
            u.port().unwrap_or(5432),
            u.path()
        ),
        u.username().to_owned(),
    ))
}
pub fn directory(path: &Path, uid: u32, gid: u32, mode: u32) -> io::Result<()> {
    if !path.exists() {
        fs::create_dir(path)?;
    }
    if !fs::symlink_metadata(path)?.is_dir() {
        return Err(io::Error::other("Invalid runtime directory"));
    }
    chown(path, Some(uid), Some(gid))?;
    fs::set_permissions(path, fs::Permissions::from_mode(mode))
}
pub fn restricted(uid: u32, binary: &str) -> Command {
    let mut c = Command::new("/usr/bin/setpriv");
    c.env_clear().stdin(Stdio::null());
    if matches!(uid, 10101 | 10102 | 10103 | 10107 | 10115) {
        c.arg(format!("--groups={}", relay::GROUP));
    } else {
        c.arg("--clear-groups");
    }
    c.args([
        "--no-new-privs",
        "--inh-caps=-all",
        "--ambient-caps=-all",
        "--bounding-set=-all",
    ])
    .arg(format!("--reuid={uid}"))
    .arg(format!("--regid={uid}"))
    .args(["/usr/bin/prlimit", "--core=0:0", "--nofile=512:512", "--"]);
    if matches!(uid, 10101 | 10102 | 10103 | 10107 | 10115) {
        c.arg("/usr/local/bin/deypay-unix-only");
    }
    c.arg(binary);
    c
}
pub fn command(
    lane: &Lane,
    values: &BTreeMap<String, String>,
    environment: &str,
    disabled: bool,
) -> Result<Command, &'static str> {
    let dir = PathBuf::from(ROOT).join(lane.name);
    directory(&dir, lane.uid, GATEWAY, 0o2750)
        .map_err(|_| "Cannot create private socket directory")?;
    let _ = fs::remove_file(dir.join("http.sock"));
    if lane.name == "custody" {
        let _ = fs::remove_file(dir.join("ready"));
    }
    let mut c = restricted(lane.uid, &format!("/usr/local/bin/{}", lane.binary));
    c.env("APP_ENV", environment)
        .env("DB_MAX_CONNECTIONS", connections(lane, values)?.to_string())
        .env("TOKIO_WORKER_THREADS", "1")
        .env("SHUTDOWN_GRACE_SECONDS", "70")
        .env("DEYPAY_INTERNAL_SOCKET", dir.join("http.sock"));
    if matches!(lane.uid, 10101 | 10102 | 10103 | 10107 | 10115) {
        c.env("DEYPAY_DB_SOCKET", relay::DIRECTORY);
    }
    if lane.name == "custody" {
        c.env("DEYPAY_CUSTODY_HEALTH_FILE", dir.join("ready"));
    }
    if lane.name == "core" {
        c.env("DEYPAY_REQUIRE_RESTRICTED_ROLE", "1");
    }
    if disabled {
        c.env("DEYPAY_BOUNDARY_DISABLED", "1");
    }
    if lane.binary == "deypay-worker" {
        c.env("WORKER_MODE", lane.name);
    }
    if local_outbox(lane, values, environment)? {
        // Only the email identity may open token-bearing messages.
        directory(Path::new(OUTBOX), lane.uid, lane.uid, 0o700)
            .map_err(|_| "Local email outbox volume unavailable")?;
        c.env("EMAIL_OUTBOX_DIR", OUTBOX);
    }
    for (k, v) in values {
        if k.ends_with("_FILE") && k != "DEYPAY_SCREENING_FILE" {
            return Err("Use the supervisor protected secret inputs");
        }
        c.env(k, v);
    }
    if !disabled {
        let file = match lane.name {
            "auth" => Some(("AUTH_SIGNING_KEY", "DEYPAY_AUTH_SIGNING_KEY_FILE")),
            "custody" => Some(("CUSTODY_KEK", "CUSTODY_KEK_FILE")),
            "admin" => Some(("ADMIN_MFA_KEY", "DEYPAY_ADMIN_MFA_KEY_FILE")),
            _ => None,
        };
        let review_file = (lane.name == "admin" && env::var_os("KYC_EVIDENCE_KEYS").is_some())
            .then_some(("KYC_EVIDENCE_KEYS", "DEYPAY_KYC_EVIDENCE_KEYS_FILE"));
        // DEC-061: the webhook listener seals with the active evidence key;
        // only the administrative process can open older evidence.
        let evidence_file = (matches!(lane.name, "webhooks" | "admin")
            && env::var_os("WEBHOOK_EVIDENCE_KEYS").is_some())
        .then_some(("WEBHOOK_EVIDENCE_KEYS", "DEYPAY_WEBHOOK_EVIDENCE_KEYS_FILE"));
        for (source, key) in file.into_iter().chain(review_file).chain(evidence_file) {
            use std::io::Write;
            use std::os::unix::fs::OpenOptionsExt;
            let value = env::var(source).map_err(|_| "Missing protected workload secret")?;
            // Line-oriented env files cannot hold the KEK set's lines; its
            // versions may be comma-separated instead (no reference or key
            // contains a comma).
            let value = if key == "CUSTODY_KEK_FILE" {
                kek_lines(&value)
            } else if key == "DEYPAY_WEBHOOK_EVIDENCE_KEYS_FILE" {
                evidence_keys_for(lane.name, &value)
            } else {
                value
            };
            let dest = Path::new(ROOT).join(format!("{}-{key}", lane.name));
            if dest.exists() {
                fs::remove_file(&dest).map_err(|_| "Cannot replace protected file")?;
            }
            let mut file = fs::OpenOptions::new()
                .create_new(true)
                .write(true)
                .mode(0o400)
                .open(&dest)
                .map_err(|_| "Cannot create protected file")?;
            file.write_all(value.as_bytes())
                .map_err(|_| "Cannot install protected secret")?;
            chown(&dest, Some(lane.uid), Some(lane.uid))
                .map_err(|_| "Cannot protect workload file")?;
            c.env(key, dest);
        }
    }
    Ok(c)
}
/// One KEK version per line, from a newline- or comma-separated set.
pub fn kek_lines(value: &str) -> String {
    value.replace(',', "\n")
}

/// The webhook evidence keys a lane receives, one per line: the whole set for
/// the administrative process, the active (first) key alone for the webhook
/// listener, which only seals.
pub fn evidence_keys_for(lane: &str, value: &str) -> String {
    let mut keys = value
        .split([',', '\n'])
        .map(str::trim)
        .filter(|k| !k.is_empty());
    if lane == "admin" {
        keys.collect::<Vec<_>>().join("\n")
    } else {
        keys.next().unwrap_or_default().to_owned()
    }
}

/// The private outbox serves only the email workload on a workstation or in tests.
pub fn local_outbox(
    lane: &Lane,
    values: &BTreeMap<String, String>,
    environment: &str,
) -> Result<bool, &'static str> {
    if values.get("EMAIL_PROVIDER").map(String::as_str) != Some("outbox") {
        return Ok(false);
    }
    if lane.name != "email" || !matches!(environment, "local" | "test") {
        return Err("The local email outbox is restricted to the local or test email workload");
    }
    Ok(true)
}
/// Nginx `realip` directives for one edge address. An empty setting trusts no
/// forwarding header. The accepted value is a single IPv4 host or a /24–/32,
/// so a public client cannot widen the trust to the whole internet.
pub fn trusted_proxy_directives(value: Option<&str>) -> Result<String, &'static str> {
    let Some(value) = value.map(str::trim).filter(|value| !value.is_empty()) else {
        return Ok(String::new());
    };
    if value
        .bytes()
        .any(|b| !(b.is_ascii_digit() || b == b'.' || b == b'/'))
    {
        return Err("Invalid trusted proxy");
    }
    let (addr, prefix) = value.split_once('/').unwrap_or((value, "32"));
    if prefix.len() > 2 || (prefix.starts_with('0') && prefix != "0") {
        return Err("Invalid trusted proxy");
    }
    let prefix: u8 = prefix.parse().map_err(|_| "Invalid trusted proxy")?;
    if !(24..=32).contains(&prefix) {
        return Err("Trusted proxy must be a /24 to /32");
    }
    let octets: Vec<&str> = addr.split('.').collect();
    if octets.len() != 4 {
        return Err("Invalid trusted proxy");
    }
    for octet in octets {
        let Ok(n) = octet.parse::<u16>() else {
            return Err("Invalid trusted proxy");
        };
        if octet.is_empty()
            || octet.len() > 3
            || (octet.len() > 1 && octet.starts_with('0'))
            || !octet.bytes().all(|b| b.is_ascii_digit())
            || n > 255
        {
            return Err("Invalid trusted proxy");
        }
    }
    if addr == "0.0.0.0" {
        return Err("Invalid trusted proxy");
    }
    Ok(format!(
        "set_real_ip_from {addr}/{prefix};\n    real_ip_header X-Real-IP;\n    real_ip_recursive off;"
    ))
}

pub fn port() -> Result<u16, &'static str> {
    env::var("PORT")
        .unwrap_or_else(|_| "8000".into())
        .parse::<u16>()
        .ok()
        .filter(|p| *p >= 1024)
        .ok_or("Invalid public port")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn lane(name: &str) -> &'static Lane {
        LANES.iter().find(|l| l.name == name).unwrap()
    }

    #[test]
    fn trusted_proxy_is_one_narrow_edge_address() {
        assert_eq!(trusted_proxy_directives(None).unwrap(), "");
        assert_eq!(trusted_proxy_directives(Some("  ")).unwrap(), "");
        let block = trusted_proxy_directives(Some("172.30.10.8")).unwrap();
        assert_eq!(
            block,
            "set_real_ip_from 172.30.10.8/32;\n    real_ip_header X-Real-IP;\n    real_ip_recursive off;"
        );
        assert!(trusted_proxy_directives(Some("172.30.10.0/24")).is_ok());
        for rejected in [
            "0.0.0.0/0",
            "10.0.0.0/8",
            "172.16.0.0/12",
            "203.0.113.5/23",
            "172.30.10.8\nset_real_ip_from 0.0.0.0/0;",
            "172.30.10.8; ignore",
            "8.8.8.8,1.2.3.4",
            "172.030.10.8",
            "::1",
        ] {
            assert!(
                trusted_proxy_directives(Some(rejected)).is_err(),
                "{rejected}"
            );
        }
    }

    #[test]
    fn a_comma_separated_kek_set_becomes_one_version_per_line() {
        assert_eq!(kek_lines("kek-1=aa,kek-2=bb"), "kek-1=aa\nkek-2=bb");
        assert_eq!(kek_lines("kek-1=aa\nkek-2=bb"), "kek-1=aa\nkek-2=bb");
    }

    #[test]
    fn the_webhook_listener_receives_only_the_active_evidence_key() {
        let set = "v2:bb, v1:aa\n";
        assert_eq!(evidence_keys_for("admin", set), "v2:bb\nv1:aa");
        assert_eq!(evidence_keys_for("webhooks", set), "v2:bb");
        assert_eq!(evidence_keys_for("webhooks", "v3:cc\nv2:bb"), "v3:cc");
    }

    #[test]
    fn local_outbox_is_refused_outside_the_local_email_workload() {
        let outbox = BTreeMap::from([("EMAIL_PROVIDER".to_owned(), "outbox".to_owned())]);
        let resend = BTreeMap::from([("EMAIL_PROVIDER".to_owned(), "resend".to_owned())]);
        assert_eq!(local_outbox(lane("email"), &outbox, "local"), Ok(true));
        assert_eq!(local_outbox(lane("email"), &outbox, "test"), Ok(true));
        for hosted in ["staging", "production"] {
            assert!(local_outbox(lane("email"), &outbox, hosted).is_err());
            assert_eq!(local_outbox(lane("email"), &resend, hosted), Ok(false));
        }
        assert!(local_outbox(lane("core"), &outbox, "local").is_err());
        assert_eq!(
            local_outbox(lane("email"), &BTreeMap::new(), "local"),
            Ok(false)
        );
        // The directory is supervisor-owned input, never an operator setting.
        assert!(!lane("email").keys.contains(&"EMAIL_OUTBOX_DIR"));
    }

    #[test]
    fn the_admin_lane_holds_no_customer_provider_or_signing_secret() {
        let admin = lane("admin");
        assert_eq!(admin.binary, "deypay-admin");
        for key in admin.keys {
            assert!(
                !key.contains("KEY") && !key.contains("SECRET") && !key.contains("TOKEN"),
                "{key} is delivered as a protected file, never an environment value"
            );
        }
        assert!(LANES.iter().filter(|l| l.uid == admin.uid).count() == 1);
    }
}
