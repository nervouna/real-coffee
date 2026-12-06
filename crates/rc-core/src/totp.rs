use crate::error::CoreError;
use crate::secret::{SecretBytes, SecretString};
use hmac::{Hmac, KeyInit, Mac};
use sha1::Sha1;
use sha2::{Sha256, Sha512};
use std::fmt;
#[cfg(feature = "native")]
use std::time::{SystemTime, UNIX_EPOCH};
use url::Url;
use zeroize::Zeroizing;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub enum TotpAlgorithm {
    #[default]
    Sha1,
    Sha256,
    Sha512,
}

#[derive(Clone, PartialEq, Eq)]
pub struct TotpConfig {
    pub secret: SecretBytes,
    pub algorithm: TotpAlgorithm,
    pub digits: u32,
    pub period_seconds: u64,
    pub issuer: Option<String>,
    pub account: Option<String>,
}

impl fmt::Debug for TotpConfig {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("TotpConfig")
            .field("secret", &self.secret)
            .field("algorithm", &self.algorithm)
            .field("digits", &self.digits)
            .field("period_seconds", &self.period_seconds)
            .field("issuer", &self.issuer)
            .field("account", &self.account)
            .finish()
    }
}

#[derive(Clone, PartialEq, Eq)]
pub struct TotpCode {
    pub code: SecretString,
    pub period_seconds: u64,
    pub remaining_seconds: u64,
}

impl fmt::Debug for TotpCode {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("TotpCode")
            .field("code", &self.code)
            .field("period_seconds", &self.period_seconds)
            .field("remaining_seconds", &self.remaining_seconds)
            .finish()
    }
}

fn decode_base32(input: &str) -> Result<Zeroizing<Vec<u8>>, CoreError> {
    let mut cleaned = Zeroizing::new(Vec::with_capacity(input.len()));
    for ch in input.bytes() {
        if ch.is_ascii_whitespace() {
            continue;
        }
        cleaned.push(ch);
    }

    while cleaned.last() == Some(&b'=') {
        cleaned.pop();
    }

    if cleaned.is_empty() {
        return Err(CoreError::InvalidInput(
            "TOTP secret cannot be empty".to_owned(),
        ));
    }

    let mut out = Zeroizing::new(Vec::with_capacity((cleaned.len() * 5) / 8));
    let mut buffer: u32 = 0;
    let mut bits_left: u8 = 0;

    for &byte in cleaned.iter() {
        let val = match byte {
            b'A'..=b'Z' => byte - b'A',
            b'a'..=b'z' => byte - b'a',
            b'2'..=b'7' => byte - b'2' + 26,
            _ => {
                return Err(CoreError::InvalidInput(
                    "invalid Base32 character in TOTP secret".to_owned(),
                ));
            }
        };
        buffer = (buffer << 5) | u32::from(val);
        bits_left += 5;
        if bits_left >= 8 {
            bits_left -= 8;
            let decoded_byte = u8::try_from((buffer >> bits_left) & 0xff)
                .map_err(|_| CoreError::Crypto("Base32 byte conversion overflow".to_owned()))?;
            out.push(decoded_byte);
        }
    }

    if out.is_empty() {
        return Err(CoreError::InvalidInput(
            "TOTP secret decoded to zero bytes".to_owned(),
        ));
    }

    Ok(out)
}

fn percent_decode_utf8(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%'
            && i + 2 < bytes.len()
            && let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2]))
        {
            out.push((hi << 4) | lo);
            i += 3;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

const fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn parse_label(path: &str) -> (Option<String>, Option<String>) {
    let trimmed = path.trim_start_matches('/');
    if trimmed.is_empty() {
        return (None, None);
    }
    let decoded = percent_decode_utf8(trimmed);
    if let Some((issuer, account)) = decoded.split_once(':') {
        let issuer = issuer.trim();
        let account = account.trim();
        let issuer_opt = (!issuer.is_empty()).then(|| issuer.to_owned());
        let account_opt = (!account.is_empty()).then(|| account.to_owned());
        (issuer_opt, account_opt)
    } else {
        let account = decoded.trim();
        let account_opt = (!account.is_empty()).then(|| account.to_owned());
        (None, account_opt)
    }
}

fn hmac_digest(algorithm: TotpAlgorithm, secret: &[u8], msg: &[u8]) -> Result<Vec<u8>, CoreError> {
    match algorithm {
        TotpAlgorithm::Sha1 => {
            let mut ctx = <Hmac<Sha1> as KeyInit>::new_from_slice(secret)
                .map_err(|_| CoreError::Crypto("invalid HMAC-SHA1 key".to_owned()))?;
            Mac::update(&mut ctx, msg);
            Ok(Mac::finalize(ctx).into_bytes().to_vec())
        }
        TotpAlgorithm::Sha256 => {
            let mut ctx = <Hmac<Sha256> as KeyInit>::new_from_slice(secret)
                .map_err(|_| CoreError::Crypto("invalid HMAC-SHA256 key".to_owned()))?;
            Mac::update(&mut ctx, msg);
            Ok(Mac::finalize(ctx).into_bytes().to_vec())
        }
        TotpAlgorithm::Sha512 => {
            let mut ctx = <Hmac<Sha512> as KeyInit>::new_from_slice(secret)
                .map_err(|_| CoreError::Crypto("invalid HMAC-SHA512 key".to_owned()))?;
            Mac::update(&mut ctx, msg);
            Ok(Mac::finalize(ctx).into_bytes().to_vec())
        }
    }
}

impl TotpConfig {
    pub fn parse(raw: &SecretString) -> Result<Self, CoreError> {
        let trimmed = raw.expose_secret().trim();
        if trimmed.is_empty() {
            return Err(CoreError::InvalidInput(
                "TOTP secret cannot be empty".to_owned(),
            ));
        }

        if trimmed
            .get(..10)
            .is_some_and(|prefix| prefix.eq_ignore_ascii_case("otpauth://"))
        {
            let url = Url::parse(trimmed)
                .map_err(|_| CoreError::InvalidInput("invalid otpauth URI".to_owned()))?;
            let host = url.host_str().unwrap_or("");
            if !host.eq_ignore_ascii_case("totp") {
                return Err(CoreError::InvalidInput(
                    "only otpauth://totp URIs are supported".to_owned(),
                ));
            }

            let (label_issuer, account) = parse_label(url.path());
            let mut secret_param: Option<Zeroizing<String>> = None;
            let mut algorithm = TotpAlgorithm::Sha1;
            let mut digits: u32 = 6;
            let mut period_seconds: u64 = 30;
            let mut query_issuer: Option<String> = None;

            for (key, value) in url.query_pairs() {
                if key.eq_ignore_ascii_case("secret") {
                    secret_param = Some(Zeroizing::new(value.into_owned()));
                } else if key.eq_ignore_ascii_case("algorithm") {
                    algorithm = if value.eq_ignore_ascii_case("SHA1") {
                        TotpAlgorithm::Sha1
                    } else if value.eq_ignore_ascii_case("SHA256") {
                        TotpAlgorithm::Sha256
                    } else if value.eq_ignore_ascii_case("SHA512") {
                        TotpAlgorithm::Sha512
                    } else {
                        return Err(CoreError::InvalidInput(
                            "unsupported TOTP algorithm".to_owned(),
                        ));
                    };
                } else if key.eq_ignore_ascii_case("digits") {
                    digits = value
                        .parse::<u32>()
                        .map_err(|_| CoreError::InvalidInput("invalid TOTP digits".to_owned()))?;
                    if digits != 6 && digits != 8 {
                        return Err(CoreError::InvalidInput(
                            "TOTP digits must be 6 or 8".to_owned(),
                        ));
                    }
                } else if key.eq_ignore_ascii_case("period") {
                    period_seconds = value
                        .parse::<u64>()
                        .map_err(|_| CoreError::InvalidInput("invalid TOTP period".to_owned()))?;
                    if period_seconds == 0 {
                        return Err(CoreError::InvalidInput(
                            "TOTP period must be at least 1 second".to_owned(),
                        ));
                    }
                } else if key.eq_ignore_ascii_case("issuer") && !value.trim().is_empty() {
                    query_issuer = Some(value.trim().to_owned());
                }
            }

            let secret_raw = secret_param.ok_or_else(|| {
                CoreError::InvalidInput("otpauth URI is missing secret parameter".to_owned())
            })?;
            let decoded = decode_base32(&secret_raw)?;

            return Ok(Self {
                secret: SecretBytes::new(decoded.to_vec()),
                algorithm,
                digits,
                period_seconds,
                issuer: query_issuer.or(label_issuer),
                account,
            });
        }

        let decoded = decode_base32(trimmed)?;
        Ok(Self {
            secret: SecretBytes::new(decoded.to_vec()),
            algorithm: TotpAlgorithm::Sha1,
            digits: 6,
            period_seconds: 30,
            issuer: None,
            account: None,
        })
    }

    pub fn generate_at(&self, timestamp_secs: u64) -> Result<TotpCode, CoreError> {
        if self.secret.is_empty() {
            return Err(CoreError::InvalidInput(
                "TOTP secret cannot be empty".to_owned(),
            ));
        }
        if self.period_seconds == 0 {
            return Err(CoreError::InvalidInput(
                "TOTP period must be at least 1 second".to_owned(),
            ));
        }
        if self.digits != 6 && self.digits != 8 {
            return Err(CoreError::InvalidInput(
                "TOTP digits must be 6 or 8".to_owned(),
            ));
        }

        let counter = timestamp_secs / self.period_seconds;
        let remaining_seconds = self.period_seconds - (timestamp_secs % self.period_seconds) + 1;
        let msg = counter.to_be_bytes();
        let digest = hmac_digest(self.algorithm, self.secret.expose_secret(), &msg)?;

        let last = *digest
            .last()
            .ok_or_else(|| CoreError::Crypto("empty HMAC digest".to_owned()))?;
        let offset = usize::from(last & 0x0f);
        let slice = digest
            .get(offset..offset + 4)
            .ok_or_else(|| CoreError::Crypto("HMAC digest too short for truncation".to_owned()))?;

        let bin_code = u32::from_be_bytes([slice[0] & 0x7f, slice[1], slice[2], slice[3]]);
        let modulus = 10_u32.pow(self.digits);
        let otp = bin_code % modulus;
        let width = usize::try_from(self.digits)
            .map_err(|_| CoreError::InvalidInput("TOTP digits overflow".to_owned()))?;

        Ok(TotpCode {
            code: SecretString::from(format!("{otp:0width$}")),
            period_seconds: self.period_seconds,
            remaining_seconds,
        })
    }
}

pub fn generate_totp(raw: &SecretString, timestamp_secs: u64) -> Result<TotpCode, CoreError> {
    TotpConfig::parse(raw)?.generate_at(timestamp_secs)
}

#[cfg(feature = "native")]
pub fn generate_totp_now(raw: &SecretString) -> Result<TotpCode, CoreError> {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|_| CoreError::InvalidInput("system clock is before UNIX epoch".to_owned()))?
        .as_secs();
    generate_totp(raw, now)
}

#[cfg(test)]
mod tests {
    use super::*;

    const SECRET_20_BASE32: &str = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ";
    const SECRET_32_BASE32: &str = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZA====";
    const SECRET_64_BASE32: &str = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNA=";

    #[test]
    fn rfc6238_appendix_b_sha1_vectors() {
        let cfg = TotpConfig {
            secret: SecretBytes::new(b"12345678901234567890".to_vec()),
            algorithm: TotpAlgorithm::Sha1,
            digits: 8,
            period_seconds: 30,
            issuer: None,
            account: None,
        };
        let vectors = [
            (59_u64, "94287082", 1_u64),
            (1_111_111_109, "07081804", 1),
            (1_111_111_111, "14050471", 29),
            (1_234_567_890, "89005924", 30),
            (2_000_000_000, "69279037", 10),
            (20_000_000_000, "65353130", 10),
        ];
        for (ts, expected, remaining) in vectors {
            let otp = cfg.generate_at(ts).unwrap();
            assert_eq!(otp.code.expose_secret(), expected);
            assert_eq!(otp.period_seconds, 30);
            assert_eq!(otp.remaining_seconds, remaining);
        }

        let uri = SecretString::new(format!(
            "otpauth://totp/Example:alice@google.com?secret={SECRET_20_BASE32}&algorithm=SHA1&digits=8&period=30"
        ));
        assert_eq!(
            generate_totp(&uri, 59).unwrap().code.expose_secret(),
            "94287082"
        );
    }

    #[test]
    fn rfc6238_appendix_b_sha256_vectors() {
        let uri = SecretString::new(format!(
            "otpauth://totp/Acme:bob?secret={SECRET_32_BASE32}&issuer=Acme&algorithm=SHA256&digits=8&period=30"
        ));
        let vectors = [
            (59_u64, "46119246"),
            (1_111_111_109, "68084774"),
            (1_111_111_111, "67062674"),
            (1_234_567_890, "91819424"),
            (2_000_000_000, "90698825"),
            (20_000_000_000, "77737706"),
        ];
        for (ts, expected) in vectors {
            assert_eq!(
                generate_totp(&uri, ts).unwrap().code.expose_secret(),
                expected
            );
        }
    }

    #[test]
    fn rfc6238_appendix_b_sha512_vectors() {
        let uri = SecretString::new(format!(
            "otpauth://totp/Acme:carol?secret={SECRET_64_BASE32}&algorithm=SHA512&digits=8&period=30"
        ));
        let vectors = [
            (59_u64, "90693936"),
            (1_111_111_109, "25091201"),
            (1_111_111_111, "99943326"),
            (1_234_567_890, "93441116"),
            (2_000_000_000, "38618901"),
            (20_000_000_000, "47863826"),
        ];
        for (ts, expected) in vectors {
            assert_eq!(
                generate_totp(&uri, ts).unwrap().code.expose_secret(),
                expected
            );
        }
    }

    #[test]
    fn bare_base32_ignores_spaces_and_case_and_defaults_to_6_digits_30s() {
        let bare = SecretString::new("  gezd gnbv gy3t qojq gezd gnbv gy3t qojq ");
        let parsed = TotpConfig::parse(&bare).unwrap();
        assert_eq!(parsed.algorithm, TotpAlgorithm::Sha1);
        assert_eq!(parsed.digits, 6);
        assert_eq!(parsed.period_seconds, 30);

        let otp = generate_totp(&bare, 59).unwrap();
        assert_eq!(otp.code.expose_secret(), "287082");
        assert_eq!(otp.remaining_seconds, 1);
    }

    #[test]
    fn custom_period_and_otpauth_metadata_and_redaction() {
        let uri = SecretString::new(format!(
            "otpauth://totp/GitHub%3Aoctocat?secret={SECRET_20_BASE32}&digits=6&period=60"
        ));
        let cfg = TotpConfig::parse(&uri).unwrap();
        assert_eq!(cfg.issuer.as_deref(), Some("GitHub"));
        assert_eq!(cfg.account.as_deref(), Some("octocat"));
        assert_eq!(cfg.period_seconds, 60);
        assert_eq!(cfg.digits, 6);

        let debug = format!("{cfg:?}");
        assert!(!debug.contains(SECRET_20_BASE32));
        assert!(debug.contains("[REDACTED]"));

        let otp = cfg.generate_at(65).unwrap();
        assert_eq!(otp.period_seconds, 60);
        assert_eq!(otp.remaining_seconds, 55);
        assert_eq!(otp.code.expose_secret().len(), 6);

        let code = otp.code.expose_secret().to_owned();
        let otp_debug = format!("{otp:?}");
        assert!(!otp_debug.contains(&code));
        assert!(otp_debug.contains("[REDACTED]"));
    }

    #[test]
    fn rejects_invalid_inputs_without_leaking_secret() {
        let bad_inputs = [
            "   ",
            "not-valid-base32-0189",
            "otpauth://hotp/Test?secret=GEZDGNBVGY3TQOJQ",
            "otpauth://totp/Test?algorithm=MD5&secret=GEZDGNBVGY3TQOJQ",
            "otpauth://totp/Test?digits=4&secret=GEZDGNBVGY3TQOJQ",
            "otpauth://totp/Test?period=0&secret=GEZDGNBVGY3TQOJQ",
            "otpauth://totp/Test?digits=6",
        ];
        for raw in bad_inputs {
            let err = TotpConfig::parse(&SecretString::new(raw)).unwrap_err();
            let msg = err.to_string();
            assert!(!msg.contains("GEZDGNBVGY3TQOJQ"));
            assert!(!msg.contains(raw));
        }
    }
}
