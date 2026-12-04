use crate::crypto::keys::SymmetricKey;
use crate::error::CoreError;
use crate::secret::SecretBytes;
use aes::Aes256;
use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use cbc::cipher::block_padding::Pkcs7;
use cbc::cipher::{BlockModeDecrypt, BlockModeEncrypt, KeyIvInit};
use cbc::{Decryptor, Encryptor};
use hmac::{Hmac, KeyInit, Mac};
use sha2::Sha256;
use std::fmt;
use std::str::FromStr;
use zeroize::Zeroizing;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EncString {
    iv: [u8; Self::IV_LEN],
    ciphertext: Vec<u8>,
    mac: [u8; Self::MAC_LEN],
}

impl EncString {
    pub const TYPE_AES_CBC_256_HMAC_SHA256_B64: u8 = 2;
    pub const IV_LEN: usize = 16;
    pub const MAC_LEN: usize = 32;
    pub const BLOCK_LEN: usize = 16;

    pub fn from_parts(
        iv: [u8; Self::IV_LEN],
        ciphertext: Vec<u8>,
        mac: [u8; Self::MAC_LEN],
    ) -> Result<Self, CoreError> {
        validate_ciphertext_len(ciphertext.len())?;
        Ok(Self {
            iv,
            ciphertext,
            mac,
        })
    }

    pub fn parse(encoded: &str) -> Result<Self, CoreError> {
        let (type_prefix, payload) = encoded
            .split_once('.')
            .ok_or_else(|| CoreError::InvalidInput("missing EncString type prefix".to_owned()))?;
        if type_prefix != "2" {
            return Err(CoreError::InvalidInput(
                "unsupported EncString encryption type".to_owned(),
            ));
        }

        let mut parts = payload.split('|');
        let (Some(iv_b64), Some(ct_b64), Some(mac_b64), None) =
            (parts.next(), parts.next(), parts.next(), parts.next())
        else {
            return Err(CoreError::InvalidInput(
                "EncString type 2 must contain exactly 3 parts".to_owned(),
            ));
        };

        let iv_vec = STANDARD
            .decode(iv_b64)
            .map_err(|_| CoreError::InvalidInput("invalid base64 in EncString IV".to_owned()))?;
        let iv: [u8; Self::IV_LEN] = iv_vec
            .try_into()
            .map_err(|_| CoreError::InvalidInput("invalid EncString IV length".to_owned()))?;

        let ciphertext = STANDARD.decode(ct_b64).map_err(|_| {
            CoreError::InvalidInput("invalid base64 in EncString ciphertext".to_owned())
        })?;
        validate_ciphertext_len(ciphertext.len())?;

        let mac_vec = STANDARD
            .decode(mac_b64)
            .map_err(|_| CoreError::InvalidInput("invalid base64 in EncString MAC".to_owned()))?;
        let mac: [u8; Self::MAC_LEN] = mac_vec
            .try_into()
            .map_err(|_| CoreError::InvalidInput("invalid EncString MAC length".to_owned()))?;

        Ok(Self {
            iv,
            ciphertext,
            mac,
        })
    }

    pub fn encrypt(plaintext: &[u8], key: &SymmetricKey) -> Result<Self, CoreError> {
        let mut iv = [0_u8; Self::IV_LEN];
        getrandom::fill(&mut iv)
            .map_err(|err| CoreError::Crypto(format!("CSPRNG failure: {err}")))?;
        Self::encrypt_with_iv(plaintext, key, iv)
    }

    pub fn encrypt_with_iv(
        plaintext: &[u8],
        key: &SymmetricKey,
        iv: [u8; Self::IV_LEN],
    ) -> Result<Self, CoreError> {
        let padded_len = plaintext
            .len()
            .checked_div(Self::BLOCK_LEN)
            .and_then(|blocks| blocks.checked_add(1))
            .and_then(|blocks| blocks.checked_mul(Self::BLOCK_LEN))
            .ok_or_else(|| CoreError::InvalidInput("plaintext length overflow".to_owned()))?;

        let mut ciphertext = vec![0_u8; padded_len];
        let encrypted_len = Encryptor::<Aes256>::new_from_slices(key.enc_key(), &iv)
            .map_err(|_| CoreError::Crypto("invalid AES-256-CBC key or IV".to_owned()))?
            .encrypt_padded_b2b::<Pkcs7>(plaintext, &mut ciphertext)
            .map_err(|_| CoreError::Crypto("AES-256-CBC encryption failed".to_owned()))?
            .len();
        ciphertext.truncate(encrypted_len);

        let mac = compute_mac(key.mac_key(), &iv, &ciphertext)?;

        Ok(Self {
            iv,
            ciphertext,
            mac,
        })
    }

    pub fn decrypt(&self, key: &SymmetricKey) -> Result<SecretBytes, CoreError> {
        if self.iv.len() != Self::IV_LEN {
            return Err(CoreError::Crypto("invalid EncString IV length".to_owned()));
        }
        if self.mac.len() != Self::MAC_LEN {
            return Err(CoreError::Crypto("invalid EncString MAC length".to_owned()));
        }
        validate_ciphertext_len(self.ciphertext.len())?;

        verify_mac(key.mac_key(), &self.iv, &self.ciphertext, &self.mac)?;

        let mut buf = Zeroizing::new(vec![0_u8; self.ciphertext.len()]);
        let pt_len = Decryptor::<Aes256>::new_from_slices(key.enc_key(), &self.iv)
            .map_err(|_| CoreError::Crypto("invalid AES-256-CBC key or IV".to_owned()))?
            .decrypt_padded_b2b::<Pkcs7>(&self.ciphertext, &mut buf)
            .map_err(|_| CoreError::Crypto("invalid PKCS#7 padding".to_owned()))?
            .len();

        Ok(SecretBytes::new(buf[..pt_len].to_vec()))
    }

    #[must_use]
    pub fn iv(&self) -> &[u8; Self::IV_LEN] {
        &self.iv
    }

    #[must_use]
    pub fn ciphertext(&self) -> &[u8] {
        &self.ciphertext
    }

    #[must_use]
    pub fn mac(&self) -> &[u8; Self::MAC_LEN] {
        &self.mac
    }
}

impl FromStr for EncString {
    type Err = CoreError;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        Self::parse(s)
    }
}

impl fmt::Display for EncString {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "{}.{}|{}|{}",
            Self::TYPE_AES_CBC_256_HMAC_SHA256_B64,
            STANDARD.encode(self.iv),
            STANDARD.encode(&self.ciphertext),
            STANDARD.encode(self.mac),
        )
    }
}

fn validate_ciphertext_len(len: usize) -> Result<(), CoreError> {
    if len < EncString::BLOCK_LEN || !len.is_multiple_of(EncString::BLOCK_LEN) {
        return Err(CoreError::InvalidInput(
            "EncString ciphertext must be a non-empty multiple of 16 bytes".to_owned(),
        ));
    }
    Ok(())
}

fn compute_mac(
    mac_key: &[u8],
    iv: &[u8; EncString::IV_LEN],
    ciphertext: &[u8],
) -> Result<[u8; EncString::MAC_LEN], CoreError> {
    let mut ctx = <Hmac<Sha256> as KeyInit>::new_from_slice(mac_key)
        .map_err(|_| CoreError::Crypto("invalid HMAC-SHA256 key".to_owned()))?;
    Mac::update(&mut ctx, iv);
    Mac::update(&mut ctx, ciphertext);
    let digest = Mac::finalize(ctx).into_bytes();
    let mut mac = [0_u8; EncString::MAC_LEN];
    mac.copy_from_slice(&digest);
    Ok(mac)
}

fn verify_mac(
    mac_key: &[u8],
    iv: &[u8; EncString::IV_LEN],
    ciphertext: &[u8],
    expected_mac: &[u8; EncString::MAC_LEN],
) -> Result<(), CoreError> {
    let mut ctx = <Hmac<Sha256> as KeyInit>::new_from_slice(mac_key)
        .map_err(|_| CoreError::Crypto("invalid HMAC-SHA256 key".to_owned()))?;
    Mac::update(&mut ctx, iv);
    Mac::update(&mut ctx, ciphertext);
    Mac::verify_slice(ctx, expected_mac)
        .map_err(|_| CoreError::Crypto("MAC verification failed".to_owned()))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn test_symmetric_key() -> SymmetricKey {
        let enc = [
            0xce, 0x7c, 0xef, 0x59, 0xff, 0x86, 0x87, 0x64, 0xc5, 0xa2, 0x53, 0xeb, 0xd8, 0xbe,
            0x2d, 0x98, 0x82, 0x41, 0xeb, 0x56, 0x6b, 0xd4, 0x5e, 0x11, 0xc4, 0x23, 0xd5, 0x3f,
            0xdc, 0x78, 0xb0, 0x32,
        ];
        let mac = [
            0xbd, 0xbc, 0xe9, 0xc6, 0x6c, 0xe4, 0xfe, 0x44, 0xa4, 0xd3, 0x1d, 0x24, 0xfc, 0x61,
            0x0f, 0x83, 0xc6, 0x2e, 0x44, 0x95, 0x54, 0x82, 0xda, 0x7f, 0xae, 0x7f, 0x07, 0x70,
            0xd1, 0x1d, 0x58, 0xc3,
        ];
        SymmetricKey::from_enc_mac(&enc, &mac)
    }

    #[test]
    fn enc_string_golden_vectors_match_wire_format_and_decrypt() {
        let key = test_symmetric_key();
        let iv = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15];

        let cases: &[(&[u8], &str)] = &[
            (
                b"vault secret payload",
                "2.AAECAwQFBgcICQoLDA0ODw==|reSQyr5Z1ys0zwS/q8pWjOjAPWOhMfkP053ye8nB7nY=|suPPefVGn0mHPSRusfHtukOaHk6vzkk5jnL/xA1f5dM=",
            ),
            (
                b"",
                "2.AAECAwQFBgcICQoLDA0ODw==|aVs/6cjKr0DkOAS4toJWZA==|C3f3ejdzI5Oq/JtvSNfttr7ld1SEB8lsU6B1p9paoBg=",
            ),
            (
                b"0123456789abcdef",
                "2.AAECAwQFBgcICQoLDA0ODw==|iZYfNDNjEg28ujbU4hGBcoAYWtEJct3khV/3Hd/hRBo=|Q40w4pBocoyjbNhduHNEOJLZ+eRneGZIut+yMMDqOcY=",
            ),
        ];

        for &(plaintext, expected_wire) in cases {
            let encrypted = EncString::encrypt_with_iv(plaintext, &key, iv).unwrap();
            assert_eq!(encrypted.to_string(), expected_wire);

            let parsed: EncString = expected_wire.parse().unwrap();
            assert_eq!(parsed, encrypted);

            let decrypted = parsed.decrypt(&key).unwrap();
            assert_eq!(decrypted.expose_secret(), plaintext);
        }
    }

    #[test]
    fn enc_string_csprng_roundtrip_including_empty_and_multiblock() {
        let key = SymmetricKey::generate().unwrap();
        let long_payload = vec![0x5a_u8; 257];
        let samples: &[&[u8]] = &[
            b"",
            b"a",
            b"0123456789abcdef",
            b"0123456789abcdef0",
            &long_payload,
        ];

        for &plaintext in samples {
            let enc_a = EncString::encrypt(plaintext, &key).unwrap();
            let enc_b = EncString::encrypt(plaintext, &key).unwrap();
            assert_ne!(enc_a.iv(), enc_b.iv());

            let wire = enc_a.to_string();
            let parsed = EncString::parse(&wire).unwrap();
            let decrypted = parsed.decrypt(&key).unwrap();
            assert_eq!(decrypted.expose_secret(), plaintext);
        }
    }

    #[test]
    fn enc_string_detects_tampered_iv_ciphertext_and_mac() {
        let key = test_symmetric_key();
        let original = EncString::encrypt(b"sensitive entry password", &key).unwrap();

        let mut bad_iv = *original.iv();
        bad_iv[0] ^= 0x01;
        let tampered_iv =
            EncString::from_parts(bad_iv, original.ciphertext().to_vec(), *original.mac()).unwrap();
        let tampered_iv_wire = EncString::parse(&tampered_iv.to_string()).unwrap();
        assert_eq!(
            tampered_iv_wire.decrypt(&key),
            Err(CoreError::Crypto("MAC verification failed".to_owned()))
        );

        let mut bad_ct = original.ciphertext().to_vec();
        bad_ct[0] ^= 0x80;
        let tampered_ct = EncString::from_parts(*original.iv(), bad_ct, *original.mac()).unwrap();
        let tampered_ct_wire = EncString::parse(&tampered_ct.to_string()).unwrap();
        assert_eq!(
            tampered_ct_wire.decrypt(&key),
            Err(CoreError::Crypto("MAC verification failed".to_owned()))
        );

        let mut bad_mac = *original.mac();
        bad_mac[31] ^= 0x01;
        let tampered_mac =
            EncString::from_parts(*original.iv(), original.ciphertext().to_vec(), bad_mac).unwrap();
        let tampered_mac_wire = EncString::parse(&tampered_mac.to_string()).unwrap();
        assert_eq!(
            tampered_mac_wire.decrypt(&key),
            Err(CoreError::Crypto("MAC verification failed".to_owned()))
        );

        let mut enc_only = [0_u8; 32];
        enc_only.copy_from_slice(key.enc_key());
        let mut mac_only = [0_u8; 32];
        mac_only.copy_from_slice(key.mac_key());

        let wrong_mac_key = SymmetricKey::from_enc_mac(&enc_only, &[0x44; 32]);
        assert_eq!(
            original.decrypt(&wrong_mac_key),
            Err(CoreError::Crypto("MAC verification failed".to_owned()))
        );

        let deterministic =
            EncString::encrypt_with_iv(b"sensitive entry password", &key, [7; 16]).unwrap();
        let wrong_enc_key = SymmetricKey::from_enc_mac(&[0x55; 32], &mac_only);
        assert_eq!(
            deterministic.decrypt(&wrong_enc_key),
            Err(CoreError::Crypto("invalid PKCS#7 padding".to_owned()))
        );
    }

    #[test]
    fn enc_string_verifies_mac_before_checking_pkcs7_padding() {
        let key = test_symmetric_key();
        let iv = [0_u8; 16];
        let invalid_padding_ct = vec![0_u8; 16];
        let bogus_mac = [0xff_u8; 32];

        let unauthenticated =
            EncString::from_parts(iv, invalid_padding_ct.clone(), bogus_mac).unwrap();
        assert_eq!(
            unauthenticated.decrypt(&key),
            Err(CoreError::Crypto("MAC verification failed".to_owned()))
        );

        let valid_mac = compute_mac(key.mac_key(), &iv, &invalid_padding_ct).unwrap();
        let authenticated_bad_padding =
            EncString::from_parts(iv, invalid_padding_ct, valid_mac).unwrap();
        assert_eq!(
            authenticated_bad_padding.decrypt(&key),
            Err(CoreError::Crypto("invalid PKCS#7 padding".to_owned()))
        );
    }

    #[test]
    fn enc_string_rejects_malformed_wire_strings() {
        let valid_iv = STANDARD.encode([0_u8; 16]);
        let valid_ct = STANDARD.encode([0_u8; 16]);
        let valid_mac = STANDARD.encode([0_u8; 32]);
        let short_iv = STANDARD.encode([0_u8; 15]);
        let short_mac = STANDARD.encode([0_u8; 31]);
        let unaligned_ct = STANDARD.encode([0_u8; 17]);
        let empty_b64 = STANDARD.encode([]);

        let malformed = [
            String::new(),
            "2".to_owned(),
            format!("0.{valid_iv}|{valid_ct}|{valid_mac}"),
            format!("4.{valid_iv}"),
            format!("2.{valid_iv}|{valid_ct}"),
            format!("2.{valid_iv}|{valid_ct}|{valid_mac}|extra"),
            format!(" 2.{valid_iv}|{valid_ct}|{valid_mac}"),
            format!("2.{valid_iv}|{valid_ct}|{valid_mac} "),
            format!(
                "2.{}|{valid_ct}|{valid_mac}",
                valid_iv.trim_end_matches('=')
            ),
            format!("2.not!base64|{valid_ct}|{valid_mac}"),
            format!("2.{valid_iv}|not!base64|{valid_mac}"),
            format!("2.{valid_iv}|{valid_ct}|not!base64"),
            format!("2.{short_iv}|{valid_ct}|{valid_mac}"),
            format!("2.{valid_iv}|{empty_b64}|{valid_mac}"),
            format!("2.{valid_iv}|{unaligned_ct}|{valid_mac}"),
            format!("2.{valid_iv}|{valid_ct}|{short_mac}"),
        ];

        for candidate in malformed {
            assert!(
                matches!(
                    EncString::parse(&candidate),
                    Err(CoreError::InvalidInput(_))
                ),
                "expected InvalidInput for malformed EncString"
            );
        }
    }
}
