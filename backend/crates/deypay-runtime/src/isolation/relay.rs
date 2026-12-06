//! Bounded PostgreSQL byte tunnel. TLS and database authentication terminate in SQLx.
use std::{fs, os::unix::fs::PermissionsExt, path::Path, sync::Arc, time::Duration};
use tokio::{
    io::copy_bidirectional,
    net::{TcpStream, UnixListener},
    sync::Semaphore,
};

pub const DIRECTORY: &str = "/run/deypay/postgres";
pub const GROUP: u32 = 10114;

#[tokio::main(flavor = "current_thread")]
pub async fn run() -> Result<(), &'static str> {
    let mut args = std::env::args().skip(2);
    let host = args.next().ok_or("Missing PostgreSQL host")?;
    let port: u16 = args
        .next()
        .and_then(|p| p.parse().ok())
        .ok_or("Missing PostgreSQL port")?;
    let limit: usize = args
        .next()
        .and_then(|p| p.parse().ok())
        .filter(|n| (1..=256).contains(n))
        .ok_or("Invalid relay limit")?;
    let path = Path::new(DIRECTORY).join(format!(".s.PGSQL.{port}"));
    let listener = UnixListener::bind(&path).map_err(|_| "Cannot bind PostgreSQL relay")?;
    fs::set_permissions(&path, fs::Permissions::from_mode(0o660))
        .map_err(|_| "Cannot restrict relay socket")?;
    let capacity = Arc::new(Semaphore::new(limit));
    loop {
        let permit = capacity
            .clone()
            .acquire_owned()
            .await
            .map_err(|_| "Relay stopped")?;
        let (mut local, _) = listener
            .accept()
            .await
            .map_err(|_| "PostgreSQL accept failed")?;
        let host = host.clone();
        tokio::spawn(async move {
            let _permit = permit;
            if let Ok(Ok(mut remote)) = tokio::time::timeout(
                Duration::from_secs(3),
                TcpStream::connect((host.as_str(), port)),
            )
            .await
            {
                let _ = copy_bidirectional(&mut local, &mut remote).await;
            }
        });
    }
}
