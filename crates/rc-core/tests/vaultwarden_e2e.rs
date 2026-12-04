use rc_core::api::{
    AuthSession, DeviceType, LoginOutcome, LoginRequest, ServerUrl, TwoFactorAuth,
    VaultwardenClient,
};
use rc_core::api_key::{NewApiKeyField, NewApiKeyNote, build_api_key_item, extract_api_key_note};
use rc_core::crypto::{
    EncString, KdfConfig, UserKey, derive_master_key, derive_master_password_hash,
    stretch_master_key,
};
use rc_core::error::CoreError;
use rc_core::model::{
    CipherType, NewVaultItem, VaultFido2Credential, VaultField, VaultFieldValue, VaultItem,
    VaultLogin, VaultLoginUri,
};
use rc_core::search::{SearchQuery, search_items};
use rc_core::secret::SecretString;
use rc_core::storage::VaultStorage;
use rc_core::totp::generate_totp;
use rc_core::uri::{UriMatchMode, matching_items};
use rc_core::vault::{DeviceInfo, SignInOutcome, VaultEngine, VaultStatus};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::error::Error;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

type TestResult<T = ()> = Result<T, Box<dyn Error>>;

static E2E_TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);

const LOGIN_TOTP_SEED: &str = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ";

struct TempE2eDir {
    dir: PathBuf,
}

impl TempE2eDir {
    fn new(label: &str) -> TestResult<Self> {
        let id = E2E_TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "rc-core-vw-e2e-{}-{}-{id}",
            std::process::id(),
            label
        ));
        std::fs::create_dir_all(&dir)?;
        Ok(Self { dir })
    }

    fn db_path(&self, name: &str) -> PathBuf {
        self.dir.join(format!("{name}.sqlite"))
    }
}

impl Drop for TempE2eDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct SendVerificationEmailRequest {
    email: String,
    name: String,
    receive_marketing_emails: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct AsymmetricKeysRequest {
    public_key: String,
    encrypted_private_key: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct RegisterFinishRequest {
    email: String,
    name: String,
    master_password_hash: String,
    master_password_hint: Option<String>,
    email_verification_token: String,
    user_symmetric_key: String,
    user_asymmetric_keys: AsymmetricKeysRequest,
    kdf: u8,
    kdf_iterations: u32,
    #[serde(skip_serializing_if = "Option::is_none")]
    kdf_memory: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    kdf_parallelism: Option<u32>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct GetAuthenticatorResponse {
    authenticator: AuthenticatorState,
    user_verification_token: String,
}

#[derive(Deserialize)]
struct AuthenticatorState {
    enabled: bool,
    key: String,
}

#[derive(Deserialize)]
struct PutAuthenticatorResponse {
    authenticator: AuthenticatorState,
}

struct TestUser<'a> {
    base_url: &'a ServerUrl,
    email: &'a str,
    password: &'a SecretString,
    device: &'a DeviceInfo,
}

fn server_url() -> TestResult<ServerUrl> {
    let raw = std::env::var("RC_VW_URL").unwrap_or_else(|_| "http://127.0.0.1:18080".to_owned());
    Ok(ServerUrl::parse_loopback_http(&raw)?)
}

fn unique_email(prefix: &str) -> String {
    let seq = E2E_TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    format!("{prefix}-{}-{seq}-{nanos}@example.com", std::process::id())
}

fn test_device(suffix: &str) -> DeviceInfo {
    DeviceInfo::new(
        DeviceType::MAC_OS_DESKTOP,
        format!("rc-e2e-dev-{}-{suffix}", std::process::id()),
        format!("real-coffee-e2e-{suffix}"),
    )
}

async fn register_user(
    base_url: &ServerUrl,
    http: &reqwest::Client,
    email: &str,
    name: &str,
    password: &SecretString,
    kdf: KdfConfig,
) -> TestResult<SecretString> {
    let master_key = derive_master_key(password, email, kdf)?;
    let password_hash = derive_master_password_hash(&master_key, password);
    let stretched = stretch_master_key(&master_key)?;
    let user_key = UserKey::generate()?;
    let wrapped_user_key = user_key.encrypt(&stretched)?.to_string();
    let wrapped_priv_key = EncString::encrypt(
        b"e2e-rsa-private-key-placeholder",
        user_key.as_symmetric_key(),
    )?
    .to_string();

    let send_verif_url = base_url.endpoint(&[
        "identity",
        "accounts",
        "register",
        "send-verification-email",
    ])?;
    let verif_resp = http
        .post(send_verif_url)
        .json(&SendVerificationEmailRequest {
            email: email.to_owned(),
            name: name.to_owned(),
            receive_marketing_emails: false,
        })
        .send()
        .await?;
    assert!(
        verif_resp.status().is_success(),
        "send-verification-email failed with {}",
        verif_resp.status()
    );
    let raw_verif = verif_resp.text().await?;
    let verification_token = serde_json::from_str::<String>(&raw_verif)
        .unwrap_or_else(|_| raw_verif.trim().trim_matches('"').to_owned());

    let (kdf_type, kdf_iterations, kdf_memory, kdf_parallelism) = match kdf {
        KdfConfig::Pbkdf2 { iterations } => (KdfConfig::PBKDF2_TYPE, iterations, None, None),
        KdfConfig::Argon2id {
            iterations,
            memory_mb,
            parallelism,
        } => (
            KdfConfig::ARGON2ID_TYPE,
            iterations,
            Some(memory_mb),
            Some(parallelism),
        ),
    };

    let finish_url = base_url.endpoint(&["identity", "accounts", "register", "finish"])?;
    let finish_resp = http
        .post(finish_url)
        .json(&RegisterFinishRequest {
            email: email.to_owned(),
            name: name.to_owned(),
            master_password_hash: password_hash.expose_secret().to_owned(),
            master_password_hint: None,
            email_verification_token: verification_token,
            user_symmetric_key: wrapped_user_key,
            user_asymmetric_keys: AsymmetricKeysRequest {
                public_key: "AAAA".to_owned(),
                encrypted_private_key: wrapped_priv_key,
            },
            kdf: kdf_type,
            kdf_iterations,
            kdf_memory,
            kdf_parallelism,
        })
        .send()
        .await?;
    let finish_status = finish_resp.status();
    let finish_body = finish_resp.text().await.unwrap_or_default();
    assert!(
        finish_status.is_success(),
        "register/finish failed with {finish_status}: {finish_body}"
    );

    Ok(password_hash)
}

async fn stable_totp_window_secs() -> u64 {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    let rem = now % 30;
    if rem >= 27 {
        tokio::time::sleep(Duration::from_secs(31 - rem)).await;
    }
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

async fn enable_totp_2fa(
    base_url: &ServerUrl,
    http: &reqwest::Client,
    access_token: &SecretString,
    password_hash: &SecretString,
    step_ts: u64,
) -> TestResult<SecretString> {
    let get_auth_url = base_url.endpoint(&["api", "two-factor", "get-authenticator"])?;
    let get_resp = http
        .post(get_auth_url)
        .bearer_auth(access_token.expose_secret())
        .json(&json!({
            "masterPasswordHash": password_hash.expose_secret()
        }))
        .send()
        .await?;
    assert!(get_resp.status().is_success());
    let get_body: GetAuthenticatorResponse = get_resp.json().await?;
    assert!(!get_body.authenticator.enabled);
    assert_ne!(get_body.authenticator.key, "");

    let secret = SecretString::from(get_body.authenticator.key);
    let enable_code = generate_totp(&secret, step_ts.saturating_sub(30))?;

    let put_auth_url = base_url.endpoint(&["api", "two-factor", "authenticator"])?;
    let put_resp = http
        .put(put_auth_url)
        .bearer_auth(access_token.expose_secret())
        .json(&json!({
            "key": secret.expose_secret(),
            "token": enable_code.code,
            "masterPasswordHash": password_hash.expose_secret(),
            "userVerificationToken": get_body.user_verification_token
        }))
        .send()
        .await?;
    assert!(
        put_resp.status().is_success(),
        "enable authenticator failed: {}",
        put_resp.status()
    );
    let put_body: PutAuthenticatorResponse = put_resp.json().await?;
    assert!(put_body.authenticator.enabled);
    Ok(secret)
}

fn build_sample_login_item(folder_id: Option<String>) -> NewVaultItem {
    let mut item = NewVaultItem::login(
        "Example Cloud",
        VaultLogin {
            username: Some("alice@example.org".to_owned()),
            password: Some(SecretString::new("INITIAL_SECRET_PASS_!23")),
            totp: Some(SecretString::new(format!(
                "otpauth://totp/ExampleCloud:alice@example.org?secret={LOGIN_TOTP_SEED}&algorithm=SHA1&digits=6&period=30"
            ))),
            uris: vec![
                VaultLoginUri {
                    uri: Some("https://app.example.org/login".to_owned()),
                    match_type: Some(0),
                },
                VaultLoginUri {
                    uri: Some("https://auth.example.org/oauth".to_owned()),
                    match_type: Some(1),
                },
            ],
            password_revision_date: None,
            fido2_credentials: vec![VaultFido2Credential {
                credential_id: Some("cred-e2e-123".to_owned()),
                key_type: Some("public-key".to_owned()),
                key_algorithm: Some("ECDSA".to_owned()),
                key_curve: Some("P-256".to_owned()),
                key_value: Some(SecretString::new("PASSKEY_PRIVATE_JWK_SECRET")),
                rp_id: Some("example.org".to_owned()),
                user_handle: Some(SecretString::new("USER_HANDLE_SECRET")),
                user_name: Some("alice@example.org".to_owned()),
                counter: Some("7".to_owned()),
                rp_name: Some("Example Cloud".to_owned()),
                user_display_name: Some("Alice E2E".to_owned()),
                discoverable: Some("true".to_owned()),
                creation_date: Some("2026-01-25T00:00:00Z".to_owned()),
            }],
        },
    );
    item.folder_id = folder_id;
    item.favorite = true;
    item.notes = Some(SecretString::new("E2E_LOGIN_SECRET_NOTE"));
    item.fields = vec![
        VaultField::hidden("Recovery PIN", SecretString::new("987654-PIN")),
        VaultField::text("Environment", "production"),
        VaultField::boolean("HardwareKey", "true"),
    ];
    item
}

fn build_sample_api_key_item(folder_id: Option<String>) -> TestResult<NewVaultItem> {
    Ok(build_api_key_item(NewApiKeyNote {
        name: "Anthropic Prod Key".to_owned(),
        credential: SecretString::new("sk-ant-e2e-super-secret-token-999"),
        credential_field_name: Some("API Key".to_owned()),
        extra_fields: vec![
            NewApiKeyField {
                name: "signing_secret".to_owned(),
                value: SecretString::new("whsec_e2e_signing_888"),
                secret: true,
            },
            NewApiKeyField {
                name: "org_id".to_owned(),
                value: SecretString::new("org_e2e_123"),
                secret: false,
            },
        ],
        notes: Some(SecretString::new("E2E_API_KEY_NOTE_BODY")),
        folder_id,
        favorite: false,
    })?)
}

fn assert_no_plaintext_secrets_in_db_file(db_path: &Path, secrets: &[&[u8]]) -> TestResult {
    let mut disk_bytes = std::fs::read(db_path)?;
    let wal_path = db_path.with_extension("sqlite-wal");
    if wal_path.exists() {
        disk_bytes.extend(std::fs::read(wal_path)?);
    }
    for secret in secrets {
        assert!(
            !disk_bytes.windows(secret.len()).any(|w| w == *secret),
            "plaintext secret leaked to SQLite database on disk"
        );
    }
    Ok(())
}

fn verify_login_item_fields(login_item: &VaultItem) -> TestResult {
    assert_eq!(login_item.name, "Example Cloud");
    assert!(login_item.favorite);
    assert_eq!(
        login_item.notes.as_ref().map(SecretString::expose_secret),
        Some("E2E_LOGIN_SECRET_NOTE")
    );
    assert_eq!(login_item.fields.len(), 3);
    assert!(matches!(
        &login_item.fields[0].value,
        VaultFieldValue::Hidden(Some(val)) if val.expose_secret() == "987654-PIN"
    ));
    assert_eq!(
        login_item.fields[1].value,
        VaultFieldValue::Text(Some("production".to_owned()))
    );
    assert_eq!(
        login_item.fields[2].value,
        VaultFieldValue::Boolean(Some("true".to_owned()))
    );

    let login = login_item
        .login
        .as_ref()
        .ok_or("login item missing login payload")?;
    assert_eq!(login.username.as_deref(), Some("alice@example.org"));
    assert_eq!(
        login.password.as_ref().map(SecretString::expose_secret),
        Some("INITIAL_SECRET_PASS_!23")
    );
    assert_eq!(login.uris.len(), 2);
    assert_eq!(
        login.uris[0].uri.as_deref(),
        Some("https://app.example.org/login")
    );
    assert_eq!(login.uris[0].match_type, Some(0));

    let totp_secret = login.totp.as_ref().ok_or("login item missing totp")?;
    let otp = generate_totp(totp_secret, 1_700_000_000)?;
    assert_eq!(otp.code.len(), 6);
    assert_eq!(otp.period_seconds, 30);

    assert_eq!(login.fido2_credentials.len(), 1);
    let passkey = &login.fido2_credentials[0];
    assert_eq!(passkey.credential_id.as_deref(), Some("cred-e2e-123"));
    assert_eq!(passkey.key_type.as_deref(), Some("public-key"));
    assert_eq!(passkey.key_algorithm.as_deref(), Some("ECDSA"));
    assert_eq!(passkey.key_curve.as_deref(), Some("P-256"));
    assert_eq!(
        passkey.key_value.as_ref().map(SecretString::expose_secret),
        Some("PASSKEY_PRIVATE_JWK_SECRET")
    );
    assert_eq!(passkey.rp_id.as_deref(), Some("example.org"));
    assert_eq!(
        passkey
            .user_handle
            .as_ref()
            .map(SecretString::expose_secret),
        Some("USER_HANDLE_SECRET")
    );
    assert_eq!(passkey.user_name.as_deref(), Some("alice@example.org"));
    assert_eq!(passkey.counter.as_deref(), Some("7"));
    assert_eq!(passkey.rp_name.as_deref(), Some("Example Cloud"));
    assert_eq!(passkey.user_display_name.as_deref(), Some("Alice E2E"));
    assert_eq!(passkey.discoverable.as_deref(), Some("true"));
    assert_eq!(
        passkey.creation_date.as_deref(),
        Some("2026-01-25T00:00:00Z")
    );
    Ok(())
}

fn verify_fresh_vault_contents(
    engine: &VaultEngine,
    login_id: &str,
    api_key_id: &str,
) -> TestResult {
    let folders = engine.list_folders()?;
    assert_eq!(folders.len(), 1);
    assert_eq!(folders[0].name, "E2E Work");

    let items = engine.list_items()?;
    assert_eq!(items.len(), 2);

    let login_item = engine.get_item(login_id)?;
    verify_login_item_fields(&login_item)?;

    let note_item = engine.get_item(api_key_id)?;
    assert_eq!(note_item.cipher_type, CipherType::SECURE_NOTE);
    let extracted = extract_api_key_note(&note_item).ok_or("expected API key note")?;
    assert_eq!(extracted.name, "Anthropic Prod Key");
    assert_eq!(
        extracted
            .primary_secret()
            .ok_or("expected primary secret")?
            .value
            .expose_secret(),
        "sk-ant-e2e-super-secret-token-999"
    );

    let uri_matches = matching_items(
        &items,
        "https://sub.example.org/callback",
        UriMatchMode::BaseDomain,
    );
    assert_eq!(uri_matches.len(), 1);
    assert_eq!(uri_matches[0].id, login_id);

    let search_hits = search_items(
        &items,
        &SearchQuery {
            query: "example",
            context_url: Some("https://app.example.org/dashboard"),
            folders: &folders,
            ..Default::default()
        },
    );
    assert_eq!(search_hits.len(), 1);
    assert_eq!(search_hits[0].item.id, login_id);
    assert!(search_hits[0].domain_matched);
    Ok(())
}

async fn verify_remember_and_refresh(
    user: &TestUser<'_>,
    password_hash: &SecretString,
    totp_secret: &SecretString,
    step_ts: u64,
) -> TestResult<(SecretString, AuthSession)> {
    let client = VaultwardenClient::new(user.base_url.clone())?;
    let code_next = generate_totp(totp_secret, step_ts + 30)?;
    let LoginOutcome::Authenticated(client_session) = client
        .login(
            &LoginRequest::new(
                user.email,
                password_hash.clone(),
                user.device.device_type,
                &user.device.device_identifier,
                &user.device.device_name,
            )
            .with_totp(SecretString::from(code_next.code), true),
        )
        .await?
    else {
        return Err("expected authenticated session with TOTP".into());
    };

    let remember_token = client_session
        .two_factor_token
        .clone()
        .ok_or("remember=true must return two_factor_token")?;
    let refresh_tok = client_session
        .refresh_token
        .clone()
        .ok_or("offline_access scope must return refresh_token")?;

    let mut refreshed = client.refresh_token(&refresh_tok).await?;
    assert_ne!(refreshed.access_token.expose_secret(), "");
    let synced = client.sync(&refreshed.access_token).await?;
    let profile = synced
        .profile
        .as_ref()
        .ok_or("sync response missing profile")?;
    assert_eq!(profile.email, user.email);
    if refreshed.encrypted_user_key.is_none() {
        refreshed.encrypted_user_key.clone_from(&profile.key);
    }

    Ok((remember_token, refreshed))
}

async fn verify_2fa_remember_and_refresh_flow(
    user: &TestUser<'_>,
    http: &reqwest::Client,
    password_hash: &SecretString,
    engine: &VaultEngine,
) -> TestResult<(SecretString, AuthSession)> {
    let client = VaultwardenClient::new(user.base_url.clone())?;
    let LoginOutcome::Authenticated(initial_session) = client
        .login(&LoginRequest::new(
            user.email,
            password_hash.clone(),
            user.device.device_type,
            &user.device.device_identifier,
            &user.device.device_name,
        ))
        .await?
    else {
        return Err("2FA should not be enabled yet".into());
    };

    let step_ts = stable_totp_window_secs().await;
    let totp_secret = enable_totp_2fa(
        user.base_url,
        http,
        &initial_session.access_token,
        password_hash,
        step_ts,
    )
    .await?;

    engine.sign_out()?;
    assert_eq!(engine.status(), VaultStatus::SignedOut);

    let SignInOutcome::TwoFactorRequired(challenge) = engine
        .sign_in(user.email, user.password, user.device, None)
        .await?
    else {
        return Err("expected TwoFactorRequired after enabling TOTP".into());
    };
    assert!(challenge.supports_totp());
    assert_eq!(engine.status(), VaultStatus::SignedOut);

    let code_now = generate_totp(&totp_secret, step_ts)?;
    let unlocked = engine
        .sign_in(
            user.email,
            user.password,
            user.device,
            Some(TwoFactorAuth::totp(SecretString::from(code_now.code), true)),
        )
        .await?;
    assert_eq!(unlocked, SignInOutcome::Unlocked);
    assert_eq!(engine.status(), VaultStatus::Unlocked);

    verify_remember_and_refresh(user, password_hash, &totp_secret, step_ts).await
}

async fn verify_update_and_history_on_server(
    user: &TestUser<'_>,
    temp_dir: &TempE2eDir,
    kdf: KdfConfig,
    session: &AuthSession,
    fresh_engine: &VaultEngine,
    login_id: &str,
) -> TestResult {
    let mut item_to_edit = fresh_engine.get_item(login_id)?;
    let rev_before = item_to_edit.revision_date.clone();
    let hist_len_before = item_to_edit.password_history.len();

    let login_mut = item_to_edit
        .login
        .as_mut()
        .ok_or("login item missing login struct")?;
    login_mut.password = Some(SecretString::new("ROTATED_SECRET_PASS_456"));
    let updated = fresh_engine.update_item(&item_to_edit).await?;
    assert_ne!(updated.revision_date, rev_before);
    assert_eq!(updated.password_history.len(), hist_len_before + 1);
    assert_eq!(
        updated
            .password_history
            .last()
            .and_then(|h| h.password.as_ref())
            .map(SecretString::expose_secret),
        Some("INITIAL_SECRET_PASS_!23")
    );

    let verify_storage = VaultStorage::open(temp_dir.db_path("verify-update"))?;
    let verify_engine = VaultEngine::new(
        verify_storage,
        VaultwardenClient::new(user.base_url.clone())?,
    )?;
    verify_engine.establish_session(user.email, kdf, session, user.password)?;
    verify_engine.sync().await?;
    let server_updated = verify_engine.get_item(login_id)?;
    assert_eq!(server_updated.revision_date, updated.revision_date);
    assert_eq!(server_updated.password_history.len(), hist_len_before + 1);
    assert_eq!(
        server_updated
            .login
            .as_ref()
            .and_then(|l| l.password.as_ref())
            .map(SecretString::expose_secret),
        Some("ROTATED_SECRET_PASS_456")
    );
    Ok(())
}

async fn verify_delete_lifecycle(
    fresh_engine: &VaultEngine,
    login_id: &str,
    api_key_id: &str,
) -> TestResult {
    fresh_engine.soft_delete_item(login_id).await?;
    assert!(fresh_engine.list_items()?.iter().all(|i| i.id != login_id));
    assert_eq!(fresh_engine.list_deleted_items()?.len(), 1);
    fresh_engine.sync().await?;
    assert_eq!(fresh_engine.list_deleted_items()?.len(), 1);

    let restored = fresh_engine.restore_item(login_id).await?;
    assert_eq!(restored.deleted_date, None);
    assert_eq!(fresh_engine.list_deleted_items()?, Vec::new());
    fresh_engine.sync().await?;
    assert_eq!(fresh_engine.list_deleted_items()?, Vec::new());
    assert!(fresh_engine.get_item(login_id)?.deleted_date.is_none());

    fresh_engine.delete_item(login_id).await?;
    assert!(matches!(
        fresh_engine.get_item(login_id),
        Err(CoreError::NotFound(_))
    ));
    fresh_engine.sync().await?;
    assert!(
        fresh_engine
            .list_all_items()?
            .iter()
            .all(|i| i.id != login_id)
    );

    fresh_engine.delete_item(api_key_id).await?;
    fresh_engine.sync().await?;
    assert_eq!(fresh_engine.list_all_items()?, Vec::new());
    Ok(())
}

async fn sync_and_verify_fresh_db(
    user: &TestUser<'_>,
    fresh_db_path: &Path,
    remember_token: &SecretString,
    login_id: &str,
    api_key_id: &str,
) -> TestResult<VaultEngine> {
    {
        let fresh_storage = VaultStorage::open(fresh_db_path)?;
        let fresh_engine = VaultEngine::new(
            fresh_storage,
            VaultwardenClient::new(user.base_url.clone())?,
        )?;
        assert_eq!(
            fresh_engine
                .sign_in(
                    user.email,
                    user.password,
                    user.device,
                    Some(TwoFactorAuth::remember_token(remember_token.clone())),
                )
                .await?,
            SignInOutcome::Unlocked
        );
        let summary = fresh_engine.sync().await?;
        assert_eq!(summary.ciphers, 2);
        assert_eq!(summary.folders, 1);
        fresh_engine.lock()?;
    }

    assert_no_plaintext_secrets_in_db_file(
        fresh_db_path,
        &[
            user.password.expose_secret().as_bytes(),
            b"INITIAL_SECRET_PASS_!23",
            b"E2E_LOGIN_SECRET_NOTE",
            b"987654-PIN",
            b"PASSKEY_PRIVATE_JWK_SECRET",
            b"USER_HANDLE_SECRET",
            b"sk-ant-e2e-super-secret-token-999",
            b"whsec_e2e_signing_888",
            b"E2E_API_KEY_NOTE_BODY",
            LOGIN_TOTP_SEED.as_bytes(),
        ],
    )?;

    let reopened_storage = VaultStorage::open(fresh_db_path)?;
    let reopened_engine = VaultEngine::new(
        reopened_storage,
        VaultwardenClient::new(user.base_url.clone())?,
    )?;
    assert_eq!(reopened_engine.status(), VaultStatus::Locked);
    reopened_engine.unlock_with_password(user.password)?;
    assert_eq!(reopened_engine.status(), VaultStatus::Unlocked);
    verify_fresh_vault_contents(&reopened_engine, login_id, api_key_id)?;
    Ok(reopened_engine)
}

#[tokio::test]
#[ignore = "requires live local Vaultwarden container; run ./scripts/test-e2e.sh"]
async fn pbkdf2_2fa_remember_refresh_crud_and_sync_contract() -> TestResult {
    let base_url = server_url()?;
    let http = reqwest::Client::new();
    let temp_dir = TempE2eDir::new("pbkdf2")?;

    let email = unique_email("e2e-pbkdf2");
    let password = SecretString::new("Pbkdf2!Master#Password2026");
    let kdf = KdfConfig::Pbkdf2 {
        iterations: 600_000,
    };
    let password_hash =
        register_user(&base_url, &http, &email, "E2E PBKDF2 User", &password, kdf).await?;

    let client = VaultwardenClient::new(base_url.clone())?;
    assert_eq!(client.prelogin(&email).await?, kdf);

    let device = test_device("pbkdf2");
    let user = TestUser {
        base_url: &base_url,
        email: &email,
        password: &password,
        device: &device,
    };
    let storage = VaultStorage::open(temp_dir.db_path("primary"))?;
    let engine = VaultEngine::new(storage, client)?;

    let (remember_token, refreshed_session) =
        verify_2fa_remember_and_refresh_flow(&user, &http, &password_hash, &engine).await?;

    let folder = engine.create_folder("E2E Work").await?;
    let created_login = engine
        .create_item(&build_sample_login_item(Some(folder.id.clone())))
        .await?;
    let created_api_key = engine
        .create_item(&build_sample_api_key_item(Some(folder.id))?)
        .await?;

    let fresh_db_path = temp_dir.db_path("fresh");
    let reopened_engine = sync_and_verify_fresh_db(
        &user,
        &fresh_db_path,
        &remember_token,
        &created_login.id,
        &created_api_key.id,
    )
    .await?;

    let bogus_access_session = AuthSession {
        access_token: SecretString::new("expired.invalid.jwt"),
        refresh_token: refreshed_session.refresh_token.clone(),
        ..refreshed_session.clone()
    };
    reopened_engine.attach_session(&bogus_access_session)?;
    reopened_engine.sync().await?;

    verify_update_and_history_on_server(
        &user,
        &temp_dir,
        kdf,
        &refreshed_session,
        &reopened_engine,
        &created_login.id,
    )
    .await?;
    verify_delete_lifecycle(&reopened_engine, &created_login.id, &created_api_key.id).await?;
    Ok(())
}

#[tokio::test]
#[ignore = "requires live local Vaultwarden container; run ./scripts/test-e2e.sh"]
async fn argon2id_registration_sign_in_and_sync_roundtrip() -> TestResult {
    let base_url = server_url()?;
    let http = reqwest::Client::new();
    let temp_dir = TempE2eDir::new("argon2id")?;

    let email = unique_email("e2e-argon2id");
    let password = SecretString::new("Argon2id!Master#Password2026");
    let kdf = KdfConfig::Argon2id {
        iterations: 3,
        memory_mb: 64,
        parallelism: 4,
    };
    let _ = register_user(
        &base_url,
        &http,
        &email,
        "E2E Argon2id User",
        &password,
        kdf,
    )
    .await?;

    let client = VaultwardenClient::new(base_url.clone())?;
    assert_eq!(client.prelogin(&email).await?, kdf);

    let device = test_device("argon2");
    let primary_storage = VaultStorage::open(temp_dir.db_path("primary"))?;
    let engine = VaultEngine::new(primary_storage, client)?;
    assert_eq!(
        engine.sign_in(&email, &password, &device, None).await?,
        SignInOutcome::Unlocked
    );

    let note = build_api_key_item(NewApiKeyNote {
        name: "Argon2id Service Token".to_owned(),
        credential: SecretString::new("arg2_secret_credential_value"),
        credential_field_name: None,
        extra_fields: Vec::new(),
        notes: Some(SecretString::new("ARGON2_SECRET_NOTES")),
        folder_id: None,
        favorite: true,
    })?;
    let created = engine.create_item(&note).await?;

    let fresh_db = temp_dir.db_path("fresh");
    {
        let fresh_storage = VaultStorage::open(&fresh_db)?;
        let fresh_engine =
            VaultEngine::new(fresh_storage, VaultwardenClient::new(base_url.clone())?)?;
        assert_eq!(
            fresh_engine
                .sign_in(&email, &password, &device, None)
                .await?,
            SignInOutcome::Unlocked
        );
        let summary = fresh_engine.sync().await?;
        assert_eq!(summary.ciphers, 1);
        fresh_engine.lock()?;
    }

    assert_no_plaintext_secrets_in_db_file(
        &fresh_db,
        &[
            password.expose_secret().as_bytes(),
            b"arg2_secret_credential_value",
            b"ARGON2_SECRET_NOTES",
        ],
    )?;

    let reopened = VaultEngine::new(
        VaultStorage::open(&fresh_db)?,
        VaultwardenClient::new(base_url)?,
    )?;
    reopened.unlock_with_password(&password)?;
    let loaded = reopened.get_item(&created.id)?;
    assert_eq!(loaded.name, "Argon2id Service Token");
    assert_eq!(
        extract_api_key_note(&loaded)
            .ok_or("expected API key note")?
            .primary_secret()
            .ok_or("expected primary secret")?
            .value
            .expose_secret(),
        "arg2_secret_credential_value"
    );

    engine.delete_item(&created.id).await?;
    engine.sync().await?;
    assert_eq!(engine.list_all_items()?, Vec::new());
    Ok(())
}
