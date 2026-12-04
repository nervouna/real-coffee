use crate::error::FfiError;
use crate::types::{
    FfiApiKeyNote, FfiFrecencyEntry, FfiPassphraseOptions, FfiPasswordAssessment,
    FfiPasswordOptions, FfiSearchHit, FfiSearchOptions, FfiTotpCode, FfiUriMatchMode, FfiVaultItem,
    FfiWatchtowerReport, NewFfiApiKeyNote, NewFfiVaultItem,
};
use rc_core::api_key::NewApiKeyNote;
use rc_core::generator::{PassphraseOptions, PasswordOptions};
use rc_core::model::{VaultFolder, VaultItem};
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
pub fn is_api_key_note(item: FfiVaultItem) -> bool {
    let core_item = VaultItem::from(item);
    rc_core::api_key::is_api_key_note(&core_item)
}

#[uniffi::export]
#[must_use]
pub fn extract_api_key_note(item: FfiVaultItem) -> Option<FfiApiKeyNote> {
    let core_item = VaultItem::from(item);
    rc_core::api_key::extract_api_key_note(&core_item)
        .as_ref()
        .map(FfiApiKeyNote::from)
}

#[uniffi::export]
pub fn build_api_key_item(spec: NewFfiApiKeyNote) -> Result<NewFfiVaultItem, FfiError> {
    let core_spec = NewApiKeyNote::from(spec);
    let built = rc_core::api_key::build_api_key_item(core_spec)?;
    Ok(NewFfiVaultItem::from(&built))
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
