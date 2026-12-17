use rc_core::crypto::{
    EncString, KdfConfig, UserKey, derive_master_key, derive_master_password_hash,
    stretch_master_key,
};
use rc_core::model::{
    Cipher, CipherType, Field, Folder, Login, LoginUri, NewVaultItem, Profile, SecureNote,
    SyncResponse, VaultField, VaultFieldValue,
};
use rc_core::secret::SecretString;
use rc_core::storage::{AccountRecord, VaultStorage};
use rc_core::totp::generate_totp;
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::error::Error;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};
use wiremock::matchers::{body_string_contains, method, path};
use wiremock::{Mock, MockServer, ResponseTemplate};

type TestResult<T = ()> = Result<T, Box<dyn Error>>;

static CLI_TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);

const TEST_EMAIL: &str = "cli-smoke@example.com";
const TEST_PASSWORD: &str = "CliSmoke!MasterPass#2026";
const TEST_ITEM_PW: &str = "SUPER_SECRET_ITEM_PASSWORD_9182";
const TEST_TOTP_SEED: &str = "JBSWY3DPEHPK3PXP";
const TEST_HIDDEN_FIELD: &str = "SECRET_HIDDEN_FIELD_7744";
const TEST_LOGIN_NOTE: &str = "SECRET_LOGIN_NOTES_5533";
const TEST_TEXT_FIELD_KEY: &str = "ghp_TEXT_FIELD_API_KEY_5566";
const TEST_API_KEY: &str = "sk-live-cli-smoke-secret-99887766";
const TEST_SIGNING_SEED: &str = "cli-smoke-signing-seed-5544";

struct TempCliDir {
    dir: PathBuf,
}

impl TempCliDir {
    fn new(label: &str) -> TestResult<Self> {
        let id = CLI_TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "rc-cli-smoke-{}-{}-{id}",
            std::process::id(),
            label
        ));
        std::fs::create_dir_all(&dir)?;
        Ok(Self { dir })
    }

    fn path(&self) -> &Path {
        &self.dir
    }
}

impl Drop for TempCliDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn enc(key: &UserKey, plaintext: &str) -> TestResult<String> {
    Ok(EncString::encrypt(plaintext.as_bytes(), key.as_symmetric_key())?.to_string())
}

fn run_cli(args: &[&str], envs: &[(&str, &str)], stdin_data: Option<&str>) -> TestResult<Output> {
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_rc-cli"));
    cmd.args(args);
    cmd.env_remove("RC_MASTER_PASSWORD");
    for (k, v) in envs {
        cmd.env(k, v);
    }
    if stdin_data.is_some() {
        cmd.stdin(Stdio::piped());
    } else {
        cmd.stdin(Stdio::null());
    }
    cmd.stdout(Stdio::piped());
    cmd.stderr(Stdio::piped());

    let mut child = cmd.spawn()?;
    if let Some(input) = stdin_data
        && let Some(mut stdin) = child.stdin.take()
    {
        stdin.write_all(input.as_bytes())?;
    }
    Ok(child.wait_with_output()?)
}

fn stdout_json(output: &Output) -> TestResult<Value> {
    let text = String::from_utf8(output.stdout.clone())?;
    Ok(serde_json::from_str(&text)?)
}

fn make_login_cipher(user_key: &UserKey) -> TestResult<Cipher> {
    Ok(Cipher {
        object: Some("cipher".to_owned()),
        id: "cipher-github-1".to_owned(),
        organization_id: None,
        folder_id: Some("folder-1".to_owned()),
        cipher_type: CipherType::LOGIN,
        name: enc(user_key, "GitHub Production")?,
        notes: Some(enc(user_key, TEST_LOGIN_NOTE)?),
        favorite: true,
        reprompt: None,
        fields: Some(vec![
            Field {
                name: Some(enc(user_key, "Backup PIN")?),
                value: Some(enc(user_key, TEST_HIDDEN_FIELD)?),
                field_type: 1,
                linked_id: None,
                extra: BTreeMap::new(),
            },
            Field {
                name: Some(enc(user_key, "Region")?),
                value: Some(enc(user_key, "us-east-1")?),
                field_type: 0,
                linked_id: None,
                extra: BTreeMap::new(),
            },
            Field {
                name: Some(enc(user_key, "Deploy API Token")?),
                value: Some(enc(user_key, TEST_TEXT_FIELD_KEY)?),
                field_type: 0,
                linked_id: None,
                extra: BTreeMap::new(),
            },
        ]),
        login: Some(Login {
            username: Some(enc(user_key, "octocat@example.com")?),
            password: Some(enc(user_key, TEST_ITEM_PW)?),
            totp: Some(enc(
                user_key,
                &format!("otpauth://totp/GitHub:octocat?secret={TEST_TOTP_SEED}"),
            )?),
            uri: None,
            uris: Some(vec![LoginUri {
                uri: Some(enc(user_key, "https://github.com/login")?),
                match_type: Some(0),
                uri_checksum: None,
                extra: BTreeMap::new(),
            }]),
            password_revision_date: None,
            fido2_credentials: None,
            extra: BTreeMap::new(),
        }),
        secure_note: None,
        card: None,
        identity: None,
        ssh_key: None,
        key: None,
        attachments: None,
        collection_ids: None,
        organization_use_totp: None,
        edit: Some(true),
        view_password: Some(true),
        revision_date: Some("2026-04-01T00:00:00Z".to_owned()),
        creation_date: Some("2026-04-01T00:00:00Z".to_owned()),
        deleted_date: None,
        password_history: None,
        extra: BTreeMap::new(),
    })
}

fn make_api_cipher(user_key: &UserKey) -> TestResult<Cipher> {
    let mut api_note_spec = NewVaultItem::secure_note(
        "Stripe API Token",
        Some(SecretString::new("CLI_API_NOTE_SECRET")),
    );
    api_note_spec.fields = vec![
        VaultField::text("API Key", TEST_API_KEY),
        VaultField::hidden("Signing Seed", SecretString::new(TEST_SIGNING_SEED)),
        VaultField::text("Region", "eu-west-1"),
    ];
    let api_fields = encrypt_domain_fields(&api_note_spec.fields, user_key)?;
    Ok(Cipher {
        object: Some("cipher".to_owned()),
        id: "cipher-stripe-1".to_owned(),
        organization_id: None,
        folder_id: Some("folder-1".to_owned()),
        cipher_type: CipherType::SECURE_NOTE,
        name: enc(user_key, &api_note_spec.name)?,
        notes: Some(enc(user_key, "CLI_API_NOTE_SECRET")?),
        favorite: false,
        reprompt: None,
        fields: Some(api_fields),
        login: None,
        secure_note: Some(SecureNote {
            note_type: 0,
            extra: BTreeMap::new(),
        }),
        card: None,
        identity: None,
        ssh_key: None,
        key: None,
        attachments: None,
        collection_ids: None,
        organization_use_totp: None,
        edit: Some(true),
        view_password: Some(true),
        revision_date: Some("2026-04-01T00:00:00Z".to_owned()),
        creation_date: Some("2026-04-01T00:00:00Z".to_owned()),
        deleted_date: None,
        password_history: None,
        extra: BTreeMap::new(),
    })
}

fn populate_encrypted_cache(data_dir: &Path) -> TestResult<UserKey> {
    let kdf = KdfConfig::Pbkdf2 { iterations: 5000 };
    let pw = SecretString::new(TEST_PASSWORD);
    let mk = derive_master_key(&pw, TEST_EMAIL, kdf)?;
    let stretched = stretch_master_key(&mk)?;
    let user_key = UserKey::generate()?;
    let wrapped_user_key = user_key.encrypt(&stretched)?.to_string();
    let verifier = enc(&user_key, "real-coffee:user-key-verifier:v1")?;

    let storage = VaultStorage::open(data_dir.join("vault.sqlite"))?;
    storage.save_account(&AccountRecord {
        user_id: Some("user-cli-1".to_owned()),
        email: TEST_EMAIL.to_owned(),
        kdf,
        encrypted_user_key: wrapped_user_key.clone(),
        encrypted_private_key: None,
        user_key_verifier: Some(verifier),
        server_url: None,
    })?;

    let sync = SyncResponse {
        object: Some("sync".to_owned()),
        profile: Some(Profile {
            object: Some("profile".to_owned()),
            id: "user-cli-1".to_owned(),
            name: Some("CLI Smoke".to_owned()),
            email: TEST_EMAIL.to_owned(),
            email_verified: Some(true),
            premium: Some(true),
            master_password_hint: None,
            culture: Some("en-US".to_owned()),
            two_factor_enabled: Some(false),
            key: Some(wrapped_key_or(&wrapped_user_key)),
            private_key: None,
            security_stamp: None,
            kdf: Some(0),
            kdf_iterations: Some(5000),
            kdf_memory: None,
            kdf_parallelism: None,
            extra: BTreeMap::new(),
        }),
        folders: vec![Folder {
            object: Some("folder".to_owned()),
            id: "folder-1".to_owned(),
            name: enc(&user_key, "Engineering")?,
            creation_date: None,
            revision_date: None,
            extra: BTreeMap::new(),
        }],
        collections: Vec::new(),
        ciphers: vec![make_login_cipher(&user_key)?, make_api_cipher(&user_key)?],
        domains: None,
        sends: Vec::new(),
        policies: Vec::new(),
        extra: BTreeMap::new(),
    };

    storage.apply_sync(&sync, 1_770_000_000_000, None)?;
    Ok(user_key)
}

fn wrapped_key_or(value: &str) -> String {
    value.to_owned()
}

fn encrypt_domain_fields(fields: &[VaultField], user_key: &UserKey) -> TestResult<Vec<Field>> {
    let mut out = Vec::with_capacity(fields.len());
    for field in fields {
        let name = field
            .name
            .as_deref()
            .map(|n| enc(user_key, n))
            .transpose()?;
        let value = match &field.value {
            VaultFieldValue::Text(v) | VaultFieldValue::Boolean(v) | VaultFieldValue::Linked(v) => {
                v.as_deref().map(|s| enc(user_key, s)).transpose()?
            }
            VaultFieldValue::Hidden(v) | VaultFieldValue::Other { value: v, .. } => v
                .as_ref()
                .map(|s| enc(user_key, s.expose_secret()))
                .transpose()?,
        };
        out.push(Field {
            name,
            value,
            field_type: field.field_type().code(),
            linked_id: field.linked_id,
            extra: BTreeMap::new(),
        });
    }
    Ok(out)
}

#[test]
fn status_on_empty_data_dir_reports_signed_out_without_creating_db() -> TestResult {
    let temp = TempCliDir::new("empty-status")?;
    let empty_dir = temp.path().join("uninitialized");
    std::fs::create_dir_all(&empty_dir)?;
    let dir_str = empty_dir.to_str().ok_or("non-utf8 temp dir")?;

    let out = run_cli(&["status", "--data-dir", dir_str], &[], None)?;
    assert!(out.status.success());
    let json = stdout_json(&out)?;
    assert_eq!(json["status"], json!("signed_out"));
    assert_eq!(json["ciphers"], json!(0));
    assert_eq!(json["folders"], json!(0));
    assert!(!empty_dir.join("vault.sqlite").exists());
    Ok(())
}

#[test]
fn argument_validation_rejects_missing_or_unsafe_flags() -> TestResult {
    let temp = TempCliDir::new("arg-validation")?;
    let dir_str = temp.path().to_str().ok_or("non-utf8 temp dir")?;

    for bad_args in [
        &["status"][..],
        &["lock"][..],
        &[
            "login",
            "--server",
            "https://vault.example.com",
            "--email",
            "a@b.com",
        ][..],
        &[
            "login",
            "--data-dir",
            dir_str,
            "--server",
            "http://vault.example.com",
            "--email",
            "a@b.com",
            "--password-env",
            "PW",
        ][..],
        &[
            "login",
            "--data-dir",
            dir_str,
            "--server",
            "https://vault.example.com",
            "--email",
            "a@b.com",
            "--password",
            "literal-secret",
        ][..],
        &["totp", "--data-dir", dir_str][..],
        &["lock", "--data-dir", dir_str][..],
    ] {
        let out = run_cli(bad_args, &[("PW", "master-pw")], None)?;
        assert!(
            !out.status.success(),
            "expected failure for args: {bad_args:?}"
        );
    }
    Ok(())
}

#[test]
fn status_and_lock_report_locked_metadata_without_secrets() -> TestResult {
    let temp = TempCliDir::new("status-lock")?;
    let _user_key = populate_encrypted_cache(temp.path())?;
    let dir_str = temp.path().to_str().ok_or("non-utf8 temp dir")?;

    let status_out = run_cli(&["status", "--data-dir", dir_str], &[], None)?;
    assert!(status_out.status.success());
    let status_json = stdout_json(&status_out)?;
    assert_eq!(status_json["status"], json!("locked"));
    assert_eq!(status_json["email"], json!(TEST_EMAIL));
    assert_eq!(status_json["ciphers"], json!(2));
    assert_eq!(status_json["folders"], json!(1));

    let lock_out = run_cli(&["lock", "--data-dir", dir_str], &[], None)?;
    assert!(lock_out.status.success());
    assert_eq!(stdout_json(&lock_out)?["status"], json!("locked"));
    Ok(())
}

#[test]
fn search_redacts_secrets_unless_reveal_is_passed() -> TestResult {
    let temp = TempCliDir::new("search-redact")?;
    let _user_key = populate_encrypted_cache(temp.path())?;
    let dir_str = temp.path().to_str().ok_or("non-utf8 temp dir")?;

    let redacted_search = run_cli(
        &[
            "search",
            "--data-dir",
            dir_str,
            "--password-env",
            "RC_CLI_TEST_PW",
            "github",
        ],
        &[("RC_CLI_TEST_PW", TEST_PASSWORD)],
        None,
    )?;
    assert!(redacted_search.status.success());
    let redacted_stdout = String::from_utf8(redacted_search.stdout)?;
    for secret in [
        TEST_PASSWORD,
        TEST_ITEM_PW,
        TEST_TOTP_SEED,
        TEST_HIDDEN_FIELD,
        TEST_LOGIN_NOTE,
    ] {
        assert!(!redacted_stdout.contains(secret));
    }
    let redacted_json: Value = serde_json::from_str(&redacted_stdout)?;
    assert_eq!(redacted_json["revealed"], json!(false));
    assert_eq!(redacted_json["items"][0]["password"], json!("[REDACTED]"));
    assert_eq!(redacted_json["items"][0]["totp"], json!("[REDACTED]"));
    assert_eq!(redacted_json["items"][0]["notes"], json!("[REDACTED]"));
    assert_eq!(
        redacted_json["items"][0]["fields"][0]["value"],
        json!("[REDACTED]")
    );
    assert_eq!(
        redacted_json["items"][0]["fields"][1]["value"],
        json!("us-east-1")
    );

    let revealed_login = run_cli(
        &["search", "--data-dir", dir_str, "--reveal", "github"],
        &[("RC_MASTER_PASSWORD", TEST_PASSWORD)],
        None,
    )?;
    assert!(revealed_login.status.success());
    let login_json = stdout_json(&revealed_login)?;
    assert_eq!(login_json["items"][0]["password"], json!(TEST_ITEM_PW));
    assert_eq!(
        login_json["items"][0]["fields"][0]["value"],
        json!(TEST_HIDDEN_FIELD)
    );

    let wrong_pw = run_cli(
        &["search", "--data-dir", dir_str, "github"],
        &[("RC_MASTER_PASSWORD", "wrong-password")],
        None,
    )?;
    assert!(!wrong_pw.status.success());
    Ok(())
}

#[test]
fn search_redacts_secure_note_fields_unless_reveal_is_passed() -> TestResult {
    let temp = TempCliDir::new("search-note-fields")?;
    let _user_key = populate_encrypted_cache(temp.path())?;
    let dir_str = temp.path().to_str().ok_or("non-utf8 temp dir")?;

    let redacted_api = run_cli(
        &[
            "search",
            "--data-dir",
            dir_str,
            "--password-env",
            "RC_CLI_TEST_PW",
            "stripe",
        ],
        &[("RC_CLI_TEST_PW", TEST_PASSWORD)],
        None,
    )?;
    assert!(redacted_api.status.success());
    let api_stdout = String::from_utf8(redacted_api.stdout)?;
    assert!(!api_stdout.contains(TEST_API_KEY));
    assert!(!api_stdout.contains(TEST_SIGNING_SEED));
    assert!(!api_stdout.contains("CLI_API_NOTE_SECRET"));
    let api_json: Value = serde_json::from_str(&api_stdout)?;
    assert_eq!(api_json["items"][0]["fields"][0]["name"], json!("API Key"));
    assert_eq!(api_json["items"][0]["fields"][0]["kind"], json!("text"));
    assert_eq!(
        api_json["items"][0]["fields"][0]["value"],
        json!("[REDACTED]")
    );
    assert_eq!(
        api_json["items"][0]["fields"][1]["value"],
        json!("[REDACTED]")
    );
    assert_eq!(
        api_json["items"][0]["fields"][2]["value"],
        json!("eu-west-1")
    );

    let revealed_api = run_cli(
        &[
            "search",
            "--data-dir",
            dir_str,
            "--password-stdin",
            "--reveal",
            "stripe",
        ],
        &[],
        Some(&format!("{TEST_PASSWORD}\n")),
    )?;
    assert!(revealed_api.status.success());
    let revealed_json = stdout_json(&revealed_api)?;
    assert_eq!(revealed_json["revealed"], json!(true));
    assert_eq!(
        revealed_json["items"][0]["fields"][0]["value"],
        json!(TEST_API_KEY)
    );
    assert_eq!(
        revealed_json["items"][0]["fields"][1]["value"],
        json!(TEST_SIGNING_SEED)
    );
    assert_eq!(
        revealed_json["items"][0]["notes"],
        json!("CLI_API_NOTE_SECRET")
    );

    Ok(())
}

#[test]
fn totp_subcommand_redacts_code_and_seed_unless_reveal_is_passed() -> TestResult {
    let temp = TempCliDir::new("totp-redact")?;
    let _user_key = populate_encrypted_cache(temp.path())?;
    let dir_str = temp.path().to_str().ok_or("non-utf8 temp dir")?;

    let now_secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    let expected_now = generate_totp(&SecretString::new(TEST_TOTP_SEED), now_secs)?;

    let redacted_totp = run_cli(
        &["totp", "--data-dir", dir_str, "github"],
        &[("RC_MASTER_PASSWORD", TEST_PASSWORD)],
        None,
    )?;
    assert!(redacted_totp.status.success());
    let redacted_text = String::from_utf8(redacted_totp.stdout)?;
    assert!(!redacted_text.contains(TEST_TOTP_SEED));
    assert!(!redacted_text.contains(expected_now.code.expose_secret()));
    let redacted_json: Value = serde_json::from_str(&redacted_text)?;
    assert_eq!(redacted_json["revealed"], json!(false));
    assert_eq!(redacted_json["code"], json!("[REDACTED]"));

    let revealed_totp = run_cli(
        &["totp", "--data-dir", dir_str, "github", "--reveal"],
        &[("RC_MASTER_PASSWORD", TEST_PASSWORD)],
        None,
    )?;
    assert!(revealed_totp.status.success());
    let revealed_text = String::from_utf8(revealed_totp.stdout)?;
    assert!(!revealed_text.contains(TEST_TOTP_SEED));
    let revealed_json: Value = serde_json::from_str(&revealed_text)?;
    assert_eq!(revealed_json["revealed"], json!(true));
    let code_str = revealed_json["code"].as_str().ok_or("missing totp code")?;
    assert_eq!(code_str.len(), 6);
    assert!(code_str.bytes().all(|b| b.is_ascii_digit()));

    let after_secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    let expected_after = generate_totp(&SecretString::new(TEST_TOTP_SEED), after_secs)?;
    assert!(
        code_str == expected_now.code.expose_secret()
            || code_str == expected_after.code.expose_secret()
    );
    Ok(())
}

async fn mount_prelogin_and_token(
    server: &MockServer,
    wrapped_key: &str,
    expected_hash: &SecretString,
    require_2fa: bool,
) {
    Mock::given(method("POST"))
        .and(path("/identity/accounts/prelogin"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "kdf": 0,
            "kdfIterations": 5000
        })))
        .mount(server)
        .await;

    let hash_encoded = expected_hash
        .expose_secret()
        .replace('+', "%2B")
        .replace('=', "%3D")
        .replace('/', "%2F");
    Mock::given(method("POST"))
        .and(path("/identity/connect/token"))
        .and(body_string_contains(format!("password={hash_encoded}")))
        .and(body_string_contains("twoFactorToken=654321"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "access_token": "mock-jwt-access-secret",
            "token_type": "Bearer",
            "expires_in": 3600,
            "refresh_token": "mock-refresh-secret",
            "Key": wrapped_key
        })))
        .mount(server)
        .await;

    if require_2fa {
        Mock::given(method("POST"))
            .and(path("/identity/connect/token"))
            .respond_with(ResponseTemplate::new(400).set_body_json(json!({
                "error": "invalid_grant",
                "TwoFactorProviders": [0]
            })))
            .mount(server)
            .await;
    }
}

async fn mount_sync_ciphers(
    server: &MockServer,
    wrapped_key: &str,
    user_key: &UserKey,
    ciphers: Vec<Value>,
) {
    Mock::given(method("GET"))
        .and(path("/api/sync"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "object": "sync",
            "profile": {
                "id": "user-mock-1",
                "email": TEST_EMAIL,
                "kdf": 0,
                "kdfIterations": 5000,
                "key": wrapped_key
            },
            "folders": [],
            "collections": [],
            "ciphers": ciphers
        })))
        .mount(server)
        .await;
    let _ = user_key;
}

#[tokio::test]
async fn login_and_sync_with_mock_server_persist_no_plaintext_secrets_to_disk() -> TestResult {
    let temp = TempCliDir::new("login-sync")?;
    let dir_str = temp.path().to_str().ok_or("non-utf8 temp dir")?;
    let server = MockServer::start().await;

    let kdf = KdfConfig::Pbkdf2 { iterations: 5000 };
    let pw = SecretString::new(TEST_PASSWORD);
    let mk = derive_master_key(&pw, TEST_EMAIL, kdf)?;
    let expected_hash = derive_master_password_hash(&mk, &pw);
    let stretched = stretch_master_key(&mk)?;
    let user_key = UserKey::generate()?;
    let wrapped_key = user_key.encrypt(&stretched)?.to_string();

    let cipher1_pw = "FIRST_SYNCED_PW_SECRET";
    let cipher1 = json!({
        "id": "mock-c1",
        "type": 1,
        "name": enc(&user_key, "Synced Primary")?,
        "login": {
            "username": enc(&user_key, "user1")?,
            "password": enc(&user_key, cipher1_pw)?
        }
    });
    mount_prelogin_and_token(&server, &wrapped_key, &expected_hash, true).await;
    mount_sync_ciphers(&server, &wrapped_key, &user_key, vec![cipher1.clone()]).await;

    let missing_2fa = run_cli(
        &[
            "login",
            "--data-dir",
            dir_str,
            "--server",
            &server.uri(),
            "--email",
            TEST_EMAIL,
        ],
        &[("RC_MASTER_PASSWORD", TEST_PASSWORD)],
        None,
    )?;
    assert!(!missing_2fa.status.success());

    let login_ok = run_cli(
        &[
            "login",
            "--data-dir",
            dir_str,
            "--server",
            &server.uri(),
            "--email",
            TEST_EMAIL,
            "--totp",
            "654321",
        ],
        &[("RC_MASTER_PASSWORD", TEST_PASSWORD)],
        None,
    )?;
    assert!(login_ok.status.success());
    let login_json = stdout_json(&login_ok)?;
    assert_eq!(login_json["status"], json!("locked"));
    assert_eq!(login_json["ciphers"], json!(1));

    let cipher2_pw = "SECOND_SYNCED_PW_SECRET";
    let cipher2 = json!({
        "id": "mock-c2",
        "type": 1,
        "name": enc(&user_key, "Synced Secondary")?,
        "login": {
            "username": enc(&user_key, "user2")?,
            "password": enc(&user_key, cipher2_pw)?
        }
    });
    server.reset().await;
    mount_prelogin_and_token(&server, &wrapped_key, &expected_hash, false).await;
    mount_sync_ciphers(&server, &wrapped_key, &user_key, vec![cipher1, cipher2]).await;

    let sync_ok = run_cli(
        &["sync", "--data-dir", dir_str, "--totp-env", "CLI_TOTP_CODE"],
        &[
            ("RC_MASTER_PASSWORD", TEST_PASSWORD),
            ("CLI_TOTP_CODE", "654321"),
        ],
        None,
    )?;
    assert!(sync_ok.status.success());
    assert_eq!(stdout_json(&sync_ok)?["ciphers"], json!(2));

    let revealed = run_cli(
        &["search", "--data-dir", dir_str, "--reveal", "Secondary"],
        &[("RC_MASTER_PASSWORD", TEST_PASSWORD)],
        None,
    )?;
    assert!(revealed.status.success());
    assert_eq!(
        stdout_json(&revealed)?["items"][0]["password"],
        json!(cipher2_pw)
    );

    assert_no_plaintext_secrets_in_dir(
        temp.path(),
        &[
            TEST_PASSWORD.as_bytes(),
            cipher1_pw.as_bytes(),
            cipher2_pw.as_bytes(),
            b"mock-jwt-access-secret",
            b"mock-refresh-secret",
            user_key.as_bytes().as_slice(),
        ],
    )
}

fn assert_no_plaintext_secrets_in_dir(dir: &Path, secrets: &[&[u8]]) -> TestResult {
    let mut all_bytes = Vec::new();
    for entry in std::fs::read_dir(dir)? {
        let path = entry?.path();
        if path.is_file() {
            all_bytes.extend(std::fs::read(&path)?);
        }
    }
    for secret in secrets {
        assert!(
            !all_bytes.windows(secret.len()).any(|w| w == *secret),
            "plaintext secret leaked to data-dir disk file"
        );
    }
    Ok(())
}

#[tokio::test]
async fn failed_replacement_login_keeps_the_cached_vault_and_config() -> TestResult {
    let temp = TempCliDir::new("login-failed-replacement")?;
    let dir_str = temp.path().to_str().ok_or("non-utf8 temp dir")?;
    let _user_key = populate_encrypted_cache(temp.path())?;
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/identity/accounts/prelogin"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "kdf": 0,
            "kdfIterations": 5000
        })))
        .mount(&server)
        .await;
    Mock::given(method("POST"))
        .and(path("/identity/connect/token"))
        .respond_with(ResponseTemplate::new(400).set_body_json(json!({
            "error": "invalid_grant",
            "error_description": "invalid_username_or_password"
        })))
        .mount(&server)
        .await;

    let failed = run_cli(
        &[
            "login",
            "--data-dir",
            dir_str,
            "--server",
            &server.uri(),
            "--email",
            "someone-else@example.com",
        ],
        &[("RC_MASTER_PASSWORD", "not-the-password")],
        None,
    )?;
    assert!(!failed.status.success());
    assert!(!temp.path().join("config.json").exists());

    let still_there = run_cli(
        &["search", "--data-dir", dir_str, "github"],
        &[("RC_MASTER_PASSWORD", TEST_PASSWORD)],
        None,
    )?;
    assert!(still_there.status.success());
    assert_eq!(stdout_json(&still_there)?["count"], json!(1));
    Ok(())
}

#[test]
fn search_redacts_text_fields_named_like_credentials_unless_reveal_is_passed() -> TestResult {
    let temp = TempCliDir::new("search-text-field")?;
    let _user_key = populate_encrypted_cache(temp.path())?;
    let dir_str = temp.path().to_str().ok_or("non-utf8 temp dir")?;

    let redacted = run_cli(
        &["search", "--data-dir", dir_str, "hub"],
        &[("RC_MASTER_PASSWORD", TEST_PASSWORD)],
        None,
    )?;
    assert!(redacted.status.success());
    let redacted_text = String::from_utf8(redacted.stdout)?;
    assert!(!redacted_text.contains(TEST_TEXT_FIELD_KEY));
    let redacted_json: Value = serde_json::from_str(&redacted_text)?;
    assert_eq!(
        redacted_json["items"][0]["fields"][2]["kind"],
        json!("text")
    );
    assert_eq!(
        redacted_json["items"][0]["fields"][2]["value"],
        json!("[REDACTED]")
    );
    assert_eq!(
        redacted_json["items"][0]["fields"][1]["value"],
        json!("us-east-1")
    );

    let revealed = run_cli(
        &["search", "--data-dir", dir_str, "--reveal", "hub"],
        &[("RC_MASTER_PASSWORD", TEST_PASSWORD)],
        None,
    )?;
    assert!(revealed.status.success());
    assert_eq!(
        stdout_json(&revealed)?["items"][0]["fields"][2]["value"],
        json!(TEST_TEXT_FIELD_KEY)
    );
    Ok(())
}
