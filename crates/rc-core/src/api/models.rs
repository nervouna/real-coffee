use crate::crypto::KdfConfig;
use crate::secret::SecretString;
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
