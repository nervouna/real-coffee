use rc_core::api_key::{
    ApiKeyFieldSource, ApiKeyNote, ExtractedApiKeyField, NewApiKeyField, NewApiKeyNote,
};
use rc_core::crypto::KdfConfig;
use rc_core::error::CoreError;
use rc_core::generator::{CharClassRule, PassphraseOptions, PasswordOptions};
use rc_core::model::{
    CipherType, FieldType, NewVaultItem, VaultCard, VaultFido2Credential, VaultField,
    VaultFieldValue, VaultFolder, VaultIdentity, VaultItem, VaultLogin, VaultLoginUri,
    VaultPasswordHistory, VaultProfile, VaultSecureNote, VaultSshKey,
};
use rc_core::passkey::PasskeyMatch;
use rc_core::search::{FrecencyEntry, MatchedField, SearchHit};
use rc_core::secret::SecretString;
use rc_core::totp::TotpCode;
use rc_core::uri::UriMatchMode;
use rc_core::watchtower::{
    PasswordAssessment, PasswordStrength, ReusedPasswordGroup, WatchtowerItemRef, WatchtowerReport,
    WeakPasswordFinding, WeakPasswordReason,
};
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use std::fmt;

const REDACTED: &str = "[REDACTED]";

fn redacted_opt<T>(value: Option<&T>) -> Option<&'static str> {
    value.map(|_| REDACTED)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct WasmCipherType(pub u8);

impl Serialize for WasmCipherType {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_u8(self.0)
    }
}

impl<'de> Deserialize<'de> for WasmCipherType {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        #[serde(untagged)]
        enum Repr {
            Code(u8),
            Name(String),
        }
        match Repr::deserialize(deserializer)? {
            Repr::Code(code) => Ok(Self(code)),
            Repr::Name(name) => match name.as_str() {
                "login" | "Login" => Ok(Self(CipherType::LOGIN.0)),
                "secureNote" | "SecureNote" => Ok(Self(CipherType::SECURE_NOTE.0)),
                "card" | "Card" => Ok(Self(CipherType::CARD.0)),
                "identity" | "Identity" => Ok(Self(CipherType::IDENTITY.0)),
                "sshKey" | "SshKey" => Ok(Self(CipherType::SSH_KEY.0)),
                _ => Err(serde::de::Error::custom("unknown cipherType")),
            },
        }
    }
}

impl From<CipherType> for WasmCipherType {
    fn from(value: CipherType) -> Self {
        Self(value.0)
    }
}

impl From<WasmCipherType> for CipherType {
    fn from(value: WasmCipherType) -> Self {
        Self(value.0)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct WasmFieldType(pub u8);

impl Serialize for WasmFieldType {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_u8(self.0)
    }
}

impl<'de> Deserialize<'de> for WasmFieldType {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        #[serde(untagged)]
        enum Repr {
            Code(u8),
            Name(String),
        }
        match Repr::deserialize(deserializer)? {
            Repr::Code(code) => Ok(Self(code)),
            Repr::Name(name) => match name.as_str() {
                "text" | "Text" => Ok(Self(FieldType::Text.code())),
                "hidden" | "Hidden" => Ok(Self(FieldType::Hidden.code())),
                "boolean" | "Boolean" => Ok(Self(FieldType::Boolean.code())),
                "linked" | "Linked" => Ok(Self(FieldType::Linked.code())),
                _ => Err(serde::de::Error::custom("unknown fieldType")),
            },
        }
    }
}

impl From<FieldType> for WasmFieldType {
    fn from(value: FieldType) -> Self {
        Self(value.code())
    }
}

impl From<WasmFieldType> for FieldType {
    fn from(value: WasmFieldType) -> Self {
        Self::from_code(value.0)
    }
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WasmVaultField {
    #[serde(default)]
    pub name: Option<String>,
    #[serde(rename = "fieldType", alias = "type")]
    pub field_type: WasmFieldType,
    #[serde(default)]
    pub value: Option<String>,
    #[serde(default)]
    pub linked_id: Option<u32>,
}

impl fmt::Debug for WasmVaultField {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let debug_value = match FieldType::from(self.field_type) {
            FieldType::Hidden | FieldType::Other(_) => redacted_opt(self.value.as_ref()),
            FieldType::Text | FieldType::Boolean | FieldType::Linked => self.value.as_deref(),
        };
        f.debug_struct("WasmVaultField")
            .field("name", &self.name)
            .field("field_type", &self.field_type)
            .field("value", &debug_value)
            .field("linked_id", &self.linked_id)
            .finish()
    }
}

impl From<&VaultField> for WasmVaultField {
    fn from(field: &VaultField) -> Self {
        let (field_type, value) = match &field.value {
            VaultFieldValue::Text(val) => (WasmFieldType::from(FieldType::Text), val.clone()),
            VaultFieldValue::Hidden(val) => (
                WasmFieldType::from(FieldType::Hidden),
                val.as_ref().map(|s| s.expose_secret().to_owned()),
            ),
            VaultFieldValue::Boolean(val) => (WasmFieldType::from(FieldType::Boolean), val.clone()),
            VaultFieldValue::Linked(val) => (WasmFieldType::from(FieldType::Linked), val.clone()),
            VaultFieldValue::Other { field_type, value } => (
                WasmFieldType(*field_type),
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

impl From<WasmVaultField> for VaultField {
    fn from(field: WasmVaultField) -> Self {
        let value = match FieldType::from(field.field_type) {
            FieldType::Text => VaultFieldValue::Text(field.value),
            FieldType::Hidden => VaultFieldValue::Hidden(field.value.map(SecretString::from)),
            FieldType::Boolean => VaultFieldValue::Boolean(field.value),
            FieldType::Linked => VaultFieldValue::Linked(field.value),
            FieldType::Other(code) => VaultFieldValue::Other {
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

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WasmVaultLoginUri {
    #[serde(default)]
    pub uri: Option<String>,
    #[serde(default, alias = "match")]
    pub match_type: Option<u8>,
}

impl From<&VaultLoginUri> for WasmVaultLoginUri {
    fn from(value: &VaultLoginUri) -> Self {
        Self {
            uri: value.uri.clone(),
            match_type: value.match_type,
        }
    }
}

impl From<WasmVaultLoginUri> for VaultLoginUri {
    fn from(value: WasmVaultLoginUri) -> Self {
        Self {
            uri: value.uri,
            match_type: value.match_type,
        }
    }
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WasmVaultFido2Credential {
    #[serde(default)]
    pub credential_id: Option<String>,
    #[serde(default)]
    pub key_type: Option<String>,
    #[serde(default)]
    pub key_algorithm: Option<String>,
    #[serde(default)]
    pub key_curve: Option<String>,
    #[serde(default)]
    pub key_value: Option<String>,
    #[serde(default)]
    pub rp_id: Option<String>,
    #[serde(default)]
    pub user_handle: Option<String>,
    #[serde(default)]
    pub user_name: Option<String>,
    #[serde(default)]
    pub counter: Option<String>,
    #[serde(default)]
    pub rp_name: Option<String>,
    #[serde(default)]
    pub user_display_name: Option<String>,
    #[serde(default)]
    pub discoverable: Option<String>,
    #[serde(default)]
    pub creation_date: Option<String>,
}

impl fmt::Debug for WasmVaultFido2Credential {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("WasmVaultFido2Credential")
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

impl From<&VaultFido2Credential> for WasmVaultFido2Credential {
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

impl From<WasmVaultFido2Credential> for VaultFido2Credential {
    fn from(value: WasmVaultFido2Credential) -> Self {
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

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WasmVaultLogin {
    #[serde(default)]
    pub username: Option<String>,
    #[serde(default)]
    pub password: Option<String>,
    #[serde(default)]
    pub totp: Option<String>,
    #[serde(default)]
    pub uris: Vec<WasmVaultLoginUri>,
    #[serde(default)]
    pub password_revision_date: Option<String>,
    #[serde(default)]
    pub fido2_credentials: Vec<WasmVaultFido2Credential>,
}

impl fmt::Debug for WasmVaultLogin {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("WasmVaultLogin")
            .field("username", &self.username)
            .field("password", &redacted_opt(self.password.as_ref()))
            .field("totp", &redacted_opt(self.totp.as_ref()))
            .field("uris", &self.uris)
            .field("password_revision_date", &self.password_revision_date)
            .field("fido2_credentials", &self.fido2_credentials)
            .finish()
    }
}

impl From<&VaultLogin> for WasmVaultLogin {
    fn from(value: &VaultLogin) -> Self {
        Self {
            username: value.username.clone(),
            password: value
                .password
                .as_ref()
                .map(|s| s.expose_secret().to_owned()),
            totp: value.totp.as_ref().map(|s| s.expose_secret().to_owned()),
            uris: value.uris.iter().map(WasmVaultLoginUri::from).collect(),
            password_revision_date: value.password_revision_date.clone(),
            fido2_credentials: value
                .fido2_credentials
                .iter()
                .map(WasmVaultFido2Credential::from)
                .collect(),
        }
    }
}

impl From<WasmVaultLogin> for VaultLogin {
    fn from(value: WasmVaultLogin) -> Self {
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

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WasmVaultSecureNote {
    #[serde(alias = "type")]
    pub note_type: u8,
}

impl From<&VaultSecureNote> for WasmVaultSecureNote {
    fn from(value: &VaultSecureNote) -> Self {
        Self {
            note_type: value.note_type,
        }
    }
}

impl From<WasmVaultSecureNote> for VaultSecureNote {
    fn from(value: WasmVaultSecureNote) -> Self {
        Self {
            note_type: value.note_type,
        }
    }
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WasmVaultCard {
    #[serde(default)]
    pub cardholder_name: Option<String>,
    #[serde(default)]
    pub brand: Option<String>,
    #[serde(default)]
    pub number: Option<String>,
    #[serde(default)]
    pub exp_month: Option<String>,
    #[serde(default)]
    pub exp_year: Option<String>,
    #[serde(default)]
    pub code: Option<String>,
}

impl fmt::Debug for WasmVaultCard {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("WasmVaultCard")
            .field("cardholder_name", &self.cardholder_name)
            .field("brand", &self.brand)
            .field("number", &redacted_opt(self.number.as_ref()))
            .field("exp_month", &self.exp_month)
            .field("exp_year", &self.exp_year)
            .field("code", &redacted_opt(self.code.as_ref()))
            .finish()
    }
}

impl From<&VaultCard> for WasmVaultCard {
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

impl From<WasmVaultCard> for VaultCard {
    fn from(value: WasmVaultCard) -> Self {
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

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WasmVaultIdentity {
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub first_name: Option<String>,
    #[serde(default)]
    pub middle_name: Option<String>,
    #[serde(default)]
    pub last_name: Option<String>,
    #[serde(default)]
    pub address1: Option<String>,
    #[serde(default)]
    pub address2: Option<String>,
    #[serde(default)]
    pub address3: Option<String>,
    #[serde(default)]
    pub city: Option<String>,
    #[serde(default)]
    pub state: Option<String>,
    #[serde(default)]
    pub postal_code: Option<String>,
    #[serde(default)]
    pub country: Option<String>,
    #[serde(default)]
    pub company: Option<String>,
    #[serde(default)]
    pub email: Option<String>,
    #[serde(default)]
    pub phone: Option<String>,
    #[serde(default)]
    pub ssn: Option<String>,
    #[serde(default)]
    pub username: Option<String>,
    #[serde(default)]
    pub passport_number: Option<String>,
    #[serde(default)]
    pub license_number: Option<String>,
}

impl fmt::Debug for WasmVaultIdentity {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("WasmVaultIdentity")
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

impl From<&VaultIdentity> for WasmVaultIdentity {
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

impl From<WasmVaultIdentity> for VaultIdentity {
    fn from(value: WasmVaultIdentity) -> Self {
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

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WasmVaultSshKey {
    #[serde(default)]
    pub private_key: Option<String>,
    #[serde(default)]
    pub public_key: Option<String>,
    #[serde(default)]
    pub key_fingerprint: Option<String>,
}

impl fmt::Debug for WasmVaultSshKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("WasmVaultSshKey")
            .field("private_key", &redacted_opt(self.private_key.as_ref()))
            .field("public_key", &self.public_key)
            .field("key_fingerprint", &self.key_fingerprint)
            .finish()
    }
}

impl From<&VaultSshKey> for WasmVaultSshKey {
    fn from(value: &VaultSshKey) -> Self {
        Self {
            private_key: value
                .private_key
                .as_ref()
                .map(|s| s.expose_secret().to_owned()),
            public_key: value.public_key.clone(),
            key_fingerprint: value.key_fingerprint.clone(),
        }
    }
}

impl From<WasmVaultSshKey> for VaultSshKey {
    fn from(value: WasmVaultSshKey) -> Self {
        Self {
            private_key: value.private_key.map(SecretString::from),
            public_key: value.public_key,
            key_fingerprint: value.key_fingerprint,
        }
    }
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WasmVaultPasswordHistory {
    #[serde(default)]
    pub password: Option<String>,
    #[serde(default)]
    pub last_used_date: Option<String>,
}

impl fmt::Debug for WasmVaultPasswordHistory {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("WasmVaultPasswordHistory")
            .field("password", &redacted_opt(self.password.as_ref()))
            .field("last_used_date", &self.last_used_date)
            .finish()
    }
}

impl From<&VaultPasswordHistory> for WasmVaultPasswordHistory {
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

impl From<WasmVaultPasswordHistory> for VaultPasswordHistory {
    fn from(value: WasmVaultPasswordHistory) -> Self {
        Self {
            password: value.password.map(SecretString::from),
            last_used_date: value.last_used_date,
        }
    }
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WasmVaultItem {
    pub id: String,
    #[serde(default)]
    pub organization_id: Option<String>,
    #[serde(default)]
    pub folder_id: Option<String>,
    #[serde(alias = "type")]
    pub cipher_type: WasmCipherType,
    pub name: String,
    #[serde(default)]
    pub notes: Option<String>,
    #[serde(default)]
    pub favorite: bool,
    #[serde(default)]
    pub reprompt: Option<u8>,
    #[serde(default)]
    pub fields: Vec<WasmVaultField>,
    #[serde(default)]
    pub login: Option<WasmVaultLogin>,
    #[serde(default)]
    pub secure_note: Option<WasmVaultSecureNote>,
    #[serde(default)]
    pub card: Option<WasmVaultCard>,
    #[serde(default)]
    pub identity: Option<WasmVaultIdentity>,
    #[serde(default)]
    pub ssh_key: Option<WasmVaultSshKey>,
    #[serde(default)]
    pub password_history: Vec<WasmVaultPasswordHistory>,
    #[serde(default)]
    pub collection_ids: Vec<String>,
    #[serde(default)]
    pub revision_date: Option<String>,
    #[serde(default)]
    pub creation_date: Option<String>,
    #[serde(default)]
    pub deleted_date: Option<String>,
}

impl fmt::Debug for WasmVaultItem {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("WasmVaultItem")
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
            .finish()
    }
}

impl From<&VaultItem> for WasmVaultItem {
    fn from(value: &VaultItem) -> Self {
        Self {
            id: value.id.clone(),
            organization_id: value.organization_id.clone(),
            folder_id: value.folder_id.clone(),
            cipher_type: WasmCipherType::from(value.cipher_type),
            name: value.name.clone(),
            notes: value.notes.as_ref().map(|s| s.expose_secret().to_owned()),
            favorite: value.favorite,
            reprompt: value.reprompt,
            fields: value.fields.iter().map(WasmVaultField::from).collect(),
            login: value.login.as_ref().map(WasmVaultLogin::from),
            secure_note: value.secure_note.as_ref().map(WasmVaultSecureNote::from),
            card: value.card.as_ref().map(WasmVaultCard::from),
            identity: value.identity.as_ref().map(WasmVaultIdentity::from),
            ssh_key: value.ssh_key.as_ref().map(WasmVaultSshKey::from),
            password_history: value
                .password_history
                .iter()
                .map(WasmVaultPasswordHistory::from)
                .collect(),
            collection_ids: value.collection_ids.clone(),
            revision_date: value.revision_date.clone(),
            creation_date: value.creation_date.clone(),
            deleted_date: value.deleted_date.clone(),
        }
    }
}

impl From<WasmVaultItem> for VaultItem {
    fn from(value: WasmVaultItem) -> Self {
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
            ssh_key: value.ssh_key.map(VaultSshKey::from),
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

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WasmNewVaultItem {
    #[serde(default)]
    pub organization_id: Option<String>,
    #[serde(default)]
    pub folder_id: Option<String>,
    #[serde(alias = "type")]
    pub cipher_type: WasmCipherType,
    pub name: String,
    #[serde(default)]
    pub notes: Option<String>,
    #[serde(default)]
    pub favorite: bool,
    #[serde(default)]
    pub reprompt: Option<u8>,
    #[serde(default)]
    pub fields: Vec<WasmVaultField>,
    #[serde(default)]
    pub login: Option<WasmVaultLogin>,
    #[serde(default)]
    pub secure_note: Option<WasmVaultSecureNote>,
    #[serde(default)]
    pub card: Option<WasmVaultCard>,
    #[serde(default)]
    pub identity: Option<WasmVaultIdentity>,
}

impl fmt::Debug for WasmNewVaultItem {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("WasmNewVaultItem")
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
            .finish()
    }
}

impl From<&NewVaultItem> for WasmNewVaultItem {
    fn from(value: &NewVaultItem) -> Self {
        Self {
            organization_id: value.organization_id.clone(),
            folder_id: value.folder_id.clone(),
            cipher_type: WasmCipherType::from(value.cipher_type),
            name: value.name.clone(),
            notes: value.notes.as_ref().map(|s| s.expose_secret().to_owned()),
            favorite: value.favorite,
            reprompt: value.reprompt,
            fields: value.fields.iter().map(WasmVaultField::from).collect(),
            login: value.login.as_ref().map(WasmVaultLogin::from),
            secure_note: value.secure_note.as_ref().map(WasmVaultSecureNote::from),
            card: value.card.as_ref().map(WasmVaultCard::from),
            identity: value.identity.as_ref().map(WasmVaultIdentity::from),
        }
    }
}

impl From<WasmNewVaultItem> for NewVaultItem {
    fn from(value: WasmNewVaultItem) -> Self {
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
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WasmVaultFolder {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub creation_date: Option<String>,
    #[serde(default)]
    pub revision_date: Option<String>,
}

impl From<&VaultFolder> for WasmVaultFolder {
    fn from(value: &VaultFolder) -> Self {
        Self {
            id: value.id.clone(),
            name: value.name.clone(),
            creation_date: value.creation_date.clone(),
            revision_date: value.revision_date.clone(),
        }
    }
}

impl From<WasmVaultFolder> for VaultFolder {
    fn from(value: WasmVaultFolder) -> Self {
        Self {
            id: value.id,
            name: value.name,
            creation_date: value.creation_date,
            revision_date: value.revision_date,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "camelCase")]
pub enum WasmKdfConfig {
    Pbkdf2 {
        iterations: u32,
    },
    #[serde(rename_all = "camelCase")]
    Argon2id {
        iterations: u32,
        memory_mb: u32,
        parallelism: u32,
    },
}

impl From<KdfConfig> for WasmKdfConfig {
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

#[derive(Debug, Clone, Deserialize)]
#[serde(untagged)]
pub enum WasmKdfInput {
    Tagged(WasmKdfConfig),
    Wire {
        #[serde(alias = "Kdf")]
        kdf: u8,
        #[serde(rename = "kdfIterations", alias = "KdfIterations")]
        kdf_iterations: u32,
        #[serde(default, rename = "kdfMemory", alias = "KdfMemory")]
        kdf_memory: Option<u32>,
        #[serde(default, rename = "kdfParallelism", alias = "KdfParallelism")]
        kdf_parallelism: Option<u32>,
    },
}

impl TryFrom<WasmKdfInput> for KdfConfig {
    type Error = CoreError;

    fn try_from(value: WasmKdfInput) -> Result<Self, Self::Error> {
        match value {
            WasmKdfInput::Tagged(WasmKdfConfig::Pbkdf2 { iterations }) => {
                let cfg = Self::Pbkdf2 { iterations };
                cfg.validate()?;
                Ok(cfg)
            }
            WasmKdfInput::Tagged(WasmKdfConfig::Argon2id {
                iterations,
                memory_mb,
                parallelism,
            }) => {
                let cfg = Self::Argon2id {
                    iterations,
                    memory_mb,
                    parallelism,
                };
                cfg.validate()?;
                Ok(cfg)
            }
            WasmKdfInput::Wire {
                kdf,
                kdf_iterations,
                kdf_memory,
                kdf_parallelism,
            } => Self::from_prelogin(kdf, kdf_iterations, kdf_memory, kdf_parallelism),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WasmVaultProfile {
    pub id: String,
    pub name: Option<String>,
    pub email: String,
    pub email_verified: Option<bool>,
    pub premium: Option<bool>,
    pub master_password_hint: Option<String>,
    pub culture: Option<String>,
    pub two_factor_enabled: Option<bool>,
    pub security_stamp: Option<String>,
    pub kdf: Option<WasmKdfConfig>,
}

impl From<&VaultProfile> for WasmVaultProfile {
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
            kdf: value.kdf.map(WasmKdfConfig::from),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum WasmUriMatchMode {
    #[default]
    BaseDomain,
    Host,
    StartsWith,
    Exact,
    RegularExpression,
    Never,
}

impl Serialize for WasmUriMatchMode {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let name = match self {
            Self::BaseDomain => "baseDomain",
            Self::Host => "host",
            Self::StartsWith => "startsWith",
            Self::Exact => "exact",
            Self::RegularExpression => "regularExpression",
            Self::Never => "never",
        };
        serializer.serialize_str(name)
    }
}

impl<'de> Deserialize<'de> for WasmUriMatchMode {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        #[serde(untagged)]
        enum Repr {
            Code(u8),
            Name(String),
        }
        match Repr::deserialize(deserializer)? {
            Repr::Code(code) => match UriMatchMode::from_code(code) {
                Some(UriMatchMode::BaseDomain) => Ok(Self::BaseDomain),
                Some(UriMatchMode::Host) => Ok(Self::Host),
                Some(UriMatchMode::StartsWith) => Ok(Self::StartsWith),
                Some(UriMatchMode::Exact) => Ok(Self::Exact),
                Some(UriMatchMode::RegularExpression) => Ok(Self::RegularExpression),
                Some(UriMatchMode::Never) => Ok(Self::Never),
                None => Err(serde::de::Error::custom("invalid uriMatchMode code")),
            },
            Repr::Name(name) => match name.as_str() {
                "baseDomain" | "BaseDomain" => Ok(Self::BaseDomain),
                "host" | "Host" => Ok(Self::Host),
                "startsWith" | "StartsWith" => Ok(Self::StartsWith),
                "exact" | "Exact" => Ok(Self::Exact),
                "regularExpression" | "RegularExpression" => Ok(Self::RegularExpression),
                "never" | "Never" => Ok(Self::Never),
                _ => Err(serde::de::Error::custom("invalid uriMatchMode")),
            },
        }
    }
}

impl From<WasmUriMatchMode> for UriMatchMode {
    fn from(value: WasmUriMatchMode) -> Self {
        match value {
            WasmUriMatchMode::BaseDomain => Self::BaseDomain,
            WasmUriMatchMode::Host => Self::Host,
            WasmUriMatchMode::StartsWith => Self::StartsWith,
            WasmUriMatchMode::Exact => Self::Exact,
            WasmUriMatchMode::RegularExpression => Self::RegularExpression,
            WasmUriMatchMode::Never => Self::Never,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WasmFrecencyEntry {
    pub use_count: u32,
    pub last_used_unix_secs: i64,
}

impl From<WasmFrecencyEntry> for FrecencyEntry {
    fn from(value: WasmFrecencyEntry) -> Self {
        Self {
            use_count: value.use_count,
            last_used_unix_secs: value.last_used_unix_secs,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum WasmMatchedField {
    DomainContext,
    Name,
    Username,
    UriHost,
    Folder,
    CustomField,
    Notes,
}

impl From<MatchedField> for WasmMatchedField {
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

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WasmSearchHit {
    pub item: WasmVaultItem,
    pub score: i64,
    pub domain_matched: bool,
    pub matched_fields: Vec<WasmMatchedField>,
}

impl From<SearchHit<'_>> for WasmSearchHit {
    fn from(value: SearchHit<'_>) -> Self {
        Self {
            item: WasmVaultItem::from(value.item),
            score: value.score,
            domain_matched: value.domain_matched,
            matched_fields: value
                .matched_fields
                .into_iter()
                .map(WasmMatchedField::from)
                .collect(),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum WasmApiKeyFieldSource {
    CustomFieldHidden,
    CustomFieldText,
    NotesPattern,
}

impl From<ApiKeyFieldSource> for WasmApiKeyFieldSource {
    fn from(value: ApiKeyFieldSource) -> Self {
        match value {
            ApiKeyFieldSource::CustomFieldHidden => Self::CustomFieldHidden,
            ApiKeyFieldSource::CustomFieldText => Self::CustomFieldText,
            ApiKeyFieldSource::NotesPattern => Self::NotesPattern,
        }
    }
}

#[derive(Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WasmExtractedApiKeyField {
    pub name: String,
    pub value: String,
    pub masked_value: String,
    pub source: WasmApiKeyFieldSource,
    pub is_secret: bool,
}

impl fmt::Debug for WasmExtractedApiKeyField {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let debug_val = if self.is_secret {
            REDACTED
        } else {
            self.value.as_str()
        };
        f.debug_struct("WasmExtractedApiKeyField")
            .field("name", &self.name)
            .field("value", &debug_val)
            .field("masked_value", &self.masked_value)
            .field("source", &self.source)
            .field("is_secret", &self.is_secret)
            .finish()
    }
}

impl From<&ExtractedApiKeyField> for WasmExtractedApiKeyField {
    fn from(value: &ExtractedApiKeyField) -> Self {
        Self {
            name: value.name.clone(),
            value: value.value.expose_secret().to_owned(),
            masked_value: value.masked_value(),
            source: WasmApiKeyFieldSource::from(value.source),
            is_secret: value.is_secret,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WasmApiKeyNote {
    pub item_id: String,
    pub name: String,
    pub fields: Vec<WasmExtractedApiKeyField>,
}

impl From<&ApiKeyNote> for WasmApiKeyNote {
    fn from(value: &ApiKeyNote) -> Self {
        Self {
            item_id: value.item_id.clone(),
            name: value.name.clone(),
            fields: value
                .fields
                .iter()
                .map(WasmExtractedApiKeyField::from)
                .collect(),
        }
    }
}

#[derive(Clone, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WasmNewApiKeyField {
    pub name: String,
    pub value: String,
    #[serde(default)]
    pub secret: bool,
}

impl fmt::Debug for WasmNewApiKeyField {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let debug_val = if self.secret {
            REDACTED
        } else {
            self.value.as_str()
        };
        f.debug_struct("WasmNewApiKeyField")
            .field("name", &self.name)
            .field("value", &debug_val)
            .field("secret", &self.secret)
            .finish()
    }
}

impl From<WasmNewApiKeyField> for NewApiKeyField {
    fn from(value: WasmNewApiKeyField) -> Self {
        Self {
            name: value.name,
            value: SecretString::from(value.value),
            secret: value.secret,
        }
    }
}

#[derive(Clone, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WasmNewApiKeyNote {
    pub name: String,
    pub credential: String,
    #[serde(default)]
    pub credential_field_name: Option<String>,
    #[serde(default)]
    pub extra_fields: Vec<WasmNewApiKeyField>,
    #[serde(default)]
    pub notes: Option<String>,
    #[serde(default)]
    pub folder_id: Option<String>,
    #[serde(default)]
    pub favorite: bool,
}

impl fmt::Debug for WasmNewApiKeyNote {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("WasmNewApiKeyNote")
            .field("name", &self.name)
            .field("credential", &REDACTED)
            .field("credential_field_name", &self.credential_field_name)
            .field("extra_fields", &self.extra_fields)
            .field("notes", &redacted_opt(self.notes.as_ref()))
            .field("folder_id", &self.folder_id)
            .field("favorite", &self.favorite)
            .finish()
    }
}

impl From<WasmNewApiKeyNote> for NewApiKeyNote {
    fn from(value: WasmNewApiKeyNote) -> Self {
        Self {
            name: value.name,
            credential: SecretString::from(value.credential),
            credential_field_name: value.credential_field_name,
            extra_fields: value
                .extra_fields
                .into_iter()
                .map(NewApiKeyField::from)
                .collect(),
            notes: value.notes.map(SecretString::from),
            folder_id: value.folder_id,
            favorite: value.favorite,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum WasmPasswordStrength {
    VeryWeak,
    Weak,
    Fair,
    Strong,
    VeryStrong,
}

impl From<PasswordStrength> for WasmPasswordStrength {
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

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum WasmWeakPasswordReason {
    Empty,
    TooShort,
    CommonPassword,
    LowEntropy,
    RepeatedOrSequential,
}

impl From<WeakPasswordReason> for WasmWeakPasswordReason {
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

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WasmPasswordAssessment {
    pub strength: WasmPasswordStrength,
    pub score: u8,
    pub reasons: Vec<WasmWeakPasswordReason>,
    pub is_weak: bool,
}

impl From<&PasswordAssessment> for WasmPasswordAssessment {
    fn from(value: &PasswordAssessment) -> Self {
        Self {
            strength: WasmPasswordStrength::from(value.strength),
            score: value.score,
            reasons: value
                .reasons
                .iter()
                .copied()
                .map(WasmWeakPasswordReason::from)
                .collect(),
            is_weak: value.is_weak(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WasmWatchtowerItemRef {
    pub item_id: String,
    pub item_name: String,
    pub username: Option<String>,
}

impl From<&WatchtowerItemRef> for WasmWatchtowerItemRef {
    fn from(value: &WatchtowerItemRef) -> Self {
        Self {
            item_id: value.item_id.clone(),
            item_name: value.item_name.clone(),
            username: value.username.clone(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WasmWeakPasswordFinding {
    pub item_id: String,
    pub item_name: String,
    pub username: Option<String>,
    pub assessment: WasmPasswordAssessment,
}

impl From<&WeakPasswordFinding> for WasmWeakPasswordFinding {
    fn from(value: &WeakPasswordFinding) -> Self {
        Self {
            item_id: value.item_id.clone(),
            item_name: value.item_name.clone(),
            username: value.username.clone(),
            assessment: WasmPasswordAssessment::from(&value.assessment),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WasmReusedPasswordGroup {
    pub items: Vec<WasmWatchtowerItemRef>,
}

impl From<&ReusedPasswordGroup> for WasmReusedPasswordGroup {
    fn from(value: &ReusedPasswordGroup) -> Self {
        Self {
            items: value
                .items
                .iter()
                .map(WasmWatchtowerItemRef::from)
                .collect(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WasmWatchtowerReport {
    pub total_logins: usize,
    pub weak_passwords: Vec<WasmWeakPasswordFinding>,
    pub reused_password_groups: Vec<WasmReusedPasswordGroup>,
    pub missing_two_factor: Vec<WasmWatchtowerItemRef>,
    pub reused_item_count: usize,
}

impl From<&WatchtowerReport> for WasmWatchtowerReport {
    fn from(value: &WatchtowerReport) -> Self {
        Self {
            total_logins: value.total_logins,
            weak_passwords: value
                .weak_passwords
                .iter()
                .map(WasmWeakPasswordFinding::from)
                .collect(),
            reused_password_groups: value
                .reused_password_groups
                .iter()
                .map(WasmReusedPasswordGroup::from)
                .collect(),
            missing_two_factor: value
                .missing_two_factor
                .iter()
                .map(WasmWatchtowerItemRef::from)
                .collect(),
            reused_item_count: value.reused_item_count(),
        }
    }
}

#[derive(Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WasmTotpCode {
    pub code: String,
    pub period: u64,
    pub remaining_secs: u64,
}

impl fmt::Debug for WasmTotpCode {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("WasmTotpCode")
            .field("code", &REDACTED)
            .field("period", &self.period)
            .field("remaining_secs", &self.remaining_secs)
            .finish()
    }
}

impl From<TotpCode> for WasmTotpCode {
    fn from(value: TotpCode) -> Self {
        Self {
            code: value.code.expose_secret().to_owned(),
            period: value.period_seconds,
            remaining_secs: value.remaining_seconds,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WasmCharClassRule {
    pub enabled: bool,
    #[serde(default)]
    pub min_count: usize,
}

impl From<WasmCharClassRule> for CharClassRule {
    fn from(value: WasmCharClassRule) -> Self {
        Self {
            enabled: value.enabled,
            min_count: value.min_count,
        }
    }
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct WasmPasswordOptions {
    pub length: usize,
    pub uppercase: WasmCharClassRule,
    pub lowercase: WasmCharClassRule,
    pub digits: WasmCharClassRule,
    pub symbols: WasmCharClassRule,
    pub exclude_ambiguous: bool,
}

impl Default for WasmPasswordOptions {
    fn default() -> Self {
        let defaults = PasswordOptions::default();
        Self {
            length: defaults.length,
            uppercase: WasmCharClassRule {
                enabled: defaults.uppercase.enabled,
                min_count: defaults.uppercase.min_count,
            },
            lowercase: WasmCharClassRule {
                enabled: defaults.lowercase.enabled,
                min_count: defaults.lowercase.min_count,
            },
            digits: WasmCharClassRule {
                enabled: defaults.digits.enabled,
                min_count: defaults.digits.min_count,
            },
            symbols: WasmCharClassRule {
                enabled: defaults.symbols.enabled,
                min_count: defaults.symbols.min_count,
            },
            exclude_ambiguous: defaults.exclude_ambiguous,
        }
    }
}

impl From<WasmPasswordOptions> for PasswordOptions {
    fn from(value: WasmPasswordOptions) -> Self {
        Self {
            length: value.length,
            uppercase: CharClassRule::from(value.uppercase),
            lowercase: CharClassRule::from(value.lowercase),
            digits: CharClassRule::from(value.digits),
            symbols: CharClassRule::from(value.symbols),
            exclude_ambiguous: value.exclude_ambiguous,
        }
    }
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct WasmPassphraseOptions {
    pub word_count: usize,
    pub separator: String,
    pub capitalize: bool,
    pub include_number: bool,
}

impl Default for WasmPassphraseOptions {
    fn default() -> Self {
        let defaults = PassphraseOptions::default();
        Self {
            word_count: defaults.word_count,
            separator: defaults.separator,
            capitalize: defaults.capitalize,
            include_number: defaults.include_number,
        }
    }
}

impl From<WasmPassphraseOptions> for PassphraseOptions {
    fn from(value: WasmPassphraseOptions) -> Self {
        Self {
            word_count: value.word_count,
            separator: value.separator,
            capitalize: value.capitalize,
            include_number: value.include_number,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WasmVaultPasskeyEntry {
    pub item_id: String,
    pub item_name: String,
    pub username: Option<String>,
    pub credential_index: usize,
    pub credential: WasmVaultFido2Credential,
    pub id: String,
    pub raw_id: String,
}

impl From<&PasskeyMatch<'_>> for WasmVaultPasskeyEntry {
    fn from(value: &PasskeyMatch<'_>) -> Self {
        Self {
            item_id: value.item.id.clone(),
            item_name: value.item.name.clone(),
            username: value.item.login.as_ref().and_then(|l| l.username.clone()),
            credential_index: value.credential_index,
            credential: WasmVaultFido2Credential::from(value.credential),
            id: value.credential_id_b64.clone(),
            raw_id: value.credential_id_b64.clone(),
        }
    }
}
