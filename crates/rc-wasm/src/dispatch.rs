use crate::types::{
    WasmApiKeyNote, WasmFrecencyEntry, WasmKdfInput, WasmNewApiKeyNote, WasmNewVaultItem,
    WasmPassphraseOptions, WasmPasswordOptions, WasmSearchHit, WasmTotpCode, WasmUriMatchMode,
    WasmVaultFolder, WasmVaultItem, WasmVaultProfile, WasmWatchtowerReport,
};
use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use rc_core::api_key::{NewApiKeyNote, build_api_key_item, extract_api_key_note, is_api_key_note};
use rc_core::crypto::{
    EncString, KdfConfig, SymmetricKey, UserKey, derive_master_key, derive_master_password_hash,
    normalize_email, stretch_master_key,
};
use rc_core::error::CoreError;
use rc_core::generator::{
    PassphraseOptions, PasswordOptions, generate_passphrase, generate_password,
};
use rc_core::model::{Cipher, CipherRequest, NewVaultItem, SyncResponse, VaultFolder, VaultItem};
use rc_core::search::{FrecencyEntry, SearchQuery, search_items};
use rc_core::secret::SecretString;
use rc_core::totp::generate_totp;
use rc_core::uri::{UriMatchMode, matching_items};
use rc_core::vault::codec::{
    build_user_key_verifier, decrypt_cipher, decrypt_folder, encrypt_new_item,
    encrypt_update_item_at, profile_to_domain, verify_user_key_against_verifier,
};
use rc_core::vault::now_utc_iso8601_at;
use rc_core::watchtower::analyze_vault;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;
use std::fmt;
use zeroize::Zeroizing;

#[derive(Serialize)]
struct SuccessEnvelope<T: Serialize> {
    ok: bool,
    result: T,
}

#[derive(Serialize)]
struct ErrorBody<'a> {
    code: &'a str,
    message: &'a str,
}

#[derive(Serialize)]
struct ErrorEnvelope<'a> {
    ok: bool,
    error: ErrorBody<'a>,
}

#[derive(Deserialize)]
struct RpcRequest {
    method: String,
    #[serde(default)]
    params: Value,
}

#[derive(Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct DeriveLoginProofParams {
    email: String,
    master_password: String,
    kdf: WasmKdfInput,
}

impl fmt::Debug for DeriveLoginProofParams {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("DeriveLoginProofParams")
            .field("email", &self.email)
            .field("master_password", &"[REDACTED]")
            .field("kdf", &self.kdf)
            .finish()
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct DeriveLoginProofResult {
    master_password_hash: String,
    stretched_key: String,
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct VaultState {
    user_key: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    verifier: Option<String>,
}

impl fmt::Debug for VaultState {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("VaultState")
            .field("user_key", &"[REDACTED]")
            .field("verifier", &self.verifier)
            .finish()
    }
}

#[derive(Clone, Deserialize)]
#[serde(untagged)]
enum VaultStateInput {
    Object(VaultState),
    Json(String),
}

#[derive(Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct UnlockWithKeysParams {
    #[serde(default)]
    stretched_key: Option<String>,
    #[serde(default)]
    protected_key: Option<String>,
    #[serde(default)]
    user_key: Option<String>,
    #[serde(default)]
    verifier: Option<String>,
    #[serde(default)]
    wrapping_key: Option<String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct UnlockWithKeysResult {
    user_key: String,
    verifier: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    wrapped_user_key: Option<String>,
    state: VaultState,
}

#[derive(Deserialize)]
#[serde(untagged)]
enum SyncPayloadInput {
    RawString(String),
    Parsed(Box<SyncResponse>),
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DecryptSyncPayloadParams {
    #[serde(default)]
    user_key: Option<String>,
    #[serde(default)]
    state: Option<VaultStateInput>,
    #[serde(alias = "payload", alias = "syncPayload")]
    sync: SyncPayloadInput,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct DecryptSyncPayloadResult {
    items: Vec<WasmVaultItem>,
    folders: Vec<WasmVaultFolder>,
    profile: Option<WasmVaultProfile>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct EncryptNewItemParams {
    #[serde(default)]
    user_key: Option<String>,
    #[serde(default)]
    state: Option<VaultStateInput>,
    item: WasmNewVaultItem,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct EncryptUpdateItemParams {
    #[serde(default)]
    user_key: Option<String>,
    #[serde(default)]
    state: Option<VaultStateInput>,
    #[serde(alias = "existing")]
    existing_cipher: Box<Cipher>,
    item: WasmVaultItem,
    #[serde(default)]
    now_iso8601: Option<String>,
    #[serde(default)]
    now_unix_secs: Option<u64>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct CipherRequestResult {
    cipher_request: CipherRequest,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MatchingItemsParams {
    target_uri: String,
    items: Vec<WasmVaultItem>,
    #[serde(default, alias = "defaultMatchMode")]
    default_uri_match_mode: WasmUriMatchMode,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct ItemsResult {
    items: Vec<WasmVaultItem>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SearchItemsParams {
    items: Vec<WasmVaultItem>,
    #[serde(default)]
    query: String,
    #[serde(default, alias = "contextUrl")]
    context_uri: Option<String>,
    #[serde(default)]
    folders: Vec<WasmVaultFolder>,
    #[serde(default)]
    frecency: BTreeMap<String, WasmFrecencyEntry>,
    #[serde(default)]
    now_unix_secs: Option<i64>,
    #[serde(default)]
    default_uri_match_mode: WasmUriMatchMode,
    #[serde(default)]
    include_deleted: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct SearchItemsResult {
    hits: Vec<WasmSearchHit>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct GenerateTotpParams {
    raw_secret: String,
    timestamp_secs: u64,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct GeneratePasswordResult {
    password: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct GeneratePassphraseResult {
    passphrase: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ItemParam {
    item: WasmVaultItem,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct IsApiKeyNoteResult {
    is_api_key_note: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct ExtractApiKeyNoteResult {
    api_key_note: Option<WasmApiKeyNote>,
}

#[derive(Deserialize)]
#[serde(untagged)]
enum BuildApiKeyInput {
    Wrapped { spec: WasmNewApiKeyNote },
    Direct(WasmNewApiKeyNote),
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct BuildApiKeyItemResult {
    item: WasmNewVaultItem,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AnalyzeVaultParams {
    items: Vec<WasmVaultItem>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct AnalyzeVaultResult {
    report: WasmWatchtowerReport,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct VersionResult<'a> {
    version: &'a str,
}

#[must_use]
pub fn error_json(code: &str, message: &str) -> String {
    let envelope = ErrorEnvelope {
        ok: false,
        error: ErrorBody { code, message },
    };
    serde_json::to_string(&envelope).unwrap_or_else(|_| {
        r#"{"ok":false,"error":{"code":"serialization","message":"error serialization failed"}}"#
            .to_owned()
    })
}

fn success_json<T: Serialize>(result: &T) -> String {
    let envelope = SuccessEnvelope { ok: true, result };
    serde_json::to_string(&envelope)
        .unwrap_or_else(|_| error_json("serialization", "response serialization failed"))
}

const fn map_core_error_code(err: &CoreError) -> &'static str {
    match err {
        CoreError::InvalidInput(_) => "invalid_input",
        CoreError::Crypto(_) => "crypto",
        CoreError::Network(_) => "network",
        CoreError::Auth(_) => "auth",
        CoreError::Api { .. } => "api",
        CoreError::Storage(_) => "storage",
        CoreError::Serialization(_) => "serialization",
        CoreError::VaultLocked => "vault_locked",
        CoreError::SignedOut => "signed_out",
        CoreError::Conflict(_) => "conflict",
        CoreError::NotFound(_) => "not_found",
    }
}

fn map_core_error(err: &CoreError) -> String {
    error_json(map_core_error_code(err), &err.to_string())
}

fn decode_base64_secret(encoded: &str, field: &str) -> Result<Zeroizing<Vec<u8>>, CoreError> {
    let trimmed = encoded.trim();
    if trimmed.is_empty() {
        return Err(CoreError::InvalidInput(format!("{field} cannot be empty")));
    }
    STANDARD
        .decode(trimmed)
        .map(Zeroizing::new)
        .map_err(|_| CoreError::InvalidInput(format!("invalid base64 in {field}")))
}

fn parse_symmetric_key(encoded: &str, field: &str) -> Result<SymmetricKey, CoreError> {
    let bytes = decode_base64_secret(encoded, field)?;
    SymmetricKey::try_from_slice(&bytes)
}

fn parse_user_key(encoded: &str, field: &str) -> Result<UserKey, CoreError> {
    let bytes = decode_base64_secret(encoded, field)?;
    UserKey::try_from_slice(&bytes)
}

fn resolve_user_key(
    user_key: Option<&str>,
    state: Option<VaultStateInput>,
) -> Result<UserKey, CoreError> {
    if let Some(encoded) = user_key {
        return parse_user_key(encoded, "userKey");
    }
    let Some(state_input) = state else {
        return Err(CoreError::InvalidInput(
            "userKey or state is required".to_owned(),
        ));
    };
    let parsed_state = match state_input {
        VaultStateInput::Object(obj) => obj,
        VaultStateInput::Json(raw) => serde_json::from_str::<VaultState>(&raw)
            .map_err(|_| CoreError::InvalidInput("invalid state payload".to_owned()))?,
    };
    let key = parse_user_key(&parsed_state.user_key, "state.userKey")?;
    if let Some(verifier) = parsed_state.verifier.as_deref() {
        verify_user_key_against_verifier(&key, verifier)?;
    }
    Ok(key)
}

fn parse_params<T: for<'de> Deserialize<'de>>(params: Value, method: &str) -> Result<T, CoreError> {
    let normalized = if params.is_null() {
        Value::Object(serde_json::Map::new())
    } else {
        params
    };
    serde_json::from_value(normalized)
        .map_err(|_| CoreError::InvalidInput(format!("invalid parameters for {method}")))
}

fn handle_derive_login_proof(params: Value) -> Result<DeriveLoginProofResult, CoreError> {
    let req: DeriveLoginProofParams = parse_params(params, "deriveLoginProof")?;
    let email = normalize_email(&req.email);
    if email.is_empty() {
        return Err(CoreError::InvalidInput("email cannot be empty".to_owned()));
    }
    let password = SecretString::from(req.master_password);
    if password.is_empty() {
        return Err(CoreError::InvalidInput(
            "masterPassword cannot be empty".to_owned(),
        ));
    }
    let kdf = KdfConfig::try_from(req.kdf)?;
    let master_key = derive_master_key(&password, &email, kdf)?;
    let password_hash = derive_master_password_hash(&master_key, &password);
    let stretched = stretch_master_key(&master_key)?;
    Ok(DeriveLoginProofResult {
        master_password_hash: password_hash.expose_secret().to_owned(),
        stretched_key: STANDARD.encode(stretched.as_bytes()),
    })
}

fn handle_unlock_with_keys(params: Value) -> Result<UnlockWithKeysResult, CoreError> {
    let req: UnlockWithKeysParams = parse_params(params, "unlockWithKeys")?;
    let user_key = match (
        req.stretched_key.as_deref(),
        req.protected_key.as_deref(),
        req.user_key.as_deref(),
    ) {
        (Some(stretched_b64), Some(protected), _) => {
            let stretched = parse_symmetric_key(stretched_b64, "stretchedKey")?;
            let enc = EncString::parse(protected)
                .map_err(|_| CoreError::Auth("invalid protectedKey format".to_owned()))?;
            UserKey::decrypt(&enc, &stretched).map_err(|_| {
                CoreError::Auth("invalid master password or protected key".to_owned())
            })?
        }
        (None, None, Some(user_key_b64)) => parse_user_key(user_key_b64, "userKey")?,
        _ => {
            return Err(CoreError::InvalidInput(
                "unlockWithKeys requires stretchedKey + protectedKey or userKey".to_owned(),
            ));
        }
    };

    let verifier = match req.verifier {
        Some(existing) => {
            verify_user_key_against_verifier(&user_key, &existing)?;
            existing
        }
        None => build_user_key_verifier(&user_key)?,
    };

    let wrapped_user_key = req
        .wrapping_key
        .as_deref()
        .map(|raw| {
            let wrapping = parse_symmetric_key(raw, "wrappingKey")?;
            user_key.encrypt(&wrapping).map(|enc| enc.to_string())
        })
        .transpose()?;

    let user_key_b64 = STANDARD.encode(user_key.as_bytes());
    let state = VaultState {
        user_key: user_key_b64.clone(),
        verifier: Some(verifier.clone()),
    };

    Ok(UnlockWithKeysResult {
        user_key: user_key_b64,
        verifier,
        wrapped_user_key,
        state,
    })
}

fn handle_decrypt_sync_payload(params: Value) -> Result<DecryptSyncPayloadResult, CoreError> {
    let req: DecryptSyncPayloadParams = parse_params(params, "decryptSyncPayload")?;
    let user_key = resolve_user_key(req.user_key.as_deref(), req.state)?;
    let sync = match req.sync {
        SyncPayloadInput::Parsed(parsed) => *parsed,
        SyncPayloadInput::RawString(raw) => serde_json::from_str::<SyncResponse>(&raw)
            .map_err(|_| CoreError::Serialization("invalid sync payload JSON".to_owned()))?,
    };

    let mut items = Vec::with_capacity(sync.ciphers.len());
    for cipher in &sync.ciphers {
        let decrypted = decrypt_cipher(cipher, &user_key)?;
        items.push(WasmVaultItem::from(&decrypted));
    }

    let mut folders = Vec::with_capacity(sync.folders.len());
    for folder in &sync.folders {
        let decrypted = decrypt_folder(folder, &user_key)?;
        folders.push(WasmVaultFolder::from(&decrypted));
    }

    let profile = sync
        .profile
        .as_ref()
        .map(profile_to_domain)
        .transpose()?
        .as_ref()
        .map(WasmVaultProfile::from);

    Ok(DecryptSyncPayloadResult {
        items,
        folders,
        profile,
    })
}

fn handle_encrypt_new_item(params: Value) -> Result<CipherRequestResult, CoreError> {
    let req: EncryptNewItemParams = parse_params(params, "encryptNewItem")?;
    let user_key = resolve_user_key(req.user_key.as_deref(), req.state)?;
    let core_item = NewVaultItem::from(req.item);
    let cipher_request = encrypt_new_item(&core_item, &user_key)?;
    Ok(CipherRequestResult { cipher_request })
}

fn handle_encrypt_update_item(params: Value) -> Result<CipherRequestResult, CoreError> {
    let req: EncryptUpdateItemParams = parse_params(params, "encryptUpdateItem")?;
    let user_key = resolve_user_key(req.user_key.as_deref(), req.state)?;
    let now_iso8601 = match (req.now_iso8601, req.now_unix_secs) {
        (Some(ts), _) => ts,
        (None, Some(secs)) => now_utc_iso8601_at(secs),
        (None, None) => {
            return Err(CoreError::InvalidInput(
                "nowIso8601 or nowUnixSecs is required".to_owned(),
            ));
        }
    };
    let core_item = VaultItem::from(req.item);
    let cipher_request =
        encrypt_update_item_at(&req.existing_cipher, &core_item, &user_key, &now_iso8601)?;
    Ok(CipherRequestResult { cipher_request })
}

fn handle_matching_items(params: Value) -> Result<ItemsResult, CoreError> {
    let req: MatchingItemsParams = parse_params(params, "matchingItems")?;
    let core_items: Vec<VaultItem> = req.items.into_iter().map(VaultItem::from).collect();
    let mode = UriMatchMode::from(req.default_uri_match_mode);
    let items = matching_items(&core_items, &req.target_uri, mode)
        .into_iter()
        .map(WasmVaultItem::from)
        .collect();
    Ok(ItemsResult { items })
}

fn handle_search_items(params: Value) -> Result<SearchItemsResult, CoreError> {
    let req: SearchItemsParams = parse_params(params, "searchItems")?;
    let core_items: Vec<VaultItem> = req.items.into_iter().map(VaultItem::from).collect();
    let core_folders: Vec<VaultFolder> = req.folders.into_iter().map(VaultFolder::from).collect();
    let core_frecency: BTreeMap<String, FrecencyEntry> = req
        .frecency
        .into_iter()
        .map(|(k, v)| (k, FrecencyEntry::from(v)))
        .collect();
    let frecency_ref = (!core_frecency.is_empty()).then_some(&core_frecency);
    let query = SearchQuery {
        query: &req.query,
        context_url: req.context_uri.as_deref(),
        folders: &core_folders,
        frecency: frecency_ref,
        now_unix_secs: req.now_unix_secs,
        default_uri_match_mode: UriMatchMode::from(req.default_uri_match_mode),
        include_deleted: req.include_deleted,
    };
    let hits = search_items(&core_items, &query)
        .into_iter()
        .map(WasmSearchHit::from)
        .collect();
    Ok(SearchItemsResult { hits })
}

fn handle_generate_totp(params: Value) -> Result<WasmTotpCode, CoreError> {
    let req: GenerateTotpParams = parse_params(params, "generateTotp")?;
    let secret = SecretString::from(req.raw_secret);
    let code = generate_totp(&secret, req.timestamp_secs)?;
    Ok(WasmTotpCode::from(code))
}

fn handle_generate_password(params: Value) -> Result<GeneratePasswordResult, CoreError> {
    let req: WasmPasswordOptions = parse_params(params, "generatePassword")?;
    let secret = generate_password(&PasswordOptions::from(req))?;
    Ok(GeneratePasswordResult {
        password: secret.expose_secret().to_owned(),
    })
}

fn handle_generate_passphrase(params: Value) -> Result<GeneratePassphraseResult, CoreError> {
    let req: WasmPassphraseOptions = parse_params(params, "generatePassphrase")?;
    let secret = generate_passphrase(&PassphraseOptions::from(req))?;
    Ok(GeneratePassphraseResult {
        passphrase: secret.expose_secret().to_owned(),
    })
}

fn handle_is_api_key_note(params: Value) -> Result<IsApiKeyNoteResult, CoreError> {
    let req: ItemParam = parse_params(params, "isApiKeyNote")?;
    let core_item = VaultItem::from(req.item);
    Ok(IsApiKeyNoteResult {
        is_api_key_note: is_api_key_note(&core_item),
    })
}

fn handle_extract_api_key_note(params: Value) -> Result<ExtractApiKeyNoteResult, CoreError> {
    let req: ItemParam = parse_params(params, "extractApiKeyNote")?;
    let core_item = VaultItem::from(req.item);
    let note = extract_api_key_note(&core_item)
        .as_ref()
        .map(WasmApiKeyNote::from);
    Ok(ExtractApiKeyNoteResult { api_key_note: note })
}

fn handle_build_api_key_item(params: Value) -> Result<BuildApiKeyItemResult, CoreError> {
    let input: BuildApiKeyInput = parse_params(params, "buildApiKeyItem")?;
    let spec = match input {
        BuildApiKeyInput::Wrapped { spec } | BuildApiKeyInput::Direct(spec) => spec,
    };
    let built = build_api_key_item(NewApiKeyNote::from(spec))?;
    Ok(BuildApiKeyItemResult {
        item: WasmNewVaultItem::from(&built),
    })
}

fn handle_analyze_vault(params: Value) -> Result<AnalyzeVaultResult, CoreError> {
    let req: AnalyzeVaultParams = parse_params(params, "analyzeVault")?;
    let core_items: Vec<VaultItem> = req.items.into_iter().map(VaultItem::from).collect();
    let report = analyze_vault(&core_items);
    Ok(AnalyzeVaultResult {
        report: WasmWatchtowerReport::from(&report),
    })
}

fn dispatch_inner(request_json: &str) -> Result<String, CoreError> {
    let parsed: RpcRequest = serde_json::from_str(request_json)
        .map_err(|_| CoreError::InvalidInput("invalid JSON request payload".to_owned()))?;
    match parsed.method.as_str() {
        "version" => Ok(success_json(&VersionResult {
            version: rc_core::version(),
        })),
        "deriveLoginProof" => Ok(success_json(&handle_derive_login_proof(parsed.params)?)),
        "unlockWithKeys" => Ok(success_json(&handle_unlock_with_keys(parsed.params)?)),
        "decryptSyncPayload" => Ok(success_json(&handle_decrypt_sync_payload(parsed.params)?)),
        "encryptNewItem" => Ok(success_json(&handle_encrypt_new_item(parsed.params)?)),
        "encryptUpdateItem" => Ok(success_json(&handle_encrypt_update_item(parsed.params)?)),
        "matchingItems" => Ok(success_json(&handle_matching_items(parsed.params)?)),
        "searchItems" => Ok(success_json(&handle_search_items(parsed.params)?)),
        "generateTotp" => Ok(success_json(&handle_generate_totp(parsed.params)?)),
        "generatePassword" => Ok(success_json(&handle_generate_password(parsed.params)?)),
        "generatePassphrase" => Ok(success_json(&handle_generate_passphrase(parsed.params)?)),
        "isApiKeyNote" => Ok(success_json(&handle_is_api_key_note(parsed.params)?)),
        "extractApiKeyNote" => Ok(success_json(&handle_extract_api_key_note(parsed.params)?)),
        "buildApiKeyItem" => Ok(success_json(&handle_build_api_key_item(parsed.params)?)),
        "analyzeVault" => Ok(success_json(&handle_analyze_vault(parsed.params)?)),
        _ => Err(CoreError::InvalidInput("unsupported RPC method".to_owned())),
    }
}

#[must_use]
pub fn dispatch_json(request_json: &str) -> String {
    match dispatch_inner(request_json) {
        Ok(json) => json,
        Err(err) => map_core_error(&err),
    }
}
