//! Administrative one-shot for the private Docker database. Its credential arrives on stdin.
use deypay_shared::database::{DatabasePool, MIGRATOR};
use std::io::{self, Read};
use url::Url;

#[tokio::main(flavor = "current_thread")]
async fn main() -> Result<(), &'static str> {
    let mut input = String::new();
    io::stdin()
        .take(8192)
        .read_to_string(&mut input)
        .map_err(|_| "Missing Docker database configuration")?;
    let dsn = Url::parse(input.trim_end()).map_err(|_| "Invalid Docker database configuration")?;
    if dsn.scheme() != "postgresql"
        || dsn.host_str() != Some("postgres")
        || dsn.path() != "/deypay"
        || dsn.username() != "postgres"
        || dsn.query() != Some("sslmode=verify-full&sslrootcert=/opt/deypay/ca.crt")
    {
        return Err("Expected the local Docker administrator and database with verified TLS");
    }
    let pool = DatabasePool::connect(dsn.as_str())
        .await
        .map_err(|_| "Could not connect to the Docker database")?;
    MIGRATOR.run(&pool).await.map_err(|error| {
        eprintln!("SQLx migration failed: {error}");
        "Migration aborted"
    })?;
    pool.close().await;
    println!("Applied and verified the SQLx migration history.");
    Ok(())
}
