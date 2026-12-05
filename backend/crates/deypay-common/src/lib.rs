//! Primitives shared across DEYPAY crates.

pub mod config;
pub mod email;
#[cfg(feature = "axum")]
pub mod http;
pub mod runtime;
pub mod scheduler;
