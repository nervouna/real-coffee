use crate::crypto::KdfConfig;
use crate::model::wire::CipherType;
use crate::secret::SecretString;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum FieldType {
    Text,
    Hidden,
    Boolean,
    Linked,
    Other(u8),
}

impl FieldType {
    #[must_use]
    pub const fn from_code(code: u8) -> Self {
        match code {
            0 => Self::Text,
            1 => Self::Hidden,
            2 => Self::Boolean,
            3 => Self::Linked,
            other => Self::Other(other),
        }
    }

    #[must_use]
    pub const fn code(self) -> u8 {
        match self {
            Self::Text => 0,
            Self::Hidden => 1,
            Self::Boolean => 2,
            Self::Linked => 3,
            Self::Other(code) => code,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum VaultFieldValue {
    Text(Option<String>),
    Hidden(Option<SecretString>),
    Boolean(Option<String>),
    Linked(Option<String>),
    Other {
        field_type: u8,
        value: Option<SecretString>,
    },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VaultField {
    pub name: Option<String>,
    pub value: VaultFieldValue,
    pub linked_id: Option<u32>,
}

impl VaultField {
    #[must_use]
    pub fn text(name: impl Into<String>, value: impl Into<String>) -> Self {
        Self {
            name: Some(name.into()),
            value: VaultFieldValue::Text(Some(value.into())),
            linked_id: None,
        }
    }

    #[must_use]
    pub fn hidden(name: impl Into<String>, value: SecretString) -> Self {
        Self {
            name: Some(name.into()),
            value: VaultFieldValue::Hidden(Some(value)),
            linked_id: None,
        }
    }

    #[must_use]
    pub fn boolean(name: impl Into<String>, value: impl Into<String>) -> Self {
        Self {
            name: Some(name.into()),
            value: VaultFieldValue::Boolean(Some(value.into())),
            linked_id: None,
        }
    }

    #[must_use]
    pub fn linked(name: impl Into<String>, linked_id: u32, value: Option<String>) -> Self {
        Self {
            name: Some(name.into()),
            value: VaultFieldValue::Linked(value),
            linked_id: Some(linked_id),
        }
    }

    #[must_use]
    pub const fn field_type(&self) -> FieldType {
        match &self.value {
            VaultFieldValue::Text(_) => FieldType::Text,
            VaultFieldValue::Hidden(_) => FieldType::Hidden,
            VaultFieldValue::Boolean(_) => FieldType::Boolean,
            VaultFieldValue::Linked(_) => FieldType::Linked,
            VaultFieldValue::Other { field_type, .. } => FieldType::Other(*field_type),
        }
    }

    #[must_use]
    pub const fn is_hidden(&self) -> bool {
        matches!(
            self.value,
            VaultFieldValue::Hidden(_) | VaultFieldValue::Other { .. }
        )
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VaultLoginUri {
    pub uri: Option<String>,
    pub match_type: Option<u8>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct VaultFido2Credential {
    pub credential_id: Option<String>,
    pub key_type: Option<String>,
    pub key_algorithm: Option<String>,
    pub key_curve: Option<String>,
    pub key_value: Option<SecretString>,
    pub rp_id: Option<String>,
    pub user_handle: Option<SecretString>,
    pub user_name: Option<String>,
    pub counter: Option<String>,
    pub rp_name: Option<String>,
    pub user_display_name: Option<String>,
    pub discoverable: Option<String>,
    pub creation_date: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct VaultLogin {
    pub username: Option<String>,
    pub password: Option<SecretString>,
    pub totp: Option<SecretString>,
    pub uris: Vec<VaultLoginUri>,
    pub password_revision_date: Option<String>,
    pub fido2_credentials: Vec<VaultFido2Credential>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct VaultSecureNote {
    pub note_type: u8,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct VaultCard {
    pub cardholder_name: Option<String>,
    pub brand: Option<String>,
    pub number: Option<SecretString>,
    pub exp_month: Option<String>,
    pub exp_year: Option<String>,
    pub code: Option<SecretString>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct VaultIdentity {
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
    pub ssn: Option<SecretString>,
    pub username: Option<String>,
    pub passport_number: Option<SecretString>,
    pub license_number: Option<SecretString>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct VaultSshKey {
    pub private_key: Option<SecretString>,
    pub public_key: Option<String>,
    pub key_fingerprint: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct VaultPasswordHistory {
    pub password: Option<SecretString>,
    pub last_used_date: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VaultItem {
    pub id: String,
    pub organization_id: Option<String>,
    pub folder_id: Option<String>,
    pub cipher_type: CipherType,
    pub name: String,
    pub notes: Option<SecretString>,
    pub favorite: bool,
    pub reprompt: Option<u8>,
    pub fields: Vec<VaultField>,
    pub login: Option<VaultLogin>,
    pub secure_note: Option<VaultSecureNote>,
    pub card: Option<VaultCard>,
    pub identity: Option<VaultIdentity>,
    pub ssh_key: Option<VaultSshKey>,
    pub password_history: Vec<VaultPasswordHistory>,
    pub collection_ids: Vec<String>,
    pub revision_date: Option<String>,
    pub creation_date: Option<String>,
    pub deleted_date: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NewVaultItem {
    pub organization_id: Option<String>,
    pub folder_id: Option<String>,
    pub cipher_type: CipherType,
    pub name: String,
    pub notes: Option<SecretString>,
    pub favorite: bool,
    pub reprompt: Option<u8>,
    pub fields: Vec<VaultField>,
    pub login: Option<VaultLogin>,
    pub secure_note: Option<VaultSecureNote>,
    pub card: Option<VaultCard>,
    pub identity: Option<VaultIdentity>,
    pub ssh_key: Option<VaultSshKey>,
}

impl NewVaultItem {
    #[must_use]
    pub fn login(name: impl Into<String>, login: VaultLogin) -> Self {
        Self {
            organization_id: None,
            folder_id: None,
            cipher_type: CipherType::LOGIN,
            name: name.into(),
            notes: None,
            favorite: false,
            reprompt: None,
            fields: Vec::new(),
            login: Some(login),
            secure_note: None,
            card: None,
            identity: None,
            ssh_key: None,
        }
    }

    #[must_use]
    pub fn secure_note(name: impl Into<String>, notes: Option<SecretString>) -> Self {
        Self {
            organization_id: None,
            folder_id: None,
            cipher_type: CipherType::SECURE_NOTE,
            name: name.into(),
            notes,
            favorite: false,
            reprompt: None,
            fields: Vec::new(),
            login: None,
            secure_note: Some(VaultSecureNote::default()),
            card: None,
            identity: None,
            ssh_key: None,
        }
    }

    #[must_use]
    pub fn card(name: impl Into<String>, card: VaultCard) -> Self {
        Self {
            organization_id: None,
            folder_id: None,
            cipher_type: CipherType::CARD,
            name: name.into(),
            notes: None,
            favorite: false,
            reprompt: None,
            fields: Vec::new(),
            login: None,
            secure_note: None,
            card: Some(card),
            identity: None,
            ssh_key: None,
        }
    }

    #[must_use]
    pub fn identity(name: impl Into<String>, identity: VaultIdentity) -> Self {
        Self {
            organization_id: None,
            folder_id: None,
            cipher_type: CipherType::IDENTITY,
            name: name.into(),
            notes: None,
            favorite: false,
            reprompt: None,
            fields: Vec::new(),
            login: None,
            secure_note: None,
            card: None,
            identity: Some(identity),
            ssh_key: None,
        }
    }

    #[must_use]
    pub fn ssh_key(name: impl Into<String>, ssh_key: VaultSshKey) -> Self {
        Self {
            organization_id: None,
            folder_id: None,
            cipher_type: CipherType::SSH_KEY,
            name: name.into(),
            notes: None,
            favorite: false,
            reprompt: None,
            fields: Vec::new(),
            login: None,
            secure_note: None,
            card: None,
            identity: None,
            ssh_key: Some(ssh_key),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VaultFolder {
    pub id: String,
    pub name: String,
    pub creation_date: Option<String>,
    pub revision_date: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VaultProfile {
    pub id: String,
    pub name: Option<String>,
    pub email: String,
    pub email_verified: Option<bool>,
    pub premium: Option<bool>,
    pub master_password_hint: Option<String>,
    pub culture: Option<String>,
    pub two_factor_enabled: Option<bool>,
    pub security_stamp: Option<String>,
    pub kdf: Option<KdfConfig>,
}
