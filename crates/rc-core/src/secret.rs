use std::fmt;
use subtle::ConstantTimeEq;
use zeroize::Zeroizing;

#[derive(Clone)]
pub struct SecretString(Zeroizing<String>);

impl SecretString {
    #[must_use]
    pub fn new(value: impl Into<String>) -> Self {
        Self(Zeroizing::new(value.into()))
    }

    #[must_use]
    pub fn expose_secret(&self) -> &str {
        self.0.as_str()
    }

    #[must_use]
    pub fn len(&self) -> usize {
        self.0.len()
    }

    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }
}

impl From<String> for SecretString {
    fn from(value: String) -> Self {
        Self(Zeroizing::new(value))
    }
}

impl fmt::Debug for SecretString {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("[REDACTED]")
    }
}

impl fmt::Display for SecretString {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("[REDACTED]")
    }
}

impl PartialEq for SecretString {
    fn eq(&self, other: &Self) -> bool {
        bool::from(self.0.as_bytes().ct_eq(other.0.as_bytes()))
    }
}

impl Eq for SecretString {}

#[derive(Clone)]
pub struct SecretBytes(Zeroizing<Vec<u8>>);

impl SecretBytes {
    #[must_use]
    pub fn new(value: impl Into<Vec<u8>>) -> Self {
        Self(Zeroizing::new(value.into()))
    }

    #[must_use]
    pub fn expose_secret(&self) -> &[u8] {
        self.0.as_slice()
    }

    #[must_use]
    pub fn len(&self) -> usize {
        self.0.len()
    }

    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }
}

impl From<Vec<u8>> for SecretBytes {
    fn from(value: Vec<u8>) -> Self {
        Self(Zeroizing::new(value))
    }
}

impl fmt::Debug for SecretBytes {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("[REDACTED]")
    }
}

impl fmt::Display for SecretBytes {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("[REDACTED]")
    }
}

impl PartialEq for SecretBytes {
    fn eq(&self, other: &Self) -> bool {
        bool::from(self.0.as_slice().ct_eq(other.0.as_slice()))
    }
}

impl Eq for SecretBytes {}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn secret_string_redacts_debug_and_display() {
        let secret = SecretString::new("super-secret-password");
        let debug = format!("{secret:?}");
        let display = format!("{secret}");
        assert_eq!(debug, "[REDACTED]");
        assert_eq!(display, "[REDACTED]");
        assert!(!debug.contains("super-secret-password"));
        assert!(!display.contains("super-secret-password"));
    }

    #[test]
    fn secret_string_exposes_inner_value() {
        let secret = SecretString::from("my-master-key".to_owned());
        assert_eq!(secret.expose_secret(), "my-master-key");
        assert_eq!(secret.len(), 13);
        assert!(!secret.is_empty());
        assert!(SecretString::new("").is_empty());
    }

    #[test]
    fn secret_string_equality_handles_same_and_differing_lengths() {
        let a = SecretString::new("alpha-token");
        let b = SecretString::new("alpha-token");
        let c = SecretString::new("alpha-tokeX");
        let d = SecretString::new("alpha");
        let empty1 = SecretString::new("");
        let empty2 = SecretString::new("");

        assert_eq!(a, b);
        assert_ne!(a, c);
        assert_ne!(a, d);
        assert_ne!(d, a);
        assert_ne!(a, empty1);
        assert_eq!(empty1, empty2);
    }

    #[test]
    fn secret_bytes_redacts_debug_and_display() {
        let secret = SecretBytes::new(vec![0xde, 0xad, 0xbe, 0xef]);
        let debug = format!("{secret:?}");
        let display = format!("{secret}");
        assert_eq!(debug, "[REDACTED]");
        assert_eq!(display, "[REDACTED]");
        assert!(!debug.contains("dead"));
        assert!(!debug.contains("222"));
    }

    #[test]
    fn secret_bytes_exposes_inner_value() {
        let bytes = vec![1_u8, 2, 3, 4, 5];
        let secret = SecretBytes::from(bytes.clone());
        assert_eq!(secret.expose_secret(), bytes.as_slice());
        assert_eq!(secret.len(), 5);
        assert!(!secret.is_empty());
        assert!(SecretBytes::new(Vec::new()).is_empty());
    }

    #[test]
    fn secret_bytes_equality_handles_same_and_differing_lengths() {
        let a = SecretBytes::new(vec![10, 20, 30, 40]);
        let b = SecretBytes::new(vec![10, 20, 30, 40]);
        let c = SecretBytes::new(vec![10, 20, 31, 40]);
        let d = SecretBytes::new(vec![10, 20]);
        let empty1 = SecretBytes::new(Vec::new());
        let empty2 = SecretBytes::new(Vec::new());

        assert_eq!(a, b);
        assert_ne!(a, c);
        assert_ne!(a, d);
        assert_ne!(d, a);
        assert_ne!(a, empty1);
        assert_eq!(empty1, empty2);
    }
}
