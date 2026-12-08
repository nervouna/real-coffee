use crate::error::CoreError;
use crate::model::{
    CipherType, NewVaultItem, VaultField, VaultFieldValue, VaultItem, VaultSecureNote,
};
use crate::secret::SecretString;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ApiKeyFieldSource {
    CustomFieldHidden,
    CustomFieldText,
    NotesPattern,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExtractedApiKeyField {
    pub name: String,
    pub value: SecretString,
    pub source: ApiKeyFieldSource,
    pub is_secret: bool,
}

impl ExtractedApiKeyField {
    #[must_use]
    pub fn masked_value(&self) -> String {
        if !self.is_secret {
            return self.value.expose_secret().to_owned();
        }
        let raw = self.value.expose_secret();
        let char_count = raw.chars().count();
        if char_count <= 4 {
            return "••••".to_owned();
        }
        if char_count <= 8 {
            return "••••••••".to_owned();
        }
        let prefix: String = raw.chars().take(4).collect();
        let suffix: String = raw
            .chars()
            .rev()
            .take(4)
            .collect::<Vec<char>>()
            .into_iter()
            .rev()
            .collect();
        format!("{prefix}••••{suffix}")
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ApiKeyNote {
    pub item_id: String,
    pub name: String,
    pub fields: Vec<ExtractedApiKeyField>,
}

impl ApiKeyNote {
    #[must_use]
    pub fn primary_secret(&self) -> Option<&ExtractedApiKeyField> {
        self.fields
            .iter()
            .find(|f| f.is_secret && f.source == ApiKeyFieldSource::CustomFieldHidden)
            .or_else(|| self.fields.iter().find(|f| f.is_secret))
    }

    pub fn secret_fields(&self) -> impl Iterator<Item = &ExtractedApiKeyField> {
        self.fields.iter().filter(|f| f.is_secret)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NewApiKeyField {
    pub name: String,
    pub value: SecretString,
    pub secret: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NewApiKeyNote {
    pub name: String,
    pub credential: SecretString,
    pub credential_field_name: Option<String>,
    pub extra_fields: Vec<NewApiKeyField>,
    pub notes: Option<SecretString>,
    pub folder_id: Option<String>,
    pub favorite: bool,
}

const CREDENTIAL_KEY_EXACT: &[&str] = &[
    "credential",
    "apikey",
    "apitoken",
    "secretkey",
    "accesskey",
    "accesstoken",
    "authtoken",
    "bearertoken",
    "clientsecret",
    "privatekey",
    "signingsecret",
    "webhooksecret",
    "token",
    "secret",
    "key",
    "pat",
    "personalaccesstoken",
    "password",
    "passwd",
    "secretaccesskey",
    "refreshkey",
    "refreshtoken",
    "encryptionkey",
];

const CREDENTIAL_KEY_SUFFIXES: &[&str] = &[
    "apikey",
    "apitoken",
    "secretkey",
    "accesstoken",
    "authtoken",
    "bearertoken",
    "clientsecret",
    "privatekey",
    "signingsecret",
    "webhooksecret",
    "token",
    "secret",
    "credential",
];

fn normalize_key_name(name: &str) -> String {
    name.trim()
        .chars()
        .filter(char::is_ascii_alphanumeric)
        .map(|c| c.to_ascii_lowercase())
        .collect()
}

#[must_use]
pub fn is_credential_key_name(name: &str) -> bool {
    let norm = normalize_key_name(name);
    if norm.is_empty() {
        return false;
    }
    if CREDENTIAL_KEY_EXACT.contains(&norm.as_str()) {
        return true;
    }
    CREDENTIAL_KEY_SUFFIXES
        .iter()
        .any(|suffix| norm.ends_with(suffix))
}

fn is_valid_env_key(key: &str) -> bool {
    !key.is_empty()
        && key
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.'))
        && key.bytes().any(|b| b.is_ascii_alphabetic())
}

fn is_valid_label_key(key: &str) -> bool {
    if key.is_empty() || key.len() > 48 {
        return false;
    }
    let word_count = key.split_whitespace().count();
    (1..=4).contains(&word_count)
        && key
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, ' ' | '_' | '-' | '.'))
}

fn unquote_env_value(raw: &str) -> &str {
    let trimmed = raw.trim();
    if trimmed.len() >= 2 {
        let bytes = trimmed.as_bytes();
        if (bytes[0] == b'"' && bytes[bytes.len() - 1] == b'"')
            || (bytes[0] == b'\'' && bytes[bytes.len() - 1] == b'\'')
        {
            return &trimmed[1..trimmed.len() - 1];
        }
    }
    trimmed
}

fn parse_note_line(line: &str) -> Option<(String, String, bool)> {
    let trimmed = line.trim();
    if trimmed.is_empty() || trimmed.starts_with('#') {
        return None;
    }
    let without_export = trimmed
        .strip_prefix("export ")
        .map_or(trimmed, str::trim_start);

    if let Some((raw_key, raw_val)) = without_export.split_once('=') {
        let key = raw_key.trim();
        let val = unquote_env_value(raw_val);
        if is_valid_env_key(key) && !val.is_empty() {
            let is_secret = is_credential_key_name(key);
            return Some((key.to_owned(), val.to_owned(), is_secret));
        }
    }

    if let Some((raw_key, raw_val)) = trimmed.split_once(':') {
        let key = raw_key.trim();
        let val = raw_val.trim();
        if is_valid_label_key(key) && !val.is_empty() {
            let is_secret = is_credential_key_name(key);
            return Some((key.to_owned(), val.to_owned(), is_secret));
        }
    }

    None
}

#[must_use]
pub fn is_api_key_note(item: &VaultItem) -> bool {
    extract_api_key_note(item).is_some()
}

#[must_use]
pub fn extract_api_key_note(item: &VaultItem) -> Option<ApiKeyNote> {
    if item.cipher_type != CipherType::SECURE_NOTE {
        return None;
    }

    let mut fields = Vec::new();
    let mut has_secret_signal = false;
    let mut has_1p_api_type = false;

    for field in &item.fields {
        let field_name = field
            .name
            .as_deref()
            .map(str::trim)
            .filter(|n| !n.is_empty())
            .unwrap_or("field")
            .to_owned();

        match &field.value {
            VaultFieldValue::Hidden(Some(secret))
            | VaultFieldValue::Other {
                value: Some(secret),
                ..
            } => {
                if !secret.expose_secret().trim().is_empty() {
                    has_secret_signal = true;
                    fields.push(ExtractedApiKeyField {
                        name: field_name,
                        value: secret.clone(),
                        source: ApiKeyFieldSource::CustomFieldHidden,
                        is_secret: true,
                    });
                }
            }
            VaultFieldValue::Text(Some(val)) => {
                let trimmed = val.trim();
                if trimmed.is_empty() {
                    continue;
                }
                if normalize_key_name(&field_name) == "type"
                    && normalize_key_name(trimmed) == "apicredential"
                {
                    has_1p_api_type = true;
                }
                let secret_field = is_credential_key_name(&field_name);
                if secret_field {
                    has_secret_signal = true;
                }
                fields.push(ExtractedApiKeyField {
                    name: field_name,
                    value: SecretString::new(trimmed),
                    source: ApiKeyFieldSource::CustomFieldText,
                    is_secret: secret_field,
                });
            }
            _ => {}
        }
    }

    if let Some(notes) = item.notes.as_ref() {
        for line in notes.expose_secret().lines() {
            if let Some((key, val, is_secret)) = parse_note_line(line) {
                if is_secret {
                    has_secret_signal = true;
                }
                fields.push(ExtractedApiKeyField {
                    name: key,
                    value: SecretString::from(val),
                    source: ApiKeyFieldSource::NotesPattern,
                    is_secret,
                });
            }
        }
    }

    if !has_secret_signal && (!has_1p_api_type || fields.is_empty()) {
        return None;
    }

    Some(ApiKeyNote {
        item_id: item.id.clone(),
        name: item.name.clone(),
        fields,
    })
}

pub fn build_api_key_item(spec: NewApiKeyNote) -> Result<NewVaultItem, CoreError> {
    let item_name = spec.name.trim();
    if item_name.is_empty() {
        return Err(CoreError::InvalidInput(
            "API key item name cannot be empty".to_owned(),
        ));
    }
    if spec.credential.expose_secret().trim().is_empty() {
        return Err(CoreError::InvalidInput(
            "API key credential cannot be empty".to_owned(),
        ));
    }

    let primary_field_name = spec
        .credential_field_name
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("API Key")
        .to_owned();

    let mut fields = Vec::with_capacity(1 + spec.extra_fields.len());
    fields.push(VaultField::hidden(primary_field_name, spec.credential));

    for extra in spec.extra_fields {
        let extra_name = extra.name.trim();
        if extra_name.is_empty() {
            return Err(CoreError::InvalidInput(
                "API key extra field name cannot be empty".to_owned(),
            ));
        }
        if extra.secret {
            fields.push(VaultField::hidden(extra_name, extra.value));
        } else {
            fields.push(VaultField::text(
                extra_name,
                extra.value.expose_secret().to_owned(),
            ));
        }
    }

    let mut item = NewVaultItem::secure_note(item_name, spec.notes);
    item.folder_id = spec.folder_id;
    item.favorite = spec.favorite;
    item.secure_note = Some(VaultSecureNote { note_type: 0 });
    item.fields = fields;
    Ok(item)
}

pub fn new_api_key_item(
    name: impl Into<String>,
    credential: SecretString,
) -> Result<NewVaultItem, CoreError> {
    build_api_key_item(NewApiKeyNote {
        name: name.into(),
        credential,
        credential_field_name: None,
        extra_fields: Vec::new(),
        notes: None,
        folder_id: None,
        favorite: false,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{CipherType, VaultField, VaultFieldValue, VaultLogin, VaultSecureNote};

    fn secure_note_item(
        id: &str,
        name: &str,
        fields: Vec<VaultField>,
        notes: Option<&str>,
    ) -> VaultItem {
        VaultItem {
            id: id.to_owned(),
            organization_id: None,
            folder_id: None,
            cipher_type: CipherType::SECURE_NOTE,
            name: name.to_owned(),
            notes: notes.map(SecretString::new),
            favorite: false,
            reprompt: None,
            fields,
            login: None,
            secure_note: Some(VaultSecureNote { note_type: 0 }),
            card: None,
            identity: None,
            ssh_key: None,
            password_history: Vec::new(),
            collection_ids: Vec::new(),
            revision_date: None,
            creation_date: None,
            deleted_date: None,
        }
    }

    #[test]
    fn detects_1password_imported_secure_note_with_hidden_and_metadata_fields() {
        let item = secure_note_item(
            "op-1",
            "OpenAI API",
            vec![
                VaultField::text("type", "api_credential"),
                VaultField::text("hostname", "api.openai.com"),
                VaultField::hidden("credential", SecretString::new("sk-proj-abcdef1234567890")),
                VaultField::text("validFrom", "2026-01-01"),
            ],
            None,
        );

        assert!(is_api_key_note(&item));
        let extracted = extract_api_key_note(&item).unwrap();
        assert_eq!(extracted.item_id, "op-1");
        assert_eq!(extracted.name, "OpenAI API");

        let primary = extracted.primary_secret().unwrap();
        assert_eq!(primary.name, "credential");
        assert_eq!(primary.value.expose_secret(), "sk-proj-abcdef1234567890");
        assert!(primary.is_secret);
        assert_eq!(primary.source, ApiKeyFieldSource::CustomFieldHidden);
        assert_eq!(primary.masked_value(), "sk-p••••7890");
        assert!(!format!("{extracted:?}").contains("sk-proj-abcdef1234567890"));
    }

    #[test]
    fn detects_1password_text_custom_field_api_keys_and_note_patterns() {
        let text_field_item = secure_note_item(
            "op-2",
            "Stripe Key",
            vec![VaultField::text("api_key", "sk_live_9876543210")],
            None,
        );
        assert!(is_api_key_note(&text_field_item));
        let extracted_tf = extract_api_key_note(&text_field_item).unwrap();
        let primary_tf = extracted_tf.primary_secret().unwrap();
        assert_eq!(primary_tf.value.expose_secret(), "sk_live_9876543210");
        assert!(primary_tf.is_secret);
        assert_eq!(primary_tf.source, ApiKeyFieldSource::CustomFieldText);

        let env_note_item = secure_note_item(
            "env-1",
            "Anthropic Production",
            Vec::new(),
            Some(
                "ANTHROPIC_API_KEY=sk-ant-secret-value-123\nEndpoint: https://api.anthropic.com\nAPI Token: tok_abc123456789",
            ),
        );
        assert!(is_api_key_note(&env_note_item));
        let extracted_env = extract_api_key_note(&env_note_item).unwrap();
        let secrets: Vec<&str> = extracted_env
            .secret_fields()
            .map(|f| f.value.expose_secret())
            .collect();
        assert_eq!(secrets, vec!["sk-ant-secret-value-123", "tok_abc123456789"]);
        assert!(
            extracted_env
                .fields
                .iter()
                .any(|f| f.name == "Endpoint" && !f.is_secret)
        );
    }

    #[test]
    fn ignores_non_secure_notes_and_plain_prose_notes() {
        let prose_note = secure_note_item(
            "note-1",
            "Meeting Notes",
            Vec::new(),
            Some("Agenda: review Q1 metrics\nAction: follow up with Alice"),
        );
        assert!(!is_api_key_note(&prose_note));
        assert!(extract_api_key_note(&prose_note).is_none());

        let login_item = VaultItem {
            id: "login-1".to_owned(),
            organization_id: None,
            folder_id: None,
            cipher_type: CipherType::LOGIN,
            name: "Login".to_owned(),
            notes: None,
            favorite: false,
            reprompt: None,
            fields: vec![VaultField::hidden("api_key", SecretString::new("secret"))],
            login: Some(VaultLogin::default()),
            secure_note: None,
            card: None,
            identity: None,
            ssh_key: None,
            password_history: Vec::new(),
            collection_ids: Vec::new(),
            revision_date: None,
            creation_date: None,
            deleted_date: None,
        };
        assert!(!is_api_key_note(&login_item));
    }

    #[test]
    fn builds_standard_vaultwarden_secure_note_with_hidden_fields() {
        let item = build_api_key_item(NewApiKeyNote {
            name: "Cloudflare Token".to_owned(),
            credential: SecretString::new("cf_secret_token_value"),
            credential_field_name: None,
            extra_fields: vec![
                NewApiKeyField {
                    name: "signing_secret".to_owned(),
                    value: SecretString::new("whsec_12345"),
                    secret: true,
                },
                NewApiKeyField {
                    name: "account_id".to_owned(),
                    value: SecretString::new("acct_999"),
                    secret: false,
                },
            ],
            notes: Some(SecretString::new("DNS edit scope")),
            folder_id: Some("folder-dev".to_owned()),
            favorite: true,
        })
        .unwrap();

        assert_eq!(item.cipher_type, CipherType::SECURE_NOTE);
        assert_eq!(item.secure_note, Some(VaultSecureNote { note_type: 0 }));
        assert_eq!(item.folder_id.as_deref(), Some("folder-dev"));
        assert!(item.favorite);
        assert_eq!(item.fields.len(), 3);
        assert!(matches!(
            item.fields[0].value,
            VaultFieldValue::Hidden(Some(_))
        ));
        assert!(matches!(
            item.fields[1].value,
            VaultFieldValue::Hidden(Some(_))
        ));
        assert!(matches!(
            item.fields[2].value,
            VaultFieldValue::Text(Some(_))
        ));

        let simple = new_api_key_item("Simple Key", SecretString::new("secret-xyz")).unwrap();
        assert_eq!(simple.cipher_type, CipherType::SECURE_NOTE);
        assert_eq!(simple.secure_note, Some(VaultSecureNote { note_type: 0 }));
        assert_eq!(simple.fields.len(), 1);
    }

    #[test]
    fn build_api_key_rejects_empty_name_or_credential() {
        assert!(matches!(
            new_api_key_item("  ", SecretString::new("secret")),
            Err(CoreError::InvalidInput(_))
        ));
        assert!(matches!(
            new_api_key_item("Valid", SecretString::new("   ")),
            Err(CoreError::InvalidInput(_))
        ));
    }
}
