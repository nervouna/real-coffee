use crate::error::CoreError;
use ciborium::value::Value;
use ed25519_dalek::{Signature as EdSignature, VerifyingKey as EdVerifyingKey};
use p256::ecdsa::signature::Verifier;
use p256::ecdsa::{DerSignature as P256DerSignature, VerifyingKey as P256VerifyingKey};
use sha2::{Digest, Sha256};

const COSE_KEY_KTY: i8 = 1;
const COSE_KEY_ALG: i8 = 3;
const COSE_KEY_CRV: i8 = -1;
const COSE_KEY_X: i8 = -2;
const COSE_KEY_Y: i8 = -3;

const COSE_KTY_OKP: i8 = 1;
const COSE_KTY_EC2: i8 = 2;
const COSE_ALG_ES256: i8 = -7;
const COSE_ALG_EDDSA: i8 = -8;
const COSE_CRV_P256: i8 = 1;
const COSE_CRV_ED25519: i8 = 6;

pub(crate) fn encode_cose_es256(verifying_key: &P256VerifyingKey) -> Result<Vec<u8>, CoreError> {
    let point = verifying_key.to_sec1_point(false);
    let x = point
        .x()
        .ok_or_else(|| CoreError::Crypto("missing P-256 x coordinate".to_owned()))?;
    let y = point
        .y()
        .ok_or_else(|| CoreError::Crypto("missing P-256 y coordinate".to_owned()))?;
    let map = Value::Map(vec![
        (
            Value::Integer(COSE_KEY_KTY.into()),
            Value::Integer(COSE_KTY_EC2.into()),
        ),
        (
            Value::Integer(COSE_KEY_ALG.into()),
            Value::Integer(COSE_ALG_ES256.into()),
        ),
        (
            Value::Integer(COSE_KEY_CRV.into()),
            Value::Integer(COSE_CRV_P256.into()),
        ),
        (
            Value::Integer(COSE_KEY_X.into()),
            Value::Bytes(x.as_slice().to_vec()),
        ),
        (
            Value::Integer(COSE_KEY_Y.into()),
            Value::Bytes(y.as_slice().to_vec()),
        ),
    ]);
    serialize_cbor(&map)
}

pub(crate) fn encode_cose_eddsa(verifying_key: &EdVerifyingKey) -> Result<Vec<u8>, CoreError> {
    let map = Value::Map(vec![
        (
            Value::Integer(COSE_KEY_KTY.into()),
            Value::Integer(COSE_KTY_OKP.into()),
        ),
        (
            Value::Integer(COSE_KEY_ALG.into()),
            Value::Integer(COSE_ALG_EDDSA.into()),
        ),
        (
            Value::Integer(COSE_KEY_CRV.into()),
            Value::Integer(COSE_CRV_ED25519.into()),
        ),
        (
            Value::Integer(COSE_KEY_X.into()),
            Value::Bytes(verifying_key.as_bytes().to_vec()),
        ),
    ]);
    serialize_cbor(&map)
}

pub(crate) fn serialize_cbor(value: &Value) -> Result<Vec<u8>, CoreError> {
    let mut out = Vec::new();
    ciborium::ser::into_writer(value, &mut out)
        .map_err(|_| CoreError::Serialization("failed to encode CBOR".to_owned()))?;
    Ok(out)
}

fn map_lookup(entries: &[(Value, Value)], key: i8) -> Option<&Value> {
    let target = Value::Integer(key.into());
    entries.iter().find(|(k, _)| k == &target).map(|(_, v)| v)
}

fn map_lookup_i64(entries: &[(Value, Value)], key: i8) -> Result<i64, CoreError> {
    let int_val = map_lookup(entries, key)
        .and_then(Value::as_integer)
        .ok_or_else(|| CoreError::InvalidInput("missing integer field in COSE key".to_owned()))?;
    i64::try_from(int_val)
        .map_err(|_| CoreError::InvalidInput("COSE integer out of range".to_owned()))
}

fn map_lookup_bytes(entries: &[(Value, Value)], key: i8) -> Result<&[u8], CoreError> {
    map_lookup(entries, key)
        .and_then(Value::as_bytes)
        .map(Vec::as_slice)
        .ok_or_else(|| CoreError::InvalidInput("missing byte string in COSE key".to_owned()))
}

pub fn verify_cose_signature(
    cose_public_key: &[u8],
    signed_data: &[u8],
    signature: &[u8],
) -> Result<(), CoreError> {
    let mut reader = cose_public_key;
    let decoded: Value = ciborium::de::from_reader(&mut reader)
        .map_err(|_| CoreError::InvalidInput("invalid COSE public key CBOR".to_owned()))?;
    if !reader.is_empty() {
        return Err(CoreError::InvalidInput(
            "trailing bytes after COSE public key CBOR".to_owned(),
        ));
    }
    let entries = decoded
        .as_map()
        .ok_or_else(|| CoreError::InvalidInput("COSE public key must be a CBOR map".to_owned()))?;

    let kty = map_lookup_i64(entries, COSE_KEY_KTY)?;
    let alg = map_lookup_i64(entries, COSE_KEY_ALG)?;
    let crv = map_lookup_i64(entries, COSE_KEY_CRV)?;

    match (kty, alg, crv) {
        (2, -7, 1) => {
            let x = map_lookup_bytes(entries, COSE_KEY_X)?;
            let y = map_lookup_bytes(entries, COSE_KEY_Y)?;
            if x.len() != 32 || y.len() != 32 {
                return Err(CoreError::InvalidInput(
                    "invalid P-256 coordinate length in COSE key".to_owned(),
                ));
            }
            let mut sec1 = [0_u8; 65];
            sec1[0] = 0x04;
            sec1[1..33].copy_from_slice(x);
            sec1[33..65].copy_from_slice(y);
            let verifying_key = P256VerifyingKey::from_sec1_bytes(&sec1)
                .map_err(|_| CoreError::Crypto("invalid P-256 public key".to_owned()))?;
            let der_sig = P256DerSignature::from_bytes(signature)
                .map_err(|_| CoreError::Crypto("invalid DER ECDSA signature".to_owned()))?;
            verifying_key
                .verify(signed_data, &der_sig)
                .map_err(|_| CoreError::Crypto("ES256 signature verification failed".to_owned()))
        }
        (1, -8, 6) => {
            let x = map_lookup_bytes(entries, COSE_KEY_X)?;
            let raw: [u8; 32] = x.try_into().map_err(|_| {
                CoreError::InvalidInput("invalid Ed25519 public key length in COSE key".to_owned())
            })?;
            let verifying_key = EdVerifyingKey::from_bytes(&raw)
                .map_err(|_| CoreError::Crypto("invalid Ed25519 public key".to_owned()))?;
            let sig = EdSignature::try_from(signature)
                .map_err(|_| CoreError::Crypto("invalid Ed25519 signature".to_owned()))?;
            verifying_key
                .verify_strict(signed_data, &sig)
                .map_err(|_| CoreError::Crypto("EdDSA signature verification failed".to_owned()))
        }
        _ => Err(CoreError::InvalidInput(
            "unsupported COSE key type or algorithm".to_owned(),
        )),
    }
}

pub fn verify_cose_assertion_signature(
    cose_public_key: &[u8],
    authenticator_data: &[u8],
    client_data_json: &[u8],
    signature: &[u8],
) -> Result<(), CoreError> {
    let client_hash: [u8; 32] = Sha256::digest(client_data_json).into();
    let mut signed = Vec::with_capacity(authenticator_data.len() + client_hash.len());
    signed.extend_from_slice(authenticator_data);
    signed.extend_from_slice(&client_hash);
    verify_cose_signature(cose_public_key, &signed, signature)
}
