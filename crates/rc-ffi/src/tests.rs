use super::*;
use rc_core::api::{AuthSession, TwoFactorChallenge, TwoFactorProvider};
use rc_core::crypto::{
    EncString, KdfConfig, UserKey, derive_master_key, derive_master_password_hash,
    stretch_master_key,
};
use rc_core::error::CoreError;
use rc_core::model::{
    CipherType, NewVaultItem, VaultCard, VaultFido2Credential, VaultField, VaultFieldValue,
    VaultFolder, VaultIdentity, VaultItem, VaultLogin, VaultLoginUri, VaultPasswordHistory,
    VaultProfile, VaultSecureNote, VaultSshKey,
};
use rc_core::secret::SecretString;
use rc_core::vault::{SignInOutcome, SyncSummary, VaultStatus};
use serde_json::{Map, json};
use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use wiremock::matchers::{body_string_contains, header, method, path};
use wiremock::{Mock, MockServer, ResponseTemplate};

static TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);

struct TempDirGuard {
    dir: PathBuf,
    db_path: PathBuf,
}

impl TempDirGuard {
    fn new(label: &str) -> Self {
        let id = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
        let dir =
            std::env::temp_dir().join(format!("rc-ffi-test-{}-{}-{id}", std::process::id(), label));
        std::fs::create_dir_all(&dir).unwrap();
        let db_path = dir.join("vault.sqlite");
        Self { dir, db_path }
    }

    fn db_path_str(&self) -> String {
        self.db_path.to_string_lossy().into_owned()
    }

    fn db_path(&self) -> &Path {
        &self.db_path
    }
}

impl Drop for TempDirGuard {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn enc(key: &UserKey, plaintext: &str) -> String {
    EncString::encrypt(plaintext.as_bytes(), key.as_symmetric_key())
        .unwrap()
        .to_string()
}

fn make_login_ffi_item(id: &str, name: &str, uri: &str, pw: &str) -> FfiVaultItem {
    FfiVaultItem {
        id: id.to_owned(),
        organization_id: None,
        folder_id: None,
        cipher_type: FfiCipherType::Login,
        name: name.to_owned(),
        notes: None,
        favorite: false,
        reprompt: None,
        fields: Vec::new(),
        login: Some(FfiVaultLogin {
            username: Some("alice@example.com".to_owned()),
            password: Some(pw.to_owned()),
            totp: Some("GEZDGNBVGY3TQOJQ".to_owned()),
            uris: vec![FfiVaultLoginUri {
                uri: Some(uri.to_owned()),
                match_type: None,
            }],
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
        is_api_credential: false,
        api_credential_expiry: None,
    }
}

#[test]
fn reprompt_allows_only_proven_organization_changes() {
    let mut original = make_login_ffi_item("one", "Login", "https://example.invalid", "sample");
    original.reprompt = Some(1);
    let classify = |updated| classify_item_change(original.clone(), updated, true);
    assert_eq!(classify(original.clone()), FfiItemChange::Unchanged);
    let mut metadata = original.clone();
    metadata.revision_date = Some("2026-12-27T00:00:01Z".to_owned());
    assert_eq!(classify(metadata.clone()), FfiItemChange::Content);
    metadata.favorite = true;
    assert_eq!(classify(metadata.clone()), FfiItemChange::MetadataOnly);
    metadata.folder_id = Some("work".to_owned());
    assert_eq!(classify(metadata.clone()), FfiItemChange::MetadataOnly);
    metadata.favorite = false;
    assert_eq!(classify(metadata.clone()), FfiItemChange::MetadataOnly);
    let mut changed = metadata.clone();
    changed.name.push('x');
    assert_eq!(classify(changed), FfiItemChange::Content);
    let mut changed = metadata.clone();
    changed.login.as_mut().unwrap().totp = None;
    assert_eq!(classify(changed), FfiItemChange::Content);
    let mut changed = metadata.clone();
    changed.collection_ids.push("one".to_owned());
    assert_eq!(classify(changed), FfiItemChange::Content);
    let mut changed = metadata.clone();
    changed.reprompt = None;
    assert_eq!(classify(changed), FfiItemChange::Content);
    metadata.deleted_date = metadata.revision_date.clone();
    assert_eq!(classify(metadata), FfiItemChange::Content);
}

#[test]
fn reprompt_compares_exact_bytes_in_nested_fields() {
    let mut item = make_login_ffi_item("one", "Login", "https://example.invalid", "é");
    item.reprompt = Some(1);
    item.fields.push(FfiVaultField {
        name: Some("custom".to_owned()),
        field_type: FfiFieldType::Hidden,
        value: Some("é".to_owned()),
        linked_id: None,
    });
    let mut changed = item.clone();
    changed.fields[0].value = Some("e\u{301}".to_owned());
    assert_eq!(
        classify_item_change(item.clone(), changed, true),
        FfiItemChange::Content
    );
    let mut changed = item.clone();
    changed.favorite = true;
    changed.login.as_mut().unwrap().password = Some("e\u{301}".to_owned());
    assert_eq!(
        classify_item_change(item, changed, true),
        FfiItemChange::Content
    );
}

#[test]
fn unsupported_field_or_policy_cannot_prove_an_unchanged_record() {
    let mut item = make_login_ffi_item("one", "Login", "https://example.invalid", "sample");
    item.reprompt = Some(1);
    item.fields.push(FfiVaultField {
        name: None,
        field_type: FfiFieldType::Other { code: 42 },
        value: None,
        linked_id: None,
    });
    assert_eq!(
        classify_item_change(item.clone(), item.clone(), true),
        FfiItemChange::Content
    );
    let mut updated = item.clone();
    updated.favorite = true;
    assert_eq!(
        classify_item_change(item.clone(), updated, true),
        FfiItemChange::Content
    );
    item.fields.clear();
    let mut incomplete = item.clone();
    incomplete.login = None;
    assert_eq!(
        classify_item_change(incomplete.clone(), incomplete, true),
        FfiItemChange::Content
    );
    item.reprompt = Some(42);
    assert_eq!(
        classify_item_change(item.clone(), item, true),
        FfiItemChange::Content
    );
}

#[test]
fn reprompt_cannot_assume_opaque_rows_did_not_change() {
    for kind in [FfiCipherType::SshKey, FfiCipherType::Other { code: 71 }] {
        let mut item = make_login_ffi_item("one", "Item", "https://example.invalid", "sample");
        item.login = None;
        item.cipher_type = kind;
        item.reprompt = Some(1);
        assert_eq!(
            classify_item_change(item.clone(), item.clone(), false),
            FfiItemChange::Unchanged
        );
        assert_eq!(
            classify_item_change(item.clone(), item.clone(), true),
            FfiItemChange::Content
        );
        item.revision_date = Some("2026-12-27T00:00:01Z".to_owned());
        assert_eq!(
            classify_item_change(item.clone(), item.clone(), true),
            FfiItemChange::Content
        );
        assert_eq!(
            classify_item_change(item.clone(), item.clone(), false),
            FfiItemChange::Unchanged
        );
        let mut updated = item.clone();
        updated.favorite = true;
        assert_eq!(
            classify_item_change(item, updated, true),
            FfiItemChange::Content
        );
    }
}

fn sample_full_core_item() -> VaultItem {
    VaultItem {
        id: "item-1".to_owned(),
        organization_id: Some("org-1".to_owned()),
        folder_id: Some("folder-1".to_owned()),
        cipher_type: CipherType::LOGIN,
        name: "GitHub".to_owned(),
        notes: Some(SecretString::new("SUPER_SECRET_NOTE_VAL")),
        favorite: true,
        reprompt: Some(1),
        fields: vec![
            VaultField::text("region", "us-east"),
            VaultField::hidden("token", SecretString::new("SUPER_SECRET_FIELD_VAL")),
            VaultField::boolean("mfa", "true"),
            VaultField::linked("linked", 100, Some("val".to_owned())),
            VaultField {
                name: Some("ext".to_owned()),
                value: VaultFieldValue::Other {
                    field_type: 9,
                    value: Some(SecretString::new("SUPER_SECRET_OTHER_VAL")),
                },
                linked_id: None,
            },
        ],
        login: Some(VaultLogin {
            username: Some("octocat".to_owned()),
            password: Some(SecretString::new("SUPER_SECRET_LOGIN_PW")),
            totp: Some(SecretString::new("SUPER_SECRET_TOTP_SEED")),
            uris: vec![VaultLoginUri {
                uri: Some("https://github.com/login".to_owned()),
                match_type: Some(1),
            }],
            password_revision_date: Some("2026-01-01T00:00:00Z".to_owned()),
            fido2_credentials: vec![VaultFido2Credential {
                credential_id: Some("cred-1".to_owned()),
                key_type: Some("public-key".to_owned()),
                key_algorithm: Some("ECDSA".to_owned()),
                key_curve: Some("P-256".to_owned()),
                key_value: Some(SecretString::new("SUPER_SECRET_PASSKEY_PRIV")),
                rp_id: Some("github.com".to_owned()),
                user_handle: Some(SecretString::new("SUPER_SECRET_USER_HANDLE")),
                user_name: Some("octocat".to_owned()),
                counter: Some("1".to_owned()),
                rp_name: Some("GitHub".to_owned()),
                user_display_name: Some("Octocat".to_owned()),
                discoverable: Some("true".to_owned()),
                creation_date: Some("2026-01-01T00:00:00Z".to_owned()),
            }],
        }),
        secure_note: Some(VaultSecureNote { note_type: 0 }),
        card: Some(VaultCard {
            cardholder_name: Some("Alice".to_owned()),
            brand: Some("Visa".to_owned()),
            number: Some(SecretString::new("4111111111119999")),
            exp_month: Some("12".to_owned()),
            exp_year: Some("2030".to_owned()),
            code: Some(SecretString::new("842")),
        }),
        identity: Some(VaultIdentity {
            title: Some("Ms".to_owned()),
            first_name: Some("Alice".to_owned()),
            middle_name: Some("M".to_owned()),
            last_name: Some("Example".to_owned()),
            address1: Some("1 Main".to_owned()),
            address2: None,
            address3: None,
            city: Some("SF".to_owned()),
            state: Some("CA".to_owned()),
            postal_code: Some("94105".to_owned()),
            country: Some("US".to_owned()),
            company: Some("Acme".to_owned()),
            email: Some("alice@example.com".to_owned()),
            phone: Some("555-0100".to_owned()),
            ssn: Some(SecretString::new("999-00-1234")),
            username: Some("alice".to_owned()),
            passport_number: Some(SecretString::new("P-987654")),
            license_number: Some(SecretString::new("L-555444")),
        }),
        ssh_key: None,
        password_history: vec![VaultPasswordHistory {
            password: Some(SecretString::new("SUPER_SECRET_OLD_PW")),
            last_used_date: Some("2025-12-01T00:00:00Z".to_owned()),
        }],
        collection_ids: vec!["col-1".to_owned()],
        revision_date: Some("2026-02-01T00:00:00Z".to_owned()),
        creation_date: Some("2026-01-01T00:00:00Z".to_owned()),
        deleted_date: None,
    }
}

#[test]
fn core_error_maps_to_structured_ffi_error_variants() {
    let cases = [
        (
            CoreError::InvalidInput("bad field".to_owned()),
            FfiError::InvalidInput {
                message: "bad field".to_owned(),
            },
        ),
        (
            CoreError::Crypto("invalid padding".to_owned()),
            FfiError::Crypto {
                message: "invalid padding".to_owned(),
            },
        ),
        (
            CoreError::Network("timeout".to_owned()),
            FfiError::Network {
                message: "timeout".to_owned(),
            },
        ),
        (
            CoreError::Auth("invalid token".to_owned()),
            FfiError::Auth {
                message: "invalid token".to_owned(),
            },
        ),
        (
            CoreError::Api {
                status: 429,
                message: "rate limited".to_owned(),
            },
            FfiError::Api {
                status: 429,
                message: "rate limited".to_owned(),
            },
        ),
        (
            CoreError::Storage("corrupt db".to_owned()),
            FfiError::Storage {
                message: "corrupt db".to_owned(),
            },
        ),
        (
            CoreError::Serialization("bad json".to_owned()),
            FfiError::Serialization {
                message: "bad json".to_owned(),
            },
        ),
        (CoreError::VaultLocked, FfiError::VaultLocked),
        (CoreError::SignedOut, FfiError::SignedOut),
        (
            CoreError::Conflict("stale revision".to_owned()),
            FfiError::Conflict {
                message: "stale revision".to_owned(),
            },
        ),
        (
            CoreError::NotFound("cipher missing".to_owned()),
            FfiError::NotFound {
                message: "cipher missing".to_owned(),
            },
        ),
        (
            CoreError::InvalidMasterPassword,
            FfiError::Auth {
                message: "invalid master password".to_owned(),
            },
        ),
    ];

    for (core_err, expected_ffi) in cases {
        let converted = FfiError::from(core_err);
        assert_eq!(converted, expected_ffi);
        assert_ne!(converted.to_string(), "");
        assert_ne!(format!("{converted:?}"), "");
    }
}

#[test]
fn ffi_error_display_and_debug_never_leak_secrets() {
    let secret_pw = "SentinelMasterPassword#991";
    let secret_totp = "JBSWY3DPEHPK3PXP";
    let secret_api = "sk-live-secret-token-777";
    let secret_bytes = vec![0xab_u8; 64];

    let temp = TempDirGuard::new("error-redaction");
    let engine = new_engine(
        temp.db_path_str(),
        "https://vault.example".to_owned(),
        "dev-1".to_owned(),
        "macOS".to_owned(),
    )
    .unwrap();

    let errors = vec![
        engine
            .unlock_with_password(secret_pw.to_owned())
            .unwrap_err(),
        engine
            .verify_master_password(secret_pw.to_owned())
            .unwrap_err(),
        engine.unlock_with_user_key(secret_bytes).unwrap_err(),
        engine
            .sign_in(
                String::new(),
                secret_pw.to_owned(),
                Some(secret_totp.to_owned()),
                None,
                false,
            )
            .unwrap_err(),
        engine
            .attach_session(FfiSessionTokens {
                access_token: String::new(),
                token_type: "Bearer".to_owned(),
                refresh_token: Some(secret_api.to_owned()),
                two_factor_token: Some(secret_totp.to_owned()),
            })
            .unwrap_err(),
        generate_totp(format!("{secret_totp}-invalid-chars!"), 59).unwrap_err(),
    ];

    for err in errors {
        let disp = format!("{err}");
        let dbg = format!("{err:?}");
        for secret in [secret_pw, secret_totp, secret_api] {
            assert!(!disp.contains(secret), "Display leaked secret: {disp}");
            assert!(!dbg.contains(secret), "Debug leaked secret: {dbg}");
        }
    }
}

#[test]
fn ffi_vault_item_roundtrip_and_debug_redaction() {
    let original = sample_full_core_item();
    let ffi_item = FfiVaultItem::from(&original);
    let item_debug = format!("{ffi_item:?}");
    for secret in [
        "SUPER_SECRET_NOTE_VAL",
        "SUPER_SECRET_FIELD_VAL",
        "SUPER_SECRET_OTHER_VAL",
        "SUPER_SECRET_LOGIN_PW",
        "SUPER_SECRET_TOTP_SEED",
        "SUPER_SECRET_PASSKEY_PRIV",
        "SUPER_SECRET_USER_HANDLE",
        "4111111111119999",
        "842",
        "999-00-1234",
        "P-987654",
        "L-555444",
        "SUPER_SECRET_OLD_PW",
    ] {
        assert!(!item_debug.contains(secret));
    }

    let round_tripped = VaultItem::from(ffi_item);
    assert_eq!(round_tripped, original);

    let new_core = NewVaultItem::login("New Login", original.login.clone().unwrap());
    let new_ffi = NewFfiVaultItem::from(&new_core);
    assert_eq!(NewVaultItem::from(new_ffi), new_core);
}

#[test]
fn ffi_auxiliary_models_roundtrip_and_redact() {
    let folder_core = VaultFolder {
        id: "f-1".to_owned(),
        name: "Work".to_owned(),
        creation_date: Some("2026-01-01T00:00:00Z".to_owned()),
        revision_date: None,
    };
    assert_eq!(
        VaultFolder::from(FfiVaultFolder::from(&folder_core)),
        folder_core
    );

    let profile = VaultProfile {
        id: "u-1".to_owned(),
        name: Some("Alice".to_owned()),
        email: "alice@example.com".to_owned(),
        email_verified: Some(true),
        premium: Some(false),
        master_password_hint: None,
        culture: Some("en-US".to_owned()),
        two_factor_enabled: Some(true),
        security_stamp: Some("stamp".to_owned()),
        kdf: Some(KdfConfig::Argon2id {
            iterations: 3,
            memory_mb: 64,
            parallelism: 4,
        }),
    };
    let ffi_profile = FfiVaultProfile::from(&profile);
    assert_eq!(
        ffi_profile.kdf,
        Some(FfiKdfConfig::Argon2id {
            iterations: 3,
            memory_mb: 64,
            parallelism: 4,
        })
    );

    assert_eq!(
        CipherType::from(FfiCipherType::from(CipherType(99))),
        CipherType(99)
    );
    assert_eq!(
        TwoFactorProvider::from(FfiTwoFactorProvider::Other { code: 42 }),
        TwoFactorProvider::Other(42)
    );
}

#[test]
fn ffi_sign_in_and_session_models_roundtrip_and_redact() {
    let mut provider_data = BTreeMap::new();
    provider_data.insert("Email".to_owned(), json!("a***@example.com"));
    let challenge = TwoFactorChallenge {
        providers: vec![TwoFactorProvider::Authenticator, TwoFactorProvider::Email],
        provider_data,
        error: Some("invalid_grant".to_owned()),
        error_description: Some("Two factor required.".to_owned()),
        extra: Map::new(),
    };
    let outcome = FfiSignInOutcome::try_from(SignInOutcome::TwoFactorRequired(challenge)).unwrap();
    match outcome {
        FfiSignInOutcome::TwoFactorRequired { challenge } => {
            assert_eq!(
                challenge.providers,
                vec![
                    FfiTwoFactorProvider::Authenticator,
                    FfiTwoFactorProvider::Email
                ]
            );
            assert!(challenge.provider_data_json.contains("a***@example.com"));
        }
        FfiSignInOutcome::Unlocked => panic!("expected TwoFactorRequired"),
    }

    let summary = FfiSyncSummary::from(SyncSummary {
        ciphers: 3,
        folders: 1,
        collections: 2,
        synced_at_ms: 1_700_000_000_000,
    });
    assert_eq!(
        (summary.ciphers, summary.folders, summary.collections),
        (3, 1, 2)
    );

    let session_tokens = FfiSessionTokens {
        access_token: "secret-access".to_owned(),
        token_type: "Bearer".to_owned(),
        refresh_token: Some("secret-refresh".to_owned()),
        two_factor_token: Some("secret-2fa".to_owned()),
    };
    let session_debug = format!("{session_tokens:?}");
    assert!(!session_debug.contains("secret-access"));
    assert!(!session_debug.contains("secret-refresh"));
    assert!(!session_debug.contains("secret-2fa"));

    let session = AuthSession {
        access_token: SecretString::new("a"),
        token_type: "Bearer".to_owned(),
        expires_in: 3600,
        refresh_token: None,
        encrypted_user_key: None,
        private_key: None,
        two_factor_token: None,
        kdf: None,
        extra: Map::new(),
    };
    assert_eq!(session.token_type, "Bearer");
    assert_eq!(
        FfiVaultStatus::from(VaultStatus::Locked),
        FfiVaultStatus::Locked
    );
}

#[test]
fn pure_generator_and_totp_functions_work() {
    assert_eq!(core_version(), rc_core::version());

    let pw = generate_password(FfiPasswordOptions {
        length: 20,
        uppercase: FfiCharClassRule {
            enabled: true,
            min_count: 2,
        },
        lowercase: FfiCharClassRule {
            enabled: true,
            min_count: 2,
        },
        digits: FfiCharClassRule {
            enabled: true,
            min_count: 2,
        },
        symbols: FfiCharClassRule {
            enabled: true,
            min_count: 2,
        },
        exclude_ambiguous: true,
    })
    .unwrap();
    assert_eq!(pw.chars().count(), 20);

    let phrase = generate_passphrase(FfiPassphraseOptions {
        word_count: 4,
        separator: ".".to_owned(),
        capitalize: true,
        include_number: true,
    })
    .unwrap();
    assert_eq!(phrase.split('.').count(), 4);

    let totp = generate_totp(
        "otpauth://totp/Example:alice@google.com?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&algorithm=SHA1&digits=8&period=30".to_owned(),
        59,
    )
    .unwrap();
    assert_eq!(totp.code, "94287082");
    assert_eq!(totp.period_seconds, 30);
    assert_eq!(totp.remaining_seconds, 1);
    assert!(!format!("{totp:?}").contains("94287082"));

    let totp_now = generate_totp_now("GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ".to_owned()).unwrap();
    assert_eq!(totp_now.code.len(), 6);
}

#[test]
fn pure_uri_search_and_watchtower_functions_work() {
    let gh = make_login_ffi_item("1", "GitHub", "https://github.com/login", "123456");
    let gl = make_login_ffi_item("2", "GitLab", "https://gitlab.com/login", "123456");
    let items = vec![gh, gl];

    assert!(uris_match(
        "https://github.com/login".to_owned(),
        "https://gist.github.com/foo".to_owned(),
        FfiUriMatchMode::BaseDomain,
    ));
    let matched = matching_items(items.clone(), "https://gist.github.com".to_owned());
    assert_eq!(matched.len(), 1);
    assert_eq!(matched[0].id, "1");

    let mut frecency = HashMap::new();
    frecency.insert(
        "2".to_owned(),
        FfiFrecencyEntry {
            use_count: 5,
            last_used_unix_secs: 1_700_000_000,
        },
    );
    let hits = search_items(
        items.clone(),
        "git".to_owned(),
        Some("https://github.com".to_owned()),
        frecency,
    );
    assert_eq!(hits.len(), 2);
    assert_eq!(hits[0].item.id, "1");
    assert!(hits[0].domain_matched);

    let report = analyze_vault(items);
    assert_eq!(report.total_logins, 2);
    assert_eq!(report.weak_passwords.len(), 2);
    assert_eq!(report.reused_password_groups.len(), 1);
    assert_eq!(report.reused_item_count, 2);
    assert_eq!(
        report.missing_two_factor,
        [] as [types::FfiWatchtowerItemRef; 0]
    );
    assert!(assess_password("123456".to_owned()).is_weak);
}

async fn mount_mock_vault_endpoints(
    server: &MockServer,
    email: &str,
    pw_hash: &SecretString,
    wrapped_user_key: &str,
    user_key: &UserKey,
) {
    Mock::given(method("POST"))
        .and(path("/identity/accounts/prelogin"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "kdf": 0,
            "kdfIterations": 5000
        })))
        .expect(2)
        .mount(server)
        .await;

    let expected_hash = pw_hash.expose_secret().to_owned();
    let wrapped = wrapped_user_key.to_owned();
    Mock::given(method("POST"))
        .and(path("/identity/connect/token"))
        .and(body_string_contains("grant_type=password"))
        .respond_with(move |req: &wiremock::Request| {
            let params: Vec<(String, String)> = url::form_urlencoded::parse(&req.body)
                .into_owned()
                .collect();
            assert!(
                params
                    .iter()
                    .any(|(k, v)| k == "password" && v == &expected_hash)
            );
            let tf_token = params
                .iter()
                .find(|(k, _)| k == "twoFactorToken")
                .map(|(_, v)| v.as_str());
            match tf_token {
                None => ResponseTemplate::new(400).set_body_json(json!({
                    "error": "invalid_grant",
                    "error_description": "Two factor required.",
                    "TwoFactorProviders": ["0"],
                    "TwoFactorProviders2": { "0": null }
                })),
                Some("123456") => ResponseTemplate::new(200).set_body_json(json!({
                    "access_token": "jwt-access-1",
                    "token_type": "Bearer",
                    "expires_in": 3600,
                    "refresh_token": "refresh-1",
                    "TwoFactorToken": "remember-2fa-1",
                    "Key": wrapped,
                    "Kdf": 0,
                    "KdfIterations": 5000
                })),
                Some(_) => ResponseTemplate::new(400).set_body_json(json!({
                    "error": "invalid_grant",
                    "error_description": "Invalid TOTP"
                })),
            }
        })
        .expect(2)
        .mount(server)
        .await;

    Mock::given(method("GET"))
        .and(path("/api/sync"))
        .and(header("authorization", "Bearer jwt-access-1"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "object": "sync",
            "profile": {
                "object": "profile",
                "id": "user-1",
                "name": "Alice",
                "email": email,
                "kdf": 0,
                "kdfIterations": 5000,
                "key": wrapped_user_key
            },
            "folders": [{
                "object": "folder",
                "id": "folder-1",
                "name": enc(user_key, "Work")
            }],
            "collections": [],
            "ciphers": [{
                "object": "cipher",
                "id": "cipher-1",
                "folderId": "folder-1",
                "type": 1,
                "name": enc(user_key, "GitHub"),
                "favorite": true,
                "revisionDate": "2026-01-01T00:00:00Z",
                "login": {
                    "username": enc(user_key, "octocat"),
                    "password": enc(user_key, "gh-secret-pw"),
                    "uris": [{ "uri": enc(user_key, "https://github.com"), "match": null }]
                }
            }],
            "domains": null,
            "sends": [],
            "policies": []
        })))
        .expect(2)
        .mount(server)
        .await;

    mount_mock_mutation_endpoints(server, user_key).await;
}

async fn mount_folder_mutation_endpoints(server: &MockServer) {
    Mock::given(method("PUT"))
        .and(path("/api/folders/folder-2"))
        .and(header("authorization", "Bearer jwt-access-1"))
        .respond_with(|req: &wiremock::Request| {
            let body: serde_json::Value = serde_json::from_slice(&req.body).unwrap();
            ResponseTemplate::new(200).set_body_json(json!({
                "id": "folder-2",
                "name": body["name"],
                "revisionDate": "2026-03-01T12:00:00Z"
            }))
        })
        .expect(1)
        .mount(server)
        .await;
    Mock::given(method("DELETE"))
        .and(path("/api/folders/folder-2"))
        .and(header("authorization", "Bearer jwt-access-1"))
        .respond_with(ResponseTemplate::new(204))
        .expect(1)
        .mount(server)
        .await;
}

async fn mount_mock_mutation_endpoints(server: &MockServer, user_key: &UserKey) {
    mount_folder_mutation_endpoints(server).await;
    Mock::given(method("POST"))
        .and(path("/api/folders"))
        .and(header("authorization", "Bearer jwt-access-1"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "object": "folder",
            "id": "folder-2",
            "name": enc(user_key, "Personal")
        })))
        .expect(1)
        .mount(server)
        .await;

    Mock::given(method("POST"))
        .and(path("/api/ciphers"))
        .and(header("authorization", "Bearer jwt-access-1"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "object": "cipher",
            "id": "cipher-2",
            "type": 1,
            "name": enc(user_key, "Created Item"),
            "favorite": false,
            "revisionDate": "2026-01-02T00:00:00Z",
            "login": {
                "username": enc(user_key, "bob"),
                "password": enc(user_key, "created-pw")
            }
        })))
        .expect(1)
        .mount(server)
        .await;

    Mock::given(method("PUT"))
        .and(path("/api/ciphers/cipher-2"))
        .and(header("authorization", "Bearer jwt-access-1"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "object": "cipher",
            "id": "cipher-2",
            "type": 1,
            "name": enc(user_key, "Updated Item"),
            "favorite": true,
            "revisionDate": "2026-01-03T00:00:00Z",
            "login": {
                "username": enc(user_key, "bob"),
                "password": enc(user_key, "created-pw")
            }
        })))
        .expect(1)
        .mount(server)
        .await;

    Mock::given(method("PUT"))
        .and(path("/api/ciphers/cipher-2/delete"))
        .and(header("authorization", "Bearer jwt-access-1"))
        .respond_with(ResponseTemplate::new(200))
        .expect(1)
        .mount(server)
        .await;

    Mock::given(method("PUT"))
        .and(path("/api/ciphers/cipher-2/restore"))
        .and(header("authorization", "Bearer jwt-access-1"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "object": "cipher",
            "id": "cipher-2",
            "type": 1,
            "name": enc(user_key, "Updated Item"),
            "favorite": true,
            "revisionDate": "2026-01-04T00:00:00Z",
            "deletedDate": null,
            "login": {
                "username": enc(user_key, "bob"),
                "password": enc(user_key, "created-pw")
            }
        })))
        .expect(1)
        .mount(server)
        .await;

    Mock::given(method("DELETE"))
        .and(path("/api/ciphers/cipher-2"))
        .and(header("authorization", "Bearer jwt-access-1"))
        .respond_with(ResponseTemplate::new(200))
        .expect(1)
        .mount(server)
        .await;
}

fn verify_folder_membership(engine: &FfiVaultEngine, empty_folder: &FfiVaultFolder, epoch: u64) {
    let members = engine
        .folder_member_versions("folder-1".to_owned(), epoch)
        .unwrap();
    assert_eq!(members.len(), 1);
    assert!(matches!(
        engine.delete_folder_if_unchanged(empty_folder.clone(), members, epoch),
        Err(FfiError::Conflict { .. })
    ));
    let empty = engine
        .folder_member_versions(empty_folder.id.clone(), epoch)
        .unwrap();
    assert_eq!(empty.len(), 0);
}

fn verify_crud_lifecycle(engine: &Arc<FfiVaultEngine>) {
    let items = engine.list_items().unwrap();
    assert_eq!(items.len(), 1);
    assert_eq!(
        engine.get_item("cipher-1".to_owned()).unwrap().name,
        "GitHub"
    );
    assert_eq!(engine.list_folders().unwrap().len(), 1);
    assert_eq!(
        engine.get_folder("folder-1".to_owned()).unwrap().name,
        "Work"
    );

    let created_folder = engine.create_folder("Personal".to_owned(), None).unwrap();
    assert_eq!(created_folder.id, "folder-2");
    let epoch = engine.session_epoch().unwrap();
    let stale = Some(epoch.wrapping_add(1));
    assert!(matches!(
        engine.rename_folder(created_folder.clone(), "Stale".to_owned(), stale),
        Err(FfiError::VaultLocked)
    ));
    assert!(matches!(
        engine.delete_folder(created_folder.clone(), stale),
        Err(FfiError::VaultLocked)
    ));
    let renamed = engine
        .rename_folder(created_folder.clone(), "Work".to_owned(), Some(epoch))
        .unwrap();
    assert_eq!(renamed.name, "Work");
    assert_eq!(renamed.id, created_folder.id);
    assert!(matches!(
        engine.delete_folder(created_folder, Some(epoch)),
        Err(FfiError::Conflict { .. })
    ));
    verify_folder_membership(engine, &renamed, epoch);
    engine.delete_folder(renamed, Some(epoch)).unwrap();
    assert_eq!(engine.list_folders().unwrap().len(), 1);
    assert_eq!(engine.list_folders().unwrap()[0].id, "folder-1");
    assert_eq!(
        engine.list_items().unwrap()[0].folder_id.as_deref(),
        Some("folder-1")
    );

    let created = engine
        .create_item(
            NewFfiVaultItem {
                organization_id: None,
                folder_id: None,
                cipher_type: FfiCipherType::Login,
                name: "Created Item".to_owned(),
                notes: None,
                favorite: false,
                reprompt: None,
                fields: Vec::new(),
                login: Some(FfiVaultLogin {
                    username: Some("bob".to_owned()),
                    password: Some("created-pw".to_owned()),
                    totp: None,
                    uris: Vec::new(),
                    password_revision_date: None,
                    fido2_credentials: Vec::new(),
                }),
                secure_note: None,
                card: None,
                identity: None,
                ssh_key: None,
            },
            None,
        )
        .unwrap();
    assert_eq!(created.id, "cipher-2");

    let mut to_update = created;
    to_update.name = "Updated Item".to_owned();
    to_update.favorite = true;
    let updated = engine.update_item(to_update, None).unwrap();
    assert_eq!(updated.name, "Updated Item");

    engine
        .soft_delete_item("cipher-2".to_owned(), None)
        .unwrap();
    assert_eq!(engine.list_items().unwrap().len(), 1);
    assert_eq!(engine.list_deleted_items().unwrap().len(), 1);
    assert_eq!(engine.list_all_items().unwrap().len(), 2);

    let restored = engine.restore_item("cipher-2".to_owned(), None).unwrap();
    assert!(restored.deleted_date.is_none());
    assert_eq!(
        engine.list_deleted_items().unwrap(),
        [] as [types::FfiVaultItem; 0]
    );

    engine.delete_item("cipher-2".to_owned(), None).unwrap();
    assert_eq!(engine.list_all_items().unwrap().len(), 1);
}

#[test]
fn engine_creation_validates_inputs() {
    let temp = TempDirGuard::new("validate-inputs");
    assert!(matches!(
        new_engine(
            String::new(),
            "https://vault.example".to_owned(),
            "dev-1".to_owned(),
            "macOS".to_owned()
        ),
        Err(FfiError::InvalidInput { .. })
    ));
    assert!(matches!(
        new_engine(
            temp.db_path_str(),
            "http://remote.example".to_owned(),
            "dev-1".to_owned(),
            "macOS".to_owned()
        ),
        Err(FfiError::InvalidInput { .. })
    ));
}

fn verify_reopen_and_unlock_flows(
    db_path: String,
    server_uri: String,
    exported_key: Vec<u8>,
    exported_tokens: FfiSessionTokens,
    password: &str,
) {
    let reopened = new_engine(
        db_path,
        server_uri,
        "device-1".to_owned(),
        "RealCoffee Test".to_owned(),
    )
    .unwrap();
    assert_eq!(reopened.status(), FfiVaultStatus::Locked);
    assert!(reopened.export_session_for_keystore().unwrap().is_none());

    let key_err = reopened
        .unlock_with_user_key(vec![0xff_u8; 64])
        .unwrap_err();
    assert!(matches!(key_err, FfiError::Auth { .. }));

    reopened.unlock_with_user_key(exported_key).unwrap();
    assert_eq!(reopened.status(), FfiVaultStatus::Unlocked);
    assert_eq!(reopened.list_items().unwrap().len(), 1);

    reopened.attach_session(exported_tokens).unwrap();
    assert_eq!(reopened.sync().unwrap().ciphers, 1);

    reopened.lock().unwrap();
    let wrong_pw = "WrongPassword!999";
    let pw_err = reopened
        .unlock_with_password(wrong_pw.to_owned())
        .unwrap_err();
    assert!(matches!(pw_err, FfiError::Auth { .. }));
    assert!(!pw_err.to_string().contains(wrong_pw));

    reopened.unlock_with_password(password.to_owned()).unwrap();
    assert_eq!(reopened.status(), FfiVaultStatus::Unlocked);

    let tokens_before = reopened.export_session_for_keystore().unwrap();
    let verify_err = reopened
        .verify_master_password(wrong_pw.to_owned())
        .unwrap_err();
    assert_eq!(
        verify_err,
        FfiError::Auth {
            message: "invalid master password".to_owned(),
        }
    );
    assert!(!verify_err.to_string().contains(wrong_pw));
    assert_eq!(reopened.status(), FfiVaultStatus::Unlocked);
    reopened
        .verify_master_password(password.to_owned())
        .unwrap();
    assert_eq!(reopened.status(), FfiVaultStatus::Unlocked);
    assert_eq!(
        reopened.export_session_for_keystore().unwrap(),
        tokens_before
    );

    reopened.lock().unwrap();
    assert_eq!(
        reopened.verify_master_password(password.to_owned()),
        Err(FfiError::VaultLocked)
    );
    assert_eq!(reopened.status(), FfiVaultStatus::Locked);
    reopened.unlock_with_password(password.to_owned()).unwrap();

    reopened.sign_out().unwrap();
    assert_eq!(reopened.status(), FfiVaultStatus::SignedOut);
    assert!(matches!(reopened.list_items(), Err(FfiError::SignedOut)));
}

#[test]
fn ffi_passkey_standalone_roundtrip_and_redaction() {
    let user_handle = b"FFI_SECRET_USER_HANDLE".to_vec();
    let user_handle_debug = format!("{user_handle:?}");
    let user_handle_needle = user_handle_debug
        .trim_start_matches('[')
        .trim_end_matches(']');
    let req = FfiCreatePasskeyRequest {
        rp_id: "example.com".to_owned(),
        rp_name: Some("Example".to_owned()),
        user_handle,
        user_name: "alice@example.com".to_owned(),
        user_display_name: Some("Alice".to_owned()),
        client_data: FfiPasskeyClientDataInput::Challenge {
            challenge: b"ffi-create-challenge".to_vec(),
            origin: Some("https://login.example.com".to_owned()),
            cross_origin: false,
        },
        pub_key_cred_params: vec![-7],
        discoverable: true,
        user_verified: true,
        creation_date: Some("2026-05-01T00:00:00Z".to_owned()),
        target_item_id: None,
        item_name: Some("Example FFI Passkey".to_owned()),
        exclude_credential_ids: Vec::new(),
    };
    assert!(!format!("{req:?}").contains(user_handle_needle));

    let standalone = create_passkey_credential(req).unwrap();
    assert_eq!(standalone.algorithm, FfiPasskeyAlgorithm::Es256);
    assert!(
        !format!("{standalone:?}").contains(standalone.credential.key_value.as_deref().unwrap())
    );

    let asserted_standalone = assert_passkey_credential(
        standalone.credential.clone(),
        FfiAssertPasskeyRequest {
            item_id: None,
            credential_id: None,
            rp_id: "example.com".to_owned(),
            client_data: FfiPasskeyClientDataInput::Challenge {
                challenge: b"ffi-assert-challenge".to_vec(),
                origin: Some("https://app.example.com".to_owned()),
                cross_origin: false,
            },
            user_verified: true,
        },
    )
    .unwrap();
    assert!(!format!("{asserted_standalone:?}").contains(user_handle_needle));
    verify_passkey_signature(
        standalone.public_key_cose.clone(),
        asserted_standalone.authenticator_data.clone(),
        asserted_standalone.client_data_json.clone(),
        asserted_standalone.signature.clone(),
    )
    .unwrap();

    let mut login_item = make_login_ffi_item("pk-item-1", "Example", "https://example.com", "pw");
    login_item
        .login
        .as_mut()
        .unwrap()
        .fido2_credentials
        .push(standalone.credential);
    let found =
        find_matching_passkeys(vec![login_item], "example.com".to_owned(), Vec::new()).unwrap();
    assert_eq!(found.len(), 1);
    assert_eq!(found[0].item_id, "pk-item-1");
}

async fn mount_mock_passkey_endpoints(
    server: &MockServer,
    email: &str,
    pw_hash: &SecretString,
    wrapped_user_key: &str,
) {
    Mock::given(method("POST"))
        .and(path("/identity/accounts/prelogin"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "kdf": 0,
            "kdfIterations": 5000
        })))
        .expect(1)
        .mount(server)
        .await;

    let expected_hash = pw_hash.expose_secret().to_owned();
    let wrapped = wrapped_user_key.to_owned();
    Mock::given(method("POST"))
        .and(path("/identity/connect/token"))
        .respond_with(move |req: &wiremock::Request| {
            let has_hash = url::form_urlencoded::parse(&req.body)
                .any(|(k, v)| k == "password" && v == expected_hash);
            assert!(has_hash);
            ResponseTemplate::new(200).set_body_json(json!({
                "access_token": "jwt-pk-1",
                "token_type": "Bearer",
                "expires_in": 3600,
                "refresh_token": "refresh-pk-1",
                "Key": wrapped,
                "Kdf": 0,
                "KdfIterations": 5000
            }))
        })
        .expect(1)
        .mount(server)
        .await;

    Mock::given(method("GET"))
        .and(path("/api/sync"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "object": "sync",
            "profile": {
                "object": "profile",
                "id": "user-pk-1",
                "email": email,
                "kdf": 0,
                "kdfIterations": 5000,
                "key": wrapped_user_key
            },
            "folders": [],
            "collections": [],
            "ciphers": [],
            "domains": null,
            "sends": [],
            "policies": []
        })))
        .expect(1)
        .mount(server)
        .await;

    Mock::given(method("POST"))
        .and(path("/api/ciphers"))
        .respond_with(|req: &wiremock::Request| {
            let mut body: serde_json::Value = serde_json::from_slice(&req.body).unwrap();
            body["object"] = json!("cipher");
            body["id"] = json!("cipher-ffi-pk-1");
            body["revisionDate"] = json!("2026-05-01T00:00:00Z");
            ResponseTemplate::new(200).set_body_json(body)
        })
        .expect(1)
        .mount(server)
        .await;

    Mock::given(method("PUT"))
        .and(path("/api/ciphers/cipher-ffi-pk-1"))
        .respond_with(|req: &wiremock::Request| {
            let mut body: serde_json::Value = serde_json::from_slice(&req.body).unwrap();
            body["object"] = json!("cipher");
            body["id"] = json!("cipher-ffi-pk-1");
            body["revisionDate"] = json!("2026-05-01T00:01:00Z");
            ResponseTemplate::new(200).set_body_json(body)
        })
        .expect(2)
        .mount(server)
        .await;
}

#[test]
fn ffi_passkey_engine_lifecycle_persists_passkeys_and_counter() {
    let temp = TempDirGuard::new("ffi-passkey-engine");
    let rt = tokio::runtime::Runtime::new().unwrap();
    let server = rt.block_on(MockServer::start());

    let email = "ffipk@example.com";
    let password = "MasterPassword!2026#PK";
    let kdf = KdfConfig::Pbkdf2 { iterations: 5000 };
    let master_key = derive_master_key(&SecretString::new(password), email, kdf).unwrap();
    let pw_hash = derive_master_password_hash(&master_key, &SecretString::new(password));
    let stretched = stretch_master_key(&master_key).unwrap();
    let user_key = UserKey::generate().unwrap();
    let wrapped_user_key =
        EncString::encrypt(user_key.to_secret_bytes().expose_secret(), &stretched)
            .unwrap()
            .to_string();

    rt.block_on(mount_mock_passkey_endpoints(
        &server,
        email,
        &pw_hash,
        &wrapped_user_key,
    ));

    let engine = new_engine(
        temp.db_path_str(),
        server.uri(),
        "dev-pk".to_owned(),
        "macOS".to_owned(),
    )
    .unwrap();
    assert_eq!(
        engine
            .sign_in(email.to_owned(), password.to_owned(), None, None, false)
            .unwrap(),
        FfiSignInOutcome::Unlocked
    );
    engine.sync().unwrap();

    let created = engine
        .create_passkey(
            FfiCreatePasskeyRequest {
                rp_id: "example.org".to_owned(),
                rp_name: Some("Example Org".to_owned()),
                user_handle: b"user-handle-99".to_vec(),
                user_name: "bob@example.org".to_owned(),
                user_display_name: Some("Bob".to_owned()),
                client_data: FfiPasskeyClientDataInput::Challenge {
                    challenge: b"engine-reg-challenge".to_vec(),
                    origin: Some("https://example.org".to_owned()),
                    cross_origin: false,
                },
                pub_key_cred_params: vec![-8],
                discoverable: true,
                user_verified: true,
                creation_date: None,
                target_item_id: None,
                item_name: Some("Org Passkey".to_owned()),
                exclude_credential_ids: Vec::new(),
            },
            None,
        )
        .unwrap();
    assert_eq!(created.item.id, "cipher-ffi-pk-1");
    assert_eq!(created.response.algorithm, FfiPasskeyAlgorithm::EdDsa);

    let listed = engine
        .list_passkeys_for_rp("example.org".to_owned(), Vec::new())
        .unwrap();
    assert_eq!(listed.len(), 1);
    assert_eq!(listed[0].item_id, "cipher-ffi-pk-1");

    let mut updated_item = created.item;
    updated_item.login.as_mut().unwrap().fido2_credentials[0].counter = Some("9".to_owned());
    let _ = engine.update_item(updated_item, None).unwrap();

    let asserted = engine
        .assert_passkey(
            FfiAssertPasskeyRequest {
                item_id: Some("cipher-ffi-pk-1".to_owned()),
                credential_id: Some(created.response.credential_id_raw),
                rp_id: "example.org".to_owned(),
                client_data: FfiPasskeyClientDataInput::Challenge {
                    challenge: b"engine-auth-challenge".to_vec(),
                    origin: Some("https://app.example.org".to_owned()),
                    cross_origin: false,
                },
                user_verified: true,
            },
            None,
        )
        .unwrap();

    assert!(asserted.response.counter_updated);
    assert_eq!(asserted.response.credential.counter.as_deref(), Some("10"));
    assert_eq!(
        asserted.item.login.as_ref().unwrap().fido2_credentials[0]
            .counter
            .as_deref(),
        Some("10")
    );
    verify_passkey_signature(
        created.response.public_key_cose,
        asserted.response.authenticator_data,
        asserted.response.client_data_json,
        asserted.response.signature,
    )
    .unwrap();
}

#[test]
fn engine_lifecycle_sign_in_sync_crud_lock_and_restore() {
    let temp = TempDirGuard::new("lifecycle");
    let rt = tokio::runtime::Runtime::new().unwrap();
    let server = rt.block_on(MockServer::start());

    let email = "ffi@example.com";
    let password = "MasterPassword!2026#FFI";
    let kdf = KdfConfig::Pbkdf2 { iterations: 5000 };
    let master_key = derive_master_key(&SecretString::new(password), email, kdf).unwrap();
    let pw_hash = derive_master_password_hash(&master_key, &SecretString::new(password));
    let stretched = stretch_master_key(&master_key).unwrap();
    let user_key = UserKey::generate().unwrap();
    let wrapped_user_key =
        EncString::encrypt(user_key.to_secret_bytes().expose_secret(), &stretched)
            .unwrap()
            .to_string();

    rt.block_on(mount_mock_vault_endpoints(
        &server,
        email,
        &pw_hash,
        &wrapped_user_key,
        &user_key,
    ));

    let engine = new_engine(
        temp.db_path_str(),
        server.uri(),
        "device-1".to_owned(),
        "RealCoffee Test".to_owned(),
    )
    .unwrap();
    assert_eq!(engine.status(), FfiVaultStatus::SignedOut);
    assert!(matches!(engine.lock(), Err(FfiError::SignedOut)));
    assert!(matches!(engine.list_items(), Err(FfiError::SignedOut)));
    assert!(matches!(
        engine.export_session_for_keystore(),
        Err(FfiError::SignedOut)
    ));

    let first_sign_in = engine
        .sign_in(email.to_owned(), password.to_owned(), None, None, false)
        .unwrap();
    assert!(matches!(
        first_sign_in,
        FfiSignInOutcome::TwoFactorRequired { .. }
    ));

    let second_sign_in = engine
        .sign_in(
            email.to_owned(),
            password.to_owned(),
            Some("123456".to_owned()),
            Some(FfiTwoFactorProvider::Authenticator),
            true,
        )
        .unwrap();
    assert_eq!(second_sign_in, FfiSignInOutcome::Unlocked);
    assert_eq!(engine.status(), FfiVaultStatus::Unlocked);
    assert!(temp.db_path().exists());

    let exported_tokens = engine.export_session_for_keystore().unwrap().unwrap();
    assert_eq!(exported_tokens.access_token, "jwt-access-1");
    assert_eq!(exported_tokens.refresh_token.as_deref(), Some("refresh-1"));
    assert_eq!(
        exported_tokens.two_factor_token.as_deref(),
        Some("remember-2fa-1")
    );

    let exported_key = engine.export_user_key_for_keystore().unwrap();
    assert_eq!(exported_key.len(), 64);

    let summary = engine.sync().unwrap();
    assert_eq!(summary.ciphers, 1);
    assert_eq!(summary.folders, 1);
    assert!(engine.last_sync_at_ms().unwrap().is_some());
    assert_eq!(engine.profile().unwrap().unwrap().email, email);

    verify_crud_lifecycle(&engine);

    engine.lock().unwrap();
    assert_eq!(engine.status(), FfiVaultStatus::Locked);
    assert!(matches!(engine.list_items(), Err(FfiError::VaultLocked)));
    assert!(matches!(
        engine.export_user_key_for_keystore(),
        Err(FfiError::VaultLocked)
    ));
    drop(engine);

    verify_reopen_and_unlock_flows(
        temp.db_path_str(),
        server.uri(),
        exported_key,
        exported_tokens,
        password,
    );
}

fn stale_epoch_passkey_request(challenge: &[u8]) -> FfiCreatePasskeyRequest {
    FfiCreatePasskeyRequest {
        rp_id: "example.org".to_owned(),
        rp_name: None,
        user_handle: b"user".to_vec(),
        user_name: "bob@example.org".to_owned(),
        user_display_name: None,
        client_data: FfiPasskeyClientDataInput::Challenge {
            challenge: challenge.to_vec(),
            origin: Some("https://example.org".to_owned()),
            cross_origin: false,
        },
        pub_key_cred_params: vec![-8],
        discoverable: true,
        user_verified: true,
        creation_date: None,
        target_item_id: None,
        item_name: None,
        exclude_credential_ids: Vec::new(),
    }
}

fn stale_epoch_assert_request(item_id: &str) -> FfiAssertPasskeyRequest {
    FfiAssertPasskeyRequest {
        item_id: Some(item_id.to_owned()),
        credential_id: None,
        rp_id: "example.org".to_owned(),
        client_data: FfiPasskeyClientDataInput::Challenge {
            challenge: b"stale".to_vec(),
            origin: Some("https://example.org".to_owned()),
            cross_origin: false,
        },
        user_verified: true,
    }
}

#[test]
fn stale_session_epoch_is_rejected_before_any_request() {
    let temp = TempDirGuard::new("stale-epoch");
    let rt = tokio::runtime::Runtime::new().unwrap();
    let server = rt.block_on(MockServer::start());

    let email = "epoch@example.com";
    let password = "MasterPassword!2026#Epoch";
    let kdf = KdfConfig::Pbkdf2 { iterations: 5000 };
    let master_key = derive_master_key(&SecretString::new(password), email, kdf).unwrap();
    let pw_hash = derive_master_password_hash(&master_key, &SecretString::new(password));
    let stretched = stretch_master_key(&master_key).unwrap();
    let user_key = UserKey::generate().unwrap();
    let wrapped_user_key =
        EncString::encrypt(user_key.to_secret_bytes().expose_secret(), &stretched)
            .unwrap()
            .to_string();

    rt.block_on(mount_mock_passkey_endpoints(
        &server,
        email,
        &pw_hash,
        &wrapped_user_key,
    ));

    let engine = new_engine(
        temp.db_path_str(),
        server.uri(),
        "device-epoch".to_owned(),
        "RealCoffee Test".to_owned(),
    )
    .unwrap();
    engine
        .sign_in(email.to_owned(), password.to_owned(), None, None, false)
        .unwrap();
    engine.sync().unwrap();
    let seed_request = stale_epoch_passkey_request(b"seed");
    let seeded = engine.create_passkey(seed_request, None).unwrap();

    let old_epoch = engine.session_epoch().unwrap();
    assert_eq!(engine.session_epoch().unwrap(), old_epoch);
    let mut seeded_item = seeded.item;
    seeded_item.login.as_mut().unwrap().fido2_credentials[0].counter = Some("9".to_owned());
    let existing = engine.update_item(seeded_item, None).unwrap();
    let existing_id = existing.id.clone();

    engine.lock().unwrap();
    engine.unlock_with_password(password.to_owned()).unwrap();
    assert_ne!(engine.session_epoch().unwrap(), old_epoch);

    rt.block_on(server.reset());
    let stale = Some(old_epoch);

    let new_item = NewFfiVaultItem {
        organization_id: None,
        folder_id: None,
        cipher_type: FfiCipherType::Login,
        name: "Stale".to_owned(),
        notes: None,
        favorite: false,
        reprompt: None,
        fields: Vec::new(),
        login: None,
        secure_note: None,
        card: None,
        identity: None,
        ssh_key: None,
    };
    let passkey_request = stale_epoch_passkey_request(b"stale");
    let assert_request = stale_epoch_assert_request(&existing_id);

    assert!(matches!(
        engine.create_item(new_item, stale),
        Err(FfiError::VaultLocked)
    ));
    assert!(matches!(
        engine.update_item(existing, stale),
        Err(FfiError::VaultLocked)
    ));
    assert!(matches!(
        engine.soft_delete_item(existing_id.clone(), stale),
        Err(FfiError::VaultLocked)
    ));
    assert!(matches!(
        engine.restore_item(existing_id.clone(), stale),
        Err(FfiError::VaultLocked)
    ));
    assert!(matches!(
        engine.delete_item(existing_id.clone(), stale),
        Err(FfiError::VaultLocked)
    ));
    assert!(matches!(
        engine.create_folder("Stale".to_owned(), stale),
        Err(FfiError::VaultLocked)
    ));
    assert!(matches!(
        engine.create_passkey(passkey_request, stale),
        Err(FfiError::VaultLocked)
    ));
    assert!(matches!(
        engine.assert_passkey(assert_request, stale),
        Err(FfiError::VaultLocked)
    ));

    assert!(rt.block_on(server.received_requests()).unwrap().is_empty());
}

const SSH_PRIVATE_KEY: &str = "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW\nQyNTUxOQAAACDFFIPRIVATEKEYMATERIALFORTESTSONLYxyzzy\n-----END OPENSSH PRIVATE KEY-----\n";
const SSH_PUBLIC_KEY: &str = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPublicHalfOnly test@example";
const SSH_FINGERPRINT: &str = "SHA256:Zm9vYmFyZmluZ2VycHJpbnQ";

fn assert_no_private_key_window(text: &str) {
    assert_no_secret_window(SSH_PRIVATE_KEY, "", text);
}

fn assert_no_secret_window(secret: &str, public: &str, text: &str) {
    let mut checked = 0_usize;
    for window in secret.as_bytes().windows(20) {
        let needle = std::str::from_utf8(window).unwrap();
        if public.contains(needle) {
            continue;
        }
        checked += 1;
        assert!(
            !text.contains(needle),
            "leaked private key window {needle:?}"
        );
    }
    assert!(checked > 0);
}

fn sample_ssh_core_item() -> VaultItem {
    VaultItem {
        id: "ssh-item-1".to_owned(),
        organization_id: None,
        folder_id: None,
        cipher_type: CipherType::SSH_KEY,
        name: "Deploy Key".to_owned(),
        notes: None,
        favorite: false,
        reprompt: None,
        fields: Vec::new(),
        login: None,
        secure_note: None,
        card: None,
        identity: None,
        ssh_key: Some(VaultSshKey {
            private_key: Some(SecretString::new(SSH_PRIVATE_KEY)),
            public_key: Some(SSH_PUBLIC_KEY.to_owned()),
            key_fingerprint: Some(SSH_FINGERPRINT.to_owned()),
        }),
        password_history: Vec::new(),
        collection_ids: Vec::new(),
        revision_date: Some("2026-02-01T00:00:00Z".to_owned()),
        creation_date: None,
        deleted_date: None,
    }
}

#[test]
fn ffi_ssh_key_item_carries_public_half_only_and_debug_never_prints_private_key() {
    let ffi_item = FfiVaultItem::from(&sample_ssh_core_item());
    assert_eq!(
        ffi_item.ssh_key,
        Some(FfiVaultSshKey {
            public_key: Some(SSH_PUBLIC_KEY.to_owned()),
            key_fingerprint: Some(SSH_FINGERPRINT.to_owned()),
        })
    );
    let item_debug = format!("{ffi_item:?}");
    assert!(item_debug.contains(SSH_PUBLIC_KEY));
    assert_no_private_key_window(&item_debug);
    assert_no_private_key_window(&format!("{:?}", ffi_item.ssh_key));
    assert_eq!(VaultItem::from(ffi_item).ssh_key, None);
}

struct SshKeyEngineFixture {
    temp: TempDirGuard,
    rt: tokio::runtime::Runtime,
    server: MockServer,
    engine: Arc<FfiVaultEngine>,
    password: &'static str,
    stored_ssh_key_json: serde_json::Value,
}

fn ssh_key_engine_fixture(label: &str) -> SshKeyEngineFixture {
    let temp = TempDirGuard::new(label);
    let rt = tokio::runtime::Runtime::new().unwrap();
    let server = rt.block_on(MockServer::start());

    let email = "ssh@example.com";
    let password = "MasterPassword!2026#Ssh";
    let kdf = KdfConfig::Pbkdf2 { iterations: 5000 };
    let master_key = derive_master_key(&SecretString::new(password), email, kdf).unwrap();
    let pw_hash = derive_master_password_hash(&master_key, &SecretString::new(password));
    let stretched = stretch_master_key(&master_key).unwrap();
    let user_key = UserKey::generate().unwrap();
    let wrapped_user_key =
        EncString::encrypt(user_key.to_secret_bytes().expose_secret(), &stretched)
            .unwrap()
            .to_string();
    let stored_ssh_key_json = json!({
        "privateKey": enc(&user_key, SSH_PRIVATE_KEY),
        "publicKey": enc(&user_key, SSH_PUBLIC_KEY),
        "keyFingerprint": enc(&user_key, SSH_FINGERPRINT),
        "futureSshKeyProp": "kept"
    });

    rt.block_on(async {
        Mock::given(method("POST"))
            .and(path("/identity/accounts/prelogin"))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({
                "kdf": 0,
                "kdfIterations": 5000
            })))
            .mount(&server)
            .await;
        let expected_hash = pw_hash.expose_secret().to_owned();
        let wrapped = wrapped_user_key.clone();
        Mock::given(method("POST"))
            .and(path("/identity/connect/token"))
            .respond_with(move |req: &wiremock::Request| {
                assert!(
                    url::form_urlencoded::parse(&req.body)
                        .any(|(k, v)| k == "password" && v == expected_hash)
                );
                ResponseTemplate::new(200).set_body_json(json!({
                    "access_token": "jwt-ssh-1",
                    "token_type": "Bearer",
                    "expires_in": 3600,
                    "refresh_token": "refresh-ssh-1",
                    "Key": wrapped,
                    "Kdf": 0,
                    "KdfIterations": 5000
                }))
            })
            .mount(&server)
            .await;
        Mock::given(method("GET"))
            .and(path("/api/sync"))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({
                "object": "sync",
                "profile": {
                    "object": "profile",
                    "id": "user-ssh-1",
                    "email": email,
                    "kdf": 0,
                    "kdfIterations": 5000,
                    "key": wrapped_user_key
                },
                "folders": [],
                "collections": [],
                "ciphers": [{
                    "object": "cipher",
                    "id": "cipher-ssh-1",
                    "type": 5,
                    "name": enc(&user_key, "Deploy Key"),
                    "favorite": false,
                    "revisionDate": "2026-02-01T00:00:00Z",
                    "sshKey": stored_ssh_key_json.clone()
                }],
                "domains": null,
                "sends": [],
                "policies": []
            })))
            .mount(&server)
            .await;
    });

    let engine = new_engine(
        temp.db_path_str(),
        server.uri(),
        "device-ssh".to_owned(),
        "RealCoffee Test".to_owned(),
    )
    .unwrap();
    engine
        .sign_in(email.to_owned(), password.to_owned(), None, None, false)
        .unwrap();
    engine.sync().unwrap();

    SshKeyEngineFixture {
        temp,
        rt,
        server,
        engine,
        password,
        stored_ssh_key_json,
    }
}

#[test]
fn website_icon_account_check_rejects_mismatched_identity_without_network_access() {
    let fixture = ssh_key_engine_fixture("website-icons");
    let url = fixture.server.uri();
    let matches = |server: &str, device: &str| {
        fixture.engine.matches_website_icon_account(
            server.to_owned(),
            "ssh@example.com".to_owned(),
            "user-ssh-1".to_owned(),
            device.to_owned(),
        )
    };
    let request_count = || {
        fixture
            .rt
            .block_on(fixture.server.received_requests())
            .unwrap()
            .len()
    };
    let before = request_count();
    assert!(matches(&url, "device-ssh"));
    assert!(!matches(&url, "other-device"));
    assert!(!matches("https://other.invalid", "device-ssh"));
    assert!(!matches("https://user@other.invalid", "device-ssh"));
    fixture.engine.lock().unwrap();
    assert!(!matches(&url, "device-ssh"));
    assert_eq!(request_count(), before);
}

#[test]
fn ssh_private_key_is_returned_only_while_unlocked_in_the_expected_session() {
    let fixture = ssh_key_engine_fixture("ssh-private-key");
    let engine = &fixture.engine;
    let id = "cipher-ssh-1".to_owned();

    let item = engine.get_item(id.clone()).unwrap();
    assert_eq!(item.cipher_type, FfiCipherType::SshKey);
    assert_eq!(
        item.ssh_key,
        Some(FfiVaultSshKey {
            public_key: Some(SSH_PUBLIC_KEY.to_owned()),
            key_fingerprint: Some(SSH_FINGERPRINT.to_owned()),
        })
    );
    assert_no_private_key_window(&format!("{item:?}"));
    assert_no_private_key_window(&format!("{:?}", engine.list_items().unwrap()));

    let epoch = engine.session_epoch().unwrap();
    assert_eq!(
        engine.ssh_private_key(id.clone(), None).unwrap().as_deref(),
        Some(SSH_PRIVATE_KEY)
    );
    assert_eq!(
        engine
            .ssh_private_key(id.clone(), Some(epoch))
            .unwrap()
            .as_deref(),
        Some(SSH_PRIVATE_KEY)
    );

    let missing = engine
        .ssh_private_key("missing".to_owned(), Some(epoch))
        .unwrap_err();
    assert!(matches!(missing, FfiError::NotFound { .. }));
    assert_no_private_key_window(&format!("{missing:?} {missing}"));

    engine.lock().unwrap();
    let locked = engine.ssh_private_key(id.clone(), None).unwrap_err();
    assert_eq!(locked, FfiError::VaultLocked);
    assert_no_private_key_window(&format!("{locked:?} {locked}"));
    assert_eq!(
        engine.ssh_private_key(id.clone(), Some(epoch)),
        Err(FfiError::VaultLocked)
    );

    engine
        .unlock_with_password(fixture.password.to_owned())
        .unwrap();
    assert_ne!(engine.session_epoch().unwrap(), epoch);
    assert_eq!(
        engine.ssh_private_key(id.clone(), Some(epoch)),
        Err(FfiError::VaultLocked)
    );
    let current = engine.session_epoch().unwrap();
    assert_eq!(
        engine
            .ssh_private_key(id.clone(), Some(current))
            .unwrap()
            .as_deref(),
        Some(SSH_PRIVATE_KEY)
    );

    engine.sign_out().unwrap();
    assert_eq!(engine.ssh_private_key(id, None), Err(FfiError::SignedOut));
}

#[test]
fn update_item_from_ffi_ssh_key_item_keeps_stored_private_key_public_key_and_fingerprint() {
    let fixture = ssh_key_engine_fixture("ssh-update");
    let engine = &fixture.engine;
    let id = "cipher-ssh-1".to_owned();
    let stored = fixture.stored_ssh_key_json.clone();

    fixture.rt.block_on(
        Mock::given(method("PUT"))
            .and(path("/api/ciphers/cipher-ssh-1"))
            .respond_with(move |req: &wiremock::Request| {
                let mut body: serde_json::Value = serde_json::from_slice(&req.body).unwrap();
                assert_eq!(body["sshKey"], stored);
                body["object"] = json!("cipher");
                body["id"] = json!("cipher-ssh-1");
                body["revisionDate"] = json!("2026-02-02T00:00:00Z");
                ResponseTemplate::new(200).set_body_json(body)
            })
            .expect(1)
            .mount(&fixture.server),
    );

    let mut item = engine.get_item(id.clone()).unwrap();
    let ssh_before = item.ssh_key.clone();
    item.name = "Renamed Deploy Key".to_owned();
    let updated = engine.update_item(item, None).unwrap();

    assert_eq!(updated.name, "Renamed Deploy Key");
    assert_eq!(updated.ssh_key, ssh_before);
    assert_eq!(engine.get_item(id.clone()).unwrap().ssh_key, ssh_before);
    assert_eq!(
        engine.ssh_private_key(id, None).unwrap().as_deref(),
        Some(SSH_PRIVATE_KEY)
    );
    fixture.rt.block_on(fixture.server.verify());
}

const ED25519_FIXTURE: &str = include_str!("../../rc-core/tests/fixtures/ssh/ed25519");
const ED25519_PASSPHRASE_FIXTURE: &str =
    include_str!("../../rc-core/tests/fixtures/ssh/ed25519_passphrase");

fn new_ssh_key_item(name: &str, material: FfiSshKeyMaterial) -> NewFfiVaultItem {
    NewFfiVaultItem {
        organization_id: None,
        folder_id: None,
        cipher_type: FfiCipherType::SshKey,
        name: name.to_owned(),
        notes: None,
        favorite: false,
        reprompt: None,
        fields: Vec::new(),
        login: None,
        secure_note: None,
        card: None,
        identity: None,
        ssh_key: Some(material),
    }
}

#[test]
fn generated_ssh_key_creates_an_item_whose_public_half_and_private_key_read_back() {
    let fixture = ssh_key_engine_fixture("ssh-create");
    let engine = &fixture.engine;
    fixture.rt.block_on(
        Mock::given(method("POST"))
            .and(path("/api/ciphers"))
            .respond_with(|req: &wiremock::Request| {
                let mut body: serde_json::Value = serde_json::from_slice(&req.body).unwrap();
                body["object"] = json!("cipher");
                body["id"] = json!("cipher-ssh-created");
                body["revisionDate"] = json!("2026-02-03T00:00:00Z");
                ResponseTemplate::new(200).set_body_json(body)
            })
            .expect(1)
            .mount(&fixture.server),
    );

    let generated = generate_ssh_key().unwrap();
    assert!(generated.public_key.starts_with("ssh-ed25519 "));
    assert!(generated.fingerprint.starts_with("SHA256:"));
    let new_item = new_ssh_key_item("Generated Key", generated.clone());
    assert_no_secret_window(&generated.private_key, "", &format!("{new_item:?}"));

    let created = engine.create_item(new_item, None).unwrap();
    assert_no_secret_window(
        &generated.private_key,
        &generated.public_key,
        &format!("{created:?}"),
    );

    let read_back = engine.get_item(created.id.clone()).unwrap();
    assert_eq!(read_back.cipher_type, FfiCipherType::SshKey);
    assert_eq!(
        read_back.ssh_key,
        Some(FfiVaultSshKey {
            public_key: Some(generated.public_key.clone()),
            key_fingerprint: Some(generated.fingerprint.clone()),
        })
    );
    assert_eq!(
        engine.ssh_private_key(created.id, None).unwrap().as_deref(),
        Some(generated.private_key.as_str())
    );
    fixture.rt.block_on(fixture.server.verify());
}

#[test]
fn ssh_key_import_rejects_passphrase_keys_and_debug_never_prints_private_key() {
    let protected = import_ssh_key(ED25519_PASSPHRASE_FIXTURE.to_owned()).unwrap_err();
    assert!(matches!(protected, FfiError::InvalidInput { .. }));
    assert_no_secret_window(
        ED25519_PASSPHRASE_FIXTURE,
        "",
        &format!("{protected:?} {protected}"),
    );

    let unreadable =
        import_ssh_key("not an ssh key at all, just some text".to_owned()).unwrap_err();
    assert!(matches!(unreadable, FfiError::InvalidInput { .. }));
    assert!(!format!("{unreadable:?} {unreadable}").contains("just some text"));

    let imported = import_ssh_key(ED25519_FIXTURE.to_owned()).unwrap();
    assert!(imported.public_key.starts_with("ssh-ed25519 "));
    assert!(imported.fingerprint.starts_with("SHA256:"));
    let generated = generate_ssh_key().unwrap();

    for material in [imported, generated] {
        let debug = format!("{material:?}");
        assert!(debug.contains(&material.fingerprint));
        assert_no_secret_window(&material.private_key, "", &debug);
        let item = new_ssh_key_item("Key", material.clone());
        assert_no_secret_window(&material.private_key, "", &format!("{item:?}"));
        assert_no_secret_window(
            &material.private_key,
            &material.public_key,
            &format!("{:?}", NewVaultItem::from(item)),
        );
    }
}

fn api_credential_login(secret: &str) -> FfiVaultLogin {
    FfiVaultLogin {
        username: Some("AKIAEXAMPLE".to_owned()),
        password: Some(secret.to_owned()),
        totp: None,
        uris: Vec::new(),
        password_revision_date: None,
        fido2_credentials: Vec::new(),
    }
}

fn api_credential_core_item(id: &str, expiry: Option<&str>) -> VaultItem {
    let mut item = VaultItem::from(make_login_ffi_item(
        id,
        "Token",
        "https://example.com",
        "V7#pQ9$mL2!zX5&rT8@wK3",
    ));
    item.fields
        .push(VaultField::text("Real Coffee kind", "api-credential"));
    if let Some(expiry) = expiry {
        item.fields.push(VaultField::text("Expires", expiry));
    }
    item
}

#[test]
fn ffi_item_carries_api_credential_flag_and_expiry_but_never_writes_them_back() {
    let marked = FfiVaultItem::from(&api_credential_core_item("m", Some("2031-04-01")));
    assert!(marked.is_api_credential);
    assert_eq!(marked.api_credential_expiry.as_deref(), Some("2031-04-01"));

    let marked_without_expiry = FfiVaultItem::from(&api_credential_core_item("n", None));
    assert!(marked_without_expiry.is_api_credential);
    assert_eq!(marked_without_expiry.api_credential_expiry, None);

    let plain = FfiVaultItem::from(&VaultItem::from(make_login_ffi_item(
        "p",
        "Plain",
        "https://example.com",
        "pw",
    )));
    assert!(!plain.is_api_credential);
    assert_eq!(plain.api_credential_expiry, None);

    let mut forged = plain.clone();
    forged.is_api_credential = true;
    forged.api_credential_expiry = Some("2031-04-01".to_owned());
    let core = VaultItem::from(forged);
    assert!(!core.is_api_credential());
    assert_eq!(core.api_credential_expiry(), None);
    assert_eq!(core.fields, Vec::new());
}

#[test]
fn api_credential_builder_wraps_the_core_builder_and_refuses_a_bad_expiry() {
    let extra = vec![FfiVaultField {
        name: Some("Account ID".to_owned()),
        field_type: FfiFieldType::Text,
        value: Some("1234".to_owned()),
        linked_id: None,
    }];
    let built = new_api_credential_item(
        "AWS".to_owned(),
        api_credential_login("ffi-api-secret"),
        Some("2031-04-01".to_owned()),
        extra.clone(),
    )
    .unwrap();
    assert_eq!(built.cipher_type, FfiCipherType::Login);
    assert_eq!(built.name, "AWS");
    assert_eq!(built.fields.len(), 3);
    assert_eq!(built.fields[0].name.as_deref(), Some("Real Coffee kind"));
    assert_eq!(built.fields[0].value.as_deref(), Some("api-credential"));
    assert_eq!(built.fields[1].name.as_deref(), Some("Expires"));
    assert_eq!(built.fields[1].value.as_deref(), Some("2031-04-01"));
    assert_eq!(built.fields[2], extra[0]);

    let no_expiry = new_api_credential_item(
        "AWS".to_owned(),
        api_credential_login("ffi-api-secret"),
        None,
        Vec::new(),
    )
    .unwrap();
    assert_eq!(no_expiry.fields.len(), 1);

    for bad in ["", "soon", "2031-13-01", "2031-02-30"] {
        let refused = new_api_credential_item(
            "AWS".to_owned(),
            api_credential_login("ffi-api-secret"),
            Some(bad.to_owned()),
            Vec::new(),
        )
        .unwrap_err();
        assert!(matches!(refused, FfiError::InvalidInput { .. }), "{bad}");
        assert!(!format!("{refused}").contains("ffi-api-secret"));
    }
}

#[test]
fn api_credential_round_trips_through_encrypt_and_decrypt_and_plain_logins_stay_unmarked() {
    let fixture = ssh_key_engine_fixture("api-credential");
    let engine = &fixture.engine;
    let counter = Arc::new(AtomicU64::new(0));
    let ids = Arc::clone(&counter);
    fixture.rt.block_on(
        Mock::given(method("POST"))
            .and(path("/api/ciphers"))
            .respond_with(move |req: &wiremock::Request| {
                let mut body: serde_json::Value = serde_json::from_slice(&req.body).unwrap();
                body["object"] = json!("cipher");
                body["id"] = json!(format!(
                    "cipher-new-{}",
                    ids.fetch_add(1, Ordering::Relaxed)
                ));
                body["revisionDate"] = json!("2026-02-03T00:00:00Z");
                ResponseTemplate::new(200).set_body_json(body)
            })
            .expect(2)
            .mount(&fixture.server),
    );

    let built = new_api_credential_item(
        "AWS".to_owned(),
        api_credential_login("ffi-api-secret"),
        Some("2031-04-01".to_owned()),
        Vec::new(),
    )
    .unwrap();
    let created = engine.create_item(built, None).unwrap();
    let read_back = engine.get_item(created.id).unwrap();
    assert!(read_back.is_api_credential);
    assert_eq!(
        read_back.api_credential_expiry.as_deref(),
        Some("2031-04-01")
    );
    assert_eq!(
        read_back.login.as_ref().and_then(|l| l.password.as_deref()),
        Some("ffi-api-secret")
    );

    let plain = NewFfiVaultItem {
        organization_id: None,
        folder_id: None,
        cipher_type: FfiCipherType::Login,
        name: "Plain".to_owned(),
        notes: None,
        favorite: false,
        reprompt: None,
        fields: Vec::new(),
        login: Some(api_credential_login("plain-secret")),
        secure_note: None,
        card: None,
        identity: None,
        ssh_key: None,
    };
    let created = engine.create_item(plain, None).unwrap();
    let read_back = engine.get_item(created.id).unwrap();
    assert!(!read_back.is_api_credential);
    assert_eq!(read_back.api_credential_expiry, None);
    fixture.rt.block_on(fixture.server.verify());
}

#[test]
fn watchtower_report_lists_expiring_api_credentials_in_core_order() {
    let items = vec![
        FfiVaultItem::from(&api_credential_core_item("later", Some("2000-03-01"))),
        FfiVaultItem::from(&api_credential_core_item("sooner", Some("2000-01-01"))),
        FfiVaultItem::from(&api_credential_core_item("far", Some("2999-01-01"))),
        FfiVaultItem::from(&api_credential_core_item("none", None)),
    ];
    let report = analyze_vault(items);
    let listed: Vec<(&str, &str)> = report
        .expiring_credentials
        .iter()
        .map(|entry| (entry.item.item_id.as_str(), entry.expiry.as_str()))
        .collect();
    assert_eq!(listed, [("sooner", "2000-01-01"), ("later", "2000-03-01")]);
    assert_eq!(report.expiring_credentials[0].item.item_name, "Token");
}

#[test]
fn sync_if_changed_reports_unchanged_without_a_sync_request_and_synced_after_a_change() {
    let fixture = ssh_key_engine_fixture("sync-if-changed");
    let engine = &fixture.engine;
    let sync_requests = || {
        fixture
            .rt
            .block_on(fixture.server.received_requests())
            .unwrap()
            .iter()
            .filter(|req| req.url.path() == "/api/sync")
            .count()
    };
    fixture.rt.block_on(
        Mock::given(method("GET"))
            .and(path("/api/accounts/revision-date"))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!(1_000)))
            .up_to_n_times(2)
            .mount(&fixture.server),
    );
    fixture.rt.block_on(
        Mock::given(method("GET"))
            .and(path("/api/accounts/revision-date"))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!(2_000)))
            .mount(&fixture.server),
    );

    let before = sync_requests();
    let FfiSyncIfChangedOutcome::Synced { summary } = engine.sync_if_changed().unwrap() else {
        panic!("a database without a stored revision must sync");
    };
    assert_eq!(summary.ciphers, 1);
    assert_eq!(sync_requests(), before + 1);

    engine.lock().unwrap();
    let FfiSyncIfChangedOutcome::Unchanged { checked_at_ms } = engine.sync_if_changed().unwrap()
    else {
        panic!("an unchanged revision must not sync");
    };
    assert_eq!(engine.last_sync_at_ms().unwrap(), Some(checked_at_ms));
    assert_eq!(sync_requests(), before + 1);

    let changed = engine.sync_if_changed().unwrap();
    assert!(
        matches!(changed, FfiSyncIfChangedOutcome::Synced { .. }),
        "{changed:?}"
    );
    assert_eq!(sync_requests(), before + 2);
    assert_eq!(engine.status(), FfiVaultStatus::Locked);
}

#[test]
fn dotenv_utf8_ranges_preserve_source_and_copy_forms() {
    fn slice<'a>(source: &'a str, range: &FfiUtf8Range) -> &'a str {
        let start = usize::try_from(range.start).unwrap();
        let end = usize::try_from(range.end_exclusive).unwrap();
        &source[start..end]
    }

    for newline in ["\n", "\r\n"] {
        for ending in ["", newline] {
            let value = format!(" 🫖e\u{301}{newline}#茶=${{HOST}}\\\" ");
            let source =
                format!("\u{feff}# 前{newline}export\tK \t= \"{value}\" # 後{newline}Z={ending}");
            let analysis = analyze_dotenv(source.clone());
            assert_eq!(analysis.kind, FfiDotenvKind::Complete);
            assert!(analysis.diagnostics.is_empty());
            assert_eq!(analysis.occurrences.len(), 2);
            let first = &analysis.occurrences[0];
            assert_eq!(first.line, 2);
            assert_eq!(
                slice(&source, first.export_prefix.as_ref().unwrap()),
                "export"
            );
            assert_eq!(slice(&source, &first.value), value);
            let assignment = [
                slice(&source, &first.name),
                slice(&source, &first.equals),
                slice(&source, &first.value_token),
            ]
            .concat();
            assert_eq!(assignment, format!("K=\"{value}\""));
            assert_eq!(slice(&source, &analysis.comments[0]), "# 前");
            assert_eq!(slice(&source, &analysis.comments[1]), "# 後");
            let last = &analysis.occurrences[1];
            assert_eq!(last.line, 4);
            assert_eq!(slice(&source, &last.value), "");
            assert_eq!(slice(&source, &last.value_token), "");
            let end = usize::try_from(last.value_token.end_exclusive).unwrap();
            assert_eq!(&source[end..], ending);

            let spans = [
                &analysis.comments[0],
                first.export_prefix.as_ref().unwrap(),
                &first.name,
                &first.equals,
                &first.value_token,
                &analysis.comments[1],
                &last.name,
                &last.equals,
                &last.value_token,
            ];
            let mut rebuilt = String::new();
            let mut cursor = 0;
            for span in spans {
                let start = usize::try_from(span.start).unwrap();
                rebuilt.push_str(&source[cursor..start]);
                rebuilt.push_str(slice(&source, span));
                cursor = usize::try_from(span.end_exclusive).unwrap();
            }
            rebuilt.push_str(&source[cursor..]);
            assert_eq!(rebuilt.as_bytes(), source.as_bytes());
        }
    }
}

#[test]
fn dotenv_diagnostics_and_debug_contain_only_metadata() {
    let analysis = analyze_dotenv(
        "TEST_NAME=synthetic-one # private-note\nTEST_NAME=synthetic-two\nBAD-NAME=synthetic-three"
            .to_owned(),
    );
    assert_eq!(analysis.kind, FfiDotenvKind::Invalid);
    let issues: Vec<_> = analysis
        .diagnostics
        .iter()
        .map(|d| (d.line, d.kind))
        .collect();
    assert_eq!(
        issues,
        [
            (2, FfiDotenvDiagnosticKind::DuplicateName),
            (3, FfiDotenvDiagnosticKind::InvalidName)
        ]
    );
    let debug = format!("{analysis:?}");
    for marker in ["TEST_NAME", "BAD-NAME", "synthetic", "private-note"] {
        assert!(!debug.contains(marker));
    }
}

#[test]
fn trash_session_ffi_distinguishes_a_local_unlock_from_an_attached_session() {
    let fixture = ssh_key_engine_fixture("trash-session");
    assert!(fixture.engine.has_trash_session());
    let tokens = fixture
        .engine
        .export_session_for_keystore()
        .unwrap()
        .unwrap();
    let reopened = new_engine(
        fixture.temp.db_path_str(),
        fixture.server.uri(),
        "device-ssh".to_owned(),
        "RealCoffee Test".to_owned(),
    )
    .unwrap();
    fixture.rt.block_on(fixture.server.reset());
    assert!(!reopened.has_trash_session());
    reopened
        .unlock_with_password(fixture.password.to_owned())
        .unwrap();
    assert_eq!(reopened.list_items().unwrap().len(), 1);
    assert!(!reopened.has_trash_session());
    reopened.attach_session(tokens).unwrap();
    assert!(reopened.has_trash_session());
    reopened.lock().unwrap();
    assert!(!reopened.has_trash_session());
    assert!(
        fixture
            .rt
            .block_on(fixture.server.received_requests())
            .unwrap()
            .is_empty()
    );
}

#[test]
fn trash_membership_ffi_reports_only_deleted_ids_and_rejects_stale_authority() {
    let fixture = ssh_key_engine_fixture("trash-membership");
    let engine = &fixture.engine;
    let epoch = engine.session_epoch().unwrap();
    assert_eq!(engine.trashed_item_ids(epoch).unwrap().len(), 0);
    let store = rc_core::storage::VaultStorage::open(fixture.temp.db_path()).unwrap();
    let mut unreadable = store.get_cipher("cipher-ssh-1").unwrap().unwrap();
    unreadable.id = "hidden".to_owned();
    unreadable.name = "invalid".to_owned();
    unreadable.deleted_date = Some("2026-02-02T12:00:00.000Z".to_owned());
    store.upsert_cipher(&unreadable).unwrap();
    assert_eq!(engine.list_deleted_items().unwrap().len(), 0);
    assert_eq!(engine.trashed_item_ids(epoch).unwrap(), ["hidden"]);
    assert!(matches!(
        engine.trashed_item_ids(epoch.wrapping_add(1)),
        Err(FfiError::VaultLocked)
    ));
    let mut other = store.load_account().unwrap().unwrap();
    other.user_id = Some("another-account".to_owned());
    store.save_account(&other).unwrap();
    assert!(matches!(
        engine.trashed_item_ids(epoch),
        Err(FfiError::SignedOut)
    ));
}

struct TrashAuthorization(bool);

impl FfiTrashAuthorization for TrashAuthorization {
    fn is_current(&self) -> bool {
        self.0
    }
}

#[test]
fn checked_trash_ffi_preserves_cancellation_epoch_and_single_item_outcomes() {
    let fixture = ssh_key_engine_fixture("checked-trash");
    let store = rc_core::storage::VaultStorage::open(fixture.temp.db_path()).unwrap();
    let mut item = store.get_cipher("cipher-ssh-1").unwrap().unwrap();
    item.edit = Some(true);
    let deleted = "2026-02-02T12:00:00.000Z";
    item.deleted_date = Some(deleted.to_owned());
    store.upsert_cipher(&item).unwrap();
    let engine = &fixture.engine;
    let epoch = engine.session_epoch().unwrap();
    let delete = |current, cancellation, authorized| {
        engine.delete_trashed_item(
            item.id.clone(),
            item.revision_date.clone().unwrap(),
            deleted.to_owned(),
            current,
            cancellation,
            Box::new(TrashAuthorization(authorized)),
        )
    };
    fixture.rt.block_on(fixture.server.reset());
    let stopped = FfiTrashCancellation::new();
    assert!(!stopped.is_cancelled());
    stopped.cancel();
    assert!(stopped.is_cancelled());
    assert_eq!(
        delete(epoch, stopped, true).unwrap(),
        FfiTrashOutcome::Stopped
    );
    assert!(matches!(
        delete(epoch.wrapping_add(1), FfiTrashCancellation::new(), true),
        Err(FfiError::VaultLocked)
    ));
    assert!(
        fixture
            .rt
            .block_on(fixture.server.received_requests())
            .unwrap()
            .is_empty()
    );
    fixture.rt.block_on(async {
        for (verb, reply, count) in [
            (
                "GET",
                ResponseTemplate::new(200).set_body_json(&item),
                2_u64,
            ),
            ("DELETE", ResponseTemplate::new(204), 1),
        ] {
            Mock::given(method(verb))
                .and(path("/api/ciphers/cipher-ssh-1"))
                .and(header("authorization", "Bearer jwt-ssh-1"))
                .respond_with(reply)
                .expect(count)
                .mount(&fixture.server)
                .await;
        }
    });
    let denied = FfiTrashCancellation::new();
    assert_eq!(
        delete(epoch, denied.clone(), false).unwrap(),
        FfiTrashOutcome::Unauthorized
    );
    assert!(denied.is_cancelled());
    assert_eq!(
        delete(epoch, denied, true).unwrap(),
        FfiTrashOutcome::Stopped
    );
    assert!(store.get_cipher(&item.id).unwrap().is_some());
    let running = FfiTrashCancellation::new();
    assert_eq!(
        delete(epoch, running.clone(), true).unwrap(),
        FfiTrashOutcome::Deleted
    );
    assert_eq!(
        delete(epoch, running, true).unwrap(),
        FfiTrashOutcome::Skipped
    );
    assert!(store.get_cipher(&item.id).unwrap().is_none());
    assert_eq!(
        fixture
            .rt
            .block_on(fixture.server.received_requests())
            .unwrap()
            .len(),
        3
    );
}

#[test]
fn trash_sync_ffi_requires_the_original_unlock_and_returns_the_full_summary() {
    let fixture = ssh_key_engine_fixture("checked-trash-sync");
    let engine = &fixture.engine;
    let epoch = engine.session_epoch().unwrap();
    fixture.rt.block_on(fixture.server.reset());
    let store = rc_core::storage::VaultStorage::open(fixture.temp.db_path()).unwrap();
    let mut response = store.load_sync_response().unwrap().unwrap();
    response.ciphers.clear();
    fixture.rt.block_on(
        Mock::given(method("GET"))
            .and(path("/api/sync"))
            .and(header("authorization", "Bearer jwt-ssh-1"))
            .respond_with(ResponseTemplate::new(200).set_body_json(response))
            .expect(1)
            .mount(&fixture.server),
    );
    let summary = engine.sync_trash(epoch).unwrap();
    assert_eq!(summary.ciphers, 0);
    assert_eq!(engine.list_items().unwrap().len(), 0);
    engine.lock().unwrap();
    assert!(matches!(
        engine.sync_trash(epoch),
        Err(FfiError::VaultLocked)
    ));
    assert_eq!(
        fixture
            .rt
            .block_on(fixture.server.received_requests())
            .unwrap()
            .len(),
        1
    );
}
