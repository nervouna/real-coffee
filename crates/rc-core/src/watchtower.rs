use crate::model::{CipherType, CredentialDate, VaultItem};
use crate::secret::SecretString;
use hmac::{Hmac, KeyInit, Mac};
use sha2::Sha256;
use std::collections::BTreeMap;
use zeroize::{Zeroize, Zeroizing};

const COMMON_PASSWORDS: &[&str] = &[
    "123456",
    "12345678",
    "123456789",
    "1234567890",
    "123123",
    "111111",
    "000000",
    "password",
    "password1",
    "password123",
    "passw0rd",
    "p@ssw0rd",
    "p@ssword",
    "qwerty",
    "qwerty123",
    "abc123",
    "letmein",
    "admin",
    "admin123",
    "welcome",
    "iloveyou",
    "monkey",
    "dragon",
    "baseball",
    "football",
    "sunshine",
    "princess",
    "master",
    "shadow",
    "superman",
    "trustno1",
    "changeme",
    "root",
    "test",
    "guest",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum PasswordStrength {
    VeryWeak,
    Weak,
    Fair,
    Strong,
    VeryStrong,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum WeakPasswordReason {
    Empty,
    TooShort,
    CommonPassword,
    LowEntropy,
    RepeatedOrSequential,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PasswordAssessment {
    pub strength: PasswordStrength,
    pub score: u8,
    pub reasons: Vec<WeakPasswordReason>,
}

impl PasswordAssessment {
    #[must_use]
    pub const fn is_weak(&self) -> bool {
        matches!(
            self.strength,
            PasswordStrength::VeryWeak | PasswordStrength::Weak
        )
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WatchtowerItemRef {
    pub item_id: String,
    pub item_name: String,
    pub username: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WeakPasswordFinding {
    pub item_id: String,
    pub item_name: String,
    pub username: Option<String>,
    pub assessment: PasswordAssessment,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReusedPasswordGroup {
    pub items: Vec<WatchtowerItemRef>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExpiringCredential {
    pub item: WatchtowerItemRef,
    pub expiry: CredentialDate,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WatchtowerReport {
    pub total_logins: usize,
    pub weak_passwords: Vec<WeakPasswordFinding>,
    pub reused_password_groups: Vec<ReusedPasswordGroup>,
    pub missing_two_factor: Vec<WatchtowerItemRef>,
    pub expiring_credentials: Vec<ExpiringCredential>,
}

impl WatchtowerReport {
    #[must_use]
    pub fn reused_item_count(&self) -> usize {
        self.reused_password_groups
            .iter()
            .map(|group| group.items.len())
            .sum()
    }
}

fn distinct_count<T: Ord + Copy + Zeroize>(values: &[T]) -> usize {
    let mut sorted = Zeroizing::new(values.to_vec());
    sorted.sort_unstable();
    sorted.dedup();
    sorted.len()
}

fn lowercase_copy(raw: &str) -> Zeroizing<String> {
    Zeroizing::new(raw.to_ascii_lowercase())
}

fn has_repeated_or_sequential_run(raw: &str) -> bool {
    let chars: Zeroizing<Vec<u32>> = Zeroizing::new(raw.chars().map(u32::from).collect());
    if chars.len() < 4 {
        return false;
    }

    let mut repeat_run = 1_usize;
    let mut asc_run = 1_usize;
    let mut desc_run = 1_usize;

    for pair in chars.windows(2) {
        let a = pair[0];
        let b = pair[1];
        if a == b {
            repeat_run += 1;
            asc_run = 1;
            desc_run = 1;
        } else if b == a.saturating_add(1) {
            asc_run += 1;
            repeat_run = 1;
            desc_run = 1;
        } else if a == b.saturating_add(1) {
            desc_run += 1;
            repeat_run = 1;
            asc_run = 1;
        } else {
            repeat_run = 1;
            asc_run = 1;
            desc_run = 1;
        }
        if repeat_run >= 4 || asc_run >= 5 || desc_run >= 5 {
            return true;
        }
    }

    chars.len() >= 6 && distinct_count(&chars) <= 2
}

fn pool_bits_per_char(raw: &str) -> f64 {
    let mut has_lower = false;
    let mut has_upper = false;
    let mut has_digit = false;
    let mut has_symbol = false;
    let mut has_non_ascii = false;

    for ch in raw.chars() {
        if ch.is_ascii_lowercase() {
            has_lower = true;
        } else if ch.is_ascii_uppercase() {
            has_upper = true;
        } else if ch.is_ascii_digit() {
            has_digit = true;
        } else if ch.is_ascii() {
            has_symbol = true;
        } else {
            has_non_ascii = true;
        }
    }

    let mut pool = 0_u32;
    if has_lower {
        pool += 26;
    }
    if has_upper {
        pool += 26;
    }
    if has_digit {
        pool += 10;
    }
    if has_symbol {
        pool += 32;
    }
    if has_non_ascii {
        pool += 64;
    }

    if pool <= 1 {
        0.0
    } else {
        f64::from(pool).log2()
    }
}

#[must_use]
pub fn assess_password(password: &SecretString) -> PasswordAssessment {
    let raw = password.expose_secret();
    if raw.is_empty() {
        return PasswordAssessment {
            strength: PasswordStrength::VeryWeak,
            score: 0,
            reasons: vec![WeakPasswordReason::Empty],
        };
    }

    let mut reasons = Vec::new();
    let lower = lowercase_copy(raw);
    let char_len = raw.chars().count();
    let unique_count = distinct_count(&Zeroizing::new(raw.chars().collect::<Vec<char>>()));

    let is_common = COMMON_PASSWORDS.contains(&lower.as_str());
    if is_common {
        reasons.push(WeakPasswordReason::CommonPassword);
    }
    if char_len < 10 {
        reasons.push(WeakPasswordReason::TooShort);
    }
    let has_pattern = has_repeated_or_sequential_run(raw);
    if has_pattern {
        reasons.push(WeakPasswordReason::RepeatedOrSequential);
    }

    let effective_len = f64::from(u32::try_from(char_len.min(64)).unwrap_or(64));
    let diversity_factor = if char_len > 0 {
        let unique_u32 = u32::try_from(unique_count.min(64)).unwrap_or(64);
        let len_u32 = u32::try_from(char_len.min(64)).unwrap_or(64);
        (f64::from(unique_u32) / f64::from(len_u32)).clamp(0.25, 1.0)
    } else {
        0.25
    };
    let mut bits = effective_len * pool_bits_per_char(raw) * diversity_factor;
    if has_pattern {
        bits *= 0.5;
    }
    if is_common {
        bits = bits.min(16.0);
    }

    let score = if bits <= 0.0 {
        0
    } else {
        let clamped = bits.min(100.0).round();
        u8::try_from(format!("{clamped:.0}").parse::<u32>().unwrap_or(100)).unwrap_or(100)
    };

    let strength = if is_common || char_len < 6 || bits < 28.0 {
        PasswordStrength::VeryWeak
    } else if char_len < 8 || bits < 42.0 {
        PasswordStrength::Weak
    } else if bits < 56.0 {
        PasswordStrength::Fair
    } else if bits < 75.0 {
        PasswordStrength::Strong
    } else {
        PasswordStrength::VeryStrong
    };

    if matches!(
        strength,
        PasswordStrength::VeryWeak | PasswordStrength::Weak
    ) && !reasons.contains(&WeakPasswordReason::LowEntropy)
        && !is_common
        && !has_pattern
        && char_len >= 10
    {
        reasons.push(WeakPasswordReason::LowEntropy);
    }

    if !matches!(
        strength,
        PasswordStrength::VeryWeak | PasswordStrength::Weak
    ) {
        reasons.clear();
    }

    PasswordAssessment {
        strength,
        score,
        reasons,
    }
}

fn keyed_password_tag(key: &[u8; 32], password: &SecretString) -> [u8; 32] {
    let mut out = [0_u8; 32];
    if let Ok(mut ctx) = <Hmac<Sha256> as KeyInit>::new_from_slice(key) {
        Mac::update(&mut ctx, password.expose_secret().as_bytes());
        let digest = Mac::finalize(ctx).into_bytes();
        out.copy_from_slice(&digest);
    }
    out
}

#[cfg(any(feature = "native", test))]
fn date_from_unix_seconds(secs: u64) -> Option<CredentialDate> {
    CredentialDate::new(1970, 1, 1)?.plus_days(i64::try_from(secs / 86_400).ok()?)
}

#[cfg(feature = "native")]
fn today_utc() -> Option<CredentialDate> {
    let secs = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .ok()?
        .as_secs();
    date_from_unix_seconds(secs)
}

#[cfg(not(feature = "native"))]
const fn today_utc() -> Option<CredentialDate> {
    None
}

fn expiring_entry(item: &VaultItem, today: CredentialDate) -> Option<ExpiringCredential> {
    let expiry = item.api_credential_expiry()?;
    (today.days_until(expiry) <= 30).then(|| ExpiringCredential {
        item: WatchtowerItemRef {
            item_id: item.id.clone(),
            item_name: item.name.clone(),
            username: item.login.as_ref().and_then(|l| l.username.clone()),
        },
        expiry,
    })
}

fn expiring_credentials(items: &[VaultItem], today: CredentialDate) -> Vec<ExpiringCredential> {
    let mut expiring: Vec<ExpiringCredential> = items
        .iter()
        .filter(|item| item.deleted_date.is_none())
        .filter_map(|item| expiring_entry(item, today))
        .collect();
    expiring.sort_by(|a, b| {
        a.expiry
            .cmp(&b.expiry)
            .then_with(|| {
                a.item
                    .item_name
                    .to_lowercase()
                    .cmp(&b.item.item_name.to_lowercase())
            })
            .then_with(|| a.item.item_id.cmp(&b.item.item_id))
    });
    expiring
}

fn reused_groups(
    buckets: BTreeMap<[u8; 32], Vec<(SecretString, WatchtowerItemRef)>>,
) -> Vec<ReusedPasswordGroup> {
    let mut reused_password_groups = Vec::new();
    for bucket in buckets.into_values() {
        let mut remaining = bucket;
        while let Some((head_pw, head_ref)) = remaining.first().cloned() {
            let mut same = vec![head_ref];
            let mut rest = Vec::new();
            for (pw, r) in remaining.into_iter().skip(1) {
                if pw == head_pw {
                    same.push(r);
                } else {
                    rest.push((pw, r));
                }
            }
            if same.len() >= 2 {
                same.sort_by(|a, b| {
                    a.item_name
                        .to_lowercase()
                        .cmp(&b.item_name.to_lowercase())
                        .then_with(|| a.item_id.cmp(&b.item_id))
                });
                reused_password_groups.push(ReusedPasswordGroup { items: same });
            }
            remaining = rest;
        }
    }

    reused_password_groups.sort_by(|a, b| {
        b.items.len().cmp(&a.items.len()).then_with(|| {
            let a_first = a.items.first().map_or("", |r| r.item_id.as_str());
            let b_first = b.items.first().map_or("", |r| r.item_id.as_str());
            a_first.cmp(b_first)
        })
    });
    reused_password_groups
}

#[must_use]
pub fn analyze_vault(items: &[VaultItem]) -> WatchtowerReport {
    analyze(items, today_utc())
}

#[must_use]
pub fn analyze_vault_on(items: &[VaultItem], today: CredentialDate) -> WatchtowerReport {
    analyze(items, Some(today))
}

fn analyze(items: &[VaultItem], today: Option<CredentialDate>) -> WatchtowerReport {
    let mut hmac_key = Zeroizing::new([0_u8; 32]);
    let _ = getrandom::fill(&mut *hmac_key);

    let mut total_logins = 0_usize;
    let mut weak_passwords = Vec::new();
    let mut missing_two_factor = Vec::new();
    let mut buckets: BTreeMap<[u8; 32], Vec<(SecretString, WatchtowerItemRef)>> = BTreeMap::new();

    for item in items {
        if item.deleted_date.is_some()
            || item.cipher_type != CipherType::LOGIN
            || item.is_api_credential()
        {
            continue;
        }
        let Some(login) = item.login.as_ref() else {
            continue;
        };

        total_logins += 1;

        let item_ref = WatchtowerItemRef {
            item_id: item.id.clone(),
            item_name: item.name.clone(),
            username: login.username.clone(),
        };

        if let Some(password) = login.password.as_ref() {
            let assessment = assess_password(password);
            if assessment.is_weak() {
                weak_passwords.push(WeakPasswordFinding {
                    item_id: item.id.clone(),
                    item_name: item.name.clone(),
                    username: login.username.clone(),
                    assessment,
                });
            }

            if !password.is_empty() {
                let tag = keyed_password_tag(&hmac_key, password);
                buckets
                    .entry(tag)
                    .or_default()
                    .push((password.clone(), item_ref.clone()));
            }
        }

        let has_totp = login
            .totp
            .as_ref()
            .is_some_and(|t| !t.expose_secret().trim().is_empty());
        let has_passkey = !login.fido2_credentials.is_empty();
        if !has_totp && !has_passkey {
            missing_two_factor.push(item_ref);
        }
    }

    let reused_password_groups = reused_groups(buckets);

    weak_passwords.sort_by(|a, b| {
        a.assessment
            .score
            .cmp(&b.assessment.score)
            .then_with(|| a.item_name.to_lowercase().cmp(&b.item_name.to_lowercase()))
            .then_with(|| a.item_id.cmp(&b.item_id))
    });

    missing_two_factor.sort_by(|a, b| {
        a.item_name
            .to_lowercase()
            .cmp(&b.item_name.to_lowercase())
            .then_with(|| a.item_id.cmp(&b.item_id))
    });

    WatchtowerReport {
        total_logins,
        weak_passwords,
        reused_password_groups,
        missing_two_factor,
        expiring_credentials: today
            .map_or_else(Vec::new, |today| expiring_credentials(items, today)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{
        API_CREDENTIAL_EXPIRES_NAME, API_CREDENTIAL_MARKER_NAME, API_CREDENTIAL_MARKER_VALUE,
        CipherType, VaultFido2Credential, VaultField, VaultLogin,
    };

    fn login_item(
        id: &str,
        name: &str,
        username: Option<&str>,
        password: Option<&str>,
        totp: Option<&str>,
        passkey: bool,
    ) -> VaultItem {
        let fido2_credentials = if passkey {
            vec![VaultFido2Credential::default()]
        } else {
            Vec::new()
        };
        VaultItem {
            id: id.to_owned(),
            organization_id: None,
            folder_id: None,
            cipher_type: CipherType::LOGIN,
            name: name.to_owned(),
            notes: None,
            favorite: false,
            reprompt: None,
            fields: Vec::new(),
            login: Some(VaultLogin {
                username: username.map(str::to_owned),
                password: password.map(SecretString::new),
                totp: totp.map(SecretString::new),
                uris: Vec::new(),
                password_revision_date: None,
                fido2_credentials,
            }),
            secure_note: None,
            card: None,
            identity: None,
            ssh_key: None,
            password_history: Vec::new(),
            collection_ids: Vec::new(),
            revision_date: None,
            creation_date: None,
            deleted_date: None,
        }
    }

    #[test]
    fn assesses_weak_common_short_repeated_and_strong_passwords() {
        let common = assess_password(&SecretString::new("password"));
        assert!(common.is_weak());
        assert!(common.reasons.contains(&WeakPasswordReason::CommonPassword));

        let short = assess_password(&SecretString::new("Ab1!"));
        assert!(short.is_weak());
        assert!(short.reasons.contains(&WeakPasswordReason::TooShort));

        let repeated = assess_password(&SecretString::new("aaaaaaaaaaaa"));
        assert!(repeated.is_weak());
        assert!(
            repeated
                .reasons
                .contains(&WeakPasswordReason::RepeatedOrSequential)
        );

        let strong = assess_password(&SecretString::new("K9#mP2!vQx7$Lw4&Zr8@"));
        assert!(!strong.is_weak());
        assert!(strong.strength >= PasswordStrength::Strong);
        assert_eq!(strong.reasons, Vec::new());
    }

    #[test]
    fn password_derived_temporaries_are_zeroizing_and_keep_results() {
        let lower: Zeroizing<String> = lowercase_copy("AbC-DeF");
        assert_eq!(lower.as_str(), "abc-def");

        let codes: Zeroizing<Vec<u32>> = Zeroizing::new(vec![1, 2, 2, 3, 3, 3]);
        assert_eq!(distinct_count(&codes), 3);
        assert_eq!(distinct_count::<char>(&[]), 0);

        assert!(has_repeated_or_sequential_run("aaaaaa"));
        assert!(has_repeated_or_sequential_run("abcdefg"));
        assert!(!has_repeated_or_sequential_run("K9#mP2!vQx7$"));
        assert!(assess_password(&SecretString::new("PASSWORD")).is_weak());
    }

    #[test]
    fn groups_reused_passwords_and_detects_missing_2fa_and_skips_deleted() {
        let reused_pw = "UniqueEnough!9482#Alpha";
        let strong_pw_1 = "V7#pQ9$mL2!zX5&rT8@wK3";
        let strong_pw_2 = "N4@cB8!hJ6$fG1%dS9^kM2";

        let item_a = login_item(
            "1",
            "Site A",
            Some("a@ex.com"),
            Some(reused_pw),
            None,
            false,
        );
        let item_b = login_item(
            "2",
            "Site B",
            Some("b@ex.com"),
            Some(reused_pw),
            Some("GEZDGNBVGY3TQOJQ"),
            false,
        );
        let item_c = login_item("3", "Site C", Some("c@ex.com"), Some("123456"), None, true);
        let item_d = login_item(
            "4",
            "Site D",
            Some("d@ex.com"),
            Some(strong_pw_1),
            Some("otpauth://totp/SiteD?secret=GEZDGNBVGY3TQOJQ"),
            false,
        );
        let mut deleted = login_item(
            "5",
            "Deleted",
            Some("x@ex.com"),
            Some(reused_pw),
            None,
            false,
        );
        deleted.deleted_date = Some("2026-01-01T00:00:00Z".to_owned());

        let passkey_only = login_item("6", "Passkey Only", None, Some(strong_pw_2), None, true);

        let items = [item_a, item_b, item_c, item_d, deleted, passkey_only];
        let report = analyze_vault(&items);

        assert_eq!(report.total_logins, 5);
        assert_eq!(report.weak_passwords.len(), 1);
        assert_eq!(report.weak_passwords[0].item_id, "3");

        assert_eq!(report.reused_password_groups.len(), 1);
        assert_eq!(report.reused_item_count(), 2);
        let reused_ids: Vec<&str> = report.reused_password_groups[0]
            .items
            .iter()
            .map(|r| r.item_id.as_str())
            .collect();
        assert_eq!(reused_ids, vec!["1", "2"]);

        let missing_ids: Vec<&str> = report
            .missing_two_factor
            .iter()
            .map(|r| r.item_id.as_str())
            .collect();
        assert_eq!(missing_ids, vec!["1"]);

        let debug = format!("{report:?}");
        assert!(!debug.contains(reused_pw));
        assert!(!debug.contains("123456"));
    }

    fn today() -> CredentialDate {
        CredentialDate::new(2026, 12, 11).unwrap()
    }

    fn api_credential(
        id: &str,
        name: &str,
        password: &str,
        expiry: Option<CredentialDate>,
    ) -> VaultItem {
        let mut item = login_item(id, name, Some("svc"), Some(password), None, false);
        item.fields.push(VaultField::text(
            API_CREDENTIAL_MARKER_NAME,
            API_CREDENTIAL_MARKER_VALUE,
        ));
        if let Some(expiry) = expiry {
            item.fields.push(VaultField::text(
                API_CREDENTIAL_EXPIRES_NAME,
                expiry.to_string(),
            ));
        }
        item
    }

    fn expiring_ids(report: &WatchtowerReport) -> Vec<&str> {
        report
            .expiring_credentials
            .iter()
            .map(|entry| entry.item.item_id.as_str())
            .collect()
    }

    #[test]
    fn api_credentials_get_no_password_findings_and_are_not_counted_as_logins() {
        let login = login_item("1", "Login", Some("me"), Some("123456"), None, false);
        let first = api_credential("2", "Token A", "123456", None);
        let second = api_credential("3", "Token B", "123456", None);

        let report = analyze_vault_on(&[login, first, second], today());

        assert_eq!(report.total_logins, 1);
        let weak_ids: Vec<&str> = report
            .weak_passwords
            .iter()
            .map(|finding| finding.item_id.as_str())
            .collect();
        assert_eq!(weak_ids, vec!["1"]);
        assert_eq!(report.reused_password_groups, Vec::new());
        let missing_ids: Vec<&str> = report
            .missing_two_factor
            .iter()
            .map(|r| r.item_id.as_str())
            .collect();
        assert_eq!(missing_ids, vec!["1"]);
        assert_eq!(report.expiring_credentials, Vec::new());
    }

    #[test]
    fn expiring_credentials_lists_past_and_within_30_days_but_not_31_or_none() {
        let today = today();
        let past = today.plus_days(-3).unwrap();
        let in_30 = today.plus_days(30).unwrap();
        let in_31 = today.plus_days(31).unwrap();
        let items = [
            api_credential("in-31", "In 31", "V7#pQ9$mL2!zX5&rT8@wK3", Some(in_31)),
            api_credential("none", "No expiry", "N4@cB8!hJ6$fG1%dS9^kM2", None),
            api_credential("in-30", "In 30", "K9#mP2!vQx7$Lw4&Zr8@a1", Some(in_30)),
            api_credential("today", "Today", "Q3!rT6@yU9#iO2$pA5%sD8", Some(today)),
            api_credential("past", "Past", "Z1@xC4#vB7$nM0%lK3^jH6", Some(past)),
        ];

        let report = analyze_vault_on(&items, today);

        assert_eq!(expiring_ids(&report), vec!["past", "today", "in-30"]);
        assert_eq!(report.expiring_credentials[0].expiry, past);
        assert_eq!(report.expiring_credentials[2].expiry, in_30);
        assert_eq!(
            report.expiring_credentials[0].item,
            WatchtowerItemRef {
                item_id: "past".to_owned(),
                item_name: "Past".to_owned(),
                username: Some("svc".to_owned()),
            }
        );
    }

    #[test]
    fn expiring_credentials_skip_deleted_and_plain_logins_and_sort_soonest_first() {
        let today = today();
        let later = api_credential("later", "A later", "pw-one", today.plus_days(20));
        let sooner = api_credential("sooner", "Z sooner", "pw-two", today.plus_days(5));
        let mut deleted = api_credential("deleted", "Deleted", "pw-three", today.plus_days(1));
        deleted.deleted_date = Some("2026-12-01T00:00:00Z".to_owned());
        let mut plain = login_item("plain", "Plain", None, Some("pw-four"), None, false);
        plain.fields.push(VaultField::text(
            API_CREDENTIAL_EXPIRES_NAME,
            today.plus_days(2).unwrap().to_string(),
        ));

        let report = analyze_vault_on(&[later, deleted, sooner, plain], today);

        assert_eq!(expiring_ids(&report), vec!["sooner", "later"]);
        assert_eq!(report.total_logins, 1);
    }

    #[test]
    fn system_clock_seconds_become_the_utc_date() {
        assert_eq!(date_from_unix_seconds(0), CredentialDate::new(1970, 1, 1));
        assert_eq!(
            date_from_unix_seconds(1_796_947_200),
            CredentialDate::new(2026, 12, 11)
        );
        assert_eq!(
            date_from_unix_seconds(1_796_947_200 + 86_399),
            CredentialDate::new(2026, 12, 11)
        );
        assert_eq!(
            date_from_unix_seconds(1_796_947_200 + 86_400),
            CredentialDate::new(2026, 12, 12)
        );
    }
}
