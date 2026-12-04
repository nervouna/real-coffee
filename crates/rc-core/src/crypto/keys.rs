use crate::crypto::EncString;
use crate::error::CoreError;
use crate::secret::SecretBytes;
use std::fmt;
use subtle::ConstantTimeEq;
use zeroize::{ZeroizeOnDrop, Zeroizing};

#[derive(Clone)]
pub struct MasterKey(Zeroizing<[u8; Self::LEN]>);

impl MasterKey {
    pub const LEN: usize = 32;

    #[must_use]
    pub fn from_bytes(bytes: [u8; Self::LEN]) -> Self {
        Self(Zeroizing::new(bytes))
    }

    pub(crate) fn from_zeroizing(bytes: Zeroizing<[u8; Self::LEN]>) -> Self {
        Self(bytes)
    }

    pub fn try_from_slice(bytes: &[u8]) -> Result<Self, CoreError> {
        if bytes.len() != Self::LEN {
            return Err(CoreError::InvalidInput(format!(
                "invalid master key length: expected {}, got {}",
                Self::LEN,
                bytes.len()
            )));
        }
        let mut buf = Zeroizing::new([0_u8; Self::LEN]);
        buf.copy_from_slice(bytes);
        Ok(Self(buf))
    }

    #[must_use]
    pub fn as_bytes(&self) -> &[u8; Self::LEN] {
        &self.0
    }

    #[must_use]
    pub fn to_secret_bytes(&self) -> SecretBytes {
        SecretBytes::new(self.0.to_vec())
    }
}

impl ZeroizeOnDrop for MasterKey {}

impl fmt::Debug for MasterKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("[REDACTED]")
    }
}

impl fmt::Display for MasterKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("[REDACTED]")
    }
}

impl PartialEq for MasterKey {
    fn eq(&self, other: &Self) -> bool {
        bool::from(self.0.as_slice().ct_eq(other.0.as_slice()))
    }
}

impl Eq for MasterKey {}

#[derive(Clone)]
pub struct SymmetricKey(Zeroizing<[u8; Self::LEN]>);

impl SymmetricKey {
    pub const ENC_KEY_LEN: usize = 32;
    pub const MAC_KEY_LEN: usize = 32;
    pub const LEN: usize = Self::ENC_KEY_LEN + Self::MAC_KEY_LEN;

    #[must_use]
    pub fn from_bytes(bytes: [u8; Self::LEN]) -> Self {
        Self(Zeroizing::new(bytes))
    }

    #[must_use]
    pub fn from_enc_mac(
        enc_key: &[u8; Self::ENC_KEY_LEN],
        mac_key: &[u8; Self::MAC_KEY_LEN],
    ) -> Self {
        let mut buf = Zeroizing::new([0_u8; Self::LEN]);
        let (enc_slot, mac_slot) = buf.split_at_mut(Self::ENC_KEY_LEN);
        enc_slot.copy_from_slice(enc_key);
        mac_slot.copy_from_slice(mac_key);
        Self(buf)
    }

    pub fn try_from_slice(bytes: &[u8]) -> Result<Self, CoreError> {
        if bytes.len() != Self::LEN {
            return Err(CoreError::InvalidInput(format!(
                "invalid symmetric key length: expected {}, got {}",
                Self::LEN,
                bytes.len()
            )));
        }
        let mut buf = Zeroizing::new([0_u8; Self::LEN]);
        buf.copy_from_slice(bytes);
        Ok(Self(buf))
    }

    pub fn generate() -> Result<Self, CoreError> {
        let mut buf = Zeroizing::new([0_u8; Self::LEN]);
        getrandom::fill(&mut *buf)
            .map_err(|err| CoreError::Crypto(format!("CSPRNG failure: {err}")))?;
        Ok(Self(buf))
    }

    #[must_use]
    pub fn as_bytes(&self) -> &[u8; Self::LEN] {
        &self.0
    }

    #[must_use]
    pub fn enc_key(&self) -> &[u8] {
        let (enc, _) = self.0.split_at(Self::ENC_KEY_LEN);
        enc
    }

    #[must_use]
    pub fn mac_key(&self) -> &[u8] {
        let (_, mac) = self.0.split_at(Self::ENC_KEY_LEN);
        mac
    }

    #[must_use]
    pub fn to_secret_bytes(&self) -> SecretBytes {
        SecretBytes::new(self.0.to_vec())
    }

    pub fn from_secret_bytes(secret: &SecretBytes) -> Result<Self, CoreError> {
        Self::try_from_slice(secret.expose_secret())
    }
}

impl ZeroizeOnDrop for SymmetricKey {}

impl fmt::Debug for SymmetricKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("[REDACTED]")
    }
}

impl fmt::Display for SymmetricKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("[REDACTED]")
    }
}

impl PartialEq for SymmetricKey {
    fn eq(&self, other: &Self) -> bool {
        bool::from(self.0.as_slice().ct_eq(other.0.as_slice()))
    }
}

impl Eq for SymmetricKey {}

#[derive(Clone, PartialEq, Eq)]
pub struct UserKey(SymmetricKey);

impl UserKey {
    pub const LEN: usize = SymmetricKey::LEN;

    #[must_use]
    pub fn from_bytes(bytes: [u8; Self::LEN]) -> Self {
        Self(SymmetricKey::from_bytes(bytes))
    }

    pub fn try_from_slice(bytes: &[u8]) -> Result<Self, CoreError> {
        SymmetricKey::try_from_slice(bytes).map(Self)
    }

    pub fn generate() -> Result<Self, CoreError> {
        SymmetricKey::generate().map(Self)
    }

    pub fn decrypt(
        encrypted_key: &EncString,
        stretched_master_key: &SymmetricKey,
    ) -> Result<Self, CoreError> {
        let raw = encrypted_key.decrypt(stretched_master_key)?;
        let raw_bytes = raw.expose_secret();
        if raw_bytes.len() != Self::LEN {
            return Err(CoreError::Crypto(format!(
                "invalid decrypted user key length: expected {}, got {}",
                Self::LEN,
                raw_bytes.len()
            )));
        }
        let mut buf = Zeroizing::new([0_u8; Self::LEN]);
        buf.copy_from_slice(raw_bytes);
        Ok(Self(SymmetricKey(buf)))
    }

    pub fn encrypt(&self, stretched_master_key: &SymmetricKey) -> Result<EncString, CoreError> {
        EncString::encrypt(self.0.as_bytes(), stretched_master_key)
    }

    pub fn encrypt_with_iv(
        &self,
        stretched_master_key: &SymmetricKey,
        iv: [u8; 16],
    ) -> Result<EncString, CoreError> {
        EncString::encrypt_with_iv(self.0.as_bytes(), stretched_master_key, iv)
    }

    pub fn from_secret_bytes(secret: &SecretBytes) -> Result<Self, CoreError> {
        Self::try_from_slice(secret.expose_secret())
    }

    #[must_use]
    pub fn to_secret_bytes(&self) -> SecretBytes {
        self.0.to_secret_bytes()
    }

    #[must_use]
    pub fn as_symmetric_key(&self) -> &SymmetricKey {
        &self.0
    }

    #[must_use]
    pub fn as_bytes(&self) -> &[u8; Self::LEN] {
        self.0.as_bytes()
    }
}

impl AsRef<SymmetricKey> for UserKey {
    fn as_ref(&self) -> &SymmetricKey {
        &self.0
    }
}

impl ZeroizeOnDrop for UserKey {}

impl fmt::Debug for UserKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("[REDACTED]")
    }
}

impl fmt::Display for UserKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("[REDACTED]")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn assert_zeroize_on_drop<T: ZeroizeOnDrop>() {}

    #[test]
    fn keys_implement_zeroize_on_drop() {
        assert_zeroize_on_drop::<MasterKey>();
        assert_zeroize_on_drop::<SymmetricKey>();
        assert_zeroize_on_drop::<UserKey>();
    }

    #[test]
    fn key_types_redact_debug_and_display() {
        let master = MasterKey::from_bytes([0xab; MasterKey::LEN]);
        let sym = SymmetricKey::from_bytes([0xcd; SymmetricKey::LEN]);
        let user = UserKey::from_bytes([0xef; UserKey::LEN]);

        for formatted in [
            format!("{master:?}"),
            format!("{master}"),
            format!("{sym:?}"),
            format!("{sym}"),
            format!("{user:?}"),
            format!("{user}"),
        ] {
            assert_eq!(formatted, "[REDACTED]");
        }
    }

    #[test]
    fn key_equality_and_slice_validation() {
        let a = MasterKey::from_bytes([0x11; MasterKey::LEN]);
        let b = MasterKey::from_bytes([0x11; MasterKey::LEN]);
        let mut different = [0x11; MasterKey::LEN];
        different[31] = 0x12;
        let c = MasterKey::from_bytes(different);
        assert_eq!(a, b);
        assert_ne!(a, c);

        assert!(MasterKey::try_from_slice(&[0_u8; 31]).is_err());
        assert!(SymmetricKey::try_from_slice(&[0_u8; 63]).is_err());
        assert!(UserKey::try_from_slice(&[0_u8; 65]).is_err());
    }

    #[test]
    fn symmetric_key_splits_enc_and_mac_keys() {
        let enc = [0x01; 32];
        let mac = [0x02; 32];
        let sym = SymmetricKey::from_enc_mac(&enc, &mac);
        assert_eq!(sym.enc_key(), &enc);
        assert_eq!(sym.mac_key(), &mac);

        let sb = sym.to_secret_bytes();
        let restored = SymmetricKey::from_secret_bytes(&sb).unwrap();
        assert_eq!(sym, restored);
    }

    #[test]
    fn user_key_generate_wrap_unwrap_and_secret_bytes_roundtrip() {
        let stretched = SymmetricKey::generate().unwrap();
        let user_key = UserKey::generate().unwrap();
        let other = UserKey::generate().unwrap();
        assert_ne!(user_key, other);

        let wrapped = user_key.encrypt(&stretched).unwrap();
        let unwrapped = UserKey::decrypt(&wrapped, &stretched).unwrap();
        assert_eq!(user_key, unwrapped);

        let serialized = user_key.to_secret_bytes();
        assert_eq!(serialized.len(), UserKey::LEN);
        let deserialized = UserKey::from_secret_bytes(&serialized).unwrap();
        assert_eq!(user_key, deserialized);

        let wrong_len_payload = EncString::encrypt(&[0_u8; 32], &stretched).unwrap();
        assert!(matches!(
            UserKey::decrypt(&wrong_len_payload, &stretched),
            Err(CoreError::Crypto(_))
        ));

        let wrong_key = SymmetricKey::generate().unwrap();
        assert!(matches!(
            UserKey::decrypt(&wrapped, &wrong_key),
            Err(CoreError::Crypto(_))
        ));
    }

    #[test]
    fn user_key_matches_golden_wrap_vector() {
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
        let stretched = SymmetricKey::from_enc_mac(&enc, &mac);
        let raw: [u8; 64] = std::array::from_fn(|i| u8::try_from(i).unwrap());
        let user_key = UserKey::from_bytes(raw);
        let iv = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15];

        let expected = concat!(
            "2.AAECAwQFBgcICQoLDA0ODw==|",
            "MmwByc6jwaa1PsI5Tyu7hdD1I2uHvAL/ia+XPKWG73ecH4pftYNprN7Twmmr1/YEg8oJZJ1WH7EY5GbnjfNEaC6LYUIdtpEdA+5U9bUe76w=|",
            "3ijlPB0xtF4+kw3FPTGfTYzIDNeM1QdNUEqPhw0k/I0="
        );
        let encrypted = user_key.encrypt_with_iv(&stretched, iv).unwrap();
        assert_eq!(encrypted.to_string(), expected);

        let parsed = EncString::parse(expected).unwrap();
        let decrypted = UserKey::decrypt(&parsed, &stretched).unwrap();
        assert_eq!(decrypted, user_key);
    }

    #[test]
    fn user_key_encrypts_and_decrypts_vault_item_end_to_end() {
        let user_key = UserKey::generate().unwrap();
        let item_secret = b"hunter2-vault-item-password";
        let encrypted_item = EncString::encrypt(item_secret, user_key.as_ref()).unwrap();
        let decrypted_item = encrypted_item.decrypt(user_key.as_symmetric_key()).unwrap();
        assert_eq!(decrypted_item.expose_secret(), item_secret);
    }
}
