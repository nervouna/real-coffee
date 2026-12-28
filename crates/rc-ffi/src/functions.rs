use crate::error::FfiError;
use crate::types::{
    FfiAssertPasskeyRequest, FfiAssertPasskeyResult, FfiCipherType, FfiCreatePasskeyRequest,
    FfiCreatePasskeyResult, FfiDotenvAnalysis, FfiFieldType, FfiFrecencyEntry, FfiItemChange,
    FfiPassphraseOptions, FfiPasswordAssessment, FfiPasswordOptions, FfiSearchHit,
    FfiSearchOptions, FfiSshKeyMaterial, FfiTotpCode, FfiUriMatchMode, FfiVaultFido2Credential,
    FfiVaultField, FfiVaultItem, FfiVaultLogin, FfiVaultPasskeyEntry, FfiWatchtowerReport,
    NewFfiVaultItem,
};
use rc_core::generator::{PassphraseOptions, PasswordOptions};
use rc_core::model::{
    API_CREDENTIAL_EXPIRES_NAME, API_CREDENTIAL_MARKER_NAME, API_CREDENTIAL_MARKER_VALUE,
    CredentialDate, NewVaultItem, VaultFido2Credential, VaultField, VaultFolder, VaultItem,
    VaultLogin,
};
use rc_core::passkey::{AssertPasskeyRequest, CreatePasskeyRequest};
use rc_core::search::{FrecencyEntry, SearchQuery};
use rc_core::secret::SecretString;
use rc_core::uri::UriMatchMode;
use std::collections::{BTreeMap, HashMap};
use std::time::{SystemTime, UNIX_EPOCH};

fn current_unix_secs() -> Option<i64> {
    let secs = SystemTime::now().duration_since(UNIX_EPOCH).ok()?.as_secs();
    i64::try_from(secs).ok()
}

#[uniffi::export]
#[must_use]
pub fn core_version() -> String {
    rc_core::version().to_owned()
}

fn can_compare_contents(item: &FfiVaultItem) -> bool {
    let has_payload = match item.cipher_type {
        FfiCipherType::Login => item.login.is_some(),
        FfiCipherType::SecureNote => item.secure_note.is_some(),
        FfiCipherType::Card => item.card.is_some(),
        FfiCipherType::Identity => item.identity.is_some(),
        FfiCipherType::SshKey | FfiCipherType::Other { .. } => false,
    };
    has_payload
        && matches!(item.reprompt, None | Some(0 | 1))
        && item.ssh_key.is_none()
        && item
            .secure_note
            .as_ref()
            .is_none_or(|note| note.note_type == 0)
        && item.fields.iter().all(|field| {
            matches!(
                field.field_type,
                FfiFieldType::Text
                    | FfiFieldType::Hidden
                    | FfiFieldType::Boolean
                    | FfiFieldType::Linked
            )
        })
}

#[uniffi::export]
#[must_use]
pub fn classify_item_change(
    previous: FfiVaultItem,
    current: FfiVaultItem,
    authoritative: bool,
) -> FfiItemChange {
    if previous == current {
        if authoritative && !can_compare_contents(&current) {
            return FfiItemChange::Content;
        }
        return FfiItemChange::Unchanged;
    }
    if current.reprompt != Some(1)
        || !can_compare_contents(&current)
        || (previous.favorite == current.favorite && previous.folder_id == current.folder_id)
    {
        return FfiItemChange::Content;
    }
    let mut before = previous;
    let mut after = current;
    before.favorite = after.favorite;
    before.folder_id = None;
    after.folder_id = None;
    before.revision_date = None;
    after.revision_date = None;
    if before == after {
        FfiItemChange::MetadataOnly
    } else {
        FfiItemChange::Content
    }
}

#[uniffi::export]
pub fn generate_password(options: FfiPasswordOptions) -> Result<String, FfiError> {
    let core_opts = PasswordOptions::try_from(options)?;
    let secret = rc_core::generator::generate_password(&core_opts)?;
    Ok(secret.expose_secret().to_owned())
}

#[uniffi::export]
pub fn generate_passphrase(options: FfiPassphraseOptions) -> Result<String, FfiError> {
    let core_opts = PassphraseOptions::try_from(options)?;
    let secret = rc_core::generator::generate_passphrase(&core_opts)?;
    Ok(secret.expose_secret().to_owned())
}

#[uniffi::export]
pub fn generate_ssh_key() -> Result<FfiSshKeyMaterial, FfiError> {
    let material = rc_core::crypto::ssh::generate_ed25519()?;
    Ok(FfiSshKeyMaterial::from(material))
}

#[uniffi::export]
pub fn import_ssh_key(private_key: String) -> Result<FfiSshKeyMaterial, FfiError> {
    let private_key = SecretString::from(private_key);
    let material = rc_core::crypto::ssh::import_openssh(private_key.expose_secret())?;
    Ok(FfiSshKeyMaterial::from(material))
}

#[uniffi::export]
pub fn generate_totp(raw_secret: String, timestamp_secs: u64) -> Result<FfiTotpCode, FfiError> {
    let secret = SecretString::from(raw_secret);
    let code = rc_core::totp::generate_totp(&secret, timestamp_secs)?;
    Ok(FfiTotpCode::from(code))
}

#[uniffi::export]
pub fn generate_totp_now(raw_secret: String) -> Result<FfiTotpCode, FfiError> {
    let secret = SecretString::from(raw_secret);
    let code = rc_core::totp::generate_totp_now(&secret)?;
    Ok(FfiTotpCode::from(code))
}

#[uniffi::export]
#[must_use]
pub fn search_items(
    items: Vec<FfiVaultItem>,
    query: String,
    context_uri: Option<String>,
    frecency: HashMap<String, FfiFrecencyEntry>,
) -> Vec<FfiSearchHit> {
    search_items_with_options(
        items,
        FfiSearchOptions {
            query,
            context_uri,
            folders: Vec::new(),
            frecency,
            now_unix_secs: current_unix_secs(),
            default_uri_match_mode: FfiUriMatchMode::BaseDomain,
            include_deleted: false,
        },
    )
}

#[uniffi::export]
#[must_use]
pub fn search_items_with_options(
    items: Vec<FfiVaultItem>,
    options: FfiSearchOptions,
) -> Vec<FfiSearchHit> {
    let core_items: Vec<VaultItem> = items.into_iter().map(VaultItem::from).collect();
    let core_folders: Vec<VaultFolder> =
        options.folders.into_iter().map(VaultFolder::from).collect();
    let core_frecency: BTreeMap<String, FrecencyEntry> = options
        .frecency
        .into_iter()
        .map(|(k, v)| (k, FrecencyEntry::from(v)))
        .collect();
    let frecency_ref = (!core_frecency.is_empty()).then_some(&core_frecency);

    let request = SearchQuery {
        query: &options.query,
        context_url: options.context_uri.as_deref(),
        folders: &core_folders,
        frecency: frecency_ref,
        now_unix_secs: options.now_unix_secs.or_else(current_unix_secs),
        default_uri_match_mode: UriMatchMode::from(options.default_uri_match_mode),
        include_deleted: options.include_deleted,
    };

    rc_core::search::search_items(&core_items, &request)
        .into_iter()
        .map(FfiSearchHit::from)
        .collect()
}

#[uniffi::export]
#[must_use]
pub fn matching_items(items: Vec<FfiVaultItem>, target_uri: String) -> Vec<FfiVaultItem> {
    matching_items_with_mode(items, target_uri, FfiUriMatchMode::BaseDomain)
}

#[uniffi::export]
#[must_use]
pub fn matching_items_with_mode(
    items: Vec<FfiVaultItem>,
    target_uri: String,
    default_mode: FfiUriMatchMode,
) -> Vec<FfiVaultItem> {
    let core_items: Vec<VaultItem> = items.into_iter().map(VaultItem::from).collect();
    rc_core::uri::matching_items(&core_items, &target_uri, UriMatchMode::from(default_mode))
        .into_iter()
        .map(FfiVaultItem::from)
        .collect()
}

#[uniffi::export]
#[must_use]
pub fn uris_match(stored_uri: String, target_uri: String, mode: FfiUriMatchMode) -> bool {
    rc_core::uri::uris_match(&stored_uri, &target_uri, UriMatchMode::from(mode))
}

#[uniffi::export]
#[must_use]
pub fn assess_password(password: String) -> FfiPasswordAssessment {
    let secret = SecretString::from(password);
    FfiPasswordAssessment::from(&rc_core::watchtower::assess_password(&secret))
}

#[uniffi::export]
#[must_use]
pub fn analyze_vault(items: Vec<FfiVaultItem>) -> FfiWatchtowerReport {
    let core_items: Vec<VaultItem> = items.into_iter().map(VaultItem::from).collect();
    FfiWatchtowerReport::from(&rc_core::watchtower::analyze_vault(&core_items))
}

#[uniffi::export]
#[must_use]
pub fn api_credential_marker_name() -> String {
    API_CREDENTIAL_MARKER_NAME.to_owned()
}

#[uniffi::export]
#[must_use]
pub fn api_credential_marker_value() -> String {
    API_CREDENTIAL_MARKER_VALUE.to_owned()
}

#[uniffi::export]
#[must_use]
pub fn api_credential_expires_name() -> String {
    API_CREDENTIAL_EXPIRES_NAME.to_owned()
}

#[uniffi::export]
pub fn new_api_credential_item(
    name: String,
    login: FfiVaultLogin,
    expiry: Option<String>,
    extra_fields: Vec<FfiVaultField>,
) -> Result<NewFfiVaultItem, FfiError> {
    let expiry = expiry
        .map(|value| {
            CredentialDate::parse(&value).ok_or_else(|| FfiError::InvalidInput {
                message: "expiry must be a YYYY-MM-DD date".to_owned(),
            })
        })
        .transpose()?;
    let item = NewVaultItem::api_credential(
        name,
        VaultLogin::from(login),
        expiry,
        extra_fields.into_iter().map(VaultField::from).collect(),
    );
    Ok(NewFfiVaultItem::from(&item))
}

#[uniffi::export]
pub fn find_matching_passkeys(
    items: Vec<FfiVaultItem>,
    rp_id: String,
    allow_credential_ids: Vec<Vec<u8>>,
) -> Result<Vec<FfiVaultPasskeyEntry>, FfiError> {
    let core_items: Vec<VaultItem> = items.into_iter().map(VaultItem::from).collect();
    let matches =
        rc_core::passkey::find_matching_passkeys(&core_items, &rp_id, &allow_credential_ids)?;
    Ok(matches
        .into_iter()
        .map(|matched| FfiVaultPasskeyEntry {
            item_id: matched.item.id.clone(),
            item_name: matched.item.name.clone(),
            username: matched.item.login.as_ref().and_then(|l| l.username.clone()),
            credential_index: u32::try_from(matched.credential_index).unwrap_or(u32::MAX),
            credential: FfiVaultFido2Credential::from(matched.credential),
            credential_id_raw: matched.credential_id_raw,
            credential_id_b64: matched.credential_id_b64,
        })
        .collect())
}

#[uniffi::export]
pub fn create_passkey_credential(
    request: FfiCreatePasskeyRequest,
) -> Result<FfiCreatePasskeyResult, FfiError> {
    let core_req = CreatePasskeyRequest::try_from(request)?;
    let created = rc_core::passkey::create_passkey(&core_req)?;
    Ok(FfiCreatePasskeyResult::from(&created))
}

#[uniffi::export]
pub fn assert_passkey_credential(
    credential: FfiVaultFido2Credential,
    request: FfiAssertPasskeyRequest,
) -> Result<FfiAssertPasskeyResult, FfiError> {
    let core_cred = VaultFido2Credential::from(credential);
    let core_req = AssertPasskeyRequest::try_from(request)?;
    let asserted = rc_core::passkey::assert_passkey(&core_cred, &core_req)?;
    Ok(FfiAssertPasskeyResult::from(&asserted))
}

#[uniffi::export]
pub fn verify_passkey_signature(
    public_key_cose: Vec<u8>,
    authenticator_data: Vec<u8>,
    client_data_json: Vec<u8>,
    signature: Vec<u8>,
) -> Result<(), FfiError> {
    rc_core::passkey::cose::verify_cose_assertion_signature(
        &public_key_cose,
        &authenticator_data,
        &client_data_json,
        &signature,
    )
    .map_err(FfiError::from)
}

#[uniffi::export]
#[must_use]
pub fn analyze_dotenv(source: String) -> FfiDotenvAnalysis {
    let source = SecretString::from(source);
    rc_core::dotenv::analyze(source.expose_secret()).into()
}
