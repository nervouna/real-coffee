#[cfg(feature = "native")]
mod client;
mod models;
mod url;

#[cfg(test)]
#[cfg(feature = "native")]
mod tests;

pub use crate::model::{
    Card, Cipher, CipherCard, CipherField, CipherIdentity, CipherLogin, CipherLoginUri,
    CipherRequest, CipherSecureNote, CipherType, Collection, Fido2Credential, Field, Folder,
    FolderRequest, Identity, Login, LoginUri, PasswordHistory, Profile, SecureNote, SyncResponse,
};
#[cfg(feature = "native")]
pub use client::VaultwardenClient;
pub use models::{
    AuthSession, DeviceType, LoginOutcome, LoginRequest, TwoFactorAuth, TwoFactorChallenge,
    TwoFactorProvider,
};
pub use url::ServerUrl;
