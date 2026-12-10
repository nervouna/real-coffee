use crate::secret::SecretString;
use ssh_key::private::{Ed25519Keypair, KeypairData};
use ssh_key::{HashAlg, LineEnding, PrivateKey};
use thiserror::Error;
use zeroize::Zeroizing;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Error)]
pub enum SshKeyError {
    #[error("the SSH private key could not be read")]
    Unreadable,
    #[error("the SSH private key is passphrase-protected")]
    PassphraseProtected,
    #[error("the SSH key type is not supported")]
    UnsupportedType,
    #[error("the SSH key could not be generated")]
    Generation,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SshKeyMaterial {
    pub private_key: SecretString,
    pub public_key: String,
    pub fingerprint: String,
}

pub fn generate_ed25519() -> Result<SshKeyMaterial, SshKeyError> {
    let mut seed = Zeroizing::new([0_u8; 32]);
    getrandom::fill(&mut *seed).map_err(|_| SshKeyError::Generation)?;
    let keypair = Ed25519Keypair::from_seed(&seed);
    let private_key =
        PrivateKey::new(KeypairData::Ed25519(keypair), "").map_err(|_| SshKeyError::Generation)?;
    material(&private_key).map_err(|_| SshKeyError::Generation)
}

pub fn import_openssh(private_key: &str) -> Result<SshKeyMaterial, SshKeyError> {
    let normalized = Zeroizing::new(private_key.trim().replace("\r\n", "\n"));
    let parsed = PrivateKey::from_openssh(normalized.as_bytes()).map_err(|error| match error {
        ssh_key::Error::AlgorithmUnknown | ssh_key::Error::AlgorithmUnsupported { .. } => {
            SshKeyError::UnsupportedType
        }
        _ => SshKeyError::Unreadable,
    })?;
    if parsed.is_encrypted() {
        return Err(SshKeyError::PassphraseProtected);
    }
    match parsed.key_data() {
        KeypairData::Ed25519(_) | KeypairData::Rsa(_) => material(&parsed),
        _ => Err(SshKeyError::UnsupportedType),
    }
}

fn material(private_key: &PrivateKey) -> Result<SshKeyMaterial, SshKeyError> {
    let encoded = private_key
        .to_openssh(LineEnding::LF)
        .map_err(|_| SshKeyError::Unreadable)?;
    let public_key = private_key
        .public_key()
        .to_openssh()
        .map_err(|_| SshKeyError::Unreadable)?;
    Ok(SshKeyMaterial {
        private_key: SecretString::new(encoded.as_str()),
        public_key,
        fingerprint: private_key.fingerprint(HashAlg::Sha256).to_string(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    const ED25519: &str = include_str!("../../tests/fixtures/ssh/ed25519");
    const RSA: &str = include_str!("../../tests/fixtures/ssh/rsa");
    const ECDSA: &str = include_str!("../../tests/fixtures/ssh/ecdsa");
    const ED25519_PASSPHRASE: &str = include_str!("../../tests/fixtures/ssh/ed25519_passphrase");

    const ED25519_PUBLIC: &str = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEziupX/48U40rXEATt2eCE17+Ntp4Fyk9/DXQq7EadY rc-core-fixture";
    const ED25519_FINGERPRINT: &str = "SHA256:MOaVuWvqEsgjApWqW0H2It2AuNT6As5YS8EAjPWRpbs";
    const RSA_PUBLIC: &str = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQDoJkYiTuux6Gr8YAPki0KjjzvY6tWYPYblC+qTd/9xC8aOM8DG58KROWd1ysgVe/FvAoswmCkIj1rX0wMWnkV3qGx8QzrIDAD7cVTekIPdHVyX8+kmn5wLw1Dach8wAgKQDsB1pyVOegqH0jN+qOKkVcpg59MpW5qy24AEIyRB8hJREKB1Um+pQ9iBRcl1ltRuPORBhLRO5GSHmSQKHO9djhWPR7niEOY8/a0u9lg3prDCm5bBFe/BZ1jrk2mlmJwqdB5CIXs66rZKksMHquT9DGSzNh2ADlSdNA5/h1KOer+14SuuSL8aaGBzlUvwVmvviuAmGv4rnoyzBKlO/VHkRsuKTMxhtcSIDDjbPVybcIqQ1xTdrlPEjpev1WNrSHl23yJ4IpLN2tW1tX58KZdr3EYaZcC/5SnnjjvgD6qXJ/AkiGON+WPvOKg9wVrkqg08GXIX7VO5w9xvAxQqWYcQx6mAa54hcOrYi0aQLdXzcWSMT3VWu5zb6NTKIs4DYRs= rc-core-fixture";
    const RSA_FINGERPRINT: &str = "SHA256:H95JsnkI28ZXIpJqwqu1vnVt5kSoiLC6BZKmCrpxRXY";

    #[test]
    fn generated_key_round_trips_through_import() {
        let generated = generate_ed25519().unwrap_or_else(|e| unreachable!("{e}"));
        assert!(
            generated
                .private_key
                .expose_secret()
                .starts_with("-----BEGIN OPENSSH PRIVATE KEY-----\n")
        );
        assert!(generated.public_key.starts_with("ssh-ed25519 AAAA"));
        assert_eq!(generated.public_key.split(' ').count(), 2);
        assert!(generated.fingerprint.starts_with("SHA256:"));
        let imported = import_openssh(generated.private_key.expose_secret())
            .unwrap_or_else(|e| unreachable!("{e}"));
        assert_eq!(imported, generated);
    }

    #[test]
    fn generated_keys_differ() {
        let a = generate_ed25519().unwrap_or_else(|e| unreachable!("{e}"));
        let b = generate_ed25519().unwrap_or_else(|e| unreachable!("{e}"));
        assert_ne!(a.private_key, b.private_key);
        assert_ne!(a.public_key, b.public_key);
    }

    #[test]
    fn imports_ed25519_fixture() {
        let key = import_openssh(ED25519).unwrap_or_else(|e| unreachable!("{e}"));
        assert_eq!(key.public_key, ED25519_PUBLIC);
        assert_eq!(key.fingerprint, ED25519_FINGERPRINT);
        assert_eq!(
            import_openssh(key.private_key.expose_secret()).unwrap_or_else(|e| unreachable!("{e}")),
            key
        );
    }

    #[test]
    fn imports_rsa_fixture() {
        let key = import_openssh(RSA).unwrap_or_else(|e| unreachable!("{e}"));
        assert_eq!(key.public_key, RSA_PUBLIC);
        assert_eq!(key.fingerprint, RSA_FINGERPRINT);
    }

    #[test]
    fn imports_key_with_crlf_line_endings() {
        let crlf = ED25519.replace('\n', "\r\n");
        let key = import_openssh(&crlf).unwrap_or_else(|e| unreachable!("{e}"));
        assert_eq!(key.fingerprint, ED25519_FINGERPRINT);
    }

    fn assert_error_hides_input(input: &str, expected: SshKeyError) {
        let error = import_openssh(input).err();
        assert_eq!(error, Some(expected));
        let rendered = [
            format!("{error:?}"),
            error.map(|e| e.to_string()).unwrap_or_default(),
        ];
        for text in rendered {
            for line in input.lines().filter(|line| line.len() >= 8) {
                assert!(!text.contains(line), "{text}");
            }
            assert!(input.is_empty() || !text.contains(input));
        }
    }

    #[test]
    fn passphrase_protected_key_is_rejected_without_echoing_input() {
        assert_error_hides_input(ED25519_PASSPHRASE, SshKeyError::PassphraseProtected);
    }

    #[test]
    fn garbage_is_rejected_without_echoing_input() {
        assert_error_hides_input(
            "not-a-key garbage-input-that-must-not-leak",
            SshKeyError::Unreadable,
        );
        assert_error_hides_input("", SshKeyError::Unreadable);
        assert_error_hides_input(
            "-----BEGIN OPENSSH PRIVATE KEY-----\nZ2FyYmFnZS1ib2R5LXRoYXQtbXVzdC1ub3QtbGVhaw==\n-----END OPENSSH PRIVATE KEY-----\n",
            SshKeyError::Unreadable,
        );
    }

    #[test]
    fn unsupported_key_type_is_rejected_without_echoing_input() {
        assert_error_hides_input(ECDSA, SshKeyError::UnsupportedType);
    }

    #[test]
    fn truncated_key_is_unreadable() {
        let truncated: String = ED25519.lines().take(3).collect::<Vec<_>>().join("\n");
        assert_eq!(
            import_openssh(&truncated).err(),
            Some(SshKeyError::Unreadable)
        );
    }
}
