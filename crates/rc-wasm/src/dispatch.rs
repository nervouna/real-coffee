use crate::types::{
    WasmApiKeyNote, WasmFrecencyEntry, WasmKdfInput, WasmNewApiKeyNote, WasmNewVaultItem,
    WasmPassphraseOptions, WasmPasswordOptions, WasmSearchHit, WasmTotpCode, WasmUriMatchMode,
    WasmVaultFido2Credential, WasmVaultFolder, WasmVaultItem, WasmVaultPasskeyEntry,
    WasmVaultProfile, WasmWatchtowerReport,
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
use rc_core::model::{
    Cipher, CipherRequest, NewVaultItem, SyncResponse, VaultFido2Credential, VaultFolder, VaultItem,
};
use rc_core::passkey::cose::verify_cose_assertion_signature;
use rc_core::passkey::rp_id::normalize_rp_id;
use rc_core::passkey::{
    AssertPasskeyRequest, ClientDataInput, CreatePasskeyRequest, apply_asserted_passkey_to_item,
    assert_passkey, attach_passkey_to_item, build_login_item_for_passkey, create_passkey,
    decode_base64url, encode_base64url, find_matching_passkeys, parse_credential_id,
    select_passkey_in_items,
};
use rc_core::search::{FrecencyEntry, SearchQuery, search_items};
use rc_core::secret::{SecretBytes, SecretString};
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

#[derive(Clone)]
pub(crate) struct SecretJson(Zeroizing<String>);

impl SecretJson {
    pub(crate) fn from_bytes_base64(bytes: &[u8]) -> Self {
        let mut encoded = Zeroizing::new(String::with_capacity(bytes.len().div_ceil(3) * 4));
        STANDARD.encode_string(bytes, &mut encoded);
        Self(encoded)
    }

    fn from_secret(secret: &SecretString) -> Self {
        Self(Zeroizing::new(secret.expose_secret().to_owned()))
    }
}

impl std::ops::Deref for SecretJson {
    type Target = str;

    fn deref(&self) -> &str {
        self.0.as_str()
    }
}

impl fmt::Debug for SecretJson {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("[REDACTED]")
    }
}

impl Serialize for SecretJson {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(self.0.as_str())
    }
}

impl<'de> Deserialize<'de> for SecretJson {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        String::deserialize(deserializer).map(|value| Self(Zeroizing::new(value)))
    }
}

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
    master_password: SecretJson,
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
    master_password_hash: SecretJson,
    stretched_key: SecretJson,
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct VaultState {
    user_key: SecretJson,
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
    Json(SecretJson),
}

#[derive(Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct UnlockWithKeysParams {
    #[serde(default)]
    stretched_key: Option<SecretJson>,
    #[serde(default)]
    protected_key: Option<String>,
    #[serde(default)]
    user_key: Option<SecretJson>,
    #[serde(default)]
    verifier: Option<String>,
    #[serde(default)]
    wrapping_key: Option<SecretJson>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct UnlockWithKeysResult {
    user_key: SecretJson,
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
    user_key: Option<SecretJson>,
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
    user_key: Option<SecretJson>,
    #[serde(default)]
    state: Option<VaultStateInput>,
    item: WasmNewVaultItem,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct EncryptUpdateItemParams {
    #[serde(default)]
    user_key: Option<SecretJson>,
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
    raw_secret: SecretJson,
    timestamp_secs: u64,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct GeneratePasswordResult {
    password: SecretJson,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct GeneratePassphraseResult {
    passphrase: SecretJson,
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

const fn default_true() -> bool {
    true
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ListPasskeysForRpParams {
    items: Vec<WasmVaultItem>,
    rp_id: String,
    #[serde(default, alias = "allowCredentialIds")]
    allow_credentials: Vec<String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct ListPasskeysForRpResult {
    passkeys: Vec<WasmVaultPasskeyEntry>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CreatePasskeyParams {
    rp_id: String,
    #[serde(default)]
    rp_name: Option<String>,
    user_handle: String,
    user_name: String,
    #[serde(default)]
    user_display_name: Option<String>,
    #[serde(default)]
    challenge: Option<String>,
    #[serde(default)]
    origin: Option<String>,
    #[serde(default)]
    cross_origin: bool,
    #[serde(default)]
    client_data_json: Option<String>,
    #[serde(default)]
    client_data_hash: Option<String>,
    #[serde(default)]
    pub_key_cred_params: Vec<i64>,
    #[serde(default = "default_true")]
    discoverable: bool,
    #[serde(default = "default_true")]
    user_verified: bool,
    #[serde(default)]
    now_iso8601: Option<String>,
    #[serde(default)]
    now_unix_secs: Option<u64>,
    #[serde(default)]
    items: Vec<WasmVaultItem>,
    #[serde(default, alias = "excludeCredentialIds")]
    exclude_credentials: Vec<String>,
    #[serde(default)]
    item_name: Option<String>,
    #[serde(default)]
    target_item: Option<WasmVaultItem>,
    #[serde(default)]
    existing_cipher: Option<Box<Cipher>>,
    #[serde(default)]
    user_key: Option<SecretJson>,
    #[serde(default)]
    state: Option<VaultStateInput>,
}

impl fmt::Debug for CreatePasskeyParams {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("CreatePasskeyParams")
            .field("rp_id", &self.rp_id)
            .field("rp_name", &self.rp_name)
            .field("user_handle", &"[REDACTED]")
            .field("user_name", &self.user_name)
            .field("user_display_name", &self.user_display_name)
            .field("discoverable", &self.discoverable)
            .field("user_verified", &self.user_verified)
            .finish_non_exhaustive()
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct CreatePasskeyWasmResult {
    credential: WasmVaultFido2Credential,
    id: String,
    raw_id: String,
    client_data_json: String,
    authenticator_data: String,
    attestation_object: String,
    public_key_cose: String,
    public_key_spki: String,
    algorithm: i64,
    transports: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    new_item: Option<WasmNewVaultItem>,
    #[serde(skip_serializing_if = "Option::is_none")]
    updated_item: Option<WasmVaultItem>,
    #[serde(skip_serializing_if = "Option::is_none")]
    cipher_request: Option<CipherRequest>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AssertPasskeyParams {
    #[serde(default)]
    credential: Option<WasmVaultFido2Credential>,
    #[serde(default)]
    items: Option<Vec<WasmVaultItem>>,
    #[serde(default)]
    item_id: Option<String>,
    #[serde(default)]
    credential_id: Option<String>,
    rp_id: String,
    #[serde(default)]
    challenge: Option<String>,
    #[serde(default)]
    origin: Option<String>,
    #[serde(default)]
    cross_origin: bool,
    #[serde(default)]
    client_data_json: Option<String>,
    #[serde(default)]
    client_data_hash: Option<String>,
    #[serde(default = "default_true")]
    user_verified: bool,
    #[serde(default)]
    existing_cipher: Option<Box<Cipher>>,
    #[serde(default)]
    user_key: Option<SecretJson>,
    #[serde(default)]
    state: Option<VaultStateInput>,
    #[serde(default)]
    now_iso8601: Option<String>,
    #[serde(default)]
    now_unix_secs: Option<u64>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct AssertPasskeyWasmResult {
    credential: WasmVaultFido2Credential,
    counter_updated: bool,
    id: String,
    raw_id: String,
    vault_credential_id: String,
    client_data_json: String,
    authenticator_data: String,
    signature: String,
    user_handle: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    updated_item: Option<WasmVaultItem>,
    #[serde(skip_serializing_if = "Option::is_none")]
    cipher_request: Option<CipherRequest>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct VerifyPasskeySignatureParams {
    public_key_cose: String,
    authenticator_data: String,
    client_data_json: String,
    signature: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct VerifyPasskeySignatureResult {
    valid: bool,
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
        CoreError::Auth(_) | CoreError::InvalidMasterPassword => "auth",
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
    let password = SecretString::new(&*req.master_password);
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
        master_password_hash: SecretJson::from_secret(&password_hash),
        stretched_key: SecretJson::from_bytes_base64(stretched.as_bytes()),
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

    let user_key_b64 = SecretJson::from_bytes_base64(user_key.as_bytes());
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
    let secret = SecretString::new(&*req.raw_secret);
    let code = generate_totp(&secret, req.timestamp_secs)?;
    Ok(WasmTotpCode::from(code))
}

fn handle_generate_password(params: Value) -> Result<GeneratePasswordResult, CoreError> {
    let req: WasmPasswordOptions = parse_params(params, "generatePassword")?;
    let secret = generate_password(&PasswordOptions::from(req))?;
    Ok(GeneratePasswordResult {
        password: SecretJson::from_secret(&secret),
    })
}

fn handle_generate_passphrase(params: Value) -> Result<GeneratePassphraseResult, CoreError> {
    let req: WasmPassphraseOptions = parse_params(params, "generatePassphrase")?;
    let secret = generate_passphrase(&PassphraseOptions::from(req))?;
    Ok(GeneratePassphraseResult {
        passphrase: SecretJson::from_secret(&secret),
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

fn parse_wasm_client_data(
    client_data_json: Option<String>,
    client_data_hash: Option<&str>,
    challenge: Option<String>,
    origin: Option<String>,
    cross_origin: bool,
) -> Result<ClientDataInput, CoreError> {
    if client_data_hash.is_some() {
        return Err(CoreError::InvalidInput(
            "clientDataHash is not accepted; supply challenge and origin or clientDataJson"
                .to_owned(),
        ));
    }
    if let Some(json_b64) = client_data_json {
        return Ok(ClientDataInput::PrecomputedJson(decode_base64url(
            &json_b64,
        )?));
    }
    let challenge_b64 = challenge.ok_or_else(|| {
        CoreError::InvalidInput("challenge or clientDataJson is required".to_owned())
    })?;
    Ok(ClientDataInput::BuildFromChallenge {
        challenge: decode_base64url(&challenge_b64)?,
        origin,
        cross_origin,
    })
}

fn optional_iso8601(now_iso8601: Option<String>, now_unix_secs: Option<u64>) -> Option<String> {
    match (now_iso8601, now_unix_secs) {
        (Some(ts), _) => Some(ts),
        (None, Some(secs)) => Some(now_utc_iso8601_at(secs)),
        (None, None) => None,
    }
}

fn handle_list_passkeys_for_rp(params: Value) -> Result<ListPasskeysForRpResult, CoreError> {
    let req: ListPasskeysForRpParams = parse_params(params, "listPasskeysForRp")?;
    let core_items: Vec<VaultItem> = req.items.into_iter().map(VaultItem::from).collect();
    let allow_ids = req
        .allow_credentials
        .iter()
        .map(|s| parse_credential_id(s))
        .collect::<Result<Vec<Vec<u8>>, CoreError>>()?;
    let matches = find_matching_passkeys(&core_items, &req.rp_id, &allow_ids)?;
    let passkeys = matches.iter().map(WasmVaultPasskeyEntry::from).collect();
    Ok(ListPasskeysForRpResult { passkeys })
}

fn handle_create_passkey(params: Value) -> Result<CreatePasskeyWasmResult, CoreError> {
    let mut req: CreatePasskeyParams = parse_params(params, "createPasskey")?;
    let norm_rp_id = normalize_rp_id(&req.rp_id)?;
    let exclude_ids = req
        .exclude_credentials
        .iter()
        .map(|s| parse_credential_id(s))
        .collect::<Result<Vec<Vec<u8>>, CoreError>>()?;
    let excluded_items = std::mem::take(&mut req.items);
    if !exclude_ids.is_empty() {
        let mut core_items: Vec<VaultItem> =
            excluded_items.into_iter().map(VaultItem::from).collect();
        if let Some(target) = req.target_item.clone() {
            let core_target = VaultItem::from(target);
            core_items.retain(|item| item.id != core_target.id);
            core_items.push(core_target);
        }
        if !find_matching_passkeys(&core_items, &norm_rp_id, &exclude_ids)?.is_empty() {
            return Err(CoreError::Conflict(
                "passkey already exists for excluded credential".to_owned(),
            ));
        }
    }

    let user_handle = SecretBytes::from(decode_base64url(&req.user_handle)?);
    let client_data = parse_wasm_client_data(
        req.client_data_json.clone(),
        req.client_data_hash.as_deref(),
        req.challenge.clone(),
        req.origin.clone(),
        req.cross_origin,
    )?;
    let creation_date = optional_iso8601(req.now_iso8601.clone(), req.now_unix_secs);
    let core_req = CreatePasskeyRequest {
        rp_id: norm_rp_id,
        rp_name: req.rp_name.clone(),
        user_handle,
        user_name: req.user_name.clone(),
        user_display_name: req.user_display_name.clone(),
        client_data,
        pub_key_cred_params: req.pub_key_cred_params.clone(),
        discoverable: req.discoverable,
        user_verified: req.user_verified,
        creation_date: creation_date.clone(),
    };
    let created = create_passkey(&core_req)?;

    let persistence =
        build_create_passkey_persistence(&core_req, &created, req, creation_date.as_deref())?;

    Ok(CreatePasskeyWasmResult {
        credential: WasmVaultFido2Credential::from(&created.credential),
        id: created.credential_id_b64.clone(),
        raw_id: created.credential_id_b64,
        client_data_json: encode_base64url(&created.client_data_json),
        authenticator_data: encode_base64url(&created.authenticator_data),
        attestation_object: encode_base64url(&created.attestation_object),
        public_key_cose: encode_base64url(&created.public_key_cose),
        public_key_spki: encode_base64url(&created.public_key_spki),
        algorithm: created.algorithm.cose_id(),
        transports: created.transports,
        new_item: persistence.new_item,
        updated_item: persistence.updated_item,
        cipher_request: persistence.cipher_request,
    })
}

struct CreatePasskeyPersistence {
    new_item: Option<WasmNewVaultItem>,
    updated_item: Option<WasmVaultItem>,
    cipher_request: Option<CipherRequest>,
}

fn build_create_passkey_persistence(
    core_req: &CreatePasskeyRequest,
    created: &rc_core::passkey::CreatePasskeyResult,
    req: CreatePasskeyParams,
    now_iso8601: Option<&str>,
) -> Result<CreatePasskeyPersistence, CoreError> {
    let has_key = req.user_key.is_some() || req.state.is_some();
    let user_key = if has_key {
        Some(resolve_user_key(req.user_key.as_deref(), req.state)?)
    } else {
        None
    };
    if let Some(target) = req.target_item {
        let core_target = VaultItem::from(target);
        let core_updated = attach_passkey_to_item(&core_target, created, &core_req.user_name)?;
        let cipher_request = match (user_key.as_ref(), req.existing_cipher.as_deref()) {
            (Some(uk), Some(existing)) => {
                let ts = now_iso8601.ok_or_else(|| {
                    CoreError::InvalidInput(
                        "nowIso8601 or nowUnixSecs is required when encrypting an update"
                            .to_owned(),
                    )
                })?;
                Some(encrypt_update_item_at(existing, &core_updated, uk, ts)?)
            }
            _ => None,
        };
        Ok(CreatePasskeyPersistence {
            new_item: None,
            updated_item: Some(WasmVaultItem::from(&core_updated)),
            cipher_request,
        })
    } else {
        let core_new = build_login_item_for_passkey(core_req, created, req.item_name.as_deref())?;
        let cipher_request = user_key
            .as_ref()
            .map(|uk| encrypt_new_item(&core_new, uk))
            .transpose()?;
        Ok(CreatePasskeyPersistence {
            new_item: Some(WasmNewVaultItem::from(&core_new)),
            updated_item: None,
            cipher_request,
        })
    }
}

fn handle_assert_passkey(params: Value) -> Result<AssertPasskeyWasmResult, CoreError> {
    let req: AssertPasskeyParams = parse_params(params, "assertPasskey")?;
    let client_data = parse_wasm_client_data(
        req.client_data_json,
        req.client_data_hash.as_deref(),
        req.challenge,
        req.origin,
        req.cross_origin,
    )?;
    let core_req = AssertPasskeyRequest {
        rp_id: req.rp_id,
        client_data,
        user_verified: req.user_verified,
    };

    let (asserted, updated_item, cipher_request) = if let Some(cred) = req.credential {
        let core_cred = VaultFido2Credential::from(cred);
        (assert_passkey(&core_cred, &core_req)?, None, None)
    } else if let Some(items) = req.items {
        let core_items: Vec<VaultItem> = items.into_iter().map(VaultItem::from).collect();
        let cred_id_raw = req
            .credential_id
            .as_deref()
            .map(parse_credential_id)
            .transpose()?;
        let (item, cred_idx, cred) = select_passkey_in_items(
            &core_items,
            &core_req.rp_id,
            req.item_id.as_deref(),
            cred_id_raw.as_deref(),
        )?;
        let asserted = assert_passkey(cred, &core_req)?;
        let (updated_item, cipher_request) = if asserted.counter_updated {
            let core_updated = apply_asserted_passkey_to_item(item, cred_idx, &asserted)?;
            let cipher_req = match (
                req.user_key.as_deref(),
                req.state,
                req.existing_cipher.as_deref(),
            ) {
                (uk, st, Some(existing)) if uk.is_some() || st.is_some() => {
                    let resolved = resolve_user_key(uk, st)?;
                    let ts =
                        optional_iso8601(req.now_iso8601, req.now_unix_secs).ok_or_else(|| {
                            CoreError::InvalidInput(
                                "nowIso8601 or nowUnixSecs is required when encrypting an update"
                                    .to_owned(),
                            )
                        })?;
                    Some(encrypt_update_item_at(
                        existing,
                        &core_updated,
                        &resolved,
                        &ts,
                    )?)
                }
                _ => None,
            };
            (Some(WasmVaultItem::from(&core_updated)), cipher_req)
        } else {
            (None, None)
        };
        (asserted, updated_item, cipher_request)
    } else {
        return Err(CoreError::InvalidInput(
            "credential or items is required for assertPasskey".to_owned(),
        ));
    };

    Ok(AssertPasskeyWasmResult {
        credential: WasmVaultFido2Credential::from(&asserted.credential),
        counter_updated: asserted.counter_updated,
        id: asserted.credential_id_b64.clone(),
        raw_id: asserted.credential_id_b64,
        vault_credential_id: asserted.vault_credential_id,
        client_data_json: encode_base64url(&asserted.client_data_json),
        authenticator_data: encode_base64url(&asserted.authenticator_data),
        signature: encode_base64url(&asserted.signature),
        user_handle: asserted
            .user_handle
            .as_ref()
            .map(|h| encode_base64url(h.expose_secret())),
        updated_item,
        cipher_request,
    })
}

fn handle_verify_passkey_signature(
    params: Value,
) -> Result<VerifyPasskeySignatureResult, CoreError> {
    let req: VerifyPasskeySignatureParams = parse_params(params, "verifyPasskeySignature")?;
    let cose = decode_base64url(&req.public_key_cose)?;
    let auth_data = decode_base64url(&req.authenticator_data)?;
    let client_data = decode_base64url(&req.client_data_json)?;
    let sig = decode_base64url(&req.signature)?;
    verify_cose_assertion_signature(&cose, &auth_data, &client_data, &sig)?;
    Ok(VerifyPasskeySignatureResult { valid: true })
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
        "listPasskeysForRp" => Ok(success_json(&handle_list_passkeys_for_rp(parsed.params)?)),
        "createPasskey" => Ok(success_json(&handle_create_passkey(parsed.params)?)),
        "assertPasskey" => Ok(success_json(&handle_assert_passkey(parsed.params)?)),
        "verifyPasskeySignature" => Ok(success_json(&handle_verify_passkey_signature(
            parsed.params,
        )?)),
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
