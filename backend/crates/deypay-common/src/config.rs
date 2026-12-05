//! Configuration shared by the API and the worker.

use std::net::SocketAddr;

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Environment {
    Local,
    Test,
    Staging,
    Production,
}

// Keep credential-bearing settings out of Debug and log output.
pub struct Settings {
    pub environment: Environment,
    pub database_url: String,
    pub max_connections: u32,
    pub log_level: String,
    pub shutdown_grace: std::time::Duration,
}

impl Settings {
    pub fn from_env() -> Result<Self, &'static str> {
        Self::read(|key| std::env::var(key).ok())
    }

    fn read(get: impl Fn(&str) -> Option<String>) -> Result<Self, &'static str> {
        let environment = match get("APP_ENV").as_deref() {
            Some("local") => Environment::Local,
            Some("test") => Environment::Test,
            Some("staging") => Environment::Staging,
            Some("production") => Environment::Production,
            _ => return Err("APP_ENV must be local, test, staging or production"),
        };
        let database_url = get("DATABASE_URL")
            .filter(|s| s.starts_with("postgresql://") || s.starts_with("postgres://"))
            .ok_or("DATABASE_URL must be a PostgreSQL URL")?;
        let max_connections = get("DB_MAX_CONNECTIONS")
            .as_deref()
            .unwrap_or("5")
            .parse::<u32>()
            .ok()
            .filter(|n| (1..=100).contains(n))
            .ok_or("DB_MAX_CONNECTIONS must be between 1 and 100")?;
        let log_level = get("LOG_LEVEL").unwrap_or_else(|| String::from("info"));
        if !matches!(log_level.as_str(), "error" | "warn" | "info" | "debug") {
            return Err("LOG_LEVEL must be error, warn, info or debug");
        }
        let grace = get("SHUTDOWN_GRACE_SECONDS")
            .as_deref()
            .unwrap_or("75")
            .parse::<u64>()
            .ok()
            .filter(|n| (1..=300).contains(n))
            .ok_or("SHUTDOWN_GRACE_SECONDS must be between 1 and 300")?;
        Ok(Self {
            environment,
            database_url,
            max_connections,
            shutdown_grace: std::time::Duration::from_secs(grace),
            log_level,
        })
    }
}

impl Settings {
    /// Settings for another pool in the same process under its own database
    /// login: `url_key` names its PostgreSQL URL and `max_key` its connection
    /// cap. `None` when `url_key` is unset. Environment, log level and drain
    /// deadline are the process's own.
    pub fn workload(
        &self,
        url_key: &str,
        max_key: &str,
        default_max: u32,
    ) -> Result<Option<Self>, &'static str> {
        self.workload_from(url_key, max_key, default_max, |key| std::env::var(key).ok())
    }

    fn workload_from(
        &self,
        url_key: &str,
        max_key: &str,
        default_max: u32,
        get: impl Fn(&str) -> Option<String>,
    ) -> Result<Option<Self>, &'static str> {
        let Some(database_url) = get(url_key) else {
            return Ok(None);
        };
        if !(database_url.starts_with("postgresql://") || database_url.starts_with("postgres://")) {
            return Err("Every workload database URL must be a PostgreSQL URL");
        }
        let max_connections = match get(max_key) {
            None => default_max,
            Some(value) => value
                .parse::<u32>()
                .ok()
                .filter(|n| (1..=100).contains(n))
                .ok_or("Every workload pool limit must be between 1 and 100")?,
        };
        Ok(Some(Self {
            environment: self.environment,
            database_url,
            max_connections,
            log_level: self.log_level.clone(),
            shutdown_grace: self.shutdown_grace,
        }))
    }
}

/// The public listener: `API_BIND_ADDR` when set; otherwise every interface on
/// the platform-assigned `PORT` (Render web services); otherwise loopback 8000.
pub fn listen_bind(bind: Option<&str>, port: Option<&str>) -> Result<SocketAddr, &'static str> {
    match (bind, port) {
        (None, Some(port)) => port
            .parse::<u16>()
            .ok()
            .filter(|port| *port != 0)
            .map(|port| SocketAddr::from(([0, 0, 0, 0], port)))
            .ok_or("Invalid PORT"),
        _ => api_bind(bind),
    }
}

pub fn api_bind(value: Option<&str>) -> Result<SocketAddr, &'static str> {
    value
        .unwrap_or("127.0.0.1:8000")
        .parse()
        .map_err(|_| "Invalid API_BIND_ADDR")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn settings(overrides: &[(&str, &str)]) -> Result<Settings, &'static str> {
        let mut values = std::collections::HashMap::from([
            ("APP_ENV", "local"),
            ("DATABASE_URL", "postgres://localhost/deypay"),
        ]);
        values.extend(overrides.iter().copied());
        Settings::read(|key| values.get(key).map(|v| v.to_string()))
    }

    #[test]
    fn limits_and_defaults() {
        assert_eq!(settings(&[]).unwrap().max_connections, 5);
        assert_eq!(settings(&[]).unwrap().shutdown_grace.as_secs(), 75);
        assert!(settings(&[("SHUTDOWN_GRACE_SECONDS", "0")]).is_err());
        assert!(api_bind(None).unwrap().ip().is_loopback());
        assert!(api_bind(Some("invalid")).is_err());
        for value in ["0", "101", "-1", "bad"] {
            assert!(settings(&[("DB_MAX_CONNECTIONS", value)]).is_err());
        }
    }

    #[test]
    fn workload_pools_have_their_own_login_and_cap() {
        let base = settings(&[("DB_MAX_CONNECTIONS", "7")]).unwrap();
        let values = std::collections::HashMap::from([
            ("AUTH_URL", "postgres://verifier@db/deypay"),
            ("AUTH_MAX", "3"),
            ("BAD_URL", "mysql://other"),
            ("BAD_MAX", "0"),
        ]);
        let get = |key: &str| values.get(key).map(|v| v.to_string());
        let auth = base
            .workload_from("AUTH_URL", "AUTH_MAX", 4, get)
            .unwrap()
            .unwrap();
        assert_eq!(auth.database_url, "postgres://verifier@db/deypay");
        assert_eq!(auth.max_connections, 3);
        assert_eq!(base.max_connections, 7);
        let defaulted = base
            .workload_from("AUTH_URL", "UNSET_MAX", 4, get)
            .unwrap()
            .unwrap();
        assert_eq!(defaulted.max_connections, 4);
        assert!(
            base.workload_from("UNSET_URL", "AUTH_MAX", 4, get)
                .unwrap()
                .is_none()
        );
        assert!(base.workload_from("BAD_URL", "AUTH_MAX", 4, get).is_err());
        assert!(base.workload_from("AUTH_URL", "BAD_MAX", 4, get).is_err());
    }

    #[test]
    fn listener_follows_the_platform_port_unless_bound_explicitly() {
        assert_eq!(
            listen_bind(None, Some("10000")).unwrap(),
            "0.0.0.0:10000".parse().unwrap()
        );
        assert_eq!(
            listen_bind(Some("127.0.0.1:9000"), Some("10000")).unwrap(),
            "127.0.0.1:9000".parse().unwrap()
        );
        assert!(listen_bind(None, None).unwrap().ip().is_loopback());
        for port in ["0", "65536", "http"] {
            assert!(listen_bind(None, Some(port)).is_err());
        }
    }

    #[test]
    fn invalid_configuration_fails_without_echoing_secrets() {
        assert!(settings(&[("APP_ENV", "prodution")]).is_err());
        assert!(settings(&[("LOG_LEVEL", "all")]).is_err());
        assert_eq!(
            settings(&[("DATABASE_URL", "private-value")]).err(),
            Some("DATABASE_URL must be a PostgreSQL URL")
        );
    }
}
