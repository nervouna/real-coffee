use crate::crypto::{EncString, SymmetricKey, UserKey};
use crate::error::CoreError;
use crate::model::{
    Card, Cipher, CipherRequest, CipherType, Fido2Credential, Field, FieldType, Folder,
    FolderRequest, Identity, Login, LoginUri, NewVaultItem, PasswordHistory, Profile, SecureNote,
    SshKey, VaultCard, VaultFido2Credential, VaultField, VaultFieldValue, VaultFolder,
    VaultIdentity, VaultItem, VaultLogin, VaultLoginUri, VaultPasswordHistory, VaultProfile,
    VaultSecureNote, VaultSshKey,
};
use crate::secret::SecretString;
#[cfg(feature = "native")]
use crate::vault::now_utc_iso8601;
use crate::vault::now_utc_iso8601_at;
use std::collections::{BTreeMap, BTreeSet};
use subtle::ConstantTimeEq;

const USER_KEY_VERIFIER_PLAINTEXT: &[u8] = b"real-coffee:user-key-verifier:v1";

enum CipherKey<'a> {
    Borrowed(&'a SymmetricKey),
    Owned(SymmetricKey),
}

impl CipherKey<'_> {
    fn as_key(&self) -> &SymmetricKey {
        match self {
            Self::Borrowed(key) => key,
            Self::Owned(key) => key,
        }
    }
}

fn resolve_cipher_key<'a>(
    cipher: &Cipher,
    user_key: &'a UserKey,
) -> Result<CipherKey<'a>, CoreError> {
    let Some(encoded_key) = cipher.key.as_deref().filter(|s| !s.is_empty()) else {
        return Ok(CipherKey::Borrowed(user_key.as_symmetric_key()));
    };
    if cipher.organization_id.is_some() {
        return Err(CoreError::Crypto(
            "organization cipher key decryption is not supported".to_owned(),
        ));
    }
    let raw = EncString::parse(encoded_key)?.decrypt(user_key.as_symmetric_key())?;
    let sym = SymmetricKey::from_secret_bytes(&raw)?;
    Ok(CipherKey::Owned(sym))
}

fn decrypt_utf8<T>(
    encoded: &str,
    key: &SymmetricKey,
    build: impl FnOnce(&str) -> T,
) -> Result<T, CoreError> {
    let raw = EncString::parse(encoded)?.decrypt(key)?;
    let text = std::str::from_utf8(raw.expose_secret())
        .map_err(|_| CoreError::Crypto("decrypted field is not valid UTF-8".to_owned()))?;
    Ok(build(text))
}

fn decrypt_optional_utf8<T>(
    encoded: Option<&String>,
    key: &SymmetricKey,
    build: impl FnOnce(&str) -> T,
) -> Result<Option<T>, CoreError> {
    let Some(value) = encoded.map(String::as_str).filter(|s| !s.is_empty()) else {
        return Ok(None);
    };
    decrypt_utf8(value, key, build).map(Some)
}

fn decrypt_optional_string(
    encoded: Option<&String>,
    key: &SymmetricKey,
) -> Result<Option<String>, CoreError> {
    decrypt_optional_utf8(encoded, key, str::to_owned)
}

fn decrypt_optional_secret(
    encoded: Option<&String>,
    key: &SymmetricKey,
) -> Result<Option<SecretString>, CoreError> {
    decrypt_optional_utf8(encoded, key, |text| SecretString::new(text))
}

fn encrypt_required_str(plaintext: &str, key: &SymmetricKey) -> Result<String, CoreError> {
    EncString::encrypt(plaintext.as_bytes(), key).map(|enc| enc.to_string())
}

fn encrypt_optional_str(
    plaintext: Option<&String>,
    key: &SymmetricKey,
) -> Result<Option<String>, CoreError> {
    plaintext.map(|s| encrypt_required_str(s, key)).transpose()
}

fn encrypt_optional_secret(
    plaintext: Option<&SecretString>,
    key: &SymmetricKey,
) -> Result<Option<String>, CoreError> {
    plaintext
        .map(|s| encrypt_required_str(s.expose_secret(), key))
        .transpose()
}

pub fn decrypt_cipher(cipher: &Cipher, user_key: &UserKey) -> Result<VaultItem, CoreError> {
    let key_holder = resolve_cipher_key(cipher, user_key)?;
    let key = key_holder.as_key();

    let name = decrypt_utf8(&cipher.name, key, str::to_owned)?;
    let notes = decrypt_optional_secret(cipher.notes.as_ref(), key)?;
    let fields = decrypt_fields(cipher.fields.as_deref(), key)?;
    let login = cipher
        .login
        .as_ref()
        .map(|l| decrypt_login(l, key))
        .transpose()?;
    let secure_note = cipher.secure_note.as_ref().map(|n| VaultSecureNote {
        note_type: n.note_type,
    });
    let card = cipher
        .card
        .as_ref()
        .map(|c| decrypt_card(c, key))
        .transpose()?;
    let identity = cipher
        .identity
        .as_ref()
        .map(|i| decrypt_identity(i, key))
        .transpose()?;
    let ssh_key = cipher
        .ssh_key
        .as_ref()
        .map(|s| decrypt_ssh_key(s, key))
        .transpose()?;
    let password_history = decrypt_password_history(cipher.password_history.as_deref(), key)?;

    Ok(VaultItem {
        id: cipher.id.clone(),
        organization_id: cipher.organization_id.clone(),
        folder_id: cipher.folder_id.clone(),
        cipher_type: cipher.cipher_type,
        name,
        notes,
        favorite: cipher.favorite,
        reprompt: cipher.reprompt,
        fields,
        login,
        secure_note,
        card,
        identity,
        ssh_key,
        password_history,
        collection_ids: cipher.collection_ids.clone().unwrap_or_default(),
        revision_date: cipher.revision_date.clone(),
        creation_date: cipher.creation_date.clone(),
        deleted_date: cipher.deleted_date.clone(),
    })
}

fn decrypt_fields(
    fields: Option<&[Field]>,
    key: &SymmetricKey,
) -> Result<Vec<VaultField>, CoreError> {
    let Some(fields) = fields else {
        return Ok(Vec::new());
    };
    let mut out = Vec::with_capacity(fields.len());
    for field in fields {
        let name = decrypt_optional_string(field.name.as_ref(), key)?;
        let value = match FieldType::from_code(field.field_type) {
            FieldType::Text => {
                VaultFieldValue::Text(decrypt_optional_string(field.value.as_ref(), key)?)
            }
            FieldType::Hidden => {
                VaultFieldValue::Hidden(decrypt_optional_secret(field.value.as_ref(), key)?)
            }
            FieldType::Boolean => {
                VaultFieldValue::Boolean(decrypt_optional_string(field.value.as_ref(), key)?)
            }
            FieldType::Linked => {
                VaultFieldValue::Linked(decrypt_optional_string(field.value.as_ref(), key)?)
            }
            FieldType::Other(code) => VaultFieldValue::Other {
                field_type: code,
                value: decrypt_optional_secret(field.value.as_ref(), key)?,
            },
        };
        out.push(VaultField {
            name,
            value,
            linked_id: field.linked_id,
        });
    }
    Ok(out)
}

fn decrypt_login(login: &Login, key: &SymmetricKey) -> Result<VaultLogin, CoreError> {
    let username = decrypt_optional_string(login.username.as_ref(), key)?;
    let password = decrypt_optional_secret(login.password.as_ref(), key)?;
    let totp = decrypt_optional_secret(login.totp.as_ref(), key)?;

    let uris = if let Some(wire_uris) = &login.uris {
        let mut decoded = Vec::with_capacity(wire_uris.len());
        for entry in wire_uris {
            decoded.push(VaultLoginUri {
                uri: decrypt_optional_string(entry.uri.as_ref(), key)?,
                match_type: entry.match_type,
            });
        }
        decoded
    } else if let Some(legacy_uri) = decrypt_optional_string(login.uri.as_ref(), key)? {
        vec![VaultLoginUri {
            uri: Some(legacy_uri),
            match_type: None,
        }]
    } else {
        Vec::new()
    };

    let fido2_credentials = if let Some(creds) = &login.fido2_credentials {
        let mut decoded = Vec::with_capacity(creds.len());
        for cred in creds {
            decoded.push(decrypt_fido2_credential(cred, key)?);
        }
        decoded
    } else {
        Vec::new()
    };

    Ok(VaultLogin {
        username,
        password,
        totp,
        uris,
        password_revision_date: login.password_revision_date.clone(),
        fido2_credentials,
    })
}

fn decrypt_fido2_credential(
    cred: &Fido2Credential,
    key: &SymmetricKey,
) -> Result<VaultFido2Credential, CoreError> {
    Ok(VaultFido2Credential {
        credential_id: decrypt_optional_string(cred.credential_id.as_ref(), key)?,
        key_type: decrypt_optional_string(cred.key_type.as_ref(), key)?,
        key_algorithm: decrypt_optional_string(cred.key_algorithm.as_ref(), key)?,
        key_curve: decrypt_optional_string(cred.key_curve.as_ref(), key)?,
        key_value: decrypt_optional_secret(cred.key_value.as_ref(), key)?,
        rp_id: decrypt_optional_string(cred.rp_id.as_ref(), key)?,
        user_handle: decrypt_optional_secret(cred.user_handle.as_ref(), key)?,
        user_name: decrypt_optional_string(cred.user_name.as_ref(), key)?,
        counter: decrypt_optional_string(cred.counter.as_ref(), key)?,
        rp_name: decrypt_optional_string(cred.rp_name.as_ref(), key)?,
        user_display_name: decrypt_optional_string(cred.user_display_name.as_ref(), key)?,
        discoverable: decrypt_optional_string(cred.discoverable.as_ref(), key)?,
        creation_date: cred.creation_date.clone(),
    })
}

fn decrypt_card(card: &Card, key: &SymmetricKey) -> Result<VaultCard, CoreError> {
    Ok(VaultCard {
        cardholder_name: decrypt_optional_string(card.cardholder_name.as_ref(), key)?,
        brand: decrypt_optional_string(card.brand.as_ref(), key)?,
        number: decrypt_optional_secret(card.number.as_ref(), key)?,
        exp_month: decrypt_optional_string(card.exp_month.as_ref(), key)?,
        exp_year: decrypt_optional_string(card.exp_year.as_ref(), key)?,
        code: decrypt_optional_secret(card.code.as_ref(), key)?,
    })
}

fn decrypt_identity(identity: &Identity, key: &SymmetricKey) -> Result<VaultIdentity, CoreError> {
    Ok(VaultIdentity {
        title: decrypt_optional_string(identity.title.as_ref(), key)?,
        first_name: decrypt_optional_string(identity.first_name.as_ref(), key)?,
        middle_name: decrypt_optional_string(identity.middle_name.as_ref(), key)?,
        last_name: decrypt_optional_string(identity.last_name.as_ref(), key)?,
        address1: decrypt_optional_string(identity.address1.as_ref(), key)?,
        address2: decrypt_optional_string(identity.address2.as_ref(), key)?,
        address3: decrypt_optional_string(identity.address3.as_ref(), key)?,
        city: decrypt_optional_string(identity.city.as_ref(), key)?,
        state: decrypt_optional_string(identity.state.as_ref(), key)?,
        postal_code: decrypt_optional_string(identity.postal_code.as_ref(), key)?,
        country: decrypt_optional_string(identity.country.as_ref(), key)?,
        company: decrypt_optional_string(identity.company.as_ref(), key)?,
        email: decrypt_optional_string(identity.email.as_ref(), key)?,
        phone: decrypt_optional_string(identity.phone.as_ref(), key)?,
        ssn: decrypt_optional_secret(identity.ssn.as_ref(), key)?,
        username: decrypt_optional_string(identity.username.as_ref(), key)?,
        passport_number: decrypt_optional_secret(identity.passport_number.as_ref(), key)?,
        license_number: decrypt_optional_secret(identity.license_number.as_ref(), key)?,
    })
}

fn decrypt_ssh_key(ssh_key: &SshKey, key: &SymmetricKey) -> Result<VaultSshKey, CoreError> {
    Ok(VaultSshKey {
        private_key: decrypt_optional_secret(ssh_key.private_key.as_ref(), key)?,
        public_key: decrypt_optional_string(ssh_key.public_key.as_ref(), key)?,
        key_fingerprint: decrypt_optional_string(ssh_key.key_fingerprint.as_ref(), key)?,
    })
}

fn decrypt_password_history(
    history: Option<&[PasswordHistory]>,
    key: &SymmetricKey,
) -> Result<Vec<VaultPasswordHistory>, CoreError> {
    let Some(history) = history else {
        return Ok(Vec::new());
    };
    let mut out = Vec::with_capacity(history.len());
    for entry in history {
        out.push(VaultPasswordHistory {
            password: decrypt_optional_secret(entry.password.as_ref(), key)?,
            last_used_date: entry.last_used_date.clone(),
        });
    }
    Ok(out)
}

#[derive(Clone, Copy)]
pub(super) struct ItemEditSources<'a> {
    pub fields: &'a [Option<u32>],
    pub uris: &'a [Option<u32>],
}

impl ItemEditSources<'_> {
    fn validate(self, existing: &Cipher, item: &VaultItem) -> Result<(), CoreError> {
        let field_count = existing.fields.as_ref().map_or(0, Vec::len);
        validate_sources(self.fields, item.fields.len(), field_count)?;
        let uri_count = existing
            .login
            .as_ref()
            .map_or(0, |login| match &login.uris {
                Some(uris) => uris.len(),
                None => usize::from(login.uri.as_ref().is_some_and(|uri| !uri.is_empty())),
            });
        let edited_uri_count = item.login.as_ref().map_or(0, |login| login.uris.len());
        validate_sources(self.uris, edited_uri_count, uri_count)
    }
}

fn validate_sources(
    sources: &[Option<u32>],
    edited_count: usize,
    original_count: usize,
) -> Result<(), CoreError> {
    let mut seen = BTreeSet::new();
    let valid = sources.len() == edited_count
        && sources.iter().flatten().all(|&source| {
            usize::try_from(source).is_ok_and(|index| index < original_count && seen.insert(index))
        });
    if !valid {
        return Err(CoreError::InvalidInput(
            "invalid editor row sources".to_owned(),
        ));
    }
    Ok(())
}

fn original_row<'a, T>(
    rows: Option<&'a [T]>,
    sources: Option<&[Option<u32>]>,
    index: usize,
) -> Option<&'a T> {
    let original = match sources {
        Some(indices) => {
            let source = indices.get(index).copied().flatten()?;
            usize::try_from(source).ok()?
        }
        None => index,
    };
    rows?.get(original)
}

struct CipherBody<'a> {
    sources: Option<ItemEditSources<'a>>,
    organization_id: &'a Option<String>,
    folder_id: &'a Option<String>,
    cipher_type: CipherType,
    name: &'a str,
    notes: Option<&'a SecretString>,
    favorite: bool,
    reprompt: Option<u8>,
    fields: &'a [VaultField],
    login: Option<&'a VaultLogin>,
    secure_note: Option<&'a VaultSecureNote>,
    card: Option<&'a VaultCard>,
    identity: Option<&'a VaultIdentity>,
    ssh_key: Option<&'a VaultSshKey>,
}

fn build_cipher_request(
    body: &CipherBody<'_>,
    existing: Option<&Cipher>,
    revision_override: Option<String>,
    now_iso8601: Option<&str>,
    key: &SymmetricKey,
) -> Result<CipherRequest, CoreError> {
    if body.name.trim().is_empty() {
        return Err(CoreError::InvalidInput(
            "item name cannot be empty".to_owned(),
        ));
    }
    let mut req = CipherRequest::new(body.cipher_type, encrypt_required_str(body.name, key)?);
    req.organization_id = body
        .organization_id
        .clone()
        .or_else(|| existing.and_then(|c| c.organization_id.clone()));
    req.folder_id.clone_from(body.folder_id);
    req.notes = encrypt_optional_secret(body.notes, key)?;
    req.favorite = body.favorite;
    req.reprompt = body.reprompt.or_else(|| existing.and_then(|c| c.reprompt));
    req.fields = encrypt_fields(
        body.fields,
        existing.and_then(|c| c.fields.as_deref()),
        body.sources.map(|s| s.fields),
        key,
    )?;
    let existing_login = existing.and_then(|c| c.login.as_ref());
    let password_changed = login_password_changed(existing_login, body.login, key)?;

    req.login = body
        .login
        .map(|login| {
            encrypt_login(
                login,
                existing_login,
                body.sources.map(|s| s.uris),
                password_changed,
                now_iso8601,
                key,
            )
        })
        .transpose()?;
    req.secure_note = body.secure_note.map(|n| SecureNote {
        note_type: n.note_type,
        extra: existing
            .and_then(|c| c.secure_note.as_ref())
            .map_or_default(|e| e.extra.clone()),
    });
    req.card = body
        .card
        .map(|c| encrypt_card(c, existing.and_then(|e| e.card.as_ref()), key))
        .transpose()?;
    req.identity = body
        .identity
        .map(|i| encrypt_identity(i, existing.and_then(|e| e.identity.as_ref()), key))
        .transpose()?;
    req.ssh_key = body.ssh_key.map(|s| encrypt_ssh_key(s, key)).transpose()?;
    if let Some(prev) = existing {
        req.key.clone_from(&prev.key);
        req.ssh_key.clone_from(&prev.ssh_key);
        req.password_history =
            build_updated_password_history(prev, existing_login, password_changed);
        req.last_known_revision_date = revision_override.or_else(|| prev.revision_date.clone());
        req.extra.clone_from(&prev.extra);
    }
    Ok(req)
}

fn login_password_changed(
    existing_login: Option<&Login>,
    next_login: Option<&VaultLogin>,
    key: &SymmetricKey,
) -> Result<bool, CoreError> {
    let Some(prev_enc) = existing_login.and_then(|l| l.password.as_ref()) else {
        return Ok(false);
    };
    let Some(prev_plain) = decrypt_optional_secret(Some(prev_enc), key)? else {
        return Ok(false);
    };
    let next_plain = next_login.and_then(|l| l.password.as_ref());
    Ok(next_plain != Some(&prev_plain))
}

fn build_updated_password_history(
    prev: &Cipher,
    existing_login: Option<&Login>,
    password_changed: bool,
) -> Option<Vec<PasswordHistory>> {
    if !password_changed {
        return prev.password_history.clone();
    }
    let Some(prev_enc_pw) = existing_login
        .and_then(|l| l.password.as_ref())
        .filter(|s| !s.is_empty())
    else {
        return prev.password_history.clone();
    };
    let mut history = prev.password_history.clone().unwrap_or_default();
    let last_used_date = existing_login
        .and_then(|l| l.password_revision_date.clone())
        .or_else(|| prev.revision_date.clone())
        .or_else(|| prev.creation_date.clone());
    history.push(PasswordHistory {
        password: Some(prev_enc_pw.clone()),
        last_used_date,
        extra: BTreeMap::new(),
    });
    Some(history)
}

pub fn encrypt_new_item(
    item: &NewVaultItem,
    user_key: &UserKey,
) -> Result<CipherRequest, CoreError> {
    ensure_ssh_key_part(item)?;
    let body = CipherBody {
        sources: None,
        organization_id: &item.organization_id,
        folder_id: &item.folder_id,
        cipher_type: item.cipher_type,
        name: &item.name,
        notes: item.notes.as_ref(),
        favorite: item.favorite,
        reprompt: item.reprompt,
        fields: &item.fields,
        login: item.login.as_ref(),
        secure_note: item.secure_note.as_ref(),
        card: item.card.as_ref(),
        identity: item.identity.as_ref(),
        ssh_key: item.ssh_key.as_ref(),
    };
    build_cipher_request(&body, None, None, None, user_key.as_symmetric_key())
}

#[cfg(feature = "native")]
pub fn encrypt_update_item(
    existing: &Cipher,
    item: &VaultItem,
    user_key: &UserKey,
) -> Result<CipherRequest, CoreError> {
    let now = now_utc_iso8601();
    encrypt_update_item_at(existing, item, user_key, &now)
}

pub fn encrypt_update_item_at(
    existing: &Cipher,
    item: &VaultItem,
    user_key: &UserKey,
    now_iso8601: &str,
) -> Result<CipherRequest, CoreError> {
    encrypt_update_item_with_sources(existing, item, user_key, now_iso8601, None)
}

pub(super) fn encrypt_update_item_with_sources(
    existing: &Cipher,
    item: &VaultItem,
    user_key: &UserKey,
    now_iso8601: &str,
    sources: Option<ItemEditSources<'_>>,
) -> Result<CipherRequest, CoreError> {
    if let Some(sources) = sources {
        sources.validate(existing, item)?;
    }
    let trimmed_now = now_iso8601.trim();
    if trimmed_now.is_empty() {
        return Err(CoreError::InvalidInput(
            "timestamp cannot be empty".to_owned(),
        ));
    }
    let key_holder = resolve_cipher_key(existing, user_key)?;
    let body = CipherBody {
        sources,
        organization_id: &item.organization_id,
        folder_id: &item.folder_id,
        cipher_type: item.cipher_type,
        name: &item.name,
        notes: item.notes.as_ref(),
        favorite: item.favorite,
        reprompt: item.reprompt,
        fields: &item.fields,
        login: item.login.as_ref(),
        secure_note: item.secure_note.as_ref(),
        card: item.card.as_ref(),
        identity: item.identity.as_ref(),
        ssh_key: None,
    };
    build_cipher_request(
        &body,
        Some(existing),
        item.revision_date.clone(),
        Some(trimmed_now),
        key_holder.as_key(),
    )
}

pub fn encrypt_update_item_at_epoch(
    existing: &Cipher,
    item: &VaultItem,
    user_key: &UserKey,
    epoch_secs: u64,
) -> Result<CipherRequest, CoreError> {
    let now = now_utc_iso8601_at(epoch_secs);
    encrypt_update_item_at(existing, item, user_key, &now)
}

fn encrypt_fields(
    fields: &[VaultField],
    existing: Option<&[Field]>,
    sources: Option<&[Option<u32>]>,
    key: &SymmetricKey,
) -> Result<Option<Vec<Field>>, CoreError> {
    if fields.is_empty() {
        return Ok(existing.map(|_| Vec::new()));
    }
    let mut out = Vec::with_capacity(fields.len());
    for (idx, field) in fields.iter().enumerate() {
        let extra = original_row(existing, sources, idx).map_or_default(|f| f.extra.clone());
        let name = encrypt_optional_str(field.name.as_ref(), key)?;
        let value = match &field.value {
            VaultFieldValue::Text(v) | VaultFieldValue::Boolean(v) | VaultFieldValue::Linked(v) => {
                encrypt_optional_str(v.as_ref(), key)?
            }
            VaultFieldValue::Hidden(v) | VaultFieldValue::Other { value: v, .. } => {
                encrypt_optional_secret(v.as_ref(), key)?
            }
        };
        out.push(Field {
            name,
            value,
            field_type: field.field_type().code(),
            linked_id: field.linked_id,
            extra,
        });
    }
    Ok(Some(out))
}

fn encrypt_login(
    login: &VaultLogin,
    existing: Option<&Login>,
    sources: Option<&[Option<u32>]>,
    password_changed: bool,
    now_iso8601: Option<&str>,
    key: &SymmetricKey,
) -> Result<Login, CoreError> {
    let existing_uris = existing.and_then(|l| l.uris.as_deref());
    let uris = if login.uris.is_empty() {
        existing_uris.map(|_| Vec::new())
    } else {
        let mut out = Vec::with_capacity(login.uris.len());
        for (idx, uri) in login.uris.iter().enumerate() {
            let prev = original_row(existing_uris, sources, idx);
            let extra = prev.map_or_default(|u| u.extra.clone());
            let uri_checksum = match prev {
                Some(prev_uri)
                    if decrypt_optional_string(prev_uri.uri.as_ref(), key)? == uri.uri =>
                {
                    prev_uri.uri_checksum.clone()
                }
                _ => None,
            };
            out.push(LoginUri {
                uri: encrypt_optional_str(uri.uri.as_ref(), key)?,
                match_type: uri.match_type,
                uri_checksum,
                extra,
            });
        }
        Some(out)
    };

    let legacy_uri = if existing.and_then(|l| l.uri.as_ref()).is_some() {
        login
            .uris
            .first()
            .and_then(|u| u.uri.as_ref())
            .map(|u| encrypt_required_str(u, key))
            .transpose()?
    } else {
        None
    };

    let fido2_credentials = encrypt_fido2_credentials(
        &login.fido2_credentials,
        existing.and_then(|l| l.fido2_credentials.as_deref()),
        key,
    )?;

    let existing_pw_rev = existing.and_then(|l| l.password_revision_date.as_ref());
    let password_revision_date = if password_changed
        && login.password.is_some()
        && login.password_revision_date.as_ref() == existing_pw_rev
    {
        now_iso8601.map(str::to_owned)
    } else {
        login
            .password_revision_date
            .clone()
            .or_else(|| existing_pw_rev.cloned())
    };

    Ok(Login {
        username: encrypt_optional_str(login.username.as_ref(), key)?,
        password: encrypt_optional_secret(login.password.as_ref(), key)?,
        totp: encrypt_optional_secret(login.totp.as_ref(), key)?,
        uri: legacy_uri,
        uris,
        password_revision_date,
        fido2_credentials,
        extra: existing.map_or_default(|l| l.extra.clone()),
    })
}

fn encrypt_fido2_credentials(
    creds: &[VaultFido2Credential],
    existing: Option<&[Fido2Credential]>,
    key: &SymmetricKey,
) -> Result<Option<Vec<Fido2Credential>>, CoreError> {
    if creds.is_empty() {
        return Ok(existing.map(|_| Vec::new()));
    }
    let decoded_existing: Vec<(VaultFido2Credential, &Fido2Credential)> = match existing {
        Some(list) => {
            let mut decoded = Vec::with_capacity(list.len());
            for prev in list {
                decoded.push((decrypt_fido2_credential(prev, key)?, prev));
            }
            decoded
        }
        None => Vec::new(),
    };
    let mut claimed = vec![false; decoded_existing.len()];
    let mut slots: Vec<Option<Fido2Credential>> = vec![None; creds.len()];
    for (slot, cred) in slots.iter_mut().zip(creds) {
        let exact = decoded_existing
            .iter()
            .enumerate()
            .find(|(prev_idx, (prev, _))| !claimed[*prev_idx] && prev == cred);
        if let Some((prev_idx, (_, prev_wire))) = exact {
            claimed[prev_idx] = true;
            *slot = Some((*prev_wire).clone());
        }
    }
    let mut extras: Vec<Option<BTreeMap<String, serde_json::Value>>> = vec![None; creds.len()];
    for (idx, cred) in creds.iter().enumerate() {
        if slots[idx].is_some() {
            continue;
        }
        let by_id = cred.credential_id.as_ref().and_then(|id| {
            decoded_existing
                .iter()
                .enumerate()
                .find(|(prev_idx, (prev, _))| {
                    !claimed[*prev_idx] && prev.credential_id.as_ref() == Some(id)
                })
        });
        if let Some((prev_idx, (_, prev_wire))) = by_id {
            claimed[prev_idx] = true;
            extras[idx] = Some(prev_wire.extra.clone());
        }
    }
    let unmatched_new: Vec<usize> = (0..creds.len())
        .filter(|&idx| {
            slots[idx].is_none() && extras[idx].is_none() && creds[idx].credential_id.is_none()
        })
        .collect();
    let unmatched_prev: Vec<usize> = (0..decoded_existing.len())
        .filter(|&idx| !claimed[idx] && decoded_existing[idx].0.credential_id.is_none())
        .collect();
    if !unmatched_new.is_empty() && !unmatched_prev.is_empty() {
        if unmatched_new.len() != unmatched_prev.len() {
            return Err(CoreError::InvalidInput(
                "ambiguous passkey edit: credentials without an ID were added or removed while others changed"
                    .to_owned(),
            ));
        }
        for (&new_idx, &prev_idx) in unmatched_new.iter().zip(&unmatched_prev) {
            claimed[prev_idx] = true;
            extras[new_idx] = Some(decoded_existing[prev_idx].1.extra.clone());
        }
    }
    let mut out = Vec::with_capacity(creds.len());
    for ((slot, extra), cred) in slots.into_iter().zip(extras).zip(creds) {
        if let Some(reused) = slot {
            out.push(reused);
        } else {
            out.push(encrypt_fido2_credential(
                cred,
                extra.unwrap_or_default(),
                key,
            )?);
        }
    }
    Ok(Some(out))
}

fn encrypt_fido2_credential(
    cred: &VaultFido2Credential,
    extra: BTreeMap<String, serde_json::Value>,
    key: &SymmetricKey,
) -> Result<Fido2Credential, CoreError> {
    Ok(Fido2Credential {
        credential_id: encrypt_optional_str(cred.credential_id.as_ref(), key)?,
        key_type: encrypt_optional_str(cred.key_type.as_ref(), key)?,
        key_algorithm: encrypt_optional_str(cred.key_algorithm.as_ref(), key)?,
        key_curve: encrypt_optional_str(cred.key_curve.as_ref(), key)?,
        key_value: encrypt_optional_secret(cred.key_value.as_ref(), key)?,
        rp_id: encrypt_optional_str(cred.rp_id.as_ref(), key)?,
        user_handle: encrypt_optional_secret(cred.user_handle.as_ref(), key)?,
        user_name: encrypt_optional_str(cred.user_name.as_ref(), key)?,
        counter: encrypt_optional_str(cred.counter.as_ref(), key)?,
        rp_name: encrypt_optional_str(cred.rp_name.as_ref(), key)?,
        user_display_name: encrypt_optional_str(cred.user_display_name.as_ref(), key)?,
        discoverable: encrypt_optional_str(cred.discoverable.as_ref(), key)?,
        creation_date: cred.creation_date.clone(),
        extra,
    })
}

fn encrypt_card(
    card: &VaultCard,
    existing: Option<&Card>,
    key: &SymmetricKey,
) -> Result<Card, CoreError> {
    Ok(Card {
        cardholder_name: encrypt_optional_str(card.cardholder_name.as_ref(), key)?,
        brand: encrypt_optional_str(card.brand.as_ref(), key)?,
        number: encrypt_optional_secret(card.number.as_ref(), key)?,
        exp_month: encrypt_optional_str(card.exp_month.as_ref(), key)?,
        exp_year: encrypt_optional_str(card.exp_year.as_ref(), key)?,
        code: encrypt_optional_secret(card.code.as_ref(), key)?,
        extra: existing.map_or_default(|c| c.extra.clone()),
    })
}

fn encrypt_ssh_key(ssh_key: &VaultSshKey, key: &SymmetricKey) -> Result<SshKey, CoreError> {
    Ok(SshKey {
        private_key: encrypt_optional_secret(ssh_key.private_key.as_ref(), key)?,
        public_key: encrypt_optional_str(ssh_key.public_key.as_ref(), key)?,
        key_fingerprint: encrypt_optional_str(ssh_key.key_fingerprint.as_ref(), key)?,
        extra: BTreeMap::new(),
    })
}

fn ensure_ssh_key_part(item: &NewVaultItem) -> Result<(), CoreError> {
    if item.cipher_type != CipherType::SSH_KEY {
        return Ok(());
    }
    let has_private_key = item
        .ssh_key
        .as_ref()
        .and_then(|s| s.private_key.as_ref())
        .is_some_and(|k| !k.expose_secret().trim().is_empty());
    if has_private_key {
        Ok(())
    } else {
        Err(CoreError::InvalidInput(
            "SSH key item needs a private key".to_owned(),
        ))
    }
}

fn encrypt_identity(
    identity: &VaultIdentity,
    existing: Option<&Identity>,
    key: &SymmetricKey,
) -> Result<Identity, CoreError> {
    Ok(Identity {
        title: encrypt_optional_str(identity.title.as_ref(), key)?,
        first_name: encrypt_optional_str(identity.first_name.as_ref(), key)?,
        middle_name: encrypt_optional_str(identity.middle_name.as_ref(), key)?,
        last_name: encrypt_optional_str(identity.last_name.as_ref(), key)?,
        address1: encrypt_optional_str(identity.address1.as_ref(), key)?,
        address2: encrypt_optional_str(identity.address2.as_ref(), key)?,
        address3: encrypt_optional_str(identity.address3.as_ref(), key)?,
        city: encrypt_optional_str(identity.city.as_ref(), key)?,
        state: encrypt_optional_str(identity.state.as_ref(), key)?,
        postal_code: encrypt_optional_str(identity.postal_code.as_ref(), key)?,
        country: encrypt_optional_str(identity.country.as_ref(), key)?,
        company: encrypt_optional_str(identity.company.as_ref(), key)?,
        email: encrypt_optional_str(identity.email.as_ref(), key)?,
        phone: encrypt_optional_str(identity.phone.as_ref(), key)?,
        ssn: encrypt_optional_secret(identity.ssn.as_ref(), key)?,
        username: encrypt_optional_str(identity.username.as_ref(), key)?,
        passport_number: encrypt_optional_secret(identity.passport_number.as_ref(), key)?,
        license_number: encrypt_optional_secret(identity.license_number.as_ref(), key)?,
        extra: existing.map_or_default(|i| i.extra.clone()),
    })
}

pub fn decrypt_folder(folder: &Folder, user_key: &UserKey) -> Result<VaultFolder, CoreError> {
    let name = decrypt_utf8(&folder.name, user_key.as_symmetric_key(), str::to_owned)?;
    Ok(VaultFolder {
        id: folder.id.clone(),
        name,
        creation_date: folder.creation_date.clone(),
        revision_date: folder.revision_date.clone(),
    })
}

pub fn encrypt_folder_request(name: &str, user_key: &UserKey) -> Result<FolderRequest, CoreError> {
    let trimmed = name.trim();
    if trimmed.is_empty() {
        return Err(CoreError::InvalidInput(
            "folder name cannot be empty".to_owned(),
        ));
    }
    let encrypted = encrypt_required_str(trimmed, user_key.as_symmetric_key())?;
    Ok(FolderRequest::new(encrypted))
}

pub fn profile_to_domain(profile: &Profile) -> Result<VaultProfile, CoreError> {
    Ok(VaultProfile {
        id: profile.id.clone(),
        name: profile.name.clone(),
        email: profile.email.clone(),
        email_verified: profile.email_verified,
        premium: profile.premium,
        master_password_hint: profile.master_password_hint.clone(),
        culture: profile.culture.clone(),
        two_factor_enabled: profile.two_factor_enabled,
        security_stamp: profile.security_stamp.clone(),
        kdf: profile.kdf_config()?,
    })
}

pub fn build_user_key_verifier(user_key: &UserKey) -> Result<String, CoreError> {
    EncString::encrypt(USER_KEY_VERIFIER_PLAINTEXT, user_key.as_symmetric_key())
        .map(|enc| enc.to_string())
}

pub fn verify_user_key_against_verifier(
    user_key: &UserKey,
    verifier: &str,
) -> Result<(), CoreError> {
    let parsed = EncString::parse(verifier)
        .map_err(|_| CoreError::Auth("invalid stored user key verifier".to_owned()))?;
    let decrypted = parsed
        .decrypt(user_key.as_symmetric_key())
        .map_err(|_| CoreError::Auth("invalid user key".to_owned()))?;
    if !bool::from(decrypted.expose_secret().ct_eq(USER_KEY_VERIFIER_PLAINTEXT)) {
        return Err(CoreError::Auth("invalid user key".to_owned()));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::Cipher;
    use crate::vault::now_utc_iso8601_at;
    use serde_json::json;

    #[test]
    fn deterministic_timestamp_and_update_at_helpers_preserve_fields() {
        assert_eq!(now_utc_iso8601_at(1_770_000_000), "2026-02-02T02:40:00Z");

        let user_key = UserKey::generate().unwrap();
        let verifier = build_user_key_verifier(&user_key).unwrap();
        verify_user_key_against_verifier(&user_key, &verifier).unwrap();

        let wrong_key = UserKey::generate().unwrap();
        assert!(verify_user_key_against_verifier(&wrong_key, &verifier).is_err());

        let raw_cipher: Cipher = serde_json::from_value(json!({
            "object": "cipher",
            "id": "c-1",
            "type": 1,
            "name": EncString::encrypt(b"Site", user_key.as_symmetric_key()).unwrap().to_string(),
            "favorite": false,
            "revisionDate": "2026-01-01T00:00:00Z",
            "futureCipherProp": "kept",
            "login": {
                "username": EncString::encrypt(b"alice", user_key.as_symmetric_key()).unwrap().to_string(),
                "password": EncString::encrypt(b"old-pw", user_key.as_symmetric_key()).unwrap().to_string(),
                "uris": [
                    {
                        "uri": EncString::encrypt(b"https://example.com", user_key.as_symmetric_key()).unwrap().to_string(),
                        "match": 0,
                        "uriChecksum": "sum-1",
                        "futureUriProp": "kept-uri"
                    }
                ],
                "futureLoginProp": "kept-login"
            }
        }))
        .unwrap();

        let mut item = decrypt_cipher(&raw_cipher, &user_key).unwrap();
        item.login.as_mut().unwrap().password = Some(SecretString::new("new-pw"));

        let req =
            encrypt_update_item_at(&raw_cipher, &item, &user_key, "2026-02-02T02:40:00Z").unwrap();
        let req_json = serde_json::to_value(&req).unwrap();
        assert_eq!(req_json["futureCipherProp"], json!("kept"));
        assert_eq!(req_json["login"]["futureLoginProp"], json!("kept-login"));
        assert_eq!(
            req_json["login"]["uris"][0]["futureUriProp"],
            json!("kept-uri")
        );
        assert_eq!(req_json["login"]["uris"][0]["uriChecksum"], json!("sum-1"));
        assert_eq!(
            req_json["login"]["passwordRevisionDate"],
            json!("2026-02-02T02:40:00Z")
        );
        assert_eq!(req_json["passwordHistory"].as_array().unwrap().len(), 1);
    }

    #[test]
    fn decrypt_cipher_decodes_ssh_key_and_wire_round_trip_keeps_unknown_fields() {
        let user_key = UserKey::generate().unwrap();
        let sk = user_key.as_symmetric_key();
        let encrypt = |text: &str| EncString::encrypt(text.as_bytes(), sk).unwrap().to_string();

        let raw_cipher: Cipher = serde_json::from_value(json!({
            "object": "cipher",
            "id": "c-ssh",
            "type": 5,
            "name": encrypt("Deploy Key"),
            "favorite": false,
            "revisionDate": "2026-01-01T00:00:00Z",
            "sshKey": {
                "privateKey": encrypt("PLAINTEXT_SSH_PRIVATE_KEY"),
                "publicKey": encrypt("ssh-ed25519 AAAA"),
                "keyFingerprint": encrypt("SHA256:abc"),
                "futureSshKeyProp": "ssh-kept"
            }
        }))
        .unwrap();

        let item = decrypt_cipher(&raw_cipher, &user_key).unwrap();
        let ssh_key = item.ssh_key.as_ref().unwrap();
        assert_eq!(
            ssh_key
                .private_key
                .as_ref()
                .map(SecretString::expose_secret),
            Some("PLAINTEXT_SSH_PRIVATE_KEY")
        );
        assert_eq!(ssh_key.public_key.as_deref(), Some("ssh-ed25519 AAAA"));
        assert_eq!(ssh_key.key_fingerprint.as_deref(), Some("SHA256:abc"));

        let round_tripped: Cipher =
            serde_json::from_value(serde_json::to_value(&raw_cipher).unwrap()).unwrap();
        assert_eq!(round_tripped, raw_cipher);
        assert_eq!(
            serde_json::to_value(&raw_cipher).unwrap()["sshKey"]["futureSshKeyProp"],
            json!("ssh-kept")
        );
    }

    fn passkey_json(
        user_key: &UserKey,
        id: Option<&str>,
        rp: &str,
        counter: &str,
        tag: &str,
    ) -> serde_json::Value {
        let sk = user_key.as_symmetric_key();
        let encrypt = |text: &str| EncString::encrypt(text.as_bytes(), sk).unwrap().to_string();
        let mut value = json!({
            "keyType": encrypt("public-key"),
            "keyAlgorithm": encrypt("ECDSA"),
            "keyCurve": encrypt("P-256"),
            "keyValue": encrypt(&format!("key-{tag}")),
            "rpId": encrypt(rp),
            "userHandle": encrypt(&format!("handle-{tag}")),
            "userName": encrypt("alice"),
            "counter": encrypt(counter),
            "discoverable": encrypt("true"),
            "creationDate": "2026-01-25T00:00:00Z",
            "futurePasskeyMeta": { "tag": tag }
        });
        if let Some(id) = id {
            value["credentialId"] = json!(encrypt(id));
        }
        value
    }

    fn cipher_with_passkeys(user_key: &UserKey, passkeys: &[serde_json::Value]) -> Cipher {
        let sk = user_key.as_symmetric_key();
        serde_json::from_value(json!({
            "object": "cipher",
            "id": "c-pk",
            "type": 1,
            "name": EncString::encrypt(b"Site", sk).unwrap().to_string(),
            "favorite": false,
            "revisionDate": "2026-01-01T00:00:00Z",
            "login": {
                "username": EncString::encrypt(b"alice", sk).unwrap().to_string(),
                "fido2Credentials": passkeys
            }
        }))
        .unwrap()
    }

    fn update_passkeys(
        cipher: &Cipher,
        user_key: &UserKey,
        edit: impl FnOnce(&mut Vec<VaultFido2Credential>),
    ) -> Vec<serde_json::Value> {
        let mut item = decrypt_cipher(cipher, user_key).unwrap();
        edit(&mut item.login.as_mut().unwrap().fido2_credentials);
        let req = encrypt_update_item_at(cipher, &item, user_key, "2026-02-02T02:40:00Z").unwrap();
        let body = serde_json::to_value(&req).unwrap();
        body["login"]["fido2Credentials"]
            .as_array()
            .unwrap()
            .clone()
    }

    fn original_passkeys(cipher: &Cipher) -> Vec<serde_json::Value> {
        serde_json::to_value(cipher).unwrap()["login"]["fido2Credentials"]
            .as_array()
            .unwrap()
            .clone()
    }

    #[test]
    fn removing_one_passkey_keeps_the_others_byte_identical() {
        let user_key = UserKey::generate().unwrap();
        let cipher = cipher_with_passkeys(
            &user_key,
            &[
                passkey_json(&user_key, Some("id-a"), "a.example.com", "1", "a"),
                passkey_json(&user_key, Some("id-b"), "b.example.com", "2", "b"),
                passkey_json(&user_key, Some("id-c"), "c.example.com", "3", "c"),
            ],
        );
        let before = original_passkeys(&cipher);
        let after = update_passkeys(&cipher, &user_key, |creds| {
            creds.remove(1);
        });
        assert_eq!(after.len(), 2);
        assert_eq!(after[0], before[0]);
        assert_eq!(after[1], before[2]);
    }

    #[test]
    fn adding_one_passkey_keeps_existing_ones_byte_identical() {
        let user_key = UserKey::generate().unwrap();
        let cipher = cipher_with_passkeys(
            &user_key,
            &[
                passkey_json(&user_key, Some("id-a"), "a.example.com", "1", "a"),
                passkey_json(&user_key, Some("id-b"), "b.example.com", "2", "b"),
            ],
        );
        let before = original_passkeys(&cipher);
        let after = update_passkeys(&cipher, &user_key, |creds| {
            creds.push(VaultFido2Credential {
                credential_id: Some("id-new".to_owned()),
                rp_id: Some("new.example.com".to_owned()),
                ..VaultFido2Credential::default()
            });
        });
        assert_eq!(after.len(), 3);
        assert_eq!(after[0], before[0]);
        assert_eq!(after[1], before[1]);
        assert!(after[2].get("futurePasskeyMeta").is_none());
    }

    #[test]
    fn counter_update_keeps_neighbours_identical_and_own_unknown_fields() {
        let user_key = UserKey::generate().unwrap();
        let cipher = cipher_with_passkeys(
            &user_key,
            &[
                passkey_json(&user_key, Some("id-a"), "a.example.com", "1", "a"),
                passkey_json(&user_key, Some("id-b"), "b.example.com", "2", "b"),
                passkey_json(&user_key, Some("id-c"), "c.example.com", "3", "c"),
            ],
        );
        let before = original_passkeys(&cipher);
        let after = update_passkeys(&cipher, &user_key, |creds| {
            creds[1].counter = Some("9".to_owned());
        });
        assert_eq!(after[0], before[0]);
        assert_eq!(after[2], before[2]);
        assert_ne!(after[1]["counter"], before[1]["counter"]);
        assert_eq!(after[1]["futurePasskeyMeta"], json!({ "tag": "b" }));
    }

    #[test]
    fn removing_a_passkey_without_credential_id_never_borrows_another_passkeys_unknown_fields() {
        let user_key = UserKey::generate().unwrap();
        let cipher = cipher_with_passkeys(
            &user_key,
            &[
                passkey_json(&user_key, None, "a.example.com", "1", "a"),
                passkey_json(&user_key, None, "b.example.com", "2", "b"),
            ],
        );
        let before = original_passkeys(&cipher);
        let after = update_passkeys(&cipher, &user_key, |creds| {
            creds.remove(0);
        });
        assert_eq!(after.len(), 1);
        assert_eq!(after[0], before[1]);
    }

    #[test]
    fn reordering_passkeys_keeps_each_one_byte_identical() {
        let user_key = UserKey::generate().unwrap();
        let cipher = cipher_with_passkeys(
            &user_key,
            &[
                passkey_json(&user_key, Some("id-a"), "a.example.com", "1", "a"),
                passkey_json(&user_key, Some("id-b"), "b.example.com", "2", "b"),
            ],
        );
        let before = original_passkeys(&cipher);
        let after = update_passkeys(&cipher, &user_key, |creds| creds.reverse());
        assert_eq!(after[0], before[1]);
        assert_eq!(after[1], before[0]);
    }

    #[test]
    fn editing_the_only_passkey_without_credential_id_keeps_its_unknown_fields() {
        let user_key = UserKey::generate().unwrap();
        let cipher = cipher_with_passkeys(
            &user_key,
            &[passkey_json(&user_key, None, "a.example.com", "1", "a")],
        );
        let before = original_passkeys(&cipher);
        let after = update_passkeys(&cipher, &user_key, |creds| {
            creds[0].counter = Some("9".to_owned());
        });
        assert_eq!(after.len(), 1);
        assert_eq!(
            after[0]["futurePasskeyMeta"],
            before[0]["futurePasskeyMeta"]
        );
        assert_ne!(after[0]["counter"], before[0]["counter"]);
    }

    #[test]
    fn editing_two_passkeys_without_credential_id_keeps_each_ones_unknown_fields() {
        let user_key = UserKey::generate().unwrap();
        let cipher = cipher_with_passkeys(
            &user_key,
            &[
                passkey_json(&user_key, None, "a.example.com", "1", "a"),
                passkey_json(&user_key, None, "b.example.com", "2", "b"),
            ],
        );
        let after = update_passkeys(&cipher, &user_key, |creds| {
            creds[0].counter = Some("7".to_owned());
            creds[1].counter = Some("8".to_owned());
        });
        assert_eq!(after[0]["futurePasskeyMeta"], json!({ "tag": "a" }));
        assert_eq!(after[1]["futurePasskeyMeta"], json!({ "tag": "b" }));
    }

    #[test]
    fn removing_one_passkey_without_id_while_editing_the_other_is_rejected() {
        let user_key = UserKey::generate().unwrap();
        let cipher = cipher_with_passkeys(
            &user_key,
            &[
                passkey_json(&user_key, None, "a.example.com", "1", "a"),
                passkey_json(&user_key, None, "b.example.com", "2", "b"),
            ],
        );
        let mut item = decrypt_cipher(&cipher, &user_key).unwrap();
        let login = item.login.as_mut().unwrap();
        login.fido2_credentials.remove(0);
        login.fido2_credentials[0].counter = Some("9".to_owned());
        let result = encrypt_update_item_at(&cipher, &item, &user_key, "2026-02-02T02:40:00Z");
        assert!(matches!(result, Err(CoreError::InvalidInput(_))));
    }
}
