use crate::model::{CipherType, VaultItem, VaultLoginUri};
use regex::RegexBuilder;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use url::{Host, Url};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub enum UriMatchMode {
    #[default]
    BaseDomain,
    Host,
    StartsWith,
    Exact,
    RegularExpression,
    Never,
}

impl UriMatchMode {
    #[must_use]
    pub const fn from_code(code: u8) -> Option<Self> {
        match code {
            0 => Some(Self::BaseDomain),
            1 => Some(Self::Host),
            2 => Some(Self::StartsWith),
            3 => Some(Self::Exact),
            4 => Some(Self::RegularExpression),
            5 => Some(Self::Never),
            _ => None,
        }
    }

    #[must_use]
    pub const fn from_bitwarden(code: Option<u8>, default_mode: Self) -> Self {
        match code {
            None => default_mode,
            Some(c) => match Self::from_code(c) {
                Some(mode) => mode,
                None => Self::Never,
            },
        }
    }

    #[must_use]
    pub const fn code(self) -> u8 {
        match self {
            Self::BaseDomain => 0,
            Self::Host => 1,
            Self::StartsWith => 2,
            Self::Exact => 3,
            Self::RegularExpression => 4,
            Self::Never => 5,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum UriMatchStrength {
    RegularExpression,
    BaseDomain,
    StartsWith,
    Host,
    Exact,
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum SchemeKind {
    Web { secure: bool },
    AndroidApp,
    IosApp,
    Other(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum HostKind {
    Domain(String),
    Ipv4(Ipv4Addr),
    Ipv6(Ipv6Addr),
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct ParsedUri {
    scheme: SchemeKind,
    host: HostKind,
    non_default_port: Option<u16>,
}

impl ParsedUri {
    fn host_string(&self) -> String {
        match &self.host {
            HostKind::Domain(dom) => dom.clone(),
            HostKind::Ipv4(addr) => addr.to_string(),
            HostKind::Ipv6(addr) => format!("[{addr}]"),
        }
    }
}

fn parse_uri(raw: &str) -> Option<ParsedUri> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }

    let url = if trimmed.contains("://") {
        Url::parse(trimmed).ok()?
    } else if trimmed.parse::<IpAddr>().is_ok() {
        if trimmed.contains(':') {
            Url::parse(&format!("http://[{trimmed}]")).ok()?
        } else {
            Url::parse(&format!("http://{trimmed}")).ok()?
        }
    } else {
        Url::parse(&format!("http://{trimmed}")).ok()?
    };

    let scheme_lower = url.scheme().to_ascii_lowercase();
    let scheme = match scheme_lower.as_str() {
        "http" | "ws" => SchemeKind::Web { secure: false },
        "https" | "wss" => SchemeKind::Web { secure: true },
        "androidapp" => SchemeKind::AndroidApp,
        "iosapp" => SchemeKind::IosApp,
        _ => SchemeKind::Other(scheme_lower),
    };

    let host = match url.host()? {
        Host::Ipv4(addr) => HostKind::Ipv4(addr),
        Host::Ipv6(addr) => HostKind::Ipv6(addr),
        Host::Domain(dom) => {
            let normalized = dom.trim_end_matches('.').to_ascii_lowercase();
            if normalized.is_empty() {
                return None;
            }
            HostKind::Domain(normalized)
        }
    };

    Some(ParsedUri {
        scheme,
        host,
        non_default_port: url.port(),
    })
}

fn schemes_compatible(stored: &SchemeKind, target: &SchemeKind) -> bool {
    match (stored, target) {
        (
            SchemeKind::Web {
                secure: stored_secure,
            },
            SchemeKind::Web {
                secure: target_secure,
            },
        ) => !*stored_secure || *target_secure,
        _ => stored == target,
    }
}

fn base_domain_of_host(host: &str) -> String {
    psl::domain_str(host).map_or_else(|| host.to_owned(), str::to_owned)
}

#[must_use]
pub fn extract_host(uri: &str) -> Option<String> {
    parse_uri(uri).map(|parsed| parsed.host_string())
}

#[must_use]
pub fn base_domain(uri: &str) -> Option<String> {
    let parsed = parse_uri(uri)?;
    match (&parsed.scheme, &parsed.host) {
        (SchemeKind::AndroidApp | SchemeKind::IosApp, HostKind::Domain(dom)) => Some(dom.clone()),
        (_, HostKind::Domain(dom)) => Some(base_domain_of_host(dom)),
        _ => Some(parsed.host_string()),
    }
}

#[must_use]
pub fn uris_match(stored_uri: &str, target_uri: &str, mode: UriMatchMode) -> bool {
    let stored = stored_uri.trim();
    let target = target_uri.trim();
    if stored.is_empty() || target.is_empty() {
        return false;
    }

    match mode {
        UriMatchMode::Never => false,
        UriMatchMode::Exact => stored == target,
        UriMatchMode::StartsWith => target.starts_with(stored),
        UriMatchMode::RegularExpression => RegexBuilder::new(stored)
            .case_insensitive(true)
            .size_limit(1 << 20)
            .build()
            .is_ok_and(|re| re.is_match(target)),
        UriMatchMode::Host => {
            let (Some(s), Some(t)) = (parse_uri(stored), parse_uri(target)) else {
                return false;
            };
            schemes_compatible(&s.scheme, &t.scheme)
                && s.non_default_port == t.non_default_port
                && s.host == t.host
        }
        UriMatchMode::BaseDomain => {
            let (Some(s), Some(t)) = (parse_uri(stored), parse_uri(target)) else {
                return false;
            };
            if !schemes_compatible(&s.scheme, &t.scheme) {
                return false;
            }
            if s.non_default_port.is_some() && s.non_default_port != t.non_default_port {
                return false;
            }
            match (&s.scheme, &s.host, &t.host) {
                (
                    SchemeKind::AndroidApp | SchemeKind::IosApp,
                    HostKind::Domain(a),
                    HostKind::Domain(b),
                ) => a == b,
                (_, HostKind::Domain(a), HostKind::Domain(b)) => {
                    base_domain_of_host(a) == base_domain_of_host(b)
                }
                (_, HostKind::Ipv4(a), HostKind::Ipv4(b)) => a == b,
                (_, HostKind::Ipv6(a), HostKind::Ipv6(b)) => a == b,
                _ => false,
            }
        }
    }
}

const fn strength_for_mode(mode: UriMatchMode) -> Option<UriMatchStrength> {
    match mode {
        UriMatchMode::Exact => Some(UriMatchStrength::Exact),
        UriMatchMode::Host => Some(UriMatchStrength::Host),
        UriMatchMode::StartsWith => Some(UriMatchStrength::StartsWith),
        UriMatchMode::BaseDomain => Some(UriMatchStrength::BaseDomain),
        UriMatchMode::RegularExpression => Some(UriMatchStrength::RegularExpression),
        UriMatchMode::Never => None,
    }
}

#[must_use]
pub fn login_uri_matches(
    login_uri: &VaultLoginUri,
    target_uri: &str,
    default_mode: UriMatchMode,
) -> bool {
    let Some(stored) = login_uri.uri.as_deref() else {
        return false;
    };
    let mode = UriMatchMode::from_bitwarden(login_uri.match_type, default_mode);
    uris_match(stored, target_uri, mode)
}

#[must_use]
pub fn uri_match_strength(
    item: &VaultItem,
    target_uri: &str,
    default_mode: UriMatchMode,
) -> Option<UriMatchStrength> {
    if item.cipher_type != CipherType::LOGIN || item.is_api_credential() {
        return None;
    }
    let login = item.login.as_ref()?;
    let mut best: Option<UriMatchStrength> = None;
    for login_uri in &login.uris {
        let Some(stored) = login_uri.uri.as_deref() else {
            continue;
        };
        let mode = UriMatchMode::from_bitwarden(login_uri.match_type, default_mode);
        if uris_match(stored, target_uri, mode)
            && let Some(strength) = strength_for_mode(mode)
        {
            best = Some(best.map_or(strength, |cur| cur.max(strength)));
        }
    }
    best
}

#[must_use]
pub fn item_matches_uri(item: &VaultItem, target_uri: &str, default_mode: UriMatchMode) -> bool {
    uri_match_strength(item, target_uri, default_mode).is_some()
}

#[must_use]
pub fn matching_items<'a>(
    items: &'a [VaultItem],
    target_uri: &str,
    default_mode: UriMatchMode,
) -> Vec<&'a VaultItem> {
    let mut scored: Vec<(UriMatchStrength, &'a VaultItem)> = items
        .iter()
        .filter(|item| item.deleted_date.is_none())
        .filter_map(|item| uri_match_strength(item, target_uri, default_mode).map(|s| (s, item)))
        .collect();
    scored.sort_by(|(sa, ia), (sb, ib)| {
        sb.cmp(sa)
            .then_with(|| ib.favorite.cmp(&ia.favorite))
            .then_with(|| ia.name.to_lowercase().cmp(&ib.name.to_lowercase()))
            .then_with(|| ia.id.cmp(&ib.id))
    });
    scored.into_iter().map(|(_, item)| item).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{
        API_CREDENTIAL_MARKER_NAME, API_CREDENTIAL_MARKER_VALUE, CipherType, VaultField, VaultLogin,
    };

    fn login_item(id: &str, name: &str, uris: Vec<(&str, Option<u8>)>) -> VaultItem {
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
                username: Some("user".to_owned()),
                password: None,
                totp: None,
                uris: uris
                    .into_iter()
                    .map(|(u, m)| VaultLoginUri {
                        uri: Some(u.to_owned()),
                        match_type: m,
                    })
                    .collect(),
                password_revision_date: None,
                fido2_credentials: Vec::new(),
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
    fn match_mode_codes_roundtrip_and_unknown_fails_closed() {
        for mode in [
            UriMatchMode::BaseDomain,
            UriMatchMode::Host,
            UriMatchMode::StartsWith,
            UriMatchMode::Exact,
            UriMatchMode::RegularExpression,
            UriMatchMode::Never,
        ] {
            assert_eq!(UriMatchMode::from_code(mode.code()), Some(mode));
            assert_eq!(
                UriMatchMode::from_bitwarden(Some(mode.code()), UriMatchMode::Host),
                mode
            );
        }
        assert_eq!(UriMatchMode::from_code(99), None);
        assert_eq!(
            UriMatchMode::from_bitwarden(None, UriMatchMode::BaseDomain),
            UriMatchMode::BaseDomain
        );
        assert_eq!(
            UriMatchMode::from_bitwarden(Some(99), UriMatchMode::BaseDomain),
            UriMatchMode::Never
        );
    }

    #[test]
    fn base_domain_handles_psl_multi_part_tlds_and_private_suffixes() {
        assert!(uris_match(
            "https://login.bbc.co.uk/auth",
            "https://news.bbc.co.uk/home",
            UriMatchMode::BaseDomain
        ));
        assert!(!uris_match(
            "https://bbc.co.uk",
            "https://evil.co.uk",
            UriMatchMode::BaseDomain
        ));
        assert!(!uris_match(
            "https://co.uk",
            "https://bbc.co.uk",
            UriMatchMode::BaseDomain
        ));

        assert!(uris_match(
            "https://alice.github.io/app",
            "https://docs.alice.github.io/guide",
            UriMatchMode::BaseDomain
        ));
        assert!(!uris_match(
            "https://alice.github.io",
            "https://bob.github.io",
            UriMatchMode::BaseDomain
        ));

        assert_eq!(
            base_domain("https://SUB.Example.CO.UK:8443/path").as_deref(),
            Some("example.co.uk")
        );
        assert_eq!(base_domain("example.com.").as_deref(), Some("example.com"));
    }

    #[test]
    fn https_saved_uri_does_not_match_http_page_in_domain_and_host_modes() {
        for mode in [UriMatchMode::BaseDomain, UriMatchMode::Host] {
            assert!(!uris_match(
                "https://bank.example",
                "http://bank.example",
                mode
            ));
            assert!(!uris_match("wss://bank.example", "ws://bank.example", mode));
            assert!(uris_match(
                "https://bank.example",
                "https://bank.example",
                mode
            ));
            assert!(uris_match(
                "http://bank.example",
                "http://bank.example",
                mode
            ));
            assert!(uris_match(
                "http://bank.example",
                "https://bank.example",
                mode
            ));
            assert!(uris_match("bank.example", "https://bank.example", mode));
            assert!(uris_match("bank.example", "http://bank.example", mode));
        }
        assert!(uris_match(
            "https://bank.example",
            "https://bank.example",
            UriMatchMode::Exact
        ));
        assert!(uris_match(
            "https://bank.example",
            "https://bank.example/login",
            UriMatchMode::StartsWith
        ));
    }

    #[test]
    fn host_mode_matches_host_and_port_across_http_and_https_defaults() {
        assert!(uris_match(
            "https://app.example.com/login",
            "https://app.example.com/settings",
            UriMatchMode::Host
        ));
        assert!(uris_match(
            "http://app.example.com",
            "https://app.example.com:443/login",
            UriMatchMode::Host
        ));
        assert!(uris_match(
            "app.example.com",
            "https://app.example.com/login",
            UriMatchMode::Host
        ));
        assert!(!uris_match(
            "https://app.example.com",
            "https://other.example.com",
            UriMatchMode::Host
        ));
        assert!(!uris_match(
            "https://app.example.com",
            "https://app.example.com:8443",
            UriMatchMode::Host
        ));
        assert!(uris_match(
            "https://app.example.com:8443/a",
            "https://app.example.com:8443/b",
            UriMatchMode::Host
        ));
    }

    #[test]
    fn ipv4_ipv6_and_localhost_matching_respects_ports_and_normalization() {
        assert!(uris_match(
            "http://localhost:3000/login",
            "http://localhost:3000/dashboard",
            UriMatchMode::BaseDomain
        ));
        assert!(!uris_match(
            "http://localhost:3000",
            "http://localhost:8080",
            UriMatchMode::BaseDomain
        ));
        assert!(!uris_match(
            "http://localhost",
            "http://localhost:3000",
            UriMatchMode::Host
        ));
        assert!(!uris_match(
            "http://localhost",
            "http://sub.localhost",
            UriMatchMode::BaseDomain
        ));

        assert!(uris_match(
            "http://192.168.1.10:8080",
            "https://192.168.1.10:8080/admin",
            UriMatchMode::BaseDomain
        ));
        assert!(!uris_match(
            "http://192.168.1.10",
            "http://192.168.1.11",
            UriMatchMode::BaseDomain
        ));

        assert!(uris_match(
            "http://[2001:0db8::1]:8443/a",
            "https://[2001:db8::1]:8443/b",
            UriMatchMode::Host
        ));
        assert!(!uris_match(
            "http://[::1]:3000",
            "http://[::1]:4000",
            UriMatchMode::Host
        ));
        assert_eq!(
            extract_host("http://[::1]:8080/test").as_deref(),
            Some("[::1]")
        );
    }

    #[test]
    fn app_schemes_androidapp_and_iosapp_are_isolated_from_web_and_each_other() {
        assert!(uris_match(
            "androidapp://com.example.app",
            "androidapp://com.example.app",
            UriMatchMode::BaseDomain
        ));
        assert!(!uris_match(
            "androidapp://com.example.app",
            "androidapp://org.example.app",
            UriMatchMode::BaseDomain
        ));
        assert!(!uris_match(
            "androidapp://com.example.app",
            "https://com.example.app",
            UriMatchMode::BaseDomain
        ));
        assert!(!uris_match(
            "androidapp://com.example.app",
            "iosapp://com.example.app",
            UriMatchMode::BaseDomain
        ));
        assert!(uris_match(
            "iosapp://com.apple.Safari",
            "iosapp://com.apple.safari",
            UriMatchMode::Host
        ));
        assert_eq!(
            extract_host("androidapp://com.google.android.gm").as_deref(),
            Some("com.google.android.gm")
        );
    }

    #[test]
    fn starts_with_exact_regex_and_never_modes_work_as_specified() {
        assert!(uris_match(
            "https://example.com/app/",
            "https://example.com/app/login?next=1",
            UriMatchMode::StartsWith
        ));
        assert!(!uris_match(
            "https://example.com/app/",
            "https://example.com/other",
            UriMatchMode::StartsWith
        ));
        assert!(!uris_match(
            "",
            "https://example.com",
            UriMatchMode::StartsWith
        ));

        assert!(uris_match(
            "https://example.com/login",
            "https://example.com/login",
            UriMatchMode::Exact
        ));
        assert!(!uris_match(
            "https://example.com/login",
            "https://example.com/login?foo=bar",
            UriMatchMode::Exact
        ));

        assert!(uris_match(
            r"^https://[a-z]+\.internal\.example\.com(:\d+)?/sso$",
            "https://auth.internal.example.com:8443/sso",
            UriMatchMode::RegularExpression
        ));
        assert!(!uris_match(
            "[invalid-regex",
            "https://example.com",
            UriMatchMode::RegularExpression
        ));

        assert!(!uris_match(
            "https://example.com",
            "https://example.com",
            UriMatchMode::Never
        ));
    }

    #[test]
    fn matching_items_ranks_strength_and_skips_deleted_and_never() {
        let base_item = login_item("1", "Base", vec![("https://example.com", None)]);
        let exact_item = login_item(
            "2",
            "Exact",
            vec![("https://app.example.com/login", Some(3))],
        );
        let never_item = login_item(
            "3",
            "Never",
            vec![("https://app.example.com/login", Some(5))],
        );
        let mut deleted_item = login_item(
            "4",
            "Deleted",
            vec![("https://app.example.com/login", Some(3))],
        );
        deleted_item.deleted_date = Some("2026-01-01T00:00:00Z".to_owned());

        let items = [base_item, exact_item, never_item, deleted_item];
        let matched = matching_items(
            &items,
            "https://app.example.com/login",
            UriMatchMode::BaseDomain,
        );
        let ids: Vec<&str> = matched.iter().map(|i| i.id.as_str()).collect();
        assert_eq!(ids, vec!["2", "1"]);
    }

    #[test]
    fn api_credentials_never_match_a_uri() {
        let plain = login_item("1", "Plain", vec![("https://api.example.com", None)]);
        let mut marked = plain.clone();
        marked.id = "2".to_owned();
        marked.fields.push(VaultField::text(
            API_CREDENTIAL_MARKER_NAME,
            API_CREDENTIAL_MARKER_VALUE,
        ));
        let target = "https://api.example.com/v1";

        let items = [plain.clone(), marked.clone()];
        let matched = matching_items(&items, target, UriMatchMode::BaseDomain);
        let ids: Vec<&str> = matched.iter().map(|i| i.id.as_str()).collect();
        assert_eq!(ids, vec!["1"]);

        assert!(item_matches_uri(&plain, target, UriMatchMode::BaseDomain));
        for mode in [
            UriMatchMode::BaseDomain,
            UriMatchMode::Host,
            UriMatchMode::StartsWith,
            UriMatchMode::RegularExpression,
        ] {
            assert!(!item_matches_uri(&marked, target, mode));
            assert_eq!(uri_match_strength(&marked, target, mode), None);
        }
    }
}
