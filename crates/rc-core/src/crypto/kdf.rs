use crate::crypto::keys::{MasterKey, SymmetricKey};
use crate::error::CoreError;
use crate::secret::SecretString;
use argon2::{Algorithm, Argon2, Params, Version};
use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use hkdf::Hkdf;
use pbkdf2::pbkdf2_hmac;
use sha2::{Digest, Sha256};
use zeroize::Zeroizing;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KdfConfig {
    Pbkdf2 {
        iterations: u32,
    },
    Argon2id {
        iterations: u32,
        memory_mb: u32,
        parallelism: u32,
    },
}

impl KdfConfig {
    pub const PBKDF2_TYPE: u8 = 0;
    pub const ARGON2ID_TYPE: u8 = 1;

    pub fn from_prelogin(
        kdf_type: u8,
        iterations: u32,
        memory_mb: Option<u32>,
        parallelism: Option<u32>,
    ) -> Result<Self, CoreError> {
        let config = match kdf_type {
            Self::PBKDF2_TYPE => Self::Pbkdf2 { iterations },
            Self::ARGON2ID_TYPE => {
                let memory_mb = memory_mb.ok_or_else(|| {
                    CoreError::InvalidInput("missing memory_mb for Argon2id".to_owned())
                })?;
                let parallelism = parallelism.ok_or_else(|| {
                    CoreError::InvalidInput("missing parallelism for Argon2id".to_owned())
                })?;
                Self::Argon2id {
                    iterations,
                    memory_mb,
                    parallelism,
                }
            }
            _ => {
                return Err(CoreError::InvalidInput(format!(
                    "unsupported KDF type: {kdf_type}"
                )));
            }
        };
        config.validate()?;
        Ok(config)
    }

    #[must_use]
    pub const fn kdf_type(&self) -> u8 {
        match self {
            Self::Pbkdf2 { .. } => Self::PBKDF2_TYPE,
            Self::Argon2id { .. } => Self::ARGON2ID_TYPE,
        }
    }

    pub fn validate(&self) -> Result<(), CoreError> {
        match *self {
            Self::Pbkdf2 { iterations } => check_range(
                "PBKDF2 iterations",
                iterations,
                PBKDF2_MIN_ITERATIONS,
                PBKDF2_MAX_ITERATIONS,
            ),
            Self::Argon2id {
                iterations,
                memory_mb,
                parallelism,
            } => {
                check_range(
                    "Argon2id iterations",
                    iterations,
                    ARGON2_MIN_ITERATIONS,
                    ARGON2_MAX_ITERATIONS,
                )?;
                check_range(
                    "Argon2id memory_mb",
                    memory_mb,
                    ARGON2_MIN_MEMORY_MB,
                    ARGON2_MAX_MEMORY_MB,
                )?;
                check_range(
                    "Argon2id parallelism",
                    parallelism,
                    ARGON2_MIN_PARALLELISM,
                    ARGON2_MAX_PARALLELISM,
                )?;
                let _ = argon2_params(iterations, memory_mb, parallelism)?;
                Ok(())
            }
        }
    }
}

pub const PBKDF2_MIN_ITERATIONS: u32 = 5_000;
pub const PBKDF2_MAX_ITERATIONS: u32 = 2_000_000;
pub const ARGON2_MIN_ITERATIONS: u32 = 2;
pub const ARGON2_MAX_ITERATIONS: u32 = 10;
pub const ARGON2_MIN_MEMORY_MB: u32 = 16;
pub const ARGON2_MAX_MEMORY_MB: u32 = 1024;
pub const ARGON2_MIN_PARALLELISM: u32 = 1;
pub const ARGON2_MAX_PARALLELISM: u32 = 16;

fn check_range(name: &str, value: u32, min: u32, max: u32) -> Result<(), CoreError> {
    if value < min {
        return Err(CoreError::InvalidInput(format!(
            "KDF downgrade refused: {name} {value} is below the minimum {min}"
        )));
    }
    if value > max {
        return Err(CoreError::InvalidInput(format!(
            "KDF parameters refused: {name} {value} exceeds the maximum {max}"
        )));
    }
    Ok(())
}

fn argon2_params(iterations: u32, memory_mb: u32, parallelism: u32) -> Result<Params, CoreError> {
    let m_cost = memory_mb
        .checked_mul(1024)
        .ok_or_else(|| CoreError::InvalidInput("Argon2id memory_mb overflows KiB".to_owned()))?;
    Params::new(m_cost, iterations, parallelism, Some(MasterKey::LEN))
        .map_err(|err| CoreError::InvalidInput(format!("invalid Argon2id parameters: {err}")))
}

#[must_use]
pub fn normalize_email(email: &str) -> String {
    email.trim().to_lowercase()
}

pub fn derive_master_key(
    master_password: &SecretString,
    email: &str,
    config: KdfConfig,
) -> Result<MasterKey, CoreError> {
    config.validate()?;
    let normalized_email = normalize_email(email);
    let mut key = Zeroizing::new([0_u8; MasterKey::LEN]);

    match config {
        KdfConfig::Pbkdf2 { iterations } => {
            pbkdf2_hmac::<Sha256>(
                master_password.expose_secret().as_bytes(),
                normalized_email.as_bytes(),
                iterations,
                &mut *key,
            );
        }
        KdfConfig::Argon2id {
            iterations,
            memory_mb,
            parallelism,
        } => {
            let params = argon2_params(iterations, memory_mb, parallelism)?;
            let salt = Sha256::digest(normalized_email.as_bytes());
            Argon2::new(Algorithm::Argon2id, Version::V0x13, params)
                .hash_password_into(master_password.expose_secret().as_bytes(), &salt, &mut *key)
                .map_err(|err| CoreError::Crypto(format!("Argon2id derivation failed: {err}")))?;
        }
    }

    Ok(MasterKey::from_zeroizing(key))
}

#[must_use]
pub fn derive_master_password_hash(
    master_key: &MasterKey,
    master_password: &SecretString,
) -> SecretString {
    let mut hash = Zeroizing::new([0_u8; 32]);
    pbkdf2_hmac::<Sha256>(
        master_key.as_bytes(),
        master_password.expose_secret().as_bytes(),
        1,
        &mut *hash,
    );
    SecretString::from(STANDARD.encode(*hash))
}

pub fn stretch_master_key(master_key: &MasterKey) -> Result<SymmetricKey, CoreError> {
    let hk = Hkdf::<Sha256>::from_prk(master_key.as_bytes())
        .map_err(|_| CoreError::Crypto("invalid master key length for HKDF-SHA256".to_owned()))?;
    let mut enc_key = Zeroizing::new([0_u8; SymmetricKey::ENC_KEY_LEN]);
    let mut mac_key = Zeroizing::new([0_u8; SymmetricKey::MAC_KEY_LEN]);
    hk.expand(b"enc", &mut *enc_key)
        .map_err(|_| CoreError::Crypto("HKDF expand failed for enc key".to_owned()))?;
    hk.expand(b"mac", &mut *mac_key)
        .map_err(|_| CoreError::Crypto("HKDF expand failed for mac key".to_owned()))?;
    Ok(SymmetricKey::from_enc_mac(&enc_key, &mac_key))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn decode_hex_32(hex: &str) -> [u8; 32] {
        assert_eq!(hex.len(), 64);
        let mut out = [0_u8; 32];
        for (i, slot) in out.iter_mut().enumerate() {
            let chunk = &hex[i * 2..i * 2 + 2];
            *slot = u8::from_str_radix(chunk, 16).unwrap();
        }
        out
    }

    #[test]
    fn email_normalization_trims_and_lowercases() {
        assert_eq!(
            normalize_email("  Alice.Example@Bitwarden.COM \n"),
            "alice.example@bitwarden.com"
        );
        assert_eq!(normalize_email("\tUSER@EXAMPLE.ORG  "), "user@example.org");
    }

    #[test]
    fn pbkdf2_master_key_login_hash_and_hkdf_stretch_golden_vector() {
        let password = SecretString::new("correct horse battery staple");
        let email = "  Alice.Example@Bitwarden.COM \n";
        let config = KdfConfig::Pbkdf2 { iterations: 5000 };

        let master_key = derive_master_key(&password, email, config).unwrap();
        let expected_mk =
            decode_hex_32("639d8ac49bbf394c724bf0b87732ae015f631d45d14f0ad5d4cb0baecf484e37");
        assert_eq!(master_key, MasterKey::from_bytes(expected_mk));

        let login_hash = derive_master_password_hash(&master_key, &password);
        assert_eq!(
            login_hash,
            SecretString::new("fQv7aTY1M8PdzmmzAnCfcsxc3xUXI5Ea0nlHraNhoWY=")
        );

        let stretched = stretch_master_key(&master_key).unwrap();
        let expected_enc =
            decode_hex_32("4b0e303459b73be2172ef3dde28a9d21d69ad6fbd4405f5e25d765f0ebf0b5f3");
        let expected_mac =
            decode_hex_32("5d98e5bbf6466519876b9f2c227c8046f80d1227a0b9a2189d6afd4c97faf25c");
        assert_eq!(
            stretched,
            SymmetricKey::from_enc_mac(&expected_enc, &expected_mac)
        );
    }

    #[test]
    fn pbkdf2_600k_iterations_golden_vector() {
        let password = SecretString::new("password");
        let master_key = derive_master_key(
            &password,
            "user@example.com",
            KdfConfig::Pbkdf2 {
                iterations: 600_000,
            },
        )
        .unwrap();
        let expected_mk =
            decode_hex_32("81be19a9c170df7152970ab88d3bef6de90595ed232b873a876869d68a780d68");
        assert_eq!(master_key, MasterKey::from_bytes(expected_mk));
    }

    #[test]
    fn argon2id_master_key_login_hash_and_stretch_golden_vector() {
        let password = SecretString::new("argon2-master-password");
        let email = "  Bob@Example.ORG  ";
        let config = KdfConfig::Argon2id {
            iterations: 2,
            memory_mb: 16,
            parallelism: 2,
        };

        let master_key = derive_master_key(&password, email, config).unwrap();
        let expected_mk =
            decode_hex_32("77d64c54a9ba99b1ef821e9ff308dd341d0a64635488c21f00f49365c38a1af8");
        assert_eq!(master_key, MasterKey::from_bytes(expected_mk));

        let login_hash = derive_master_password_hash(&master_key, &password);
        assert_eq!(
            login_hash,
            SecretString::new("s/xKrfetpFm1gmb9qeQLVDAgjrHr4kM3+TbCQVLCBdU=")
        );

        let stretched = stretch_master_key(&master_key).unwrap();
        let expected_enc =
            decode_hex_32("4540f3e327991f6ed4347094b0197612b9c28b815d372428b6b4092475540c18");
        let expected_mac =
            decode_hex_32("ca8e1134ef7c0df30a598121eda8367fe79c76c971d624ad6776c05c0a8d9854");
        assert_eq!(
            stretched,
            SymmetricKey::from_enc_mac(&expected_enc, &expected_mac)
        );
    }

    #[test]
    fn argon2id_bitwarden_default_params_golden_vector() {
        let password = SecretString::new("bitwarden-default-params");
        let master_key = derive_master_key(
            &password,
            "default@example.com",
            KdfConfig::Argon2id {
                iterations: 3,
                memory_mb: 64,
                parallelism: 4,
            },
        )
        .unwrap();
        let expected_mk =
            decode_hex_32("46a631d33be2fac2cb5e3babc8e53aaa84e9891dde39e578132881bee5a2e01c");
        assert_eq!(master_key, MasterKey::from_bytes(expected_mk));
    }

    fn argon(iterations: u32, memory_mb: u32, parallelism: u32) -> KdfConfig {
        KdfConfig::Argon2id {
            iterations,
            memory_mb,
            parallelism,
        }
    }

    #[test]
    fn pbkdf2_bounds_are_enforced() {
        assert!(KdfConfig::from_prelogin(0, 4999, None, None).is_err());
        assert!(KdfConfig::from_prelogin(0, 5000, None, None).is_ok());
        assert!(KdfConfig::from_prelogin(0, 2_000_000, None, None).is_ok());
        assert!(KdfConfig::from_prelogin(0, 2_000_001, None, None).is_err());
        assert!(KdfConfig::from_prelogin(0, 1, None, None).is_err());
        assert!(KdfConfig::from_prelogin(0, 0, None, None).is_err());
    }

    #[test]
    fn argon2id_floors_and_ceilings_are_enforced() {
        let ok = |i, m, p| argon(i, m, p).validate().is_ok();
        assert!(ok(2, 16, 1));
        assert!(ok(10, 1024, 16));
        assert!(!ok(1, 16, 1));
        assert!(!ok(11, 16, 1));
        assert!(!ok(2, 15, 1));
        assert!(!ok(2, 1025, 1));
        assert!(!ok(2, 16, 0));
        assert!(!ok(2, 16, 17));
        assert!(KdfConfig::from_prelogin(1, 1, Some(16), Some(1)).is_err());
        assert!(KdfConfig::from_prelogin(1, 2, Some(16), Some(1)).is_ok());
    }

    #[test]
    fn derive_master_key_refuses_weak_parameters() {
        let pw = SecretString::new("pw");
        let err = derive_master_key(&pw, "u@example.com", KdfConfig::Pbkdf2 { iterations: 1 })
            .unwrap_err();
        let message = err.to_string();
        assert!(message.contains("PBKDF2 iterations"));
        assert!(message.contains("downgrade refused"));
    }

    #[test]
    fn kdf_rejects_invalid_and_missing_parameters() {
        let pw = SecretString::new("pw");
        let email = "user@example.com";

        let invalid_configs = [
            KdfConfig::Pbkdf2 { iterations: 0 },
            argon(0, 16, 1),
            argon(2, 0, 1),
            argon(2, 16, 0),
            argon(2, u32::MAX, 1),
            argon(2, 16, 200),
        ];

        for config in invalid_configs {
            assert!(matches!(
                derive_master_key(&pw, email, config),
                Err(CoreError::InvalidInput(_))
            ));
        }

        assert!(matches!(
            KdfConfig::from_prelogin(2, 5000, None, None),
            Err(CoreError::InvalidInput(_))
        ));
        assert!(matches!(
            KdfConfig::from_prelogin(1, 3, None, Some(4)),
            Err(CoreError::InvalidInput(_))
        ));
        assert!(matches!(
            KdfConfig::from_prelogin(1, 3, Some(64), None),
            Err(CoreError::InvalidInput(_))
        ));
        assert_eq!(
            KdfConfig::from_prelogin(0, 600_000, None, None)
                .unwrap()
                .kdf_type(),
            0
        );
        assert_eq!(
            KdfConfig::from_prelogin(1, 3, Some(64), Some(4))
                .unwrap()
                .kdf_type(),
            1
        );
    }
}
