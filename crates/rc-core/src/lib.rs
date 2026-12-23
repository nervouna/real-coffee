pub mod api;
pub mod crypto;
pub mod dotenv;
pub mod error;
pub mod generator;
pub mod model;
pub mod passkey;
pub mod search;
pub mod secret;
#[cfg(feature = "native")]
pub mod storage;
pub mod totp;
pub mod uri;
pub mod vault;
pub mod watchtower;

#[must_use]
pub fn version() -> &'static str {
    env!("CARGO_PKG_VERSION")
}
