use crate::isolation::{self, GATEWAY, LANES, ROOT};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::Path,
    process::{Child, Command},
    time::{Duration, Instant},
};
use tokio::signal::unix::{SignalKind, signal};

struct Children(Vec<Child>, bool);
impl Children {
    fn spawn(&mut self, mut cmd: Command) -> Result<(), &'static str> {
        self.0.push(
            cmd.spawn()
                .map_err(|_| "Cannot launch a restricted process")?,
        );
        Ok(())
    }
    fn stopped(&mut self) -> bool {
        self.0.iter_mut().any(|p| !matches!(p.try_wait(), Ok(None)))
    }
}
impl Drop for Children {
    fn drop(&mut self) {
        fn signal(child: &mut Child, name: &str) {
            if matches!(child.try_wait(), Ok(None)) {
                let _ = Command::new("/bin/kill")
                    .env_clear()
                    .args([name, &child.id().to_string()])
                    .status();
            }
        }
        if self.1
            && let Some(router) = self.0.last_mut()
        {
            signal(router, "-QUIT");
        }
        // The first child is the fixed database relay. Preserve established
        // PostgreSQL streams while workers finish transactions and HTTP drains.
        for child in self.0.iter_mut().skip(1).rev().skip(usize::from(self.1)) {
            signal(child, "-TERM");
        }
        let deadline = Instant::now() + Duration::from_secs(78);
        while Instant::now() < deadline
            && self
                .0
                .iter_mut()
                .skip(1)
                .any(|p| matches!(p.try_wait(), Ok(None)))
        {
            std::thread::sleep(Duration::from_millis(100));
        }
        for child in &mut self.0 {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}
pub fn run() -> Result<(), &'static str> {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|_| "Cannot start supervisor")?;
    runtime.block_on(supervise())
}
async fn supervise() -> Result<(), &'static str> {
    let mut term = signal(SignalKind::terminate()).map_err(|_| "Cannot watch termination")?;
    let mut interrupt = signal(SignalKind::interrupt()).map_err(|_| "Cannot watch interrupt")?;
    let environment = std::env::var("APP_ENV").map_err(|_| "Missing APP_ENV")?;
    if !matches!(
        environment.as_str(),
        "staging" | "production" | "test" | "local"
    ) {
        return Err("Invalid deployment environment");
    }
    let settings = isolation::settings()?;
    let mut target = None;
    let mut logins = BTreeSet::new();
    let mut total = 0;
    for lane in LANES {
        if let Some(config) = settings.get(lane.name) {
            let (db, login) = isolation::db_target(
                config
                    .get("DATABASE_URL")
                    .ok_or("Missing workload database URL")?,
            )?;
            if target.get_or_insert(db.clone()) != &db || !logins.insert(login) {
                return Err("Workloads require distinct logins on one database");
            }
            total += isolation::connections(lane, config)?;
        }
    }
    let budget = std::env::var("DEYPAY_POOL_BUDGET")
        .unwrap_or_else(|_| "32".into())
        .parse::<u32>()
        .map_err(|_| "Invalid instance connection budget")?;
    if total > budget || budget > 256 {
        return Err("Workload pools exceed instance connection budget");
    }
    if settings["core"]
        .get("DEYPAY_LOGIN_MODE")
        .is_some_and(|m| m == "enabled")
        != settings.contains_key("auth")
    {
        return Err("Core and Auth activation disagree");
    }
    let port = isolation::port()?;
    isolation::directory(Path::new(ROOT), 0, 0, 0o711)
        .map_err(|_| "Cannot create private runtime root")?;
    let mut children = Children(Vec::new(), false);
    let url = url::Url::parse(&settings["core"]["DATABASE_URL"]).map_err(|_| "Invalid Core DSN")?;
    let port_db = url.port().unwrap_or(5432);
    let relay_dir = Path::new(isolation::relay::DIRECTORY);
    isolation::directory(relay_dir, 10113, isolation::relay::GROUP, 0o2710)
        .map_err(|_| "Cannot create database relay directory")?;
    let _ = fs::remove_file(relay_dir.join(format!(".s.PGSQL.{port_db}")));
    let mut relay = isolation::restricted(10113, "/usr/local/bin/deypay-runtime");
    relay
        .arg("relay")
        .arg(url.host_str().ok_or("Missing PostgreSQL host")?)
        .arg(port_db.to_string())
        .arg(total.to_string());
    children.spawn(relay)?;
    let socket = relay_dir.join(format!(".s.PGSQL.{port_db}"));
    let deadline = Instant::now() + Duration::from_secs(5);
    while !socket.exists() {
        if Instant::now() >= deadline || children.stopped() {
            return Err("PostgreSQL relay failed to start");
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    let empty = BTreeMap::new();
    for lane in LANES {
        let configured = settings.get(lane.name);
        if configured.is_none() && !matches!(lane.name, "auth" | "webhooks" | "admin") {
            continue;
        }
        children.spawn(isolation::command(
            lane,
            configured.unwrap_or(&empty),
            &environment,
            configured.is_none(),
        )?)?;
    }
    let gateway = Path::new(ROOT).join("gateway");
    isolation::directory(&gateway, GATEWAY, GATEWAY, 0o700)
        .map_err(|_| "Cannot prepare ingress")?;
    let _ = fs::remove_file(gateway.join("health.sock"));
    let mut health = isolation::restricted(GATEWAY, "/usr/local/bin/deypay-runtime");
    health.arg("health").args(
        LANES
            .iter()
            .filter(|l| {
                settings.contains_key(l.name) || matches!(l.name, "auth" | "webhooks" | "admin")
            })
            .map(|l| l.name),
    );
    children.spawn(health)?;
    let trusted = isolation::trusted_proxy_directives(
        std::env::var("DEYPAY_TRUSTED_PROXY").ok().as_deref(),
    )?;
    let config = include_str!("../routing/nginx.conf")
        .replace("@PORT@", &port.to_string())
        .replace("@TRUSTED_PROXY@", &trusted);
    if config.contains('@') {
        return Err("Ingress configuration was not fully rendered");
    }
    let path = Path::new(ROOT).join("nginx.conf");
    fs::write(&path, config).map_err(|_| "Cannot install ingress configuration")?;
    let mut nginx = isolation::restricted(GATEWAY, "/usr/sbin/nginx");
    nginx.args([
        "-p",
        "/run/deypay/gateway/",
        "-c",
        "/run/deypay/nginx.conf",
        "-g",
        "daemon off;",
    ]);
    children.spawn(nginx)?;
    children.1 = true;
    loop {
        tokio::select! {
            _=term.recv()=>return Ok(()),
            _=interrupt.recv()=>return Ok(()),
            _=tokio::time::sleep(Duration::from_millis(200))=>if children.stopped(){return Err("A required process exited")},
        }
    }
}
