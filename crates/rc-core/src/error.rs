use thiserror::Error;

#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum CoreError {
    #[error("invalid input: {0}")]
    InvalidInput(String),
    #[error("crypto error: {0}")]
    Crypto(String),
    #[error("network error: {0}")]
    Network(String),
    #[error("authentication error: {0}")]
    Auth(String),
    #[error("api error ({status}): {message}")]
    Api { status: u16, message: String },
    #[error("storage error: {0}")]
    Storage(String),
    #[error("serialization error: {0}")]
    Serialization(String),
    #[error("vault is locked")]
    VaultLocked,
    #[error("vault is signed out")]
    SignedOut,
    #[error("conflict: {0}")]
    Conflict(String),
    #[error("not found: {0}")]
    NotFound(String),
    #[error("invalid master password")]
    InvalidMasterPassword,
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::error::Error;

    #[test]
    fn core_error_variants_implement_error_and_display() {
        let cases = [
            CoreError::InvalidInput("empty email".to_owned()),
            CoreError::Crypto("invalid padding".to_owned()),
            CoreError::Network("timeout".to_owned()),
            CoreError::Auth("invalid token".to_owned()),
            CoreError::Api {
                status: 404,
                message: "not found".to_owned(),
            },
            CoreError::Storage("corrupt record".to_owned()),
            CoreError::Serialization("unexpected field".to_owned()),
            CoreError::VaultLocked,
            CoreError::SignedOut,
            CoreError::Conflict("stale revision".to_owned()),
            CoreError::NotFound("missing item".to_owned()),
            CoreError::InvalidMasterPassword,
        ];

        for err in cases {
            let msg = err.to_string();
            assert_ne!(msg, "");
            let _: &dyn Error = &err;
        }
    }
}
