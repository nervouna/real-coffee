pub mod api;
pub mod crypto;
pub mod error;
pub mod model;
pub mod secret;
pub mod storage;
pub mod vault;

#[must_use]
pub fn version() -> &'static str {
    env!("CARGO_PKG_VERSION")
}
