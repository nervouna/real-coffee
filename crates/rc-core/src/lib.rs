pub mod api;
pub mod crypto;
pub mod error;
pub mod secret;

#[must_use]
pub fn version() -> &'static str {
    env!("CARGO_PKG_VERSION")
}
