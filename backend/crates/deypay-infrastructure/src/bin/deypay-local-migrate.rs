//! Apply the embedded SQLx migrations only to Compose's local database.
use sqlx::{
    Connection, PgConnection,
    postgres::{PgConnectOptions, PgSslMode},
};
#[tokio::main(flavor = "current_thread")]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let password = std::env::var("POSTGRES_PASSWORD")?;
    let options = PgConnectOptions::new()
        .host("postgres")
        .database("deypay")
        .username("postgres")
        .password(&password)
        .ssl_mode(PgSslMode::VerifyFull)
        .ssl_root_cert("/certs/ca.crt");
    let mut connection = PgConnection::connect_with(&options).await?;
    deypay_infrastructure::MIGRATOR.run(&mut connection).await?;
    Ok(())
}
