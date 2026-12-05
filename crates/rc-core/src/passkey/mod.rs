pub mod cose;
pub mod rp_id;

#[cfg(test)]
mod tests;

use crate::error::CoreError;
use crate::model::{
    CipherType, NewVaultItem, VaultFido2Credential, VaultItem, VaultLogin, VaultLoginUri,
};
use crate::secret::{SecretBytes, SecretString};
use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use ciborium::value::Value;
use ed25519_dalek::{Signature as EdSignature, Signer, SigningKey as EdSigningKey};
use p256::ecdsa::{Signature as P256Signature, SigningKey as P256SigningKey};
use p256::pkcs8::{DecodePrivateKey, EncodePrivateKey, EncodePublicKey};
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::fmt;
use uuid::{Builder, Uuid};
use zeroize::Zeroizing;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub enum PasskeyAlgorithm {
    #[default]
    Es256,
    EdDsa,
}

impl PasskeyAlgorithm {
    #[must_use]
    pub const fn cose_id(self) -> i64 {
        match self {
            Self::Es256 => -7,
            Self::EdDsa => -8,
        }
    }

    #[must_use]
    pub const fn from_cose_id(id: i64) -> Option<Self> {
        match id {
            -7 => Some(Self::Es256),
            -8 => Some(Self::EdDsa),
            _ => None,
        }
    }

    #[must_use]
    pub const fn bitwarden_key_algorithm(self) -> &'static str {
        match self {
            Self::Es256 => "ECDSA",
            Self::EdDsa => "EdDSA",
        }
    }

    #[must_use]
    pub const fn bitwarden_key_curve(self) -> &'static str {
        match self {
            Self::Es256 => "P-256",
            Self::EdDsa => "Ed25519",
        }
    }

    pub fn select_from_cose_ids(requested: &[i64]) -> Result<Self, CoreError> {
        if requested.is_empty() {
            return Ok(Self::Es256);
        }
        let supported: Vec<Self> = requested
            .iter()
            .copied()
            .filter_map(Self::from_cose_id)
            .collect();
        if supported.contains(&Self::Es256) {
            return Ok(Self::Es256);
        }
        supported.first().copied().ok_or_else(|| {
            CoreError::InvalidInput("no supported passkey algorithm requested".to_owned())
        })
    }

    pub fn from_bitwarden_fields(
        key_type: Option<&str>,
        key_algorithm: Option<&str>,
        key_curve: Option<&str>,
    ) -> Result<Self, CoreError> {
        if let Some(kt) = key_type
            && !kt.eq_ignore_ascii_case("public-key")
        {
            return Err(CoreError::InvalidInput(
                "unsupported passkey keyType".to_owned(),
            ));
        }
        let alg = key_algorithm
            .map(str::trim)
            .ok_or_else(|| CoreError::InvalidInput("passkey missing keyAlgorithm".to_owned()))?;
        let curve = key_curve
            .map(str::trim)
            .ok_or_else(|| CoreError::InvalidInput("passkey missing keyCurve".to_owned()))?;
        if alg.eq_ignore_ascii_case("ECDSA")
            && (curve.eq_ignore_ascii_case("P-256") || curve.eq_ignore_ascii_case("secp256r1"))
        {
            return Ok(Self::Es256);
        }
        if alg.eq_ignore_ascii_case("EdDSA") && curve.eq_ignore_ascii_case("Ed25519") {
            return Ok(Self::EdDsa);
        }
        Err(CoreError::InvalidInput(
            "unsupported passkey algorithm or curve".to_owned(),
        ))
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ClientDataInput {
    BuildFromChallenge {
        challenge: Vec<u8>,
        origin: Option<String>,
        cross_origin: bool,
    },
    PrecomputedJson(Vec<u8>),
    PrecomputedHash([u8; 32]),
}

#[derive(Clone, PartialEq, Eq)]
pub struct CreatePasskeyRequest {
    pub rp_id: String,
    pub rp_name: Option<String>,
    pub user_handle: SecretBytes,
    pub user_name: String,
    pub user_display_name: Option<String>,
    pub client_data: ClientDataInput,
    pub pub_key_cred_params: Vec<i64>,
    pub discoverable: bool,
    pub user_verified: bool,
    pub creation_date: Option<String>,
}

impl fmt::Debug for CreatePasskeyRequest {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("CreatePasskeyRequest")
            .field("rp_id", &self.rp_id)
            .field("rp_name", &self.rp_name)
            .field("user_handle", &self.user_handle)
            .field("user_name", &self.user_name)
            .field("user_display_name", &self.user_display_name)
            .field("client_data", &self.client_data)
            .field("pub_key_cred_params", &self.pub_key_cred_params)
            .field("discoverable", &self.discoverable)
            .field("user_verified", &self.user_verified)
            .field("creation_date", &self.creation_date)
            .finish()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CreatePasskeyResult {
    pub credential: VaultFido2Credential,
    pub credential_id_raw: Vec<u8>,
    pub credential_id_b64: String,
    pub client_data_json: Vec<u8>,
    pub authenticator_data: Vec<u8>,
    pub attestation_object: Vec<u8>,
    pub public_key_cose: Vec<u8>,
    pub public_key_spki: Vec<u8>,
    pub algorithm: PasskeyAlgorithm,
    pub transports: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PasskeyMatch<'a> {
    pub item: &'a VaultItem,
    pub credential_index: usize,
    pub credential: &'a VaultFido2Credential,
    pub credential_id_raw: Vec<u8>,
    pub credential_id_b64: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VaultPasskeyEntry {
    pub item_id: String,
    pub item_name: String,
    pub username: Option<String>,
    pub credential_index: usize,
    pub credential: VaultFido2Credential,
    pub credential_id_raw: Vec<u8>,
    pub credential_id_b64: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AssertPasskeyRequest {
    pub rp_id: String,
    pub client_data: ClientDataInput,
    pub user_verified: bool,
}

#[derive(Clone, PartialEq, Eq)]
pub struct AssertPasskeyResult {
    pub credential: VaultFido2Credential,
    pub counter_updated: bool,
    pub credential_id_raw: Vec<u8>,
    pub credential_id_b64: String,
    pub vault_credential_id: String,
    pub client_data_json: Vec<u8>,
    pub authenticator_data: Vec<u8>,
    pub signature: Vec<u8>,
    pub user_handle: Option<SecretBytes>,
}

impl fmt::Debug for AssertPasskeyResult {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("AssertPasskeyResult")
            .field("credential", &self.credential)
            .field("counter_updated", &self.counter_updated)
            .field("credential_id_raw", &self.credential_id_raw)
            .field("credential_id_b64", &self.credential_id_b64)
            .field("vault_credential_id", &self.vault_credential_id)
            .field("client_data_json", &self.client_data_json)
            .field("authenticator_data", &self.authenticator_data)
            .field("signature", &self.signature)
            .field("user_handle", &self.user_handle)
            .finish()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VaultCreatePasskeySpec {
    pub request: CreatePasskeyRequest,
    pub target_item_id: Option<String>,
    pub item_name: Option<String>,
    pub exclude_credential_ids: Vec<Vec<u8>>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VaultCreatePasskeyOutcome {
    pub item: VaultItem,
    pub response: CreatePasskeyResult,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VaultAssertPasskeySpec {
    pub item_id: Option<String>,
    pub credential_id: Option<Vec<u8>>,
    pub request: AssertPasskeyRequest,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VaultAssertPasskeyOutcome {
    pub item: VaultItem,
    pub response: AssertPasskeyResult,
}

pub const BITWARDEN_AAGUID: [u8; 16] = [
    0xd5, 0x48, 0x82, 0x6e, 0x79, 0xb4, 0xdb, 0x40, 0xa3, 0xd8, 0x11, 0x11, 0x6f, 0x7e, 0x83, 0x49,
];

const FLAG_UP: u8 = 0x01;
const FLAG_UV: u8 = 0x04;
const FLAG_BE: u8 = 0x08;
const FLAG_BS: u8 = 0x10;
const FLAG_AT: u8 = 0x40;

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct CollectedClientData<'a> {
    #[serde(rename = "type")]
    kind: &'a str,
    challenge: &'a str,
    origin: &'a str,
    cross_origin: bool,
}

#[must_use]
pub fn encode_base64url(bytes: &[u8]) -> String {
    URL_SAFE_NO_PAD.encode(bytes)
}

pub fn decode_base64url(input: &str) -> Result<Vec<u8>, CoreError> {
    let trimmed = input.trim().trim_end_matches('=');
    if trimmed.is_empty() {
        return Err(CoreError::InvalidInput(
            "base64url input cannot be empty".to_owned(),
        ));
    }
    URL_SAFE_NO_PAD
        .decode(trimmed)
        .map_err(|_| CoreError::InvalidInput("invalid base64url encoding".to_owned()))
}

fn decode_base64url_secret(input: &str, field: &str) -> Result<Zeroizing<Vec<u8>>, CoreError> {
    let trimmed = input.trim().trim_end_matches('=');
    if trimmed.is_empty() {
        return Err(CoreError::InvalidInput(format!("{field} cannot be empty")));
    }
    URL_SAFE_NO_PAD
        .decode(trimmed)
        .map(Zeroizing::new)
        .map_err(|_| CoreError::InvalidInput(format!("invalid base64url in {field}")))
}

pub fn parse_credential_id(encoded: &str) -> Result<Vec<u8>, CoreError> {
    let trimmed = encoded.trim();
    if trimmed.is_empty() {
        return Err(CoreError::InvalidInput(
            "credential ID cannot be empty".to_owned(),
        ));
    }
    if let Some(b64) = trimmed.strip_prefix("b64.") {
        return decode_base64url(b64);
    }
    if let Ok(uuid) = Uuid::parse_str(trimmed) {
        return Ok(uuid.as_bytes().to_vec());
    }
    decode_base64url(trimmed)
}

fn resolve_client_data(
    rp_id: &str,
    kind: &str,
    input: &ClientDataInput,
) -> Result<(Vec<u8>, [u8; 32]), CoreError> {
    match input {
        ClientDataInput::BuildFromChallenge {
            challenge,
            origin,
            cross_origin,
        } => {
            if challenge.is_empty() {
                return Err(CoreError::InvalidInput(
                    "WebAuthn challenge cannot be empty".to_owned(),
                ));
            }
            let effective_origin = origin
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| CoreError::InvalidInput("WebAuthn origin is required".to_owned()))?;
            rp_id::validate_rp_id_for_origin(rp_id, effective_origin)?;
            let challenge_b64 = encode_base64url(challenge);
            let data = CollectedClientData {
                kind,
                challenge: &challenge_b64,
                origin: effective_origin,
                cross_origin: *cross_origin,
            };
            let json_bytes = serde_json::to_vec(&data).map_err(|_| {
                CoreError::Serialization("failed to encode clientDataJSON".to_owned())
            })?;
            let hash: [u8; 32] = Sha256::digest(&json_bytes).into();
            Ok((json_bytes, hash))
        }
        ClientDataInput::PrecomputedJson(json_bytes) => {
            if json_bytes.is_empty() {
                return Err(CoreError::InvalidInput(
                    "clientDataJSON cannot be empty".to_owned(),
                ));
            }
            let parsed: serde_json::Value = serde_json::from_slice(json_bytes)
                .map_err(|_| CoreError::InvalidInput("invalid clientDataJSON".to_owned()))?;
            let origin = parsed
                .get("origin")
                .and_then(serde_json::Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| {
                    CoreError::InvalidInput("clientDataJSON origin is required".to_owned())
                })?;
            rp_id::validate_rp_id_for_origin(rp_id, origin)?;
            let hash: [u8; 32] = Sha256::digest(json_bytes).into();
            Ok((json_bytes.clone(), hash))
        }
        ClientDataInput::PrecomputedHash(hash) => Ok((Vec::new(), *hash)),
    }
}

fn generate_uuid_v4() -> Result<(String, Vec<u8>), CoreError> {
    let mut bytes = [0_u8; 16];
    getrandom::fill(&mut bytes)
        .map_err(|err| CoreError::Crypto(format!("CSPRNG failure: {err}")))?;
    let id = Builder::from_random_bytes(bytes).into_uuid();
    Ok((id.hyphenated().to_string(), id.as_bytes().to_vec()))
}

fn generate_p256_key() -> Result<P256SigningKey, CoreError> {
    let mut seed = Zeroizing::new([0_u8; 32]);
    for _ in 0..64 {
        getrandom::fill(&mut *seed)
            .map_err(|err| CoreError::Crypto(format!("CSPRNG failure: {err}")))?;
        if let Ok(key) = P256SigningKey::from_slice(&*seed) {
            return Ok(key);
        }
    }
    Err(CoreError::Crypto(
        "failed to generate valid P-256 key".to_owned(),
    ))
}

fn generate_ed25519_key() -> Result<EdSigningKey, CoreError> {
    let mut seed = Zeroizing::new([0_u8; 32]);
    getrandom::fill(&mut *seed)
        .map_err(|err| CoreError::Crypto(format!("CSPRNG failure: {err}")))?;
    Ok(EdSigningKey::from_bytes(&seed))
}

struct GeneratedKeypair {
    pkcs8_b64: SecretString,
    public_key_cose: Vec<u8>,
    public_key_spki: Vec<u8>,
}

fn generate_keypair(algorithm: PasskeyAlgorithm) -> Result<GeneratedKeypair, CoreError> {
    match algorithm {
        PasskeyAlgorithm::Es256 => {
            let signing_key = generate_p256_key()?;
            let verifying_key = signing_key.verifying_key();
            let public_key_cose = cose::encode_cose_es256(verifying_key)?;
            let spki_doc = verifying_key
                .to_public_key_der()
                .map_err(|_| CoreError::Crypto("failed to encode P-256 SPKI".to_owned()))?;
            let pkcs8_doc = signing_key
                .to_pkcs8_der()
                .map_err(|_| CoreError::Crypto("failed to encode P-256 PKCS#8".to_owned()))?;
            let pkcs8_b64 = SecretString::from(encode_base64url(pkcs8_doc.as_bytes()));
            Ok(GeneratedKeypair {
                pkcs8_b64,
                public_key_cose,
                public_key_spki: spki_doc.as_bytes().to_vec(),
            })
        }
        PasskeyAlgorithm::EdDsa => {
            let signing_key = generate_ed25519_key()?;
            let verifying_key = signing_key.verifying_key();
            let public_key_cose = cose::encode_cose_eddsa(&verifying_key)?;
            let spki_doc = verifying_key
                .to_public_key_der()
                .map_err(|_| CoreError::Crypto("failed to encode Ed25519 SPKI".to_owned()))?;
            let pkcs8_doc = signing_key
                .to_pkcs8_der()
                .map_err(|_| CoreError::Crypto("failed to encode Ed25519 PKCS#8".to_owned()))?;
            let pkcs8_b64 = SecretString::from(encode_base64url(pkcs8_doc.as_bytes()));
            Ok(GeneratedKeypair {
                pkcs8_b64,
                public_key_cose,
                public_key_spki: spki_doc.as_bytes().to_vec(),
            })
        }
    }
}

pub fn create_passkey(request: &CreatePasskeyRequest) -> Result<CreatePasskeyResult, CoreError> {
    let norm_rp_id = rp_id::normalize_rp_id(&request.rp_id)?;
    if request.user_handle.is_empty() {
        return Err(CoreError::InvalidInput(
            "passkey userHandle cannot be empty".to_owned(),
        ));
    }
    let algorithm = PasskeyAlgorithm::select_from_cose_ids(&request.pub_key_cred_params)?;
    let (client_data_json, _) =
        resolve_client_data(&norm_rp_id, "webauthn.create", &request.client_data)?;

    let (credential_uuid, credential_id_raw) = generate_uuid_v4()?;
    let credential_id_b64 = encode_base64url(&credential_id_raw);
    let keypair = generate_keypair(algorithm)?;

    let rp_hash: [u8; 32] = Sha256::digest(norm_rp_id.as_bytes()).into();
    let flags =
        FLAG_UP | FLAG_BE | FLAG_BS | FLAG_AT | if request.user_verified { FLAG_UV } else { 0 };
    let cred_id_len = u16::try_from(credential_id_raw.len())
        .map_err(|_| CoreError::InvalidInput("credential ID length overflow".to_owned()))?;

    let mut authenticator_data = Vec::with_capacity(
        37 + BITWARDEN_AAGUID.len() + 2 + credential_id_raw.len() + keypair.public_key_cose.len(),
    );
    authenticator_data.extend_from_slice(&rp_hash);
    authenticator_data.push(flags);
    authenticator_data.extend_from_slice(&0_u32.to_be_bytes());
    authenticator_data.extend_from_slice(&BITWARDEN_AAGUID);
    authenticator_data.extend_from_slice(&cred_id_len.to_be_bytes());
    authenticator_data.extend_from_slice(&credential_id_raw);
    authenticator_data.extend_from_slice(&keypair.public_key_cose);

    let attestation_val = Value::Map(vec![
        (
            Value::Text("fmt".to_owned()),
            Value::Text("none".to_owned()),
        ),
        (Value::Text("attStmt".to_owned()), Value::Map(Vec::new())),
        (
            Value::Text("authData".to_owned()),
            Value::Bytes(authenticator_data.clone()),
        ),
    ]);
    let attestation_object = cose::serialize_cbor(&attestation_val)?;

    let user_handle_b64 = SecretString::from(encode_base64url(request.user_handle.expose_secret()));
    let user_name = (!request.user_name.is_empty()).then(|| request.user_name.clone());
    let credential = VaultFido2Credential {
        credential_id: Some(credential_uuid),
        key_type: Some("public-key".to_owned()),
        key_algorithm: Some(algorithm.bitwarden_key_algorithm().to_owned()),
        key_curve: Some(algorithm.bitwarden_key_curve().to_owned()),
        key_value: Some(keypair.pkcs8_b64),
        rp_id: Some(norm_rp_id),
        user_handle: Some(user_handle_b64),
        user_name,
        counter: Some("0".to_owned()),
        rp_name: request.rp_name.clone(),
        user_display_name: request.user_display_name.clone(),
        discoverable: Some(
            if request.discoverable {
                "true"
            } else {
                "false"
            }
            .to_owned(),
        ),
        creation_date: request.creation_date.clone(),
    };

    Ok(CreatePasskeyResult {
        credential,
        credential_id_raw,
        credential_id_b64,
        client_data_json,
        authenticator_data,
        attestation_object,
        public_key_cose: keypair.public_key_cose,
        public_key_spki: keypair.public_key_spki,
        algorithm,
        transports: vec!["internal".to_owned()],
    })
}

pub fn find_matching_passkeys<'a>(
    items: &'a [VaultItem],
    rp_id: &str,
    allow_credential_ids: &[Vec<u8>],
) -> Result<Vec<PasskeyMatch<'a>>, CoreError> {
    let norm_query = rp_id::normalize_rp_id(rp_id)?;
    let mut matches: Vec<PasskeyMatch<'a>> = Vec::new();

    for item in items {
        if item.deleted_date.is_some() || item.cipher_type != CipherType::LOGIN {
            continue;
        }
        let Some(login) = item.login.as_ref() else {
            continue;
        };
        for (idx, cred) in login.fido2_credentials.iter().enumerate() {
            let Some(cred_rp_id) = cred.rp_id.as_deref() else {
                continue;
            };
            let Ok(norm_cred_rp_id) = rp_id::normalize_rp_id(cred_rp_id) else {
                continue;
            };
            if norm_cred_rp_id != norm_query {
                continue;
            }
            let Some(cred_id_str) = cred.credential_id.as_deref() else {
                continue;
            };
            let Ok(credential_id_raw) = parse_credential_id(cred_id_str) else {
                continue;
            };
            if allow_credential_ids.is_empty() {
                if cred
                    .discoverable
                    .as_deref()
                    .is_some_and(|flag| flag.trim().eq_ignore_ascii_case("false"))
                {
                    continue;
                }
            } else if !allow_credential_ids
                .iter()
                .any(|allowed| allowed == &credential_id_raw)
            {
                continue;
            }

            let credential_id_b64 = encode_base64url(&credential_id_raw);
            matches.push(PasskeyMatch {
                item,
                credential_index: idx,
                credential: cred,
                credential_id_raw,
                credential_id_b64,
            });
        }
    }

    matches.sort_by(|a, b| {
        b.item
            .favorite
            .cmp(&a.item.favorite)
            .then_with(|| a.item.name.to_lowercase().cmp(&b.item.name.to_lowercase()))
            .then_with(|| a.item.id.cmp(&b.item.id))
            .then_with(|| a.credential_index.cmp(&b.credential_index))
    });

    Ok(matches)
}

fn parse_counter(raw: Option<&str>) -> Result<u32, CoreError> {
    let Some(val) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
        return Ok(0);
    };
    val.parse::<u32>()
        .map_err(|_| CoreError::InvalidInput("invalid passkey counter".to_owned()))
}

fn sign_with_pkcs8(
    algorithm: PasskeyAlgorithm,
    pkcs8_der: &[u8],
    message: &[u8],
) -> Result<Vec<u8>, CoreError> {
    match algorithm {
        PasskeyAlgorithm::Es256 => {
            let signing_key = P256SigningKey::from_pkcs8_der(pkcs8_der)
                .map_err(|_| CoreError::Crypto("invalid P-256 PKCS#8 private key".to_owned()))?;
            let signature: P256Signature = signing_key.sign(message);
            Ok(signature.to_der().as_bytes().to_vec())
        }
        PasskeyAlgorithm::EdDsa => {
            let signing_key = EdSigningKey::from_pkcs8_der(pkcs8_der)
                .map_err(|_| CoreError::Crypto("invalid Ed25519 PKCS#8 private key".to_owned()))?;
            let signature: EdSignature = signing_key.sign(message);
            Ok(signature.to_bytes().to_vec())
        }
    }
}

pub fn assert_passkey(
    credential: &VaultFido2Credential,
    request: &AssertPasskeyRequest,
) -> Result<AssertPasskeyResult, CoreError> {
    let norm_rp_id = rp_id::normalize_rp_id(&request.rp_id)?;
    let (client_data_json, client_data_hash) =
        resolve_client_data(&norm_rp_id, "webauthn.get", &request.client_data)?;

    let cred_rp_id = credential
        .rp_id
        .as_deref()
        .ok_or_else(|| CoreError::InvalidInput("passkey missing rpId".to_owned()))?;
    let norm_cred_rp_id = rp_id::normalize_rp_id(cred_rp_id)?;
    if norm_cred_rp_id != norm_rp_id {
        return Err(CoreError::InvalidInput(
            "passkey RP ID does not match request RP ID".to_owned(),
        ));
    }

    let vault_credential_id = credential
        .credential_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| CoreError::InvalidInput("passkey missing credentialId".to_owned()))?
        .to_owned();
    let credential_id_raw = parse_credential_id(&vault_credential_id)?;
    let credential_id_b64 = encode_base64url(&credential_id_raw);

    let algorithm = PasskeyAlgorithm::from_bitwarden_fields(
        credential.key_type.as_deref(),
        credential.key_algorithm.as_deref(),
        credential.key_curve.as_deref(),
    )?;
    let key_b64 = credential
        .key_value
        .as_ref()
        .ok_or_else(|| CoreError::InvalidInput("passkey missing keyValue".to_owned()))?;
    let pkcs8_der = decode_base64url_secret(key_b64.expose_secret(), "keyValue")?;

    let current_counter = parse_counter(credential.counter.as_deref())?;
    let (next_counter, counter_updated) = if current_counter > 0 {
        let next = current_counter
            .checked_add(1)
            .ok_or_else(|| CoreError::InvalidInput("passkey counter overflow".to_owned()))?;
        (next, true)
    } else {
        (0, false)
    };

    let rp_hash: [u8; 32] = Sha256::digest(norm_rp_id.as_bytes()).into();
    let flags = FLAG_UP | FLAG_BE | FLAG_BS | if request.user_verified { FLAG_UV } else { 0 };
    let mut authenticator_data = Vec::with_capacity(37);
    authenticator_data.extend_from_slice(&rp_hash);
    authenticator_data.push(flags);
    authenticator_data.extend_from_slice(&next_counter.to_be_bytes());

    let mut signed_data = Vec::with_capacity(authenticator_data.len() + client_data_hash.len());
    signed_data.extend_from_slice(&authenticator_data);
    signed_data.extend_from_slice(&client_data_hash);

    let signature = sign_with_pkcs8(algorithm, &pkcs8_der, &signed_data)?;

    let user_handle = match credential
        .user_handle
        .as_ref()
        .map(SecretString::expose_secret)
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        Some(encoded) => Some(SecretBytes::from(decode_base64url(encoded)?)),
        None => None,
    };

    let mut updated_credential = credential.clone();
    if counter_updated {
        updated_credential.counter = Some(next_counter.to_string());
    }

    Ok(AssertPasskeyResult {
        credential: updated_credential,
        counter_updated,
        credential_id_raw,
        credential_id_b64,
        vault_credential_id,
        client_data_json,
        authenticator_data,
        signature,
        user_handle,
    })
}

pub fn build_login_item_for_passkey(
    request: &CreatePasskeyRequest,
    created: &CreatePasskeyResult,
    item_name: Option<&str>,
) -> Result<NewVaultItem, CoreError> {
    let norm_rp_id = rp_id::normalize_rp_id(&request.rp_id)?;
    let resolved_name = item_name
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .or_else(|| {
            request
                .rp_name
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
        })
        .unwrap_or(&norm_rp_id)
        .to_owned();
    let login_uri = match &request.client_data {
        ClientDataInput::BuildFromChallenge {
            origin: Some(origin),
            ..
        } if !origin.trim().is_empty() => origin.trim().to_owned(),
        _ => format!("https://{norm_rp_id}"),
    };
    let username = (!request.user_name.trim().is_empty()).then(|| request.user_name.clone());
    Ok(NewVaultItem::login(
        resolved_name,
        VaultLogin {
            username,
            password: None,
            totp: None,
            uris: vec![VaultLoginUri {
                uri: Some(login_uri),
                match_type: None,
            }],
            password_revision_date: None,
            fido2_credentials: vec![created.credential.clone()],
        },
    ))
}

pub fn attach_passkey_to_item(
    item: &VaultItem,
    created: &CreatePasskeyResult,
    fallback_username: &str,
) -> Result<VaultItem, CoreError> {
    if item.deleted_date.is_some() {
        return Err(CoreError::InvalidInput(
            "cannot add passkey to deleted item".to_owned(),
        ));
    }
    if item.cipher_type != CipherType::LOGIN {
        return Err(CoreError::InvalidInput(
            "passkeys can only be attached to login items".to_owned(),
        ));
    }
    let mut updated = item.clone();
    let login = updated.login.get_or_insert_with(VaultLogin::default);
    if login
        .username
        .as_deref()
        .is_none_or(|u| u.trim().is_empty())
        && !fallback_username.trim().is_empty()
    {
        login.username = Some(fallback_username.to_owned());
    }
    login.fido2_credentials.push(created.credential.clone());
    Ok(updated)
}

pub fn apply_asserted_passkey_to_item(
    item: &VaultItem,
    credential_index: usize,
    asserted: &AssertPasskeyResult,
) -> Result<VaultItem, CoreError> {
    let mut updated = item.clone();
    let login = updated
        .login
        .as_mut()
        .ok_or_else(|| CoreError::InvalidInput("item does not contain login data".to_owned()))?;
    let slot = login
        .fido2_credentials
        .get_mut(credential_index)
        .ok_or_else(|| CoreError::NotFound("passkey credential index out of bounds".to_owned()))?;
    *slot = asserted.credential.clone();
    Ok(updated)
}

pub fn select_passkey_in_item<'a>(
    item: &'a VaultItem,
    rp_id: &str,
    credential_id: Option<&[u8]>,
) -> Result<(usize, &'a VaultFido2Credential), CoreError> {
    if item.deleted_date.is_some() {
        return Err(CoreError::NotFound("item is deleted".to_owned()));
    }
    if item.cipher_type != CipherType::LOGIN {
        return Err(CoreError::InvalidInput(
            "passkeys require a login item".to_owned(),
        ));
    }
    let login = item
        .login
        .as_ref()
        .ok_or_else(|| CoreError::NotFound("login item has no login data".to_owned()))?;
    let norm_rp_id = rp_id::normalize_rp_id(rp_id)?;
    if let Some(target_id) = credential_id {
        for (idx, cred) in login.fido2_credentials.iter().enumerate() {
            let Some(raw_id_str) = cred.credential_id.as_deref() else {
                continue;
            };
            if parse_credential_id(raw_id_str).is_ok_and(|raw| raw == target_id) {
                return Ok((idx, cred));
            }
        }
        return Err(CoreError::NotFound(
            "matching passkey not found in item".to_owned(),
        ));
    }

    let matching: Vec<(usize, &VaultFido2Credential)> = login
        .fido2_credentials
        .iter()
        .enumerate()
        .filter(|(_, cred)| {
            cred.rp_id
                .as_deref()
                .and_then(|r| rp_id::normalize_rp_id(r).ok())
                .is_some_and(|r| r == norm_rp_id)
        })
        .collect();
    match matching.len() {
        0 => Err(CoreError::NotFound(
            "no passkey in item matches RP ID".to_owned(),
        )),
        1 => Ok(matching[0]),
        _ => Err(CoreError::InvalidInput(
            "credential_id is required when item has multiple matching passkeys".to_owned(),
        )),
    }
}

pub fn select_passkey_in_items<'a>(
    items: &'a [VaultItem],
    rp_id: &str,
    item_id: Option<&str>,
    credential_id: Option<&[u8]>,
) -> Result<(&'a VaultItem, usize, &'a VaultFido2Credential), CoreError> {
    if let Some(target_item_id) = item_id {
        let item = items
            .iter()
            .find(|i| i.id == target_item_id)
            .ok_or_else(|| CoreError::NotFound(format!("cipher {target_item_id} not found")))?;
        let (idx, cred) = select_passkey_in_item(item, rp_id, credential_id)?;
        return Ok((item, idx, cred));
    }

    let target_id = credential_id.ok_or_else(|| {
        CoreError::InvalidInput("item_id or credential_id is required".to_owned())
    })?;
    for item in items {
        if item.deleted_date.is_some() || item.cipher_type != CipherType::LOGIN {
            continue;
        }
        if let Ok((idx, cred)) = select_passkey_in_item(item, rp_id, Some(target_id)) {
            return Ok((item, idx, cred));
        }
    }
    Err(CoreError::NotFound("matching passkey not found".to_owned()))
}
