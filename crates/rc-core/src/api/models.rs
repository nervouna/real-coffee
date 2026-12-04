use crate::crypto::KdfConfig;
use crate::secret::SecretString;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::BTreeMap;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct DeviceType(pub u8);

impl DeviceType {
    pub const ANDROID: Self = Self(0);
    pub const IOS: Self = Self(1);
    pub const CHROME_EXTENSION: Self = Self(2);
    pub const FIREFOX_EXTENSION: Self = Self(3);
    pub const EDGE_EXTENSION: Self = Self(5);
    pub const WINDOWS_DESKTOP: Self = Self(6);
    pub const MAC_OS_DESKTOP: Self = Self(7);
    pub const LINUX_DESKTOP: Self = Self(8);
    pub const SAFARI_EXTENSION: Self = Self(20);

    #[must_use]
    pub const fn as_u8(self) -> u8 {
        self.0
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum TwoFactorProvider {
    Authenticator,
    Email,
    Duo,
    YubiKey,
    U2f,
    Remember,
    OrganizationDuo,
    WebAuthn,
    RecoveryCode,
    Other(u8),
}

impl TwoFactorProvider {
    #[must_use]
    pub const fn from_code(code: u8) -> Self {
        match code {
            0 => Self::Authenticator,
            1 => Self::Email,
            2 => Self::Duo,
            3 => Self::YubiKey,
            4 => Self::U2f,
            5 => Self::Remember,
            6 => Self::OrganizationDuo,
            7 => Self::WebAuthn,
            8 => Self::RecoveryCode,
            other => Self::Other(other),
        }
    }

    #[must_use]
    pub const fn code(self) -> u8 {
        match self {
            Self::Authenticator => 0,
            Self::Email => 1,
            Self::Duo => 2,
            Self::YubiKey => 3,
            Self::U2f => 4,
            Self::Remember => 5,
            Self::OrganizationDuo => 6,
            Self::WebAuthn => 7,
            Self::RecoveryCode => 8,
            Self::Other(code) => code,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TwoFactorAuth {
    pub provider: TwoFactorProvider,
    pub token: SecretString,
    pub remember: bool,
}

impl TwoFactorAuth {
    #[must_use]
    pub fn new(provider: TwoFactorProvider, token: SecretString, remember: bool) -> Self {
        Self {
            provider,
            token,
            remember,
        }
    }

    #[must_use]
    pub fn totp(code: SecretString, remember: bool) -> Self {
        Self::new(TwoFactorProvider::Authenticator, code, remember)
    }

    #[must_use]
    pub fn remember_token(token: SecretString) -> Self {
        Self::new(TwoFactorProvider::Remember, token, false)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LoginRequest {
    pub email: String,
    pub master_password_hash: SecretString,
    pub device_type: DeviceType,
    pub device_identifier: String,
    pub device_name: String,
    pub two_factor: Option<TwoFactorAuth>,
}

impl LoginRequest {
    #[must_use]
    pub fn new(
        email: impl Into<String>,
        master_password_hash: SecretString,
        device_type: DeviceType,
        device_identifier: impl Into<String>,
        device_name: impl Into<String>,
    ) -> Self {
        Self {
            email: email.into(),
            master_password_hash,
            device_type,
            device_identifier: device_identifier.into(),
            device_name: device_name.into(),
            two_factor: None,
        }
    }

    #[must_use]
    pub fn with_two_factor(mut self, two_factor: TwoFactorAuth) -> Self {
        self.two_factor = Some(two_factor);
        self
    }

    #[must_use]
    pub fn with_totp(self, code: SecretString, remember: bool) -> Self {
        self.with_two_factor(TwoFactorAuth::totp(code, remember))
    }

    #[must_use]
    pub fn with_remember_token(self, token: SecretString) -> Self {
        self.with_two_factor(TwoFactorAuth::remember_token(token))
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AuthSession {
    pub access_token: SecretString,
    pub token_type: String,
    pub expires_in: u64,
    pub refresh_token: Option<SecretString>,
    pub encrypted_user_key: Option<String>,
    pub private_key: Option<String>,
    pub two_factor_token: Option<SecretString>,
    pub kdf: Option<KdfConfig>,
    pub extra: Map<String, Value>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TwoFactorChallenge {
    pub providers: Vec<TwoFactorProvider>,
    pub provider_data: BTreeMap<String, Value>,
    pub error: Option<String>,
    pub error_description: Option<String>,
    pub extra: Map<String, Value>,
}

impl TwoFactorChallenge {
    #[must_use]
    pub fn supports(&self, provider: TwoFactorProvider) -> bool {
        self.providers.contains(&provider)
    }

    #[must_use]
    pub fn supports_totp(&self) -> bool {
        self.supports(TwoFactorProvider::Authenticator)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LoginOutcome {
    Authenticated(AuthSession),
    TwoFactorRequired(TwoFactorChallenge),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct CipherType(pub u8);

impl CipherType {
    pub const LOGIN: Self = Self(1);
    pub const SECURE_NOTE: Self = Self(2);
    pub const CARD: Self = Self(3);
    pub const IDENTITY: Self = Self(4);
    pub const SSH_KEY: Self = Self(5);
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncResponse {
    #[serde(default)]
    pub object: Option<String>,
    #[serde(default)]
    pub profile: Option<Profile>,
    #[serde(default)]
    pub folders: Vec<Folder>,
    #[serde(default)]
    pub collections: Vec<Collection>,
    #[serde(default)]
    pub ciphers: Vec<Cipher>,
    #[serde(default)]
    pub domains: Option<Value>,
    #[serde(default)]
    pub sends: Vec<Value>,
    #[serde(default)]
    pub policies: Vec<Value>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Profile {
    #[serde(default)]
    pub object: Option<String>,
    pub id: String,
    #[serde(default)]
    pub name: Option<String>,
    pub email: String,
    #[serde(default)]
    pub email_verified: Option<bool>,
    #[serde(default)]
    pub premium: Option<bool>,
    #[serde(default, alias = "MasterPasswordHint")]
    pub master_password_hint: Option<String>,
    #[serde(default)]
    pub culture: Option<String>,
    #[serde(default)]
    pub two_factor_enabled: Option<bool>,
    #[serde(default, alias = "Key")]
    pub key: Option<String>,
    #[serde(default, alias = "PrivateKey")]
    pub private_key: Option<String>,
    #[serde(default)]
    pub security_stamp: Option<String>,
    #[serde(default, alias = "Kdf")]
    pub kdf: Option<u8>,
    #[serde(default, alias = "KdfIterations")]
    pub kdf_iterations: Option<u32>,
    #[serde(default, alias = "KdfMemory")]
    pub kdf_memory: Option<u32>,
    #[serde(default, alias = "KdfParallelism")]
    pub kdf_parallelism: Option<u32>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Folder {
    #[serde(default)]
    pub object: Option<String>,
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub creation_date: Option<String>,
    #[serde(default)]
    pub revision_date: Option<String>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FolderRequest {
    pub name: String,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

impl FolderRequest {
    #[must_use]
    pub fn new(name: impl Into<String>) -> Self {
        Self {
            name: name.into(),
            extra: Map::new(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Collection {
    #[serde(default)]
    pub object: Option<String>,
    pub id: String,
    #[serde(default)]
    pub organization_id: Option<String>,
    pub name: String,
    #[serde(default)]
    pub external_id: Option<String>,
    #[serde(default)]
    pub read_only: Option<bool>,
    #[serde(default)]
    pub hide_passwords: Option<bool>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Cipher {
    #[serde(default)]
    pub object: Option<String>,
    pub id: String,
    #[serde(default)]
    pub organization_id: Option<String>,
    #[serde(default)]
    pub folder_id: Option<String>,
    #[serde(rename = "type")]
    pub cipher_type: CipherType,
    pub name: String,
    #[serde(default)]
    pub notes: Option<String>,
    #[serde(default)]
    pub favorite: bool,
    #[serde(default)]
    pub reprompt: Option<u8>,
    #[serde(default)]
    pub fields: Option<Vec<CipherField>>,
    #[serde(default)]
    pub login: Option<CipherLogin>,
    #[serde(default)]
    pub secure_note: Option<CipherSecureNote>,
    #[serde(default)]
    pub card: Option<CipherCard>,
    #[serde(default)]
    pub identity: Option<CipherIdentity>,
    #[serde(default)]
    pub key: Option<String>,
    #[serde(default)]
    pub attachments: Option<Vec<Value>>,
    #[serde(default)]
    pub collection_ids: Option<Vec<String>>,
    #[serde(default)]
    pub organization_use_totp: Option<bool>,
    #[serde(default)]
    pub edit: Option<bool>,
    #[serde(default)]
    pub view_password: Option<bool>,
    #[serde(default)]
    pub revision_date: Option<String>,
    #[serde(default)]
    pub creation_date: Option<String>,
    #[serde(default)]
    pub deleted_date: Option<String>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CipherRequest {
    #[serde(rename = "type")]
    pub cipher_type: CipherType,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub organization_id: Option<String>,
    pub folder_id: Option<String>,
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub notes: Option<String>,
    pub favorite: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reprompt: Option<u8>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fields: Option<Vec<CipherField>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub login: Option<CipherLogin>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub secure_note: Option<CipherSecureNote>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub card: Option<CipherCard>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub identity: Option<CipherIdentity>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub key: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub last_known_revision_date: Option<String>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

impl CipherRequest {
    #[must_use]
    pub fn new(cipher_type: CipherType, name: impl Into<String>) -> Self {
        Self {
            cipher_type,
            organization_id: None,
            folder_id: None,
            name: name.into(),
            notes: None,
            favorite: false,
            reprompt: None,
            fields: None,
            login: None,
            secure_note: None,
            card: None,
            identity: None,
            key: None,
            last_known_revision_date: None,
            extra: Map::new(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CipherField {
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub value: Option<String>,
    #[serde(rename = "type")]
    pub field_type: u8,
    #[serde(default)]
    pub linked_id: Option<u32>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CipherLogin {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub username: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub password: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub totp: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub uri: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub uris: Option<Vec<CipherLoginUri>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub password_revision_date: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fido2_credentials: Option<Vec<Value>>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CipherLoginUri {
    #[serde(default)]
    pub uri: Option<String>,
    #[serde(default, rename = "match", skip_serializing_if = "Option::is_none")]
    pub match_type: Option<u8>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub uri_checksum: Option<String>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CipherSecureNote {
    #[serde(rename = "type")]
    pub note_type: u8,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CipherCard {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cardholder_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub brand: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub number: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exp_month: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exp_year: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub code: Option<String>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CipherIdentity {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub first_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub middle_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub address1: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub address2: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub address3: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub city: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub state: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub postal_code: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub country: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub company: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub email: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub phone: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ssn: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub username: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub passport_number: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub license_number: Option<String>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}
