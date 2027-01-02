use crate::error::FfiError;
use rc_core::api::{TwoFactorChallenge, TwoFactorProvider};
use rc_core::crypto::KdfConfig;
use rc_core::crypto::ssh::SshKeyMaterial;
use rc_core::dotenv;
use rc_core::generator::{CharClassRule, PassphraseOptions, PasswordOptions};
use rc_core::model::{
    CipherType, FieldType, NewVaultItem, VaultCard, VaultFido2Credential, VaultField,
    VaultFieldValue, VaultFolder, VaultIdentity, VaultItem, VaultLogin, VaultLoginUri,
    VaultPasswordHistory, VaultProfile, VaultSecureNote, VaultSshKey,
};
use rc_core::passkey::{
    AssertPasskeyRequest, AssertPasskeyResult, ClientDataInput, CreatePasskeyRequest,
    CreatePasskeyResult, PasskeyAlgorithm, VaultAssertPasskeyOutcome, VaultAssertPasskeySpec,
    VaultCreatePasskeyOutcome, VaultCreatePasskeySpec, VaultPasskeyEntry,
};
use rc_core::search::{FrecencyEntry, MatchedField, SearchHit};
use rc_core::secret::{SecretBytes, SecretString};
use rc_core::totp::TotpCode;
use rc_core::uri::UriMatchMode;
use rc_core::vault::{
    SessionTokens, SignInOutcome as CoreSignInOutcome, SyncIfChangedOutcome, SyncSummary,
    TrashOutcome, VaultStatus,
};
use rc_core::watchtower::{
    ExpiringCredential, PasswordAssessment, PasswordStrength, ReusedPasswordGroup,
    WatchtowerItemRef, WatchtowerReport, WeakPasswordFinding, WeakPasswordReason,
};
use std::collections::HashMap;
use std::fmt;

const REDACTED: &str = "[REDACTED]";

fn redacted_opt<T>(value: Option<&T>) -> Option<&'static str> {
    value.map(|_| REDACTED)
}

pub(crate) fn usize_to_u64(value: usize) -> u64 {
    u64::try_from(value).unwrap_or(u64::MAX)
}

fn u32_to_usize(value: u32, field: &str) -> Result<usize, FfiError> {
    usize::try_from(value).map_err(|_| FfiError::InvalidInput {
        message: format!("{field} value out of range"),
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, uniffi::Enum)]
pub enum FfiCipherType {
    Login,
    SecureNote,
    Card,
    Identity,
    SshKey,
    Other { code: u8 },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiItemChange {
    Unchanged,
    MetadataOnly,
    Content,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiTrashOutcome {
    Deleted,
    Skipped,
    Failed,
    Unknown,
    Stopped,
    Unauthorized,
}

impl From<TrashOutcome> for FfiTrashOutcome {
    fn from(value: TrashOutcome) -> Self {
        match value {
            TrashOutcome::Deleted => Self::Deleted,
            TrashOutcome::Skipped => Self::Skipped,
            TrashOutcome::Failed => Self::Failed,
            TrashOutcome::Unknown => Self::Unknown,
            TrashOutcome::Stopped => Self::Stopped,
            TrashOutcome::Unauthorized => Self::Unauthorized,
        }
    }
}

impl From<CipherType> for FfiCipherType {
    fn from(value: CipherType) -> Self {
        match value {
            CipherType::LOGIN => Self::Login,
            CipherType::SECURE_NOTE => Self::SecureNote,
            CipherType::CARD => Self::Card,
            CipherType::IDENTITY => Self::Identity,
            CipherType::SSH_KEY => Self::SshKey,
            CipherType(code) => Self::Other { code },
        }
    }
}

impl From<FfiCipherType> for CipherType {
    fn from(value: FfiCipherType) -> Self {
        match value {
            FfiCipherType::Login => Self::LOGIN,
            FfiCipherType::SecureNote => Self::SECURE_NOTE,
            FfiCipherType::Card => Self::CARD,
            FfiCipherType::Identity => Self::IDENTITY,
            FfiCipherType::SshKey => Self::SSH_KEY,
            FfiCipherType::Other { code } => Self(code),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, uniffi::Enum)]
pub enum FfiFieldType {
    Text,
    Hidden,
    Boolean,
    Linked,
    Other { code: u8 },
}

impl From<FieldType> for FfiFieldType {
    fn from(value: FieldType) -> Self {
        match value {
            FieldType::Text => Self::Text,
            FieldType::Hidden => Self::Hidden,
            FieldType::Boolean => Self::Boolean,
            FieldType::Linked => Self::Linked,
            FieldType::Other(code) => Self::Other { code },
        }
    }
}

impl From<FfiFieldType> for FieldType {
    fn from(value: FfiFieldType) -> Self {
        match value {
            FfiFieldType::Text => Self::Text,
            FfiFieldType::Hidden => Self::Hidden,
            FfiFieldType::Boolean => Self::Boolean,
            FfiFieldType::Linked => Self::Linked,
            FfiFieldType::Other { code } => Self::Other(code),
        }
    }
}

#[derive(Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiVaultField {
    pub name: Option<String>,
    pub field_type: FfiFieldType,
    pub value: Option<String>,
    pub linked_id: Option<u32>,
}

impl fmt::Debug for FfiVaultField {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let debug_value = match self.field_type {
            FfiFieldType::Hidden | FfiFieldType::Other { .. } => redacted_opt(self.value.as_ref()),
            FfiFieldType::Text | FfiFieldType::Boolean | FfiFieldType::Linked => {
                self.value.as_deref()
            }
        };
        f.debug_struct("FfiVaultField")
            .field("name", &self.name)
            .field("field_type", &self.field_type)
            .field("value", &debug_value)
            .field("linked_id", &self.linked_id)
            .finish()
    }
}

impl From<&VaultField> for FfiVaultField {
    fn from(field: &VaultField) -> Self {
        let (field_type, value) = match &field.value {
            VaultFieldValue::Text(val) => (FfiFieldType::Text, val.clone()),
            VaultFieldValue::Hidden(val) => (
                FfiFieldType::Hidden,
                val.as_ref().map(|s| s.expose_secret().to_owned()),
            ),
            VaultFieldValue::Boolean(val) => (FfiFieldType::Boolean, val.clone()),
            VaultFieldValue::Linked(val) => (FfiFieldType::Linked, val.clone()),
            VaultFieldValue::Other { field_type, value } => (
                FfiFieldType::Other { code: *field_type },
                value.as_ref().map(|s| s.expose_secret().to_owned()),
            ),
        };
        Self {
            name: field.name.clone(),
            field_type,
            value,
            linked_id: field.linked_id,
        }
    }
}

impl From<FfiVaultField> for VaultField {
    fn from(field: FfiVaultField) -> Self {
        let value = match field.field_type {
            FfiFieldType::Text => VaultFieldValue::Text(field.value),
            FfiFieldType::Hidden => VaultFieldValue::Hidden(field.value.map(SecretString::from)),
            FfiFieldType::Boolean => VaultFieldValue::Boolean(field.value),
            FfiFieldType::Linked => VaultFieldValue::Linked(field.value),
            FfiFieldType::Other { code } => VaultFieldValue::Other {
                field_type: code,
                value: field.value.map(SecretString::from),
            },
        };
        Self {
            name: field.name,
            value,
            linked_id: field.linked_id,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiVaultLoginUri {
    pub uri: Option<String>,
    pub match_type: Option<u8>,
}

impl From<&VaultLoginUri> for FfiVaultLoginUri {
    fn from(value: &VaultLoginUri) -> Self {
        Self {
            uri: value.uri.clone(),
            match_type: value.match_type,
        }
    }
}

impl From<FfiVaultLoginUri> for VaultLoginUri {
    fn from(value: FfiVaultLoginUri) -> Self {
        Self {
            uri: value.uri,
            match_type: value.match_type,
        }
    }
}

#[derive(Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiVaultFido2Credential {
    pub credential_id: Option<String>,
    pub key_type: Option<String>,
    pub key_algorithm: Option<String>,
    pub key_curve: Option<String>,
    pub key_value: Option<String>,
    pub rp_id: Option<String>,
    pub user_handle: Option<String>,
    pub user_name: Option<String>,
    pub counter: Option<String>,
    pub rp_name: Option<String>,
    pub user_display_name: Option<String>,
    pub discoverable: Option<String>,
    pub creation_date: Option<String>,
}

impl fmt::Debug for FfiVaultFido2Credential {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("FfiVaultFido2Credential")
            .field("credential_id", &self.credential_id)
            .field("key_type", &self.key_type)
            .field("key_algorithm", &self.key_algorithm)
            .field("key_curve", &self.key_curve)
            .field("key_value", &redacted_opt(self.key_value.as_ref()))
            .field("rp_id", &self.rp_id)
            .field("user_handle", &redacted_opt(self.user_handle.as_ref()))
            .field("user_name", &self.user_name)
            .field("counter", &self.counter)
            .field("rp_name", &self.rp_name)
            .field("user_display_name", &self.user_display_name)
            .field("discoverable", &self.discoverable)
            .field("creation_date", &self.creation_date)
            .finish()
    }
}

impl From<&VaultFido2Credential> for FfiVaultFido2Credential {
    fn from(value: &VaultFido2Credential) -> Self {
        Self {
            credential_id: value.credential_id.clone(),
            key_type: value.key_type.clone(),
            key_algorithm: value.key_algorithm.clone(),
            key_curve: value.key_curve.clone(),
            key_value: value
                .key_value
                .as_ref()
                .map(|s| s.expose_secret().to_owned()),
            rp_id: value.rp_id.clone(),
            user_handle: value
                .user_handle
                .as_ref()
                .map(|s| s.expose_secret().to_owned()),
            user_name: value.user_name.clone(),
            counter: value.counter.clone(),
            rp_name: value.rp_name.clone(),
            user_display_name: value.user_display_name.clone(),
            discoverable: value.discoverable.clone(),
            creation_date: value.creation_date.clone(),
        }
    }
}

impl From<FfiVaultFido2Credential> for VaultFido2Credential {
    fn from(value: FfiVaultFido2Credential) -> Self {
        Self {
            credential_id: value.credential_id,
            key_type: value.key_type,
            key_algorithm: value.key_algorithm,
            key_curve: value.key_curve,
            key_value: value.key_value.map(SecretString::from),
            rp_id: value.rp_id,
            user_handle: value.user_handle.map(SecretString::from),
            user_name: value.user_name,
            counter: value.counter,
            rp_name: value.rp_name,
            user_display_name: value.user_display_name,
            discoverable: value.discoverable,
            creation_date: value.creation_date,
        }
    }
}

#[derive(Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiVaultLogin {
    pub username: Option<String>,
    pub password: Option<String>,
    pub totp: Option<String>,
    pub uris: Vec<FfiVaultLoginUri>,
    pub password_revision_date: Option<String>,
    pub fido2_credentials: Vec<FfiVaultFido2Credential>,
}

impl fmt::Debug for FfiVaultLogin {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("FfiVaultLogin")
            .field("username", &self.username)
            .field("password", &redacted_opt(self.password.as_ref()))
            .field("totp", &redacted_opt(self.totp.as_ref()))
            .field("uris", &self.uris)
            .field("password_revision_date", &self.password_revision_date)
            .field("fido2_credentials", &self.fido2_credentials)
            .finish()
    }
}

impl From<&VaultLogin> for FfiVaultLogin {
    fn from(value: &VaultLogin) -> Self {
        Self {
            username: value.username.clone(),
            password: value
                .password
                .as_ref()
                .map(|s| s.expose_secret().to_owned()),
            totp: value.totp.as_ref().map(|s| s.expose_secret().to_owned()),
            uris: value.uris.iter().map(FfiVaultLoginUri::from).collect(),
            password_revision_date: value.password_revision_date.clone(),
            fido2_credentials: value
                .fido2_credentials
                .iter()
                .map(FfiVaultFido2Credential::from)
                .collect(),
        }
    }
}

impl From<FfiVaultLogin> for VaultLogin {
    fn from(value: FfiVaultLogin) -> Self {
        Self {
            username: value.username,
            password: value.password.map(SecretString::from),
            totp: value.totp.map(SecretString::from),
            uris: value.uris.into_iter().map(VaultLoginUri::from).collect(),
            password_revision_date: value.password_revision_date,
            fido2_credentials: value
                .fido2_credentials
                .into_iter()
                .map(VaultFido2Credential::from)
                .collect(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiVaultSecureNote {
    pub note_type: u8,
}

impl From<&VaultSecureNote> for FfiVaultSecureNote {
    fn from(value: &VaultSecureNote) -> Self {
        Self {
            note_type: value.note_type,
        }
    }
}

impl From<FfiVaultSecureNote> for VaultSecureNote {
    fn from(value: FfiVaultSecureNote) -> Self {
        Self {
            note_type: value.note_type,
        }
    }
}

#[derive(Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiVaultCard {
    pub cardholder_name: Option<String>,
    pub brand: Option<String>,
    pub number: Option<String>,
    pub exp_month: Option<String>,
    pub exp_year: Option<String>,
    pub code: Option<String>,
}

impl fmt::Debug for FfiVaultCard {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("FfiVaultCard")
            .field("cardholder_name", &self.cardholder_name)
            .field("brand", &self.brand)
            .field("number", &redacted_opt(self.number.as_ref()))
            .field("exp_month", &self.exp_month)
            .field("exp_year", &self.exp_year)
            .field("code", &redacted_opt(self.code.as_ref()))
            .finish()
    }
}

impl From<&VaultCard> for FfiVaultCard {
    fn from(value: &VaultCard) -> Self {
        Self {
            cardholder_name: value.cardholder_name.clone(),
            brand: value.brand.clone(),
            number: value.number.as_ref().map(|s| s.expose_secret().to_owned()),
            exp_month: value.exp_month.clone(),
            exp_year: value.exp_year.clone(),
            code: value.code.as_ref().map(|s| s.expose_secret().to_owned()),
        }
    }
}

impl From<FfiVaultCard> for VaultCard {
    fn from(value: FfiVaultCard) -> Self {
        Self {
            cardholder_name: value.cardholder_name,
            brand: value.brand,
            number: value.number.map(SecretString::from),
            exp_month: value.exp_month,
            exp_year: value.exp_year,
            code: value.code.map(SecretString::from),
        }
    }
}

#[derive(Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiVaultIdentity {
    pub title: Option<String>,
    pub first_name: Option<String>,
    pub middle_name: Option<String>,
    pub last_name: Option<String>,
    pub address1: Option<String>,
    pub address2: Option<String>,
    pub address3: Option<String>,
    pub city: Option<String>,
    pub state: Option<String>,
    pub postal_code: Option<String>,
    pub country: Option<String>,
    pub company: Option<String>,
    pub email: Option<String>,
    pub phone: Option<String>,
    pub ssn: Option<String>,
    pub username: Option<String>,
    pub passport_number: Option<String>,
    pub license_number: Option<String>,
}

impl fmt::Debug for FfiVaultIdentity {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("FfiVaultIdentity")
            .field("title", &self.title)
            .field("first_name", &self.first_name)
            .field("middle_name", &self.middle_name)
            .field("last_name", &self.last_name)
            .field("address1", &self.address1)
            .field("address2", &self.address2)
            .field("address3", &self.address3)
            .field("city", &self.city)
            .field("state", &self.state)
            .field("postal_code", &self.postal_code)
            .field("country", &self.country)
            .field("company", &self.company)
            .field("email", &self.email)
            .field("phone", &self.phone)
            .field("ssn", &redacted_opt(self.ssn.as_ref()))
            .field("username", &self.username)
            .field(
                "passport_number",
                &redacted_opt(self.passport_number.as_ref()),
            )
            .field(
                "license_number",
                &redacted_opt(self.license_number.as_ref()),
            )
            .finish()
    }
}

impl From<&VaultIdentity> for FfiVaultIdentity {
    fn from(value: &VaultIdentity) -> Self {
        Self {
            title: value.title.clone(),
            first_name: value.first_name.clone(),
            middle_name: value.middle_name.clone(),
            last_name: value.last_name.clone(),
            address1: value.address1.clone(),
            address2: value.address2.clone(),
            address3: value.address3.clone(),
            city: value.city.clone(),
            state: value.state.clone(),
            postal_code: value.postal_code.clone(),
            country: value.country.clone(),
            company: value.company.clone(),
            email: value.email.clone(),
            phone: value.phone.clone(),
            ssn: value.ssn.as_ref().map(|s| s.expose_secret().to_owned()),
            username: value.username.clone(),
            passport_number: value
                .passport_number
                .as_ref()
                .map(|s| s.expose_secret().to_owned()),
            license_number: value
                .license_number
                .as_ref()
                .map(|s| s.expose_secret().to_owned()),
        }
    }
}

impl From<FfiVaultIdentity> for VaultIdentity {
    fn from(value: FfiVaultIdentity) -> Self {
        Self {
            title: value.title,
            first_name: value.first_name,
            middle_name: value.middle_name,
            last_name: value.last_name,
            address1: value.address1,
            address2: value.address2,
            address3: value.address3,
            city: value.city,
            state: value.state,
            postal_code: value.postal_code,
            country: value.country,
            company: value.company,
            email: value.email,
            phone: value.phone,
            ssn: value.ssn.map(SecretString::from),
            username: value.username,
            passport_number: value.passport_number.map(SecretString::from),
            license_number: value.license_number.map(SecretString::from),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiVaultSshKey {
    pub public_key: Option<String>,
    pub key_fingerprint: Option<String>,
}

impl From<&VaultSshKey> for FfiVaultSshKey {
    fn from(value: &VaultSshKey) -> Self {
        Self {
            public_key: value.public_key.clone(),
            key_fingerprint: value.key_fingerprint.clone(),
        }
    }
}

#[derive(Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiSshKeyMaterial {
    pub private_key: String,
    pub public_key: String,
    pub fingerprint: String,
}

impl fmt::Debug for FfiSshKeyMaterial {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("FfiSshKeyMaterial")
            .field("private_key", &REDACTED)
            .field("public_key", &REDACTED)
            .field("fingerprint", &self.fingerprint)
            .finish()
    }
}

impl From<SshKeyMaterial> for FfiSshKeyMaterial {
    fn from(value: SshKeyMaterial) -> Self {
        Self {
            private_key: value.private_key.expose_secret().to_owned(),
            public_key: value.public_key,
            fingerprint: value.fingerprint,
        }
    }
}

impl From<FfiSshKeyMaterial> for VaultSshKey {
    fn from(value: FfiSshKeyMaterial) -> Self {
        Self {
            private_key: Some(SecretString::from(value.private_key)),
            public_key: Some(value.public_key),
            key_fingerprint: Some(value.fingerprint),
        }
    }
}

fn ssh_key_material(value: &VaultSshKey) -> Option<FfiSshKeyMaterial> {
    Some(FfiSshKeyMaterial {
        private_key: value.private_key.as_ref()?.expose_secret().to_owned(),
        public_key: value.public_key.clone()?,
        fingerprint: value.key_fingerprint.clone()?,
    })
}

#[derive(Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiVaultPasswordHistory {
    pub password: Option<String>,
    pub last_used_date: Option<String>,
}

impl fmt::Debug for FfiVaultPasswordHistory {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("FfiVaultPasswordHistory")
            .field("password", &redacted_opt(self.password.as_ref()))
            .field("last_used_date", &self.last_used_date)
            .finish()
    }
}

impl From<&VaultPasswordHistory> for FfiVaultPasswordHistory {
    fn from(value: &VaultPasswordHistory) -> Self {
        Self {
            password: value
                .password
                .as_ref()
                .map(|s| s.expose_secret().to_owned()),
            last_used_date: value.last_used_date.clone(),
        }
    }
}

impl From<FfiVaultPasswordHistory> for VaultPasswordHistory {
    fn from(value: FfiVaultPasswordHistory) -> Self {
        Self {
            password: value.password.map(SecretString::from),
            last_used_date: value.last_used_date,
        }
    }
}

#[derive(Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiVaultItem {
    pub id: String,
    pub organization_id: Option<String>,
    pub folder_id: Option<String>,
    pub cipher_type: FfiCipherType,
    pub name: String,
    pub notes: Option<String>,
    pub favorite: bool,
    pub reprompt: Option<u8>,
    pub fields: Vec<FfiVaultField>,
    pub login: Option<FfiVaultLogin>,
    pub secure_note: Option<FfiVaultSecureNote>,
    pub card: Option<FfiVaultCard>,
    pub identity: Option<FfiVaultIdentity>,
    pub ssh_key: Option<FfiVaultSshKey>,
    pub password_history: Vec<FfiVaultPasswordHistory>,
    pub collection_ids: Vec<String>,
    pub revision_date: Option<String>,
    pub creation_date: Option<String>,
    pub deleted_date: Option<String>,
    #[uniffi(default = false)]
    pub is_api_credential: bool,
    #[uniffi(default = None)]
    pub api_credential_expiry: Option<String>,
}

impl fmt::Debug for FfiVaultItem {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("FfiVaultItem")
            .field("id", &self.id)
            .field("organization_id", &self.organization_id)
            .field("folder_id", &self.folder_id)
            .field("cipher_type", &self.cipher_type)
            .field("name", &self.name)
            .field("notes", &redacted_opt(self.notes.as_ref()))
            .field("favorite", &self.favorite)
            .field("reprompt", &self.reprompt)
            .field("fields", &self.fields)
            .field("login", &self.login)
            .field("secure_note", &self.secure_note)
            .field("card", &self.card)
            .field("identity", &self.identity)
            .field("ssh_key", &self.ssh_key)
            .field("password_history", &self.password_history)
            .field("collection_ids", &self.collection_ids)
            .field("revision_date", &self.revision_date)
            .field("creation_date", &self.creation_date)
            .field("deleted_date", &self.deleted_date)
            .field("is_api_credential", &self.is_api_credential)
            .field("api_credential_expiry", &self.api_credential_expiry)
            .finish()
    }
}

impl From<&VaultItem> for FfiVaultItem {
    fn from(value: &VaultItem) -> Self {
        Self {
            id: value.id.clone(),
            organization_id: value.organization_id.clone(),
            folder_id: value.folder_id.clone(),
            cipher_type: FfiCipherType::from(value.cipher_type),
            name: value.name.clone(),
            notes: value.notes.as_ref().map(|s| s.expose_secret().to_owned()),
            favorite: value.favorite,
            reprompt: value.reprompt,
            fields: value.fields.iter().map(FfiVaultField::from).collect(),
            login: value.login.as_ref().map(FfiVaultLogin::from),
            secure_note: value.secure_note.as_ref().map(FfiVaultSecureNote::from),
            card: value.card.as_ref().map(FfiVaultCard::from),
            identity: value.identity.as_ref().map(FfiVaultIdentity::from),
            ssh_key: value.ssh_key.as_ref().map(FfiVaultSshKey::from),
            password_history: value
                .password_history
                .iter()
                .map(FfiVaultPasswordHistory::from)
                .collect(),
            collection_ids: value.collection_ids.clone(),
            revision_date: value.revision_date.clone(),
            creation_date: value.creation_date.clone(),
            deleted_date: value.deleted_date.clone(),
            is_api_credential: value.is_api_credential(),
            api_credential_expiry: value.api_credential_expiry().map(|date| date.to_string()),
        }
    }
}

impl From<FfiVaultItem> for VaultItem {
    fn from(value: FfiVaultItem) -> Self {
        Self {
            id: value.id,
            organization_id: value.organization_id,
            folder_id: value.folder_id,
            cipher_type: CipherType::from(value.cipher_type),
            name: value.name,
            notes: value.notes.map(SecretString::from),
            favorite: value.favorite,
            reprompt: value.reprompt,
            fields: value.fields.into_iter().map(VaultField::from).collect(),
            login: value.login.map(VaultLogin::from),
            secure_note: value.secure_note.map(VaultSecureNote::from),
            card: value.card.map(VaultCard::from),
            identity: value.identity.map(VaultIdentity::from),
            ssh_key: None,
            password_history: value
                .password_history
                .into_iter()
                .map(VaultPasswordHistory::from)
                .collect(),
            collection_ids: value.collection_ids,
            revision_date: value.revision_date,
            creation_date: value.creation_date,
            deleted_date: value.deleted_date,
        }
    }
}

#[derive(Clone, PartialEq, Eq, uniffi::Record)]
pub struct NewFfiVaultItem {
    pub organization_id: Option<String>,
    pub folder_id: Option<String>,
    pub cipher_type: FfiCipherType,
    pub name: String,
    pub notes: Option<String>,
    pub favorite: bool,
    pub reprompt: Option<u8>,
    pub fields: Vec<FfiVaultField>,
    pub login: Option<FfiVaultLogin>,
    pub secure_note: Option<FfiVaultSecureNote>,
    pub card: Option<FfiVaultCard>,
    pub identity: Option<FfiVaultIdentity>,
    #[uniffi(default = None)]
    pub ssh_key: Option<FfiSshKeyMaterial>,
}

impl fmt::Debug for NewFfiVaultItem {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("NewFfiVaultItem")
            .field("organization_id", &self.organization_id)
            .field("folder_id", &self.folder_id)
            .field("cipher_type", &self.cipher_type)
            .field("name", &self.name)
            .field("notes", &redacted_opt(self.notes.as_ref()))
            .field("favorite", &self.favorite)
            .field("reprompt", &self.reprompt)
            .field("fields", &self.fields)
            .field("login", &self.login)
            .field("secure_note", &self.secure_note)
            .field("card", &self.card)
            .field("identity", &self.identity)
            .field("ssh_key", &self.ssh_key)
            .finish()
    }
}

impl From<&NewVaultItem> for NewFfiVaultItem {
    fn from(value: &NewVaultItem) -> Self {
        Self {
            organization_id: value.organization_id.clone(),
            folder_id: value.folder_id.clone(),
            cipher_type: FfiCipherType::from(value.cipher_type),
            name: value.name.clone(),
            notes: value.notes.as_ref().map(|s| s.expose_secret().to_owned()),
            favorite: value.favorite,
            reprompt: value.reprompt,
            fields: value.fields.iter().map(FfiVaultField::from).collect(),
            login: value.login.as_ref().map(FfiVaultLogin::from),
            secure_note: value.secure_note.as_ref().map(FfiVaultSecureNote::from),
            card: value.card.as_ref().map(FfiVaultCard::from),
            identity: value.identity.as_ref().map(FfiVaultIdentity::from),
            ssh_key: value.ssh_key.as_ref().and_then(ssh_key_material),
        }
    }
}

impl From<NewFfiVaultItem> for NewVaultItem {
    fn from(value: NewFfiVaultItem) -> Self {
        Self {
            organization_id: value.organization_id,
            folder_id: value.folder_id,
            cipher_type: CipherType::from(value.cipher_type),
            name: value.name,
            notes: value.notes.map(SecretString::from),
            favorite: value.favorite,
            reprompt: value.reprompt,
            fields: value.fields.into_iter().map(VaultField::from).collect(),
            login: value.login.map(VaultLogin::from),
            secure_note: value.secure_note.map(VaultSecureNote::from),
            card: value.card.map(VaultCard::from),
            identity: value.identity.map(VaultIdentity::from),
            ssh_key: value.ssh_key.map(VaultSshKey::from),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiVaultFolder {
    pub id: String,
    pub name: String,
    pub creation_date: Option<String>,
    pub revision_date: Option<String>,
}

impl From<&VaultFolder> for FfiVaultFolder {
    fn from(value: &VaultFolder) -> Self {
        Self {
            id: value.id.clone(),
            name: value.name.clone(),
            creation_date: value.creation_date.clone(),
            revision_date: value.revision_date.clone(),
        }
    }
}

impl From<FfiVaultFolder> for VaultFolder {
    fn from(value: FfiVaultFolder) -> Self {
        Self {
            id: value.id,
            name: value.name,
            creation_date: value.creation_date,
            revision_date: value.revision_date,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiKdfConfig {
    Pbkdf2 {
        iterations: u32,
    },
    Argon2id {
        iterations: u32,
        memory_mb: u32,
        parallelism: u32,
    },
}

impl From<KdfConfig> for FfiKdfConfig {
    fn from(value: KdfConfig) -> Self {
        match value {
            KdfConfig::Pbkdf2 { iterations } => Self::Pbkdf2 { iterations },
            KdfConfig::Argon2id {
                iterations,
                memory_mb,
                parallelism,
            } => Self::Argon2id {
                iterations,
                memory_mb,
                parallelism,
            },
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiVaultProfile {
    pub id: String,
    pub name: Option<String>,
    pub email: String,
    pub email_verified: Option<bool>,
    pub premium: Option<bool>,
    pub master_password_hint: Option<String>,
    pub culture: Option<String>,
    pub two_factor_enabled: Option<bool>,
    pub security_stamp: Option<String>,
    pub kdf: Option<FfiKdfConfig>,
}

impl From<&VaultProfile> for FfiVaultProfile {
    fn from(value: &VaultProfile) -> Self {
        Self {
            id: value.id.clone(),
            name: value.name.clone(),
            email: value.email.clone(),
            email_verified: value.email_verified,
            premium: value.premium,
            master_password_hint: value.master_password_hint.clone(),
            culture: value.culture.clone(),
            two_factor_enabled: value.two_factor_enabled,
            security_stamp: value.security_stamp.clone(),
            kdf: value.kdf.map(FfiKdfConfig::from),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiVaultStatus {
    SignedOut,
    Locked,
    Unlocked,
}

impl From<VaultStatus> for FfiVaultStatus {
    fn from(value: VaultStatus) -> Self {
        match value {
            VaultStatus::SignedOut => Self::SignedOut,
            VaultStatus::Locked => Self::Locked,
            VaultStatus::Unlocked => Self::Unlocked,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, uniffi::Enum)]
pub enum FfiTwoFactorProvider {
    Authenticator,
    Email,
    Duo,
    YubiKey,
    U2f,
    Remember,
    OrganizationDuo,
    WebAuthn,
    RecoveryCode,
    Other { code: u8 },
}

impl From<TwoFactorProvider> for FfiTwoFactorProvider {
    fn from(value: TwoFactorProvider) -> Self {
        match value {
            TwoFactorProvider::Authenticator => Self::Authenticator,
            TwoFactorProvider::Email => Self::Email,
            TwoFactorProvider::Duo => Self::Duo,
            TwoFactorProvider::YubiKey => Self::YubiKey,
            TwoFactorProvider::U2f => Self::U2f,
            TwoFactorProvider::Remember => Self::Remember,
            TwoFactorProvider::OrganizationDuo => Self::OrganizationDuo,
            TwoFactorProvider::WebAuthn => Self::WebAuthn,
            TwoFactorProvider::RecoveryCode => Self::RecoveryCode,
            TwoFactorProvider::Other(code) => Self::Other { code },
        }
    }
}

impl From<FfiTwoFactorProvider> for TwoFactorProvider {
    fn from(value: FfiTwoFactorProvider) -> Self {
        match value {
            FfiTwoFactorProvider::Authenticator => Self::Authenticator,
            FfiTwoFactorProvider::Email => Self::Email,
            FfiTwoFactorProvider::Duo => Self::Duo,
            FfiTwoFactorProvider::YubiKey => Self::YubiKey,
            FfiTwoFactorProvider::U2f => Self::U2f,
            FfiTwoFactorProvider::Remember => Self::Remember,
            FfiTwoFactorProvider::OrganizationDuo => Self::OrganizationDuo,
            FfiTwoFactorProvider::WebAuthn => Self::WebAuthn,
            FfiTwoFactorProvider::RecoveryCode => Self::RecoveryCode,
            FfiTwoFactorProvider::Other { code } => Self::Other(code),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiTwoFactorChallenge {
    pub providers: Vec<FfiTwoFactorProvider>,
    pub provider_data_json: String,
    pub error: Option<String>,
    pub error_description: Option<String>,
}

impl TryFrom<TwoFactorChallenge> for FfiTwoFactorChallenge {
    type Error = FfiError;

    fn try_from(value: TwoFactorChallenge) -> Result<Self, Self::Error> {
        let provider_data_json =
            serde_json::to_string(&value.provider_data).map_err(|err| FfiError::Serialization {
                message: format!("failed to serialize 2FA provider data: {err}"),
            })?;
        Ok(Self {
            providers: value
                .providers
                .into_iter()
                .map(FfiTwoFactorProvider::from)
                .collect(),
            provider_data_json,
            error: value.error,
            error_description: value.error_description,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum FfiSignInOutcome {
    Unlocked,
    TwoFactorRequired { challenge: FfiTwoFactorChallenge },
}

impl TryFrom<CoreSignInOutcome> for FfiSignInOutcome {
    type Error = FfiError;

    fn try_from(value: CoreSignInOutcome) -> Result<Self, Self::Error> {
        match value {
            CoreSignInOutcome::Unlocked => Ok(Self::Unlocked),
            CoreSignInOutcome::TwoFactorRequired(challenge) => Ok(Self::TwoFactorRequired {
                challenge: FfiTwoFactorChallenge::try_from(challenge)?,
            }),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct FfiSyncSummary {
    pub ciphers: u64,
    pub folders: u64,
    pub collections: u64,
    pub synced_at_ms: i64,
}

impl From<SyncSummary> for FfiSyncSummary {
    fn from(value: SyncSummary) -> Self {
        Self {
            ciphers: usize_to_u64(value.ciphers),
            folders: usize_to_u64(value.folders),
            collections: usize_to_u64(value.collections),
            synced_at_ms: value.synced_at_ms,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiSyncIfChangedOutcome {
    Unchanged { checked_at_ms: i64 },
    Synced { summary: FfiSyncSummary },
}

impl From<SyncIfChangedOutcome> for FfiSyncIfChangedOutcome {
    fn from(value: SyncIfChangedOutcome) -> Self {
        match value {
            SyncIfChangedOutcome::Unchanged { checked_at_ms } => Self::Unchanged { checked_at_ms },
            SyncIfChangedOutcome::Synced(summary) => Self::Synced {
                summary: FfiSyncSummary::from(summary),
            },
        }
    }
}

#[derive(Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiSessionTokens {
    pub access_token: String,
    pub token_type: String,
    pub refresh_token: Option<String>,
    pub two_factor_token: Option<String>,
}

impl fmt::Debug for FfiSessionTokens {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("FfiSessionTokens")
            .field("access_token", &REDACTED)
            .field("token_type", &self.token_type)
            .field("refresh_token", &redacted_opt(self.refresh_token.as_ref()))
            .field(
                "two_factor_token",
                &redacted_opt(self.two_factor_token.as_ref()),
            )
            .finish()
    }
}

impl From<SessionTokens> for FfiSessionTokens {
    fn from(value: SessionTokens) -> Self {
        Self {
            access_token: value.access_token.expose_secret().to_owned(),
            token_type: value.token_type,
            refresh_token: value.refresh_token.map(|s| s.expose_secret().to_owned()),
            two_factor_token: value.two_factor_token.map(|s| s.expose_secret().to_owned()),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct FfiCharClassRule {
    pub enabled: bool,
    pub min_count: u32,
}

impl TryFrom<FfiCharClassRule> for CharClassRule {
    type Error = FfiError;

    fn try_from(value: FfiCharClassRule) -> Result<Self, Self::Error> {
        Ok(Self {
            enabled: value.enabled,
            min_count: u32_to_usize(value.min_count, "min_count")?,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiPasswordOptions {
    pub length: u32,
    pub uppercase: FfiCharClassRule,
    pub lowercase: FfiCharClassRule,
    pub digits: FfiCharClassRule,
    pub symbols: FfiCharClassRule,
    pub exclude_ambiguous: bool,
}

impl TryFrom<FfiPasswordOptions> for PasswordOptions {
    type Error = FfiError;

    fn try_from(value: FfiPasswordOptions) -> Result<Self, Self::Error> {
        Ok(Self {
            length: u32_to_usize(value.length, "length")?,
            uppercase: CharClassRule::try_from(value.uppercase)?,
            lowercase: CharClassRule::try_from(value.lowercase)?,
            digits: CharClassRule::try_from(value.digits)?,
            symbols: CharClassRule::try_from(value.symbols)?,
            exclude_ambiguous: value.exclude_ambiguous,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiPassphraseOptions {
    pub word_count: u32,
    pub separator: String,
    pub capitalize: bool,
    pub include_number: bool,
}

impl TryFrom<FfiPassphraseOptions> for PassphraseOptions {
    type Error = FfiError;

    fn try_from(value: FfiPassphraseOptions) -> Result<Self, Self::Error> {
        Ok(Self {
            word_count: u32_to_usize(value.word_count, "word_count")?,
            separator: value.separator,
            capitalize: value.capitalize,
            include_number: value.include_number,
        })
    }
}

#[derive(Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiTotpCode {
    pub code: String,
    pub period_seconds: u64,
    pub remaining_seconds: u64,
}

impl fmt::Debug for FfiTotpCode {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("FfiTotpCode")
            .field("code", &REDACTED)
            .field("period_seconds", &self.period_seconds)
            .field("remaining_seconds", &self.remaining_seconds)
            .finish()
    }
}

impl From<TotpCode> for FfiTotpCode {
    fn from(value: TotpCode) -> Self {
        Self {
            code: value.code.expose_secret().to_owned(),
            period_seconds: value.period_seconds,
            remaining_seconds: value.remaining_seconds,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, uniffi::Enum)]
pub enum FfiUriMatchMode {
    BaseDomain,
    Host,
    StartsWith,
    Exact,
    RegularExpression,
    Never,
}

impl From<FfiUriMatchMode> for UriMatchMode {
    fn from(value: FfiUriMatchMode) -> Self {
        match value {
            FfiUriMatchMode::BaseDomain => Self::BaseDomain,
            FfiUriMatchMode::Host => Self::Host,
            FfiUriMatchMode::StartsWith => Self::StartsWith,
            FfiUriMatchMode::Exact => Self::Exact,
            FfiUriMatchMode::RegularExpression => Self::RegularExpression,
            FfiUriMatchMode::Never => Self::Never,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct FfiFrecencyEntry {
    pub use_count: u32,
    pub last_used_unix_secs: i64,
}

impl From<FfiFrecencyEntry> for FrecencyEntry {
    fn from(value: FfiFrecencyEntry) -> Self {
        Self {
            use_count: value.use_count,
            last_used_unix_secs: value.last_used_unix_secs,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, uniffi::Enum)]
pub enum FfiMatchedField {
    DomainContext,
    Name,
    Username,
    UriHost,
    Folder,
    CustomField,
    Notes,
}

impl From<MatchedField> for FfiMatchedField {
    fn from(value: MatchedField) -> Self {
        match value {
            MatchedField::DomainContext => Self::DomainContext,
            MatchedField::Name => Self::Name,
            MatchedField::Username => Self::Username,
            MatchedField::UriHost => Self::UriHost,
            MatchedField::Folder => Self::Folder,
            MatchedField::CustomField => Self::CustomField,
            MatchedField::Notes => Self::Notes,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiSearchHit {
    pub item: FfiVaultItem,
    pub score: i64,
    pub domain_matched: bool,
    pub matched_fields: Vec<FfiMatchedField>,
}

impl From<SearchHit<'_>> for FfiSearchHit {
    fn from(value: SearchHit<'_>) -> Self {
        Self {
            item: FfiVaultItem::from(value.item),
            score: value.score,
            domain_matched: value.domain_matched,
            matched_fields: value
                .matched_fields
                .into_iter()
                .map(FfiMatchedField::from)
                .collect(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiSearchOptions {
    pub query: String,
    pub context_uri: Option<String>,
    pub folders: Vec<FfiVaultFolder>,
    pub frecency: HashMap<String, FfiFrecencyEntry>,
    pub now_unix_secs: Option<i64>,
    pub default_uri_match_mode: FfiUriMatchMode,
    pub include_deleted: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, uniffi::Enum)]
pub enum FfiPasswordStrength {
    VeryWeak,
    Weak,
    Fair,
    Strong,
    VeryStrong,
}

impl From<PasswordStrength> for FfiPasswordStrength {
    fn from(value: PasswordStrength) -> Self {
        match value {
            PasswordStrength::VeryWeak => Self::VeryWeak,
            PasswordStrength::Weak => Self::Weak,
            PasswordStrength::Fair => Self::Fair,
            PasswordStrength::Strong => Self::Strong,
            PasswordStrength::VeryStrong => Self::VeryStrong,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, uniffi::Enum)]
pub enum FfiWeakPasswordReason {
    Empty,
    TooShort,
    CommonPassword,
    LowEntropy,
    RepeatedOrSequential,
}

impl From<WeakPasswordReason> for FfiWeakPasswordReason {
    fn from(value: WeakPasswordReason) -> Self {
        match value {
            WeakPasswordReason::Empty => Self::Empty,
            WeakPasswordReason::TooShort => Self::TooShort,
            WeakPasswordReason::CommonPassword => Self::CommonPassword,
            WeakPasswordReason::LowEntropy => Self::LowEntropy,
            WeakPasswordReason::RepeatedOrSequential => Self::RepeatedOrSequential,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiPasswordAssessment {
    pub strength: FfiPasswordStrength,
    pub score: u8,
    pub reasons: Vec<FfiWeakPasswordReason>,
    pub is_weak: bool,
}

impl From<&PasswordAssessment> for FfiPasswordAssessment {
    fn from(value: &PasswordAssessment) -> Self {
        Self {
            strength: FfiPasswordStrength::from(value.strength),
            score: value.score,
            reasons: value
                .reasons
                .iter()
                .copied()
                .map(FfiWeakPasswordReason::from)
                .collect(),
            is_weak: value.is_weak(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiWatchtowerItemRef {
    pub item_id: String,
    pub item_name: String,
    pub username: Option<String>,
}

impl From<&WatchtowerItemRef> for FfiWatchtowerItemRef {
    fn from(value: &WatchtowerItemRef) -> Self {
        Self {
            item_id: value.item_id.clone(),
            item_name: value.item_name.clone(),
            username: value.username.clone(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiWeakPasswordFinding {
    pub item_id: String,
    pub item_name: String,
    pub username: Option<String>,
    pub assessment: FfiPasswordAssessment,
}

impl From<&WeakPasswordFinding> for FfiWeakPasswordFinding {
    fn from(value: &WeakPasswordFinding) -> Self {
        Self {
            item_id: value.item_id.clone(),
            item_name: value.item_name.clone(),
            username: value.username.clone(),
            assessment: FfiPasswordAssessment::from(&value.assessment),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiReusedPasswordGroup {
    pub items: Vec<FfiWatchtowerItemRef>,
}

impl From<&ReusedPasswordGroup> for FfiReusedPasswordGroup {
    fn from(value: &ReusedPasswordGroup) -> Self {
        Self {
            items: value.items.iter().map(FfiWatchtowerItemRef::from).collect(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiWatchtowerReport {
    pub total_logins: u64,
    pub weak_passwords: Vec<FfiWeakPasswordFinding>,
    pub reused_password_groups: Vec<FfiReusedPasswordGroup>,
    pub missing_two_factor: Vec<FfiWatchtowerItemRef>,
    pub reused_item_count: u64,
    #[uniffi(default = [])]
    pub expiring_credentials: Vec<FfiExpiringCredential>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiExpiringCredential {
    pub item: FfiWatchtowerItemRef,
    pub expiry: String,
}

impl From<&ExpiringCredential> for FfiExpiringCredential {
    fn from(value: &ExpiringCredential) -> Self {
        Self {
            item: FfiWatchtowerItemRef::from(&value.item),
            expiry: value.expiry.to_string(),
        }
    }
}

impl From<&WatchtowerReport> for FfiWatchtowerReport {
    fn from(value: &WatchtowerReport) -> Self {
        Self {
            total_logins: usize_to_u64(value.total_logins),
            weak_passwords: value
                .weak_passwords
                .iter()
                .map(FfiWeakPasswordFinding::from)
                .collect(),
            reused_password_groups: value
                .reused_password_groups
                .iter()
                .map(FfiReusedPasswordGroup::from)
                .collect(),
            missing_two_factor: value
                .missing_two_factor
                .iter()
                .map(FfiWatchtowerItemRef::from)
                .collect(),
            reused_item_count: usize_to_u64(value.reused_item_count()),
            expiring_credentials: value
                .expiring_credentials
                .iter()
                .map(FfiExpiringCredential::from)
                .collect(),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, uniffi::Enum)]
pub enum FfiPasskeyAlgorithm {
    Es256,
    EdDsa,
}

impl From<PasskeyAlgorithm> for FfiPasskeyAlgorithm {
    fn from(value: PasskeyAlgorithm) -> Self {
        match value {
            PasskeyAlgorithm::Es256 => Self::Es256,
            PasskeyAlgorithm::EdDsa => Self::EdDsa,
        }
    }
}

impl From<FfiPasskeyAlgorithm> for PasskeyAlgorithm {
    fn from(value: FfiPasskeyAlgorithm) -> Self {
        match value {
            FfiPasskeyAlgorithm::Es256 => Self::Es256,
            FfiPasskeyAlgorithm::EdDsa => Self::EdDsa,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum FfiPasskeyClientDataInput {
    Challenge {
        challenge: Vec<u8>,
        origin: Option<String>,
        cross_origin: bool,
    },
    Json {
        client_data_json: Vec<u8>,
    },
    Hash {
        client_data_hash: Vec<u8>,
    },
}

impl TryFrom<FfiPasskeyClientDataInput> for ClientDataInput {
    type Error = FfiError;

    fn try_from(value: FfiPasskeyClientDataInput) -> Result<Self, Self::Error> {
        match value {
            FfiPasskeyClientDataInput::Challenge {
                challenge,
                origin,
                cross_origin,
            } => Ok(Self::BuildFromChallenge {
                challenge,
                origin,
                cross_origin,
            }),
            FfiPasskeyClientDataInput::Json { client_data_json } => {
                Ok(Self::PrecomputedJson(client_data_json))
            }
            FfiPasskeyClientDataInput::Hash { client_data_hash } => {
                let hash: [u8; 32] =
                    client_data_hash
                        .try_into()
                        .map_err(|_| FfiError::InvalidInput {
                            message: "client_data_hash must be 32 bytes".to_owned(),
                        })?;
                Ok(Self::PrecomputedHash(hash))
            }
        }
    }
}

#[derive(Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiCreatePasskeyRequest {
    pub rp_id: String,
    pub rp_name: Option<String>,
    pub user_handle: Vec<u8>,
    pub user_name: String,
    pub user_display_name: Option<String>,
    pub client_data: FfiPasskeyClientDataInput,
    pub pub_key_cred_params: Vec<i64>,
    pub discoverable: bool,
    pub user_verified: bool,
    pub creation_date: Option<String>,
    pub target_item_id: Option<String>,
    pub item_name: Option<String>,
    pub exclude_credential_ids: Vec<Vec<u8>>,
}

impl fmt::Debug for FfiCreatePasskeyRequest {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("FfiCreatePasskeyRequest")
            .field("rp_id", &self.rp_id)
            .field("rp_name", &self.rp_name)
            .field("user_handle", &REDACTED)
            .field("user_name", &self.user_name)
            .field("user_display_name", &self.user_display_name)
            .field("client_data", &self.client_data)
            .field("pub_key_cred_params", &self.pub_key_cred_params)
            .field("discoverable", &self.discoverable)
            .field("user_verified", &self.user_verified)
            .field("creation_date", &self.creation_date)
            .field("target_item_id", &self.target_item_id)
            .field("item_name", &self.item_name)
            .field("exclude_credential_ids", &self.exclude_credential_ids)
            .finish()
    }
}

impl TryFrom<FfiCreatePasskeyRequest> for CreatePasskeyRequest {
    type Error = FfiError;

    fn try_from(value: FfiCreatePasskeyRequest) -> Result<Self, Self::Error> {
        Ok(Self {
            rp_id: value.rp_id,
            rp_name: value.rp_name,
            user_handle: SecretBytes::from(value.user_handle),
            user_name: value.user_name,
            user_display_name: value.user_display_name,
            client_data: ClientDataInput::try_from(value.client_data)?,
            pub_key_cred_params: value.pub_key_cred_params,
            discoverable: value.discoverable,
            user_verified: value.user_verified,
            creation_date: value.creation_date,
        })
    }
}

impl TryFrom<FfiCreatePasskeyRequest> for VaultCreatePasskeySpec {
    type Error = FfiError;

    fn try_from(value: FfiCreatePasskeyRequest) -> Result<Self, Self::Error> {
        let target_item_id = value.target_item_id.clone();
        let item_name = value.item_name.clone();
        let exclude_credential_ids = value.exclude_credential_ids.clone();
        Ok(Self {
            request: CreatePasskeyRequest::try_from(value)?,
            target_item_id,
            item_name,
            exclude_credential_ids,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiCreatePasskeyResult {
    pub credential: FfiVaultFido2Credential,
    pub credential_id_raw: Vec<u8>,
    pub credential_id_b64: String,
    pub client_data_json: Vec<u8>,
    pub authenticator_data: Vec<u8>,
    pub attestation_object: Vec<u8>,
    pub public_key_cose: Vec<u8>,
    pub public_key_spki: Vec<u8>,
    pub algorithm: FfiPasskeyAlgorithm,
    pub transports: Vec<String>,
}

impl From<&CreatePasskeyResult> for FfiCreatePasskeyResult {
    fn from(value: &CreatePasskeyResult) -> Self {
        Self {
            credential: FfiVaultFido2Credential::from(&value.credential),
            credential_id_raw: value.credential_id_raw.clone(),
            credential_id_b64: value.credential_id_b64.clone(),
            client_data_json: value.client_data_json.clone(),
            authenticator_data: value.authenticator_data.clone(),
            attestation_object: value.attestation_object.clone(),
            public_key_cose: value.public_key_cose.clone(),
            public_key_spki: value.public_key_spki.clone(),
            algorithm: FfiPasskeyAlgorithm::from(value.algorithm),
            transports: value.transports.clone(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiCreatePasskeyOutcome {
    pub item: FfiVaultItem,
    pub response: FfiCreatePasskeyResult,
}

impl From<&VaultCreatePasskeyOutcome> for FfiCreatePasskeyOutcome {
    fn from(value: &VaultCreatePasskeyOutcome) -> Self {
        Self {
            item: FfiVaultItem::from(&value.item),
            response: FfiCreatePasskeyResult::from(&value.response),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiVaultPasskeyEntry {
    pub item_id: String,
    pub item_name: String,
    pub username: Option<String>,
    pub credential_index: u32,
    pub credential: FfiVaultFido2Credential,
    pub credential_id_raw: Vec<u8>,
    pub credential_id_b64: String,
}

impl From<&VaultPasskeyEntry> for FfiVaultPasskeyEntry {
    fn from(value: &VaultPasskeyEntry) -> Self {
        Self {
            item_id: value.item_id.clone(),
            item_name: value.item_name.clone(),
            username: value.username.clone(),
            credential_index: u32::try_from(value.credential_index).unwrap_or(u32::MAX),
            credential: FfiVaultFido2Credential::from(&value.credential),
            credential_id_raw: value.credential_id_raw.clone(),
            credential_id_b64: value.credential_id_b64.clone(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiAssertPasskeyRequest {
    pub item_id: Option<String>,
    pub credential_id: Option<Vec<u8>>,
    pub rp_id: String,
    pub client_data: FfiPasskeyClientDataInput,
    pub user_verified: bool,
}

impl TryFrom<FfiAssertPasskeyRequest> for AssertPasskeyRequest {
    type Error = FfiError;

    fn try_from(value: FfiAssertPasskeyRequest) -> Result<Self, Self::Error> {
        Ok(Self {
            rp_id: value.rp_id,
            client_data: ClientDataInput::try_from(value.client_data)?,
            user_verified: value.user_verified,
        })
    }
}

impl TryFrom<FfiAssertPasskeyRequest> for VaultAssertPasskeySpec {
    type Error = FfiError;

    fn try_from(value: FfiAssertPasskeyRequest) -> Result<Self, Self::Error> {
        let item_id = value.item_id.clone();
        let credential_id = value.credential_id.clone();
        Ok(Self {
            item_id,
            credential_id,
            request: AssertPasskeyRequest::try_from(value)?,
        })
    }
}

#[derive(Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiAssertPasskeyResult {
    pub credential: FfiVaultFido2Credential,
    pub counter_updated: bool,
    pub credential_id_raw: Vec<u8>,
    pub credential_id_b64: String,
    pub vault_credential_id: String,
    pub client_data_json: Vec<u8>,
    pub authenticator_data: Vec<u8>,
    pub signature: Vec<u8>,
    pub user_handle: Option<Vec<u8>>,
}

impl fmt::Debug for FfiAssertPasskeyResult {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("FfiAssertPasskeyResult")
            .field("credential", &self.credential)
            .field("counter_updated", &self.counter_updated)
            .field("credential_id_raw", &self.credential_id_raw)
            .field("credential_id_b64", &self.credential_id_b64)
            .field("vault_credential_id", &self.vault_credential_id)
            .field("client_data_json", &self.client_data_json)
            .field("authenticator_data", &self.authenticator_data)
            .field("signature", &self.signature)
            .field("user_handle", &redacted_opt(self.user_handle.as_ref()))
            .finish()
    }
}

impl From<&AssertPasskeyResult> for FfiAssertPasskeyResult {
    fn from(value: &AssertPasskeyResult) -> Self {
        Self {
            credential: FfiVaultFido2Credential::from(&value.credential),
            counter_updated: value.counter_updated,
            credential_id_raw: value.credential_id_raw.clone(),
            credential_id_b64: value.credential_id_b64.clone(),
            vault_credential_id: value.vault_credential_id.clone(),
            client_data_json: value.client_data_json.clone(),
            authenticator_data: value.authenticator_data.clone(),
            signature: value.signature.clone(),
            user_handle: value
                .user_handle
                .as_ref()
                .map(|h| h.expose_secret().to_vec()),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiAssertPasskeyOutcome {
    pub item: FfiVaultItem,
    pub response: FfiAssertPasskeyResult,
}

impl From<&VaultAssertPasskeyOutcome> for FfiAssertPasskeyOutcome {
    fn from(value: &VaultAssertPasskeyOutcome) -> Self {
        Self {
            item: FfiVaultItem::from(&value.item),
            response: FfiAssertPasskeyResult::from(&value.response),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiDotenvKind {
    Ordinary,
    Invalid,
    Complete,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiDotenvDiagnosticKind {
    MissingAssignment,
    InvalidName,
    UnterminatedQuote,
    UnexpectedSuffix,
    DuplicateName,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiDotenvDiagnostic {
    pub line: u64,
    pub kind: FfiDotenvDiagnosticKind,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiUtf8Range {
    pub start: u64,
    pub end_exclusive: u64,
}

impl From<std::ops::Range<usize>> for FfiUtf8Range {
    fn from(range: std::ops::Range<usize>) -> Self {
        Self {
            start: usize_to_u64(range.start),
            end_exclusive: usize_to_u64(range.end),
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiDotenvOccurrence {
    pub line: u64,
    pub export_prefix: Option<FfiUtf8Range>,
    pub name: FfiUtf8Range,
    pub equals: FfiUtf8Range,
    pub value_token: FfiUtf8Range,
    pub value: FfiUtf8Range,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiDotenvAnalysis {
    pub kind: FfiDotenvKind,
    pub occurrences: Vec<FfiDotenvOccurrence>,
    pub comments: Vec<FfiUtf8Range>,
    pub diagnostics: Vec<FfiDotenvDiagnostic>,
}

impl From<dotenv::Occurrence> for FfiDotenvOccurrence {
    fn from(row: dotenv::Occurrence) -> Self {
        Self {
            line: usize_to_u64(row.line),
            export_prefix: row.export_prefix.map(FfiUtf8Range::from),
            name: row.name.into(),
            equals: row.equals.into(),
            value_token: row.value_token.into(),
            value: row.value.into(),
        }
    }
}

impl From<dotenv::Diagnostic> for FfiDotenvDiagnostic {
    fn from(diagnostic: dotenv::Diagnostic) -> Self {
        use dotenv::DiagnosticKind;
        let kind = match diagnostic.kind {
            DiagnosticKind::MissingAssignment => FfiDotenvDiagnosticKind::MissingAssignment,
            DiagnosticKind::InvalidName => FfiDotenvDiagnosticKind::InvalidName,
            DiagnosticKind::UnterminatedQuote => FfiDotenvDiagnosticKind::UnterminatedQuote,
            DiagnosticKind::UnexpectedSuffix => FfiDotenvDiagnosticKind::UnexpectedSuffix,
            DiagnosticKind::DuplicateName => FfiDotenvDiagnosticKind::DuplicateName,
        };
        Self {
            line: usize_to_u64(diagnostic.line),
            kind,
        }
    }
}

impl From<dotenv::Analysis> for FfiDotenvAnalysis {
    fn from(analysis: dotenv::Analysis) -> Self {
        let kind = match analysis.kind {
            dotenv::DocumentKind::Ordinary => FfiDotenvKind::Ordinary,
            dotenv::DocumentKind::Invalid => FfiDotenvKind::Invalid,
            dotenv::DocumentKind::Complete => FfiDotenvKind::Complete,
        };
        Self {
            kind,
            occurrences: analysis
                .occurrences
                .into_iter()
                .map(FfiDotenvOccurrence::from)
                .collect(),
            comments: analysis
                .comments
                .into_iter()
                .map(FfiUtf8Range::from)
                .collect(),
            diagnostics: analysis
                .diagnostics
                .into_iter()
                .map(FfiDotenvDiagnostic::from)
                .collect(),
        }
    }
}
