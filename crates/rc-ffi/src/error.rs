use rc_core::crypto::ssh::SshKeyError;
use rc_core::error::CoreError;
use thiserror::Error;

#[derive(Debug, Clone, PartialEq, Eq, Error, uniffi::Error)]
pub enum FfiError {
    #[error("invalid input: {message}")]
    InvalidInput { message: String },
    #[error("crypto error: {message}")]
    Crypto { message: String },
    #[error("network error: {message}")]
    Network { message: String },
    #[error("authentication error: {message}")]
    Auth { message: String },
    #[error("api error ({status}): {message}")]
    Api { status: u16, message: String },
    #[error("storage error: {message}")]
    Storage { message: String },
    #[error("serialization error: {message}")]
    Serialization { message: String },
    #[error("vault is locked")]
    VaultLocked,
    #[error("vault is signed out")]
    SignedOut,
    #[error("conflict: {message}")]
    Conflict { message: String },
    #[error("not found: {message}")]
    NotFound { message: String },
}

impl From<CoreError> for FfiError {
    fn from(err: CoreError) -> Self {
        match err {
            CoreError::InvalidInput(message) => Self::InvalidInput { message },
            CoreError::Crypto(message) => Self::Crypto { message },
            CoreError::Network(message) => Self::Network { message },
            CoreError::Auth(message) => Self::Auth { message },
            CoreError::Api { status, message } => Self::Api { status, message },
            CoreError::Storage(message) => Self::Storage { message },
            CoreError::Serialization(message) => Self::Serialization { message },
            CoreError::VaultLocked => Self::VaultLocked,
            CoreError::SignedOut => Self::SignedOut,
            CoreError::Conflict(message) => Self::Conflict { message },
            CoreError::NotFound(message) => Self::NotFound { message },
            CoreError::InvalidMasterPassword => Self::Auth {
                message: "invalid master password".to_owned(),
            },
        }
    }
}

impl From<SshKeyError> for FfiError {
    fn from(err: SshKeyError) -> Self {
        let message = err.to_string();
        match err {
            SshKeyError::Generation => Self::Crypto { message },
            SshKeyError::Unreadable
            | SshKeyError::PassphraseProtected
            | SshKeyError::UnsupportedType => Self::InvalidInput { message },
        }
    }
}
