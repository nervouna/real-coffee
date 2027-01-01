use super::*;
use crate::api::{DeviceType, ServerUrl, VaultwardenClient};
use crate::crypto::{
    EncString, KdfConfig, UserKey, derive_master_key, derive_master_password_hash,
    stretch_master_key,
};
use crate::error::CoreError;
use crate::model::{
    Cipher, CipherType, CredentialDate, Fido2Credential, Field, Login, LoginUri, NewVaultItem,
    PasswordHistory, VaultCard, VaultField, VaultIdentity, VaultItem, VaultLogin, VaultLoginUri,
    VaultSshKey,
};
use crate::secret::{SecretBytes, SecretString};
use crate::storage::{AccountRecord, VaultStorage};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::path::{Path, PathBuf};
use std::sync::Barrier;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Instant;
use wiremock::matchers::{body_string_contains, header, method, path};
use wiremock::{Mock, MockServer, ResponseTemplate};

mod editor;
mod folders;
mod sync_account;
mod trash;

static VAULT_TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);

struct TempVaultDir {
    dir: PathBuf,
    db_path: PathBuf,
}

impl TempVaultDir {
    fn new(label: &str) -> Self {
        let id = VAULT_TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "rc-core-vault-test-{}-{}-{id}",
            std::process::id(),
            label
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let db_path = dir.join("vault.sqlite");
        Self { dir, db_path }
    }

    fn db_path(&self) -> &Path {
        &self.db_path
    }
}

impl Drop for TempVaultDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn enc(key: &UserKey, plaintext: &str) -> String {
    EncString::encrypt(plaintext.as_bytes(), key.as_symmetric_key())
        .unwrap()
        .to_string()
}

fn enc_sym(key: &crate::crypto::SymmetricKey, plaintext: &str) -> String {
    EncString::encrypt(plaintext.as_bytes(), key)
        .unwrap()
        .to_string()
}

fn test_client(server: &MockServer) -> VaultwardenClient {
    let url = ServerUrl::parse_loopback_http(&server.uri()).unwrap();
    VaultwardenClient::new(url).unwrap()
}

fn offline_client() -> VaultwardenClient {
    let url = ServerUrl::parse("https://vault.invalid").unwrap();
    VaultwardenClient::new(url).unwrap()
}

fn test_device() -> DeviceInfo {
    DeviceInfo::new(
        DeviceType::MAC_OS_DESKTOP,
        "device-uuid-test",
        "real-coffee-test",
    )
}

fn setup_user_crypto(
    email: &str,
    password: &str,
    kdf: KdfConfig,
) -> (SecretString, String, UserKey) {
    let pw = SecretString::new(password);
    let mk = derive_master_key(&pw, email, kdf).unwrap();
    let hash = derive_master_password_hash(&mk, &pw);
    let stretched = stretch_master_key(&mk).unwrap();
    let user_key = UserKey::generate().unwrap();
    let wrapped_user_key = user_key.encrypt(&stretched).unwrap().to_string();
    (hash, wrapped_user_key, user_key)
}

fn sample_login_cipher_json(user_key: &UserKey) -> Value {
    let fido2_json = json!({
        "credentialId": enc(user_key, "cred-abc-123"),
        "keyType": enc(user_key, "public-key"),
        "keyAlgorithm": enc(user_key, "ECDSA"),
        "keyCurve": enc(user_key, "P-256"),
        "keyValue": enc(user_key, "PLAINTEXT_PASSKEY_PRIVATE_KEY"),
        "rpId": enc(user_key, "example.com"),
        "userHandle": enc(user_key, "PLAINTEXT_USER_HANDLE"),
        "userName": enc(user_key, "alice"),
        "counter": enc(user_key, "5"),
        "rpName": enc(user_key, "Example"),
        "userDisplayName": enc(user_key, "Alice Example"),
        "discoverable": enc(user_key, "true"),
        "creationDate": "2026-01-25T00:00:00Z",
        "futurePasskeyMeta": { "transports": ["internal"] }
    });
    json!({
        "object": "cipher",
        "id": "cipher-login-1",
        "folderId": "folder-work",
        "type": 1,
        "name": enc(user_key, "Example Login"),
        "notes": enc(user_key, "PLAINTEXT_LOGIN_NOTE"),
        "favorite": true,
        "reprompt": 0,
        "revisionDate": "2026-02-01T12:00:00Z",
        "creationDate": "2026-01-01T00:00:00Z",
        "deletedDate": null,
        "fields": [
            {
                "name": enc(user_key, "API Key"),
                "value": enc(user_key, "PLAINTEXT_HIDDEN_API_KEY"),
                "type": 1,
                "linkedId": null,
                "futureFieldProp": "field-kept"
            },
            {
                "name": enc(user_key, "Env"),
                "value": enc(user_key, "production"),
                "type": 0,
                "linkedId": null
            }
        ],
        "login": {
            "username": enc(user_key, "alice@example.com"),
            "password": enc(user_key, "PLAINTEXT_PRIMARY_PASSWORD"),
            "totp": enc(user_key, "PLAINTEXT_JBSWY3DPEHPK3PXP"),
            "passwordRevisionDate": "2026-01-20T00:00:00Z",
            "uris": [
                {
                    "uri": enc(user_key, "https://example.com/login"),
                    "match": 0,
                    "uriChecksum": enc(user_key, "checksum-1"),
                    "futureUriProp": "uri-kept"
                }
            ],
            "fido2Credentials": [fido2_json],
            "futureLoginProp": { "autofill": "strict" }
        },
        "passwordHistory": [
            {
                "password": enc(user_key, "PLAINTEXT_HISTORY_OLD_PW"),
                "lastUsedDate": "2026-01-10T00:00:00Z",
                "futureHistoryMeta": "manual-rotate"
            }
        ],
        "sshKey": {
            "privateKey": enc(user_key, "PLAINTEXT_SSH_PRIVATE_KEY"),
            "publicKey": enc(user_key, "ssh-ed25519 AAAA")
        },
        "futureCipherProp": "cipher-kept"
    })
}

fn sample_server_sync_json(email: &str, wrapped_user_key: &str, user_key: &UserKey) -> Value {
    let login_cipher_json = sample_login_cipher_json(user_key);
    let card_cipher_json = json!({
        "object": "cipher",
        "id": "cipher-card-1",
        "type": 3,
        "name": enc(user_key, "Corporate Card"),
        "favorite": false,
        "revisionDate": "2026-02-01T12:00:00Z",
        "card": {
            "cardholderName": enc(user_key, "Alice Example"),
            "brand": enc(user_key, "Visa"),
            "number": enc(user_key, "PLAINTEXT_CARD_4111111111111111"),
            "expMonth": enc(user_key, "12"),
            "expYear": enc(user_key, "2030"),
            "code": enc(user_key, "PLAINTEXT_CVV_842")
        }
    });
    let identity_cipher_json = json!({
        "object": "cipher",
        "id": "cipher-identity-1",
        "type": 4,
        "name": enc(user_key, "My Identity"),
        "favorite": false,
        "revisionDate": "2026-02-01T12:00:00Z",
        "identity": {
            "firstName": enc(user_key, "Alice"),
            "lastName": enc(user_key, "Example"),
            "ssn": enc(user_key, "PLAINTEXT_SSN_999_00_1234"),
            "passportNumber": enc(user_key, "PLAINTEXT_PASSPORT_A123"),
            "licenseNumber": enc(user_key, "PLAINTEXT_LICENSE_B456")
        }
    });
    json!({
        "object": "sync",
        "futureTopLevel": "kept-top",
        "profile": {
            "object": "profile",
            "id": "user-42",
            "name": "Alice",
            "email": email,
            "emailVerified": true,
            "premium": true,
            "kdf": 0,
            "kdfIterations": 5000,
            "key": wrapped_user_key,
            "futureProfileProp": 123
        },
        "folders": [
            {
                "object": "folder",
                "id": "folder-work",
                "name": enc(user_key, "Work"),
                "creationDate": "2026-01-01T00:00:00Z",
                "revisionDate": "2026-01-01T00:00:00Z",
                "futureFolderProp": "work-extra"
            }
        ],
        "collections": [],
        "ciphers": [login_cipher_json, card_cipher_json, identity_cipher_json],
        "domains": null,
        "sends": [],
        "policies": []
    })
}

async fn sign_in_with_mock(
    engine: &VaultEngine,
    server: &MockServer,
    email: &str,
    password: &str,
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
    let wrapped_key_resp = wrapped_user_key.to_owned();
    Mock::given(method("POST"))
        .and(path("/identity/connect/token"))
        .and(body_string_contains("grant_type=password"))
        .respond_with(move |req: &wiremock::Request| {
            let has_hash = url::form_urlencoded::parse(&req.body)
                .any(|(k, v)| k == "password" && v == expected_hash);
            assert!(
                has_hash,
                "login request missing expected master password hash"
            );
            ResponseTemplate::new(200).set_body_json(json!({
                "access_token": "token-access-1",
                "token_type": "Bearer",
                "expires_in": 3600,
                "refresh_token": "token-refresh-1",
                "Key": wrapped_key_resp,
                "Kdf": 0,
                "KdfIterations": 5000
            }))
        })
        .expect(1)
        .mount(server)
        .await;

    let outcome = engine
        .sign_in(email, &SecretString::new(password), &test_device(), None)
        .await
        .unwrap();
    assert_eq!(outcome, SignInOutcome::Unlocked);
}

fn assert_no_plaintext_secrets_in_file(db_path: &Path, user_key: &UserKey) {
    let mut disk_bytes = std::fs::read(db_path).unwrap();
    let wal_path = db_path.with_extension("sqlite-wal");
    if wal_path.exists() {
        disk_bytes.extend(std::fs::read(wal_path).unwrap());
    }
    for secret in [
        b"correct horse battery staple".as_slice(),
        b"PLAINTEXT_LOGIN_NOTE".as_slice(),
        b"PLAINTEXT_HIDDEN_API_KEY".as_slice(),
        b"PLAINTEXT_PRIMARY_PASSWORD".as_slice(),
        b"PLAINTEXT_JBSWY3DPEHPK3PXP".as_slice(),
        b"PLAINTEXT_PASSKEY_PRIVATE_KEY".as_slice(),
        b"PLAINTEXT_USER_HANDLE".as_slice(),
        b"PLAINTEXT_HISTORY_OLD_PW".as_slice(),
        b"PLAINTEXT_SSH_PRIVATE_KEY".as_slice(),
        b"PLAINTEXT_CARD_4111111111111111".as_slice(),
        b"PLAINTEXT_CVV_842".as_slice(),
        b"PLAINTEXT_SSN_999_00_1234".as_slice(),
        b"PLAINTEXT_PASSPORT_A123".as_slice(),
        b"PLAINTEXT_LICENSE_B456".as_slice(),
        b"jwt-1".as_slice(),
        b"ref-1".as_slice(),
        user_key.as_bytes().as_slice(),
    ] {
        assert!(
            !disk_bytes.windows(secret.len()).any(|w| w == secret),
            "plaintext secret leaked to SQLite file on disk"
        );
    }
}

fn assert_decrypted_offline_vault(offline_engine: &VaultEngine) {
    let folders = offline_engine.list_folders().unwrap();
    assert_eq!(folders.len(), 1);
    assert_eq!(folders[0].name, "Work");

    let items = offline_engine.list_items().unwrap();
    assert_eq!(items.len(), 3);

    let login_item = offline_engine.get_item("cipher-login-1").unwrap();
    assert_eq!(login_item.name, "Example Login");
    assert_eq!(
        login_item.notes.as_ref().map(SecretString::expose_secret),
        Some("PLAINTEXT_LOGIN_NOTE")
    );
    let login = login_item.login.as_ref().unwrap();
    assert_eq!(login.username.as_deref(), Some("alice@example.com"));
    assert_eq!(
        login.password.as_ref().map(SecretString::expose_secret),
        Some("PLAINTEXT_PRIMARY_PASSWORD")
    );
    assert_eq!(
        login.totp.as_ref().map(SecretString::expose_secret),
        Some("PLAINTEXT_JBSWY3DPEHPK3PXP")
    );
    assert_eq!(login.fido2_credentials.len(), 1);
    assert_eq!(
        login.fido2_credentials[0].rp_id.as_deref(),
        Some("example.com")
    );
    assert_eq!(
        login.fido2_credentials[0]
            .key_value
            .as_ref()
            .map(SecretString::expose_secret),
        Some("PLAINTEXT_PASSKEY_PRIVATE_KEY")
    );
    assert!(login_item.fields[0].is_hidden());

    let card_item = offline_engine.get_item("cipher-card-1").unwrap();
    let card = card_item.card.as_ref().unwrap();
    assert_eq!(
        card.number.as_ref().map(SecretString::expose_secret),
        Some("PLAINTEXT_CARD_4111111111111111")
    );
    assert_eq!(
        card.code.as_ref().map(SecretString::expose_secret),
        Some("PLAINTEXT_CVV_842")
    );

    let identity_item = offline_engine.get_item("cipher-identity-1").unwrap();
    let identity = identity_item.identity.as_ref().unwrap();
    assert_eq!(
        identity.ssn.as_ref().map(SecretString::expose_secret),
        Some("PLAINTEXT_SSN_999_00_1234")
    );
}

async fn sign_in_with_2fa_flow(
    engine: &VaultEngine,
    server: &MockServer,
    email: &str,
    password: &str,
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

    Mock::given(method("POST"))
        .and(path("/identity/connect/token"))
        .respond_with(ResponseTemplate::new(400).set_body_json(json!({
            "error": "invalid_grant",
            "TwoFactorProviders": [0]
        })))
        .expect(1)
        .mount(server)
        .await;

    let first = engine
        .sign_in(email, &SecretString::new(password), &test_device(), None)
        .await
        .unwrap();
    assert!(matches!(first, SignInOutcome::TwoFactorRequired(_)));
    assert_eq!(engine.status(), VaultStatus::SignedOut);

    server.reset().await;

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
    let wrapped_key_resp = wrapped_user_key.to_owned();
    Mock::given(method("POST"))
        .and(path("/identity/connect/token"))
        .and(body_string_contains("twoFactorToken=654321"))
        .respond_with(move |req: &wiremock::Request| {
            let has_hash = url::form_urlencoded::parse(&req.body)
                .any(|(k, v)| k == "password" && v == expected_hash);
            assert!(
                has_hash,
                "2FA login request missing expected master password hash"
            );
            ResponseTemplate::new(200).set_body_json(json!({
                "access_token": "jwt-1",
                "token_type": "Bearer",
                "expires_in": 3600,
                "refresh_token": "ref-1",
                "Key": wrapped_key_resp
            }))
        })
        .expect(1)
        .mount(server)
        .await;

    let second = engine
        .sign_in(
            email,
            &SecretString::new(password),
            &test_device(),
            Some(crate::api::TwoFactorAuth::totp(
                SecretString::new("654321"),
                false,
            )),
        )
        .await
        .unwrap();
    assert_eq!(second, SignInOutcome::Unlocked);
    assert_eq!(engine.status(), VaultStatus::Unlocked);
}

#[tokio::test]
async fn sign_in_2fa_sync_offline_restart_and_no_plaintext_on_disk() {
    let temp = TempVaultDir::new("offline-read");
    let server = MockServer::start().await;
    let email = "alice@example.com";
    let password = "correct horse battery staple";
    let kdf = KdfConfig::Pbkdf2 { iterations: 5000 };
    let (pw_hash, wrapped_user_key, user_key) = setup_user_crypto(email, password, kdf);

    let storage = VaultStorage::open(temp.db_path()).unwrap();
    let engine = VaultEngine::new(storage, test_client(&server)).unwrap();
    assert_eq!(engine.status(), VaultStatus::SignedOut);
    assert!(matches!(engine.list_items(), Err(CoreError::SignedOut)));

    sign_in_with_2fa_flow(
        &engine,
        &server,
        email,
        password,
        &pw_hash,
        &wrapped_user_key,
    )
    .await;

    let exported_key = engine.export_user_key_for_keystore().unwrap();
    assert_eq!(exported_key.expose_secret(), user_key.as_bytes());

    let sync_json = sample_server_sync_json(email, &wrapped_user_key, &user_key);
    Mock::given(method("GET"))
        .and(path("/api/sync"))
        .and(header("authorization", "Bearer jwt-1"))
        .respond_with(ResponseTemplate::new(200).set_body_json(sync_json))
        .expect(1)
        .mount(&server)
        .await;

    let summary = engine.sync().await.unwrap();
    assert_eq!(summary.ciphers, 3);
    assert_eq!(summary.folders, 1);

    drop(engine);
    drop(server);

    assert_no_plaintext_secrets_in_file(temp.db_path(), &user_key);

    let reopened_storage = VaultStorage::open(temp.db_path()).unwrap();
    let offline_engine = VaultEngine::new(reopened_storage, offline_client()).unwrap();
    assert_eq!(offline_engine.status(), VaultStatus::Locked);
    assert!(matches!(
        offline_engine.list_items(),
        Err(CoreError::VaultLocked)
    ));
    assert!(matches!(
        offline_engine.export_user_key_for_keystore(),
        Err(CoreError::VaultLocked)
    ));

    offline_engine.unlock_with_user_key(exported_key).unwrap();
    assert_eq!(offline_engine.status(), VaultStatus::Unlocked);
    assert_decrypted_offline_vault(&offline_engine);
}

#[tokio::test]
async fn lock_zeroizes_and_biometric_rejects_wrong_or_tampered_keys() {
    let server = MockServer::start().await;
    let email = "bob@example.com";
    let password = "strong-password-123";
    let kdf = KdfConfig::Pbkdf2 { iterations: 5000 };
    let (pw_hash, wrapped_user_key, _user_key) = setup_user_crypto(email, password, kdf);

    let storage = VaultStorage::open_in_memory().unwrap();
    let engine = VaultEngine::new(storage, test_client(&server)).unwrap();

    sign_in_with_mock(
        &engine,
        &server,
        email,
        password,
        &pw_hash,
        &wrapped_user_key,
    )
    .await;
    let valid_key = engine.export_user_key_for_keystore().unwrap();

    engine.lock().unwrap();
    assert_eq!(engine.status(), VaultStatus::Locked);
    assert!(matches!(engine.list_items(), Err(CoreError::VaultLocked)));
    assert!(matches!(
        engine.export_user_key_for_keystore(),
        Err(CoreError::VaultLocked)
    ));

    let wrong_key = UserKey::generate().unwrap().to_secret_bytes();
    assert!(matches!(
        engine.unlock_with_user_key(wrong_key),
        Err(CoreError::Auth(_))
    ));
    assert_eq!(engine.status(), VaultStatus::Locked);

    let short_key = SecretBytes::new(vec![1_u8; 32]);
    assert!(matches!(
        engine.unlock_with_user_key(short_key),
        Err(CoreError::InvalidInput(_))
    ));
    assert_eq!(engine.status(), VaultStatus::Locked);

    assert!(matches!(
        engine.unlock_with_password(&SecretString::new("wrong-password")),
        Err(CoreError::Auth(_))
    ));
    assert_eq!(engine.status(), VaultStatus::Locked);

    engine.unlock_with_user_key(valid_key.clone()).unwrap();
    assert_eq!(engine.status(), VaultStatus::Unlocked);

    engine.lock().unwrap();
    engine
        .unlock_with_password(&SecretString::new(password))
        .unwrap();
    assert_eq!(engine.status(), VaultStatus::Unlocked);

    engine.lock().unwrap();
    engine.sign_out().unwrap();
    assert_eq!(engine.status(), VaultStatus::SignedOut);
    assert!(matches!(
        engine.unlock_with_user_key(valid_key),
        Err(CoreError::SignedOut)
    ));
    assert!(matches!(engine.lock(), Err(CoreError::SignedOut)));
}

fn vault_file_digests(db_path: &Path) -> (Vec<u8>, Option<Vec<u8>>) {
    let digest = |bytes: Vec<u8>| Sha256::digest(&bytes).to_vec();
    let db = digest(std::fs::read(db_path).unwrap());
    let wal = std::fs::read(db_path.with_extension("sqlite-wal"))
        .ok()
        .map(digest);
    (db, wal)
}

fn assert_session_unchanged(
    engine: &VaultEngine,
    db_path: &Path,
    files: &(Vec<u8>, Option<Vec<u8>>),
    tokens: Option<&SessionTokens>,
    user_key: &SecretBytes,
) {
    assert_eq!(engine.status(), VaultStatus::Unlocked);
    assert_eq!(vault_file_digests(db_path), *files);
    assert_eq!(
        engine.export_session_for_keystore().unwrap().as_ref(),
        tokens
    );
    assert_eq!(engine.export_user_key_for_keystore().unwrap(), *user_key);
}

#[tokio::test]
async fn verify_master_password_checks_the_unlocked_session_without_changing_state() {
    let temp = TempVaultDir::new("verify-master-password");
    let server = MockServer::start().await;
    let email = "Verify@Example.com";
    let password = "verify-master-password-1";
    let kdf = KdfConfig::Pbkdf2 { iterations: 5000 };
    let (pw_hash, wrapped_user_key, _) = setup_user_crypto(email, password, kdf);
    let storage = VaultStorage::open(temp.db_path()).unwrap();
    let engine = VaultEngine::new(storage, test_client(&server)).unwrap();
    sign_in_with_mock(
        &engine,
        &server,
        email,
        password,
        &pw_hash,
        &wrapped_user_key,
    )
    .await;

    let files = vault_file_digests(temp.db_path());
    let tokens = engine.export_session_for_keystore().unwrap();
    let user_key = engine.export_user_key_for_keystore().unwrap();

    assert_eq!(
        engine.verify_master_password(&SecretString::new("wrong-master-password")),
        Err(CoreError::InvalidMasterPassword)
    );
    assert_session_unchanged(&engine, temp.db_path(), &files, tokens.as_ref(), &user_key);

    assert_eq!(
        engine.verify_master_password(&SecretString::new("")),
        Err(CoreError::InvalidMasterPassword)
    );
    assert_session_unchanged(&engine, temp.db_path(), &files, tokens.as_ref(), &user_key);

    engine
        .verify_master_password(&SecretString::new(password))
        .unwrap();
    assert_session_unchanged(&engine, temp.db_path(), &files, tokens.as_ref(), &user_key);

    engine.lock().unwrap();
    for candidate in [password, "wrong-master-password"] {
        assert_eq!(
            engine.verify_master_password(&SecretString::new(candidate)),
            Err(CoreError::VaultLocked)
        );
        assert_eq!(engine.status(), VaultStatus::Locked);
    }

    engine.sign_out().unwrap();
    assert_eq!(
        engine.verify_master_password(&SecretString::new(password)),
        Err(CoreError::SignedOut)
    );
}

#[test]
fn invalid_master_password_error_carries_no_secret_material() {
    let err = CoreError::InvalidMasterPassword;
    assert_eq!(err.to_string(), "invalid master password");
    assert_ne!(err, CoreError::VaultLocked);
}

#[test]
fn verify_master_password_lets_a_concurrent_lock_through_and_then_reports_the_lock() {
    let email = "slow-kdf@example.com";
    let password = SecretString::new("slow-kdf-master-password");
    let kdf = KdfConfig::Pbkdf2 {
        iterations: 150_000,
    };
    let (_, wrapped_user_key, user_key) = setup_user_crypto(email, password.expose_secret(), kdf);
    let storage = VaultStorage::open_in_memory().unwrap();
    storage
        .save_account(&AccountRecord {
            user_id: Some("user-slow-kdf".to_owned()),
            email: email.to_owned(),
            kdf,
            encrypted_user_key: wrapped_user_key,
            encrypted_private_key: None,
            user_key_verifier: None,
            server_url: None,
        })
        .unwrap();
    storage
        .set_user_key_verifier(&codec::build_user_key_verifier(&user_key).unwrap())
        .unwrap();
    let engine = VaultEngine::new(storage, offline_client()).unwrap();
    engine
        .unlock_with_user_key(user_key.to_secret_bytes())
        .unwrap();

    let started = Instant::now();
    engine.verify_master_password(&password).unwrap();
    let kdf_time = started.elapsed();
    let lock_delay = kdf_time / 4;

    let start_line = Barrier::new(2);
    let (verify_result, verify_time, lock_time) = std::thread::scope(|scope| {
        let verifying = scope.spawn(|| {
            start_line.wait();
            let started = Instant::now();
            let result = engine.verify_master_password(&password);
            (result, started.elapsed())
        });
        start_line.wait();
        std::thread::sleep(lock_delay);
        let started = Instant::now();
        engine.lock().unwrap();
        let lock_time = started.elapsed();
        let (verify_result, verify_time) = verifying.join().unwrap();
        (verify_result, verify_time, lock_time)
    });

    assert_eq!(verify_result, Err(CoreError::VaultLocked));
    assert!(
        verify_time > lock_delay,
        "verification returned after {verify_time:?}, before the lock at {lock_delay:?}"
    );
    assert!(
        lock_time < lock_delay,
        "lock waited {lock_time:?} for a {kdf_time:?} key derivation"
    );
    assert_eq!(engine.status(), VaultStatus::Locked);
}

#[tokio::test]
async fn unlock_with_user_key_rejects_tampered_sqlite_verifier() {
    let storage = VaultStorage::open_in_memory().unwrap();
    let server = MockServer::start().await;
    let email = "tamper@example.com";
    let password = "tamper-test-password";
    let kdf = KdfConfig::Pbkdf2 { iterations: 5000 };
    let (pw_hash, wrapped_user_key, _) = setup_user_crypto(email, password, kdf);

    let storage_handle = storage;
    let engine = VaultEngine::new(storage_handle, test_client(&server)).unwrap();
    sign_in_with_mock(
        &engine,
        &server,
        email,
        password,
        &pw_hash,
        &wrapped_user_key,
    )
    .await;
    let valid_key = engine.export_user_key_for_keystore().unwrap();
    engine.lock().unwrap();

    let wrong_key = UserKey::generate().unwrap();
    let forged_verifier = EncString::encrypt(
        b"real-coffee:user-key-verifier:v1",
        wrong_key.as_symmetric_key(),
    )
    .unwrap()
    .to_string();
    engine
        .storage()
        .set_user_key_verifier(&forged_verifier)
        .unwrap();

    assert!(matches!(
        engine.unlock_with_user_key(valid_key),
        Err(CoreError::Auth(_))
    ));
    assert_eq!(engine.status(), VaultStatus::Locked);
}

async fn setup_synced_engine(
    server: &MockServer,
    email: &str,
    password: &str,
) -> (VaultEngine, UserKey) {
    setup_synced_engine_on(
        server,
        email,
        password,
        VaultStorage::open_in_memory().unwrap(),
    )
    .await
}

async fn setup_synced_engine_on(
    server: &MockServer,
    email: &str,
    password: &str,
    storage: VaultStorage,
) -> (VaultEngine, UserKey) {
    let kdf = KdfConfig::Pbkdf2 { iterations: 5000 };
    let (pw_hash, wrapped_user_key, user_key) = setup_user_crypto(email, password, kdf);
    let engine = VaultEngine::new(storage, test_client(server)).unwrap();
    sign_in_with_mock(
        &engine,
        server,
        email,
        password,
        &pw_hash,
        &wrapped_user_key,
    )
    .await;

    server.reset().await;

    let sync_json = sample_server_sync_json(email, &wrapped_user_key, &user_key);
    Mock::given(method("GET"))
        .and(path("/api/sync"))
        .respond_with(ResponseTemplate::new(200).set_body_json(sync_json))
        .expect(1)
        .mount(server)
        .await;
    engine.sync().await.unwrap();
    server.reset().await;
    (engine, user_key)
}

#[tokio::test]
async fn sync_decrypts_ssh_key_private_public_and_fingerprint_and_keeps_unknown_fields_stored() {
    let server = MockServer::start().await;
    let (engine, user_key) =
        setup_synced_engine(&server, "ssh-interop@example.com", "pw-ssh-interop").await;

    let encrypted_public_key = enc(&user_key, "ssh-ed25519 BBBB");
    let sync_json = json!({
        "object": "sync",
        "folders": [],
        "collections": [],
        "ciphers": [{
            "object": "cipher",
            "id": "cipher-ssh-1",
            "type": 5,
            "name": enc(&user_key, "Deploy Key"),
            "notes": enc(&user_key, "PLAINTEXT_SSH_NOTE"),
            "favorite": false,
            "revisionDate": "2026-02-02T00:00:00Z",
            "sshKey": {
                "privateKey": enc(&user_key, "PLAINTEXT_SSH_PRIVATE_KEY_2"),
                "publicKey": encrypted_public_key.clone(),
                "keyFingerprint": enc(&user_key, "SHA256:abc"),
                "futureSshKeyProp": "ssh-kept"
            }
        }],
        "domains": null,
        "sends": [],
        "policies": []
    });
    Mock::given(method("GET"))
        .and(path("/api/sync"))
        .respond_with(ResponseTemplate::new(200).set_body_json(sync_json))
        .expect(1)
        .mount(&server)
        .await;
    engine.sync().await.unwrap();

    let item = engine.get_item("cipher-ssh-1").unwrap();
    assert_eq!(item.cipher_type, CipherType::SSH_KEY);
    assert_eq!(item.name, "Deploy Key");
    assert_eq!(
        item.notes.as_ref().map(SecretString::expose_secret),
        Some("PLAINTEXT_SSH_NOTE")
    );
    assert!(item.login.is_none());
    assert!(item.secure_note.is_none());
    assert!(item.card.is_none());
    assert!(item.identity.is_none());
    let ssh_key = item.ssh_key.as_ref().expect("ssh key should be modeled");
    assert_eq!(
        ssh_key
            .private_key
            .as_ref()
            .map(SecretString::expose_secret),
        Some("PLAINTEXT_SSH_PRIVATE_KEY_2")
    );
    assert_eq!(ssh_key.public_key.as_deref(), Some("ssh-ed25519 BBBB"));
    assert_eq!(ssh_key.key_fingerprint.as_deref(), Some("SHA256:abc"));

    let listed = engine.list_items().unwrap();
    assert!(listed.iter().any(|entry| entry.id == "cipher-ssh-1"));
    assert_eq!(engine.get_item("cipher-ssh-1").unwrap(), item);

    let stored = engine
        .storage()
        .get_cipher("cipher-ssh-1")
        .unwrap()
        .unwrap();
    assert_eq!(
        stored.ssh_key.as_ref().and_then(|s| s.public_key.clone()),
        Some(encrypted_public_key)
    );
    assert_eq!(
        stored
            .ssh_key
            .as_ref()
            .and_then(|s| s.extra.get("futureSshKeyProp").cloned()),
        Some(json!("ssh-kept"))
    );
    assert!(!stored.extra.contains_key("sshKey"));
}

#[tokio::test]
async fn update_item_carries_stored_ssh_key_forward_unchanged_when_item_ssh_key_is_none() {
    let server = MockServer::start().await;
    let (engine, user_key) =
        setup_synced_engine(&server, "ssh-update@example.com", "pw-ssh-update").await;

    let stored_ssh_key_json = json!({
        "privateKey": enc(&user_key, "PLAINTEXT_SSH_PRIVATE_KEY_3"),
        "publicKey": enc(&user_key, "ssh-ed25519 CCCC"),
        "keyFingerprint": enc(&user_key, "SHA256:def"),
        "futureSshKeyProp": "ssh-kept-on-update"
    });
    let sync_json = json!({
        "object": "sync",
        "folders": [],
        "collections": [],
        "ciphers": [{
            "object": "cipher",
            "id": "cipher-ssh-2",
            "type": 5,
            "name": enc(&user_key, "Deploy Key 2"),
            "favorite": false,
            "revisionDate": "2026-02-03T00:00:00Z",
            "sshKey": stored_ssh_key_json.clone()
        }],
        "domains": null,
        "sends": [],
        "policies": []
    });
    Mock::given(method("GET"))
        .and(path("/api/sync"))
        .respond_with(ResponseTemplate::new(200).set_body_json(sync_json))
        .expect(1)
        .mount(&server)
        .await;
    engine.sync().await.unwrap();

    let mut item = engine.get_item("cipher-ssh-2").unwrap();
    assert!(item.ssh_key.is_some());
    item.name = "Renamed Deploy Key".to_owned();
    item.ssh_key = None;

    Mock::given(method("PUT"))
        .and(path("/api/ciphers/cipher-ssh-2"))
        .respond_with(move |req: &wiremock::Request| {
            let body: Value = serde_json::from_slice(&req.body).unwrap();
            assert_eq!(body["sshKey"], stored_ssh_key_json);

            let mut resp = body;
            resp["id"] = json!("cipher-ssh-2");
            resp["object"] = json!("cipher");
            resp["revisionDate"] = json!("2026-02-04T00:00:00Z");
            ResponseTemplate::new(200).set_body_json(resp)
        })
        .expect(1)
        .mount(&server)
        .await;

    let updated = engine.update_item(&item, None).await.unwrap();
    assert_eq!(updated.name, "Renamed Deploy Key");
    let ssh_key = updated
        .ssh_key
        .as_ref()
        .expect("ssh key should survive update");
    assert_eq!(
        ssh_key
            .private_key
            .as_ref()
            .map(SecretString::expose_secret),
        Some("PLAINTEXT_SSH_PRIVATE_KEY_3")
    );
    assert_eq!(ssh_key.public_key.as_deref(), Some("ssh-ed25519 CCCC"));
    assert_eq!(ssh_key.key_fingerprint.as_deref(), Some("SHA256:def"));
}

#[tokio::test]
async fn create_folder_and_create_soft_delete_and_restore_item() {
    let server = MockServer::start().await;
    let (engine, user_key) = setup_synced_engine(&server, "crud1@example.com", "pw-123").await;

    Mock::given(method("POST"))
        .and(path("/api/folders"))
        .respond_with(|req: &wiremock::Request| {
            let body: Value = serde_json::from_slice(&req.body).unwrap();
            ResponseTemplate::new(200).set_body_json(json!({
                "object": "folder",
                "id": "folder-personal",
                "name": body["name"],
                "revisionDate": "2026-03-01T00:00:00Z"
            }))
        })
        .expect(1)
        .mount(&server)
        .await;

    let created_folder = engine.create_folder("Personal", None).await.unwrap();
    assert_eq!(created_folder.id, "folder-personal");
    assert_eq!(created_folder.name, "Personal");

    Mock::given(method("POST"))
        .and(path("/api/ciphers"))
        .respond_with(|req: &wiremock::Request| {
            let body: Value = serde_json::from_slice(&req.body).unwrap();
            ResponseTemplate::new(200).set_body_json(json!({
                "object": "cipher",
                "id": "cipher-created-1",
                "folderId": body["folderId"],
                "type": body["type"],
                "name": body["name"],
                "notes": body["notes"],
                "favorite": body["favorite"],
                "login": body["login"],
                "revisionDate": "2026-03-01T00:01:00Z"
            }))
        })
        .expect(1)
        .mount(&server)
        .await;

    let mut new_item = NewVaultItem::login(
        "New Site",
        VaultLogin {
            username: Some("crud-user".to_owned()),
            password: Some(SecretString::new("initial-secret")),
            uris: vec![VaultLoginUri {
                uri: Some("https://new.example.com".to_owned()),
                match_type: Some(0),
            }],
            ..VaultLogin::default()
        },
    );
    new_item.folder_id = Some("folder-personal".to_owned());
    let created_item = engine.create_item(&new_item, None).await.unwrap();
    assert_eq!(created_item.id, "cipher-created-1");
    assert_eq!(created_item.name, "New Site");

    server.reset().await;

    Mock::given(method("PUT"))
        .and(path("/api/ciphers/cipher-created-1/delete"))
        .respond_with(ResponseTemplate::new(200))
        .expect(1)
        .mount(&server)
        .await;

    engine
        .soft_delete_item("cipher-created-1", None)
        .await
        .unwrap();
    assert!(
        engine
            .list_items()
            .unwrap()
            .iter()
            .all(|i| i.id != "cipher-created-1")
    );
    let deleted = engine.list_deleted_items().unwrap();
    assert_eq!(deleted.len(), 1);
    assert_eq!(deleted[0].id, "cipher-created-1");
    assert!(deleted[0].deleted_date.is_some());

    Mock::given(method("PUT"))
        .and(path("/api/ciphers/cipher-created-1/restore"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "object": "cipher",
            "id": "cipher-created-1",
            "type": 1,
            "name": enc(&user_key, "New Site"),
            "favorite": false,
            "deletedDate": null,
            "revisionDate": "2026-03-01T00:05:00Z"
        })))
        .expect(1)
        .mount(&server)
        .await;

    let restored = engine.restore_item("cipher-created-1", None).await.unwrap();
    assert_eq!(restored.deleted_date, None);
    assert_eq!(engine.list_deleted_items().unwrap(), Vec::new());
}

#[tokio::test]
async fn update_item_preserves_unknown_fields_and_fido2_and_detects_revision_conflicts() {
    let server = MockServer::start().await;
    let (engine, _user_key) = setup_synced_engine(&server, "crud2@example.com", "pw-456").await;

    let mut existing = engine.get_item("cipher-login-1").unwrap();
    let stale_copy = existing.clone();
    existing.login.as_mut().unwrap().password = Some(SecretString::new("ROTATED_PASSWORD"));
    existing.notes = Some(SecretString::new("UPDATED_NOTES"));

    Mock::given(method("PUT"))
        .and(path("/api/ciphers/cipher-login-1"))
        .respond_with(|req: &wiremock::Request| {
            let body: Value = serde_json::from_slice(&req.body).unwrap();
            assert_eq!(body["encryptedFor"], json!("user-42"));
            assert_eq!(body["lastKnownRevisionDate"], json!("2026-02-01T12:00:00Z"));
            assert_eq!(body["futureCipherProp"], json!("cipher-kept"));
            assert_eq!(
                body["login"]["futureLoginProp"],
                json!({ "autofill": "strict" })
            );
            assert_eq!(body["login"]["uris"][0]["futureUriProp"], json!("uri-kept"));
            assert_eq!(
                body["login"]["fido2Credentials"][0]["futurePasskeyMeta"],
                json!({ "transports": ["internal"] })
            );
            assert_eq!(body["fields"][0]["futureFieldProp"], json!("field-kept"));
            assert_eq!(
                body["passwordHistory"][0]["futureHistoryMeta"],
                json!("manual-rotate")
            );
            assert!(body["sshKey"]["publicKey"].is_string());

            let mut resp = body;
            resp["id"] = json!("cipher-login-1");
            resp["object"] = json!("cipher");
            resp["revisionDate"] = json!("2026-03-01T00:02:00Z");
            ResponseTemplate::new(200).set_body_json(resp)
        })
        .expect(1)
        .mount(&server)
        .await;

    let updated = engine.update_item(&existing, None).await.unwrap();
    assert_eq!(
        updated.revision_date.as_deref(),
        Some("2026-03-01T00:02:00Z")
    );
    assert_eq!(
        updated
            .login
            .as_ref()
            .unwrap()
            .password
            .as_ref()
            .map(SecretString::expose_secret),
        Some("ROTATED_PASSWORD")
    );
    assert_eq!(updated.password_history.len(), 2);
    assert_eq!(
        updated.password_history[1]
            .password
            .as_ref()
            .map(SecretString::expose_secret),
        Some("PLAINTEXT_PRIMARY_PASSWORD")
    );

    let cached_wire = engine
        .storage()
        .get_cipher("cipher-login-1")
        .unwrap()
        .unwrap();
    assert_eq!(
        cached_wire.extra.get("futureCipherProp"),
        Some(&json!("cipher-kept"))
    );
    assert_eq!(
        cached_wire
            .login
            .as_ref()
            .unwrap()
            .fido2_credentials
            .as_ref()
            .unwrap()
            .len(),
        1
    );

    let local_conflict = engine.update_item(&stale_copy, None).await.unwrap_err();
    assert!(matches!(local_conflict, CoreError::Conflict(_)));

    server.reset().await;

    Mock::given(method("PUT"))
        .and(path("/api/ciphers/cipher-login-1"))
        .respond_with(ResponseTemplate::new(400).set_body_json(json!({
            "Message": "The cipher you are updating is out of date. Please save your work, sync your vault, and try again."
        })))
        .expect(1)
        .mount(&server)
        .await;

    let server_conflict = engine.update_item(&updated, None).await.unwrap_err();
    assert!(matches!(server_conflict, CoreError::Conflict(_)));
}

#[test]
fn decrypt_cipher_supports_per_cipher_wrapped_key() {
    let user_key = UserKey::generate().unwrap();
    let per_cipher_key = crate::crypto::SymmetricKey::generate().unwrap();
    let wrapped_cipher_key =
        EncString::encrypt(per_cipher_key.as_bytes(), user_key.as_symmetric_key())
            .unwrap()
            .to_string();

    let cipher = crate::model::Cipher {
        object: Some("cipher".to_owned()),
        id: "per-key-1".to_owned(),
        organization_id: None,
        folder_id: None,
        cipher_type: CipherType::LOGIN,
        name: enc_sym(&per_cipher_key, "Per-Key Item"),
        notes: Some(enc_sym(&per_cipher_key, "per-key-notes")),
        favorite: false,
        reprompt: None,
        fields: Some(vec![Field {
            name: Some(enc_sym(&per_cipher_key, "pin")),
            value: Some(enc_sym(&per_cipher_key, "1234")),
            field_type: 1,
            linked_id: None,
            extra: std::collections::BTreeMap::new(),
        }]),
        login: Some(Login {
            username: Some(enc_sym(&per_cipher_key, "per-key-user")),
            password: Some(enc_sym(&per_cipher_key, "per-key-pass")),
            totp: None,
            uri: None,
            uris: Some(vec![LoginUri {
                uri: Some(enc_sym(&per_cipher_key, "https://perkey.example")),
                match_type: Some(0),
                uri_checksum: None,
                extra: std::collections::BTreeMap::new(),
            }]),
            password_revision_date: None,
            fido2_credentials: Some(vec![Fido2Credential {
                credential_id: Some(enc_sym(&per_cipher_key, "per-key-cred")),
                ..Fido2Credential::default()
            }]),
            extra: std::collections::BTreeMap::new(),
        }),
        secure_note: None,
        card: None,
        identity: None,
        ssh_key: None,
        key: Some(wrapped_cipher_key),
        attachments: None,
        collection_ids: None,
        organization_use_totp: None,
        edit: None,
        view_password: None,
        revision_date: Some("2026-01-01T00:00:00Z".to_owned()),
        creation_date: None,
        deleted_date: None,
        password_history: Some(vec![PasswordHistory {
            password: Some(enc_sym(&per_cipher_key, "old-per-key-pass")),
            last_used_date: Some("2025-12-01T00:00:00Z".to_owned()),
            extra: std::collections::BTreeMap::new(),
        }]),
        extra: std::collections::BTreeMap::new(),
    };

    let decrypted = super::codec::decrypt_cipher(&cipher, &user_key).unwrap();
    assert_eq!(decrypted.name, "Per-Key Item");
    assert_eq!(
        decrypted.login.as_ref().unwrap().username.as_deref(),
        Some("per-key-user")
    );
    assert_eq!(
        decrypted
            .login
            .as_ref()
            .unwrap()
            .password
            .as_ref()
            .map(SecretString::expose_secret),
        Some("per-key-pass")
    );
    assert_eq!(
        decrypted.login.as_ref().unwrap().fido2_credentials[0]
            .credential_id
            .as_deref(),
        Some("per-key-cred")
    );
    assert_eq!(
        decrypted.password_history[0]
            .password
            .as_ref()
            .map(SecretString::expose_secret),
        Some("old-per-key-pass")
    );
}

#[tokio::test]
async fn sign_in_falls_back_to_sync_profile_key_and_supports_sync_while_locked() {
    let server = MockServer::start().await;
    let email = "fallback@example.com";
    let password = "fallback-password-123";
    let kdf = KdfConfig::Pbkdf2 { iterations: 5000 };
    let (_pw_hash, wrapped_user_key, user_key) = setup_user_crypto(email, password, kdf);

    let storage = VaultStorage::open_in_memory().unwrap();
    let engine = VaultEngine::new(storage, test_client(&server)).unwrap();

    Mock::given(method("POST"))
        .and(path("/identity/accounts/prelogin"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "kdf": 0,
            "kdfIterations": 5000
        })))
        .expect(1)
        .mount(&server)
        .await;

    Mock::given(method("POST"))
        .and(path("/identity/connect/token"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "access_token": "jwt-fallback",
            "token_type": "Bearer",
            "expires_in": 3600
        })))
        .expect(1)
        .mount(&server)
        .await;

    let initial_sync = sample_server_sync_json(email, &wrapped_user_key, &user_key);
    Mock::given(method("GET"))
        .and(path("/api/sync"))
        .respond_with(ResponseTemplate::new(200).set_body_json(initial_sync))
        .expect(1)
        .mount(&server)
        .await;

    let outcome = engine
        .sign_in(email, &SecretString::new(password), &test_device(), None)
        .await
        .unwrap();
    assert_eq!(outcome, SignInOutcome::Unlocked);
    assert_eq!(engine.profile().unwrap().unwrap().email, email);
    assert!(engine.last_sync_at_ms().unwrap().is_some());

    let exported = engine.export_user_key_for_keystore().unwrap();
    engine.lock().unwrap();
    server.reset().await;

    let mut locked_sync = sample_server_sync_json(email, &wrapped_user_key, &user_key);
    locked_sync["ciphers"].as_array_mut().unwrap().push(json!({
        "object": "cipher",
        "id": "cipher-while-locked",
        "type": 2,
        "name": enc(&user_key, "Synced While Locked"),
        "notes": enc(&user_key, "locked-sync-note"),
        "secureNote": { "type": 0 }
    }));

    Mock::given(method("GET"))
        .and(path("/api/sync"))
        .respond_with(ResponseTemplate::new(200).set_body_json(locked_sync))
        .expect(1)
        .mount(&server)
        .await;

    let sync_summary = engine.sync().await.unwrap();
    assert_eq!(sync_summary.ciphers, 4);
    assert_eq!(engine.status(), VaultStatus::Locked);

    engine.unlock_with_user_key(exported).unwrap();
    let added = engine.get_item("cipher-while-locked").unwrap();
    assert_eq!(added.name, "Synced While Locked");
    assert_eq!(
        added.notes.as_ref().map(SecretString::expose_secret),
        Some("locked-sync-note")
    );
}

#[tokio::test]
async fn create_card_identity_note_and_empty_restore_roundtrip() {
    let server = MockServer::start().await;
    let (engine, _user_key) = setup_synced_engine(&server, "types@example.com", "pw-789").await;

    Mock::given(method("POST"))
        .and(path("/api/ciphers"))
        .respond_with(|req: &wiremock::Request| {
            let mut body: Value = serde_json::from_slice(&req.body).unwrap();
            let id = match body["type"].as_u64() {
                Some(2) => "note-new",
                Some(3) => "card-new",
                _ => "id-new",
            };
            body["id"] = json!(id);
            body["object"] = json!("cipher");
            body["revisionDate"] = json!("2026-04-01T00:00:00Z");
            ResponseTemplate::new(200).set_body_json(body)
        })
        .expect(3)
        .mount(&server)
        .await;

    let mut note = NewVaultItem::secure_note("Recovery Keys", Some(SecretString::new("note-body")));
    note.fields = vec![
        VaultField::hidden("Master PIN", SecretString::new("9876")),
        VaultField::boolean("Verified", "true"),
        VaultField::linked("LinkedField", 100, Some("val".to_owned())),
    ];
    let created_note = engine.create_item(&note, None).await.unwrap();
    assert_eq!(created_note.id, "note-new");
    assert!(created_note.fields[0].is_hidden());
    assert!(!created_note.fields[1].is_hidden());

    let card = NewVaultItem::card(
        "Travel Card",
        VaultCard {
            cardholder_name: Some("Alice".to_owned()),
            brand: Some("Mastercard".to_owned()),
            number: Some(SecretString::new("5500111122223333")),
            exp_month: Some("08".to_owned()),
            exp_year: Some("2029".to_owned()),
            code: Some(SecretString::new("321")),
        },
    );
    let created_card = engine.create_item(&card, None).await.unwrap();
    assert_eq!(
        created_card
            .card
            .as_ref()
            .unwrap()
            .number
            .as_ref()
            .map(SecretString::expose_secret),
        Some("5500111122223333")
    );

    let identity = NewVaultItem::identity(
        "Passport",
        VaultIdentity {
            first_name: Some("Alice".to_owned()),
            ssn: Some(SecretString::new("123-45-6789")),
            passport_number: Some(SecretString::new("P998877")),
            license_number: Some(SecretString::new("DL1122")),
            ..VaultIdentity::default()
        },
    );
    let created_id = engine.create_item(&identity, None).await.unwrap();
    assert_eq!(
        created_id
            .identity
            .as_ref()
            .unwrap()
            .passport_number
            .as_ref()
            .map(SecretString::expose_secret),
        Some("P998877")
    );

    Mock::given(method("PUT"))
        .and(path("/api/ciphers/note-new/delete"))
        .respond_with(ResponseTemplate::new(200))
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("PUT"))
        .and(path("/api/ciphers/note-new/restore"))
        .respond_with(ResponseTemplate::new(200))
        .expect(1)
        .mount(&server)
        .await;

    engine.soft_delete_item("note-new", None).await.unwrap();
    let restored = engine.restore_item("note-new", None).await.unwrap();
    assert_eq!(restored.deleted_date, None);
}

const SSH_TEST_PRIVATE_KEY: &str = "-----BEGIN OPENSSH PRIVATE KEY-----\nrc-core-create-ssh-test-private\n-----END OPENSSH PRIVATE KEY-----\n";
const SSH_TEST_PUBLIC_KEY: &str =
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIRcCoreCreateSshTest rc-test";
const SSH_TEST_FINGERPRINT: &str = "SHA256:rcCoreCreateSshTestFingerprint";

fn sample_ssh_key() -> VaultSshKey {
    VaultSshKey {
        private_key: Some(SecretString::new(SSH_TEST_PRIVATE_KEY)),
        public_key: Some(SSH_TEST_PUBLIC_KEY.to_owned()),
        key_fingerprint: Some(SSH_TEST_FINGERPRINT.to_owned()),
    }
}

fn decrypt_sent(key: &UserKey, value: &Value) -> String {
    let parsed = EncString::parse(value.as_str().unwrap()).unwrap();
    let plain = parsed.decrypt(key.as_symmetric_key()).unwrap();
    String::from_utf8(plain.expose_secret().to_vec()).unwrap()
}

#[tokio::test]
async fn created_api_credential_reads_back_with_marker_and_expiry() {
    let server = MockServer::start().await;
    let (engine, _user_key) = setup_synced_engine(&server, "api@example.com", "pw-api").await;

    Mock::given(method("POST"))
        .and(path("/api/ciphers"))
        .respond_with(|req: &wiremock::Request| {
            let mut body: Value = serde_json::from_slice(&req.body).unwrap();
            body["id"] = json!("api-new");
            body["object"] = json!("cipher");
            body["revisionDate"] = json!("2026-04-01T00:00:00Z");
            ResponseTemplate::new(200).set_body_json(body)
        })
        .expect(1)
        .mount(&server)
        .await;

    let item = NewVaultItem::api_credential(
        "Cloudflare",
        VaultLogin {
            username: Some("ops@example.com".to_owned()),
            password: Some(SecretString::new("rc-core-api-credential-token")),
            ..VaultLogin::default()
        },
        CredentialDate::new(2031, 4, 1),
        vec![VaultField::text("Account ID", "abc123")],
    );
    let created = engine.create_item(&item, None).await.unwrap();

    assert!(created.is_api_credential());
    assert_eq!(
        created.api_credential_expiry(),
        CredentialDate::new(2031, 4, 1)
    );
    assert_eq!(created.fields, item.fields);
}

#[tokio::test]
async fn create_ssh_key_item_encrypts_all_three_parts_with_the_item_key() {
    let server = MockServer::start().await;
    let (engine, user_key) = setup_synced_engine(&server, "ssh@example.com", "pw-ssh").await;

    Mock::given(method("POST"))
        .and(path("/api/ciphers"))
        .respond_with(|req: &wiremock::Request| {
            let mut body: Value = serde_json::from_slice(&req.body).unwrap();
            body["id"] = json!("ssh-new");
            body["object"] = json!("cipher");
            body["revisionDate"] = json!("2026-04-01T00:00:00Z");
            ResponseTemplate::new(200).set_body_json(body)
        })
        .expect(1)
        .mount(&server)
        .await;

    let item = NewVaultItem::ssh_key("Deploy key", sample_ssh_key());
    let debug = format!("{item:?}");
    assert!(!debug.contains("rc-core-create-ssh-test-private"));
    assert!(!debug.contains("OPENSSH PRIVATE KEY"));

    let created = engine.create_item(&item, None).await.unwrap();
    assert_eq!(created.cipher_type, CipherType::SSH_KEY);
    assert_eq!(created.ssh_key, Some(sample_ssh_key()));

    let requests = server.received_requests().await.unwrap();
    let sent = requests
        .iter()
        .find(|r| r.method.as_str() == "POST" && r.url.path() == "/api/ciphers")
        .unwrap();
    let body: Value = serde_json::from_slice(&sent.body).unwrap();
    assert_eq!(body["type"], json!(5));
    let ssh = &body["sshKey"];
    assert!(!ssh.to_string().contains("rc-core-create-ssh-test-private"));
    assert_eq!(
        decrypt_sent(&user_key, &ssh["privateKey"]),
        SSH_TEST_PRIVATE_KEY
    );
    assert_eq!(
        decrypt_sent(&user_key, &ssh["publicKey"]),
        SSH_TEST_PUBLIC_KEY
    );
    assert_eq!(
        decrypt_sent(&user_key, &ssh["keyFingerprint"]),
        SSH_TEST_FINGERPRINT
    );
}

#[tokio::test]
async fn create_ssh_key_item_without_private_key_sends_no_request() {
    let server = MockServer::start().await;
    let (engine, _user_key) =
        setup_synced_engine(&server, "ssh-refuse@example.com", "pw-ssh").await;

    Mock::given(method("POST"))
        .and(path("/api/ciphers"))
        .respond_with(ResponseTemplate::new(200))
        .expect(0)
        .mount(&server)
        .await;

    let mut missing_part = NewVaultItem::ssh_key("No part", sample_ssh_key());
    missing_part.ssh_key = None;
    let mut empty_key = NewVaultItem::ssh_key("Empty key", sample_ssh_key());
    if let Some(ssh) = empty_key.ssh_key.as_mut() {
        ssh.private_key = Some(SecretString::new(""));
    }
    let mut absent_key = NewVaultItem::ssh_key("Absent key", sample_ssh_key());
    if let Some(ssh) = absent_key.ssh_key.as_mut() {
        ssh.private_key = None;
    }

    let before = request_count(&server).await;
    for item in [missing_part, empty_key, absent_key] {
        let err = engine.create_item(&item, None).await.unwrap_err();
        let CoreError::InvalidInput(message) = err else {
            panic!("expected InvalidInput, got {err:?}");
        };
        assert!(!message.contains("OPENSSH"));
        assert!(!message.contains("rc-core-create-ssh-test-private"));
    }
    assert_eq!(request_count(&server).await, before);
}

#[tokio::test]
async fn delete_item_refreshes_expired_token_and_removes_cached_cipher() {
    let server = MockServer::start().await;
    let (engine, _user_key) = setup_synced_engine(&server, "del@example.com", "pw-del").await;

    Mock::given(method("DELETE"))
        .and(path("/api/ciphers/cipher-login-1"))
        .and(header("authorization", "Bearer token-access-1"))
        .respond_with(ResponseTemplate::new(401).set_body_json(json!({
            "Message": "Unauthorized"
        })))
        .expect(1)
        .mount(&server)
        .await;

    Mock::given(method("POST"))
        .and(path("/identity/connect/token"))
        .and(body_string_contains("grant_type=refresh_token"))
        .and(body_string_contains("refresh_token=token-refresh-1"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "access_token": "token-access-2",
            "token_type": "Bearer",
            "expires_in": 3600,
            "refresh_token": "token-refresh-2"
        })))
        .expect(1)
        .mount(&server)
        .await;

    Mock::given(method("DELETE"))
        .and(path("/api/ciphers/cipher-login-1"))
        .and(header("authorization", "Bearer token-access-2"))
        .respond_with(ResponseTemplate::new(200))
        .expect(1)
        .mount(&server)
        .await;

    engine.delete_item("cipher-login-1", None).await.unwrap();
    assert!(matches!(
        engine.get_item("cipher-login-1"),
        Err(CoreError::NotFound(_))
    ));
    assert!(matches!(
        engine.delete_item("cipher-login-1", None).await,
        Err(CoreError::NotFound(_))
    ));
    assert!(
        engine
            .list_all_items()
            .unwrap()
            .iter()
            .all(|item| item.id != "cipher-login-1")
    );
}

#[tokio::test]
async fn export_and_attach_session_tokens_for_keystore() {
    let dir = TempVaultDir::new("session-export");
    let storage = VaultStorage::open(dir.db_path()).unwrap();
    let client =
        VaultwardenClient::new(ServerUrl::parse("https://vault.example").unwrap()).unwrap();
    let offline = VaultEngine::new(storage, client).unwrap();
    assert!(matches!(
        offline.export_session_for_keystore(),
        Err(CoreError::SignedOut)
    ));

    let server = MockServer::start().await;
    let (engine, _user_key) = setup_synced_engine(&server, "sess@example.com", "pw-sess").await;
    let exported = engine.export_session_for_keystore().unwrap().unwrap();
    assert_eq!(exported.access_token.expose_secret(), "token-access-1");
    assert_eq!(
        exported
            .refresh_token
            .as_ref()
            .map(SecretString::expose_secret),
        Some("token-refresh-1")
    );
    let debug = format!("{exported:?}");
    assert!(!debug.contains("token-access-1"));
    assert!(!debug.contains("token-refresh-1"));

    engine.lock().unwrap();
    assert!(engine.export_session_for_keystore().unwrap().is_some());

    engine.sign_out().unwrap();
    assert!(matches!(
        engine.export_session_for_keystore(),
        Err(CoreError::SignedOut)
    ));
}

async fn mount_passkey_create_and_update_mocks(server: &MockServer) {
    Mock::given(method("POST"))
        .and(path("/api/ciphers"))
        .and(header("authorization", "Bearer token-access-1"))
        .respond_with(|req: &wiremock::Request| {
            let mut body: Value = serde_json::from_slice(&req.body).unwrap();
            body["object"] = json!("cipher");
            body["id"] = json!("cipher-passkey-1");
            body["revisionDate"] = json!("2026-05-01T00:00:00Z");
            body["creationDate"] = json!("2026-05-01T00:00:00Z");
            ResponseTemplate::new(200).set_body_json(body)
        })
        .expect(1)
        .mount(server)
        .await;

    Mock::given(method("PUT"))
        .and(path("/api/ciphers/cipher-passkey-1"))
        .and(header("authorization", "Bearer token-access-1"))
        .respond_with(|req: &wiremock::Request| {
            let mut body: Value = serde_json::from_slice(&req.body).unwrap();
            body["object"] = json!("cipher");
            body["id"] = json!("cipher-passkey-1");
            body["revisionDate"] = json!("2026-05-01T00:01:00Z");
            ResponseTemplate::new(200).set_body_json(body)
        })
        .expect(2)
        .mount(server)
        .await;
}

fn example_passkey_request(challenge: &[u8], origin: &str) -> crate::passkey::CreatePasskeyRequest {
    crate::passkey::CreatePasskeyRequest {
        rp_id: "example.com".to_owned(),
        rp_name: Some("Example".to_owned()),
        user_handle: crate::secret::SecretBytes::new(b"uid-42".to_vec()),
        user_name: "pk@example.com".to_owned(),
        user_display_name: Some("PK User".to_owned()),
        client_data: crate::passkey::ClientDataInput::BuildFromChallenge {
            challenge: challenge.to_vec(),
            origin: Some(origin.to_owned()),
            cross_origin: false,
        },
        pub_key_cred_params: vec![-7],
        discoverable: true,
        user_verified: true,
        creation_date: None,
    }
}

#[tokio::test]
async fn vault_engine_passkey_create_list_and_counter_persistence() {
    use crate::passkey::cose::verify_cose_signature;
    use crate::passkey::{
        AssertPasskeyRequest, ClientDataInput, VaultAssertPasskeySpec, VaultCreatePasskeySpec,
    };
    use sha2::{Digest, Sha256};

    let server = MockServer::start().await;
    let (engine, user_key) = setup_synced_engine(&server, "pk@example.com", "pw-passkey").await;
    mount_passkey_create_and_update_mocks(&server).await;

    let created = engine
        .create_passkey(
            &VaultCreatePasskeySpec {
                request: example_passkey_request(b"reg-challenge-1", "https://login.example.com"),
                target_item_id: None,
                item_name: Some("Example Passkey".to_owned()),
                exclude_credential_ids: Vec::new(),
            },
            None,
        )
        .await
        .unwrap();

    assert_eq!(created.item.id, "cipher-passkey-1");
    assert_eq!(created.item.name, "Example Passkey");
    assert!(created.response.credential.creation_date.is_some());

    let excluded = engine
        .create_passkey(
            &VaultCreatePasskeySpec {
                request: example_passkey_request(b"reg-challenge-2", "https://example.com"),
                target_item_id: Some("cipher-passkey-1".to_owned()),
                item_name: None,
                exclude_credential_ids: vec![created.response.credential_id_raw.clone()],
            },
            None,
        )
        .await;
    assert!(matches!(excluded, Err(CoreError::Conflict(_))));

    let listed = engine.list_passkeys_for_rp("example.com", &[]).unwrap();
    assert_eq!(
        engine
            .list_passkeys_for_rp("app.example.com", &[])
            .unwrap()
            .len(),
        0
    );
    assert!(listed.iter().any(|entry| {
        entry.item_id == "cipher-passkey-1"
            && entry.credential_id_raw == created.response.credential_id_raw
    }));

    let mut stored_item = engine.get_item("cipher-passkey-1").unwrap();
    stored_item.login.as_mut().unwrap().fido2_credentials[0].counter = Some("4".to_owned());
    let _ = engine.update_item(&stored_item, None).await.unwrap();

    let asserted = engine
        .assert_passkey(
            &VaultAssertPasskeySpec {
                item_id: Some("cipher-passkey-1".to_owned()),
                credential_id: Some(created.response.credential_id_raw.clone()),
                request: AssertPasskeyRequest {
                    rp_id: "example.com".to_owned(),
                    client_data: ClientDataInput::BuildFromChallenge {
                        challenge: b"auth-challenge-1".to_vec(),
                        origin: Some("https://app.example.com".to_owned()),
                        cross_origin: false,
                    },
                    user_verified: true,
                },
            },
            None,
        )
        .await
        .unwrap();

    assert!(asserted.response.counter_updated);
    assert_eq!(asserted.response.credential.counter.as_deref(), Some("5"));

    let mut signed = asserted.response.authenticator_data.clone();
    signed.extend_from_slice(&Sha256::digest(&asserted.response.client_data_json));
    verify_cose_signature(
        &created.response.public_key_cose,
        &signed,
        &asserted.response.signature,
    )
    .unwrap();

    let cached_cipher = engine
        .storage()
        .get_cipher("cipher-passkey-1")
        .unwrap()
        .unwrap();
    let decrypted = crate::vault::codec::decrypt_cipher(&cached_cipher, &user_key).unwrap();
    assert_eq!(
        decrypted.login.as_ref().unwrap().fido2_credentials[0]
            .counter
            .as_deref(),
        Some("5")
    );
}

#[tokio::test]
async fn vault_engine_passkey_attach_and_exclude_credentials_work() {
    use crate::passkey::{ClientDataInput, CreatePasskeyRequest, VaultCreatePasskeySpec};

    let server = MockServer::start().await;
    let (engine, _user_key) = setup_synced_engine(&server, "pk2@example.com", "pw-passkey2").await;

    let existing_cred_raw = crate::passkey::parse_credential_id(
        engine
            .get_item("cipher-login-1")
            .unwrap()
            .login
            .as_ref()
            .unwrap()
            .fido2_credentials[0]
            .credential_id
            .as_deref()
            .unwrap(),
    )
    .unwrap();

    let conflict = engine
        .create_passkey(
            &VaultCreatePasskeySpec {
                request: CreatePasskeyRequest {
                    rp_id: "example.com".to_owned(),
                    rp_name: None,
                    user_handle: SecretBytes::new(b"uid-42".to_vec()),
                    user_name: "pk2@example.com".to_owned(),
                    user_display_name: None,
                    client_data: ClientDataInput::BuildFromChallenge {
                        challenge: b"reg-challenge-2".to_vec(),
                        origin: Some("https://example.com".to_owned()),
                        cross_origin: false,
                    },
                    pub_key_cred_params: vec![-7],
                    discoverable: true,
                    user_verified: true,
                    creation_date: None,
                },
                target_item_id: None,
                item_name: None,
                exclude_credential_ids: vec![existing_cred_raw],
            },
            None,
        )
        .await;
    assert!(matches!(conflict, Err(CoreError::Conflict(_))));

    Mock::given(method("PUT"))
        .and(path("/api/ciphers/cipher-login-1"))
        .and(header("authorization", "Bearer token-access-1"))
        .respond_with(|req: &wiremock::Request| {
            let mut body: Value = serde_json::from_slice(&req.body).unwrap();
            body["object"] = json!("cipher");
            body["id"] = json!("cipher-login-1");
            body["revisionDate"] = json!("2026-05-01T00:02:00Z");
            ResponseTemplate::new(200).set_body_json(body)
        })
        .expect(1)
        .mount(&server)
        .await;

    let attached = engine
        .create_passkey(
            &VaultCreatePasskeySpec {
                request: CreatePasskeyRequest {
                    rp_id: "example.com".to_owned(),
                    rp_name: Some("Example".to_owned()),
                    user_handle: SecretBytes::new(b"uid-43".to_vec()),
                    user_name: "alice@example.com".to_owned(),
                    user_display_name: None,
                    client_data: ClientDataInput::BuildFromChallenge {
                        challenge: b"reg-challenge-attach".to_vec(),
                        origin: Some("https://example.com".to_owned()),
                        cross_origin: false,
                    },
                    pub_key_cred_params: vec![-8],
                    discoverable: true,
                    user_verified: true,
                    creation_date: None,
                },
                target_item_id: Some("cipher-login-1".to_owned()),
                item_name: None,
                exclude_credential_ids: Vec::new(),
            },
            None,
        )
        .await
        .unwrap();
    assert_eq!(attached.item.id, "cipher-login-1");
    assert_eq!(
        attached
            .item
            .login
            .as_ref()
            .unwrap()
            .fido2_credentials
            .len(),
        2
    );
    assert_eq!(
        attached.response.credential.key_algorithm.as_deref(),
        Some("EdDSA")
    );
}

struct LoginFixture {
    email: String,
    password: String,
    wrapped_user_key: String,
    user_key: UserKey,
}

fn login_fixture(email: &str, password: &str) -> LoginFixture {
    let kdf = KdfConfig::Pbkdf2 { iterations: 5000 };
    let (_pw_hash, wrapped_user_key, user_key) = setup_user_crypto(email, password, kdf);
    LoginFixture {
        email: email.to_owned(),
        password: password.to_owned(),
        wrapped_user_key,
        user_key,
    }
}

async fn mount_prelogin(server: &MockServer) {
    Mock::given(method("POST"))
        .and(path("/identity/accounts/prelogin"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "kdf": 0,
            "kdfIterations": 5000
        })))
        .mount(server)
        .await;
}

async fn mount_login(server: &MockServer, wrapped_user_key: &str, token: &str) {
    server.reset().await;
    mount_prelogin(server).await;
    Mock::given(method("POST"))
        .and(path("/identity/connect/token"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "access_token": token,
            "token_type": "Bearer",
            "expires_in": 3600,
            "refresh_token": "ref-switch",
            "Key": wrapped_user_key,
        })))
        .mount(server)
        .await;
}

async fn mount_sync(server: &MockServer, body: Value) {
    Mock::given(method("GET"))
        .and(path("/api/sync"))
        .respond_with(ResponseTemplate::new(200).set_body_json(body))
        .mount(server)
        .await;
}

fn cached_cipher_ids(engine: &VaultEngine) -> Vec<String> {
    let mut ids: Vec<String> = engine
        .storage()
        .list_ciphers()
        .unwrap()
        .into_iter()
        .map(|c| c.id)
        .collect();
    ids.sort();
    ids
}

fn cached_account_email(engine: &VaultEngine) -> String {
    engine.storage().load_account().unwrap().unwrap().email
}

#[tokio::test]
async fn website_icons_require_the_unlocked_account_client_and_storage_to_agree() {
    let server = MockServer::start().await;
    let email = "icons@example.com";
    let (engine, key) = setup_synced_engine(&server, email, "pw-icons").await;
    let url = engine.client().base_url();
    let other = offline_client();
    let matches = |client: &ServerUrl, email: &str, id: &str| {
        engine
            .matches_website_icon_account(client, email, id)
            .unwrap()
    };
    assert!(matches(url, email, "user-42"));
    assert!(!matches(other.base_url(), email, "user-42"));
    assert!(!matches(url, "other@example.com", "user-42"));
    assert!(!matches(url, email, "other-id"));

    let mut stored = engine.storage().load_account().unwrap().unwrap();
    let reopened_storage = VaultStorage::open_in_memory().unwrap();
    reopened_storage.save_account(&stored).unwrap();
    let reopened = VaultEngine::new(reopened_storage, other).unwrap();
    reopened
        .unlock_with_user_key(key.to_secret_bytes())
        .unwrap();
    assert!(
        !reopened
            .matches_website_icon_account(reopened.client().base_url(), email, "user-42")
            .unwrap()
    );
    assert!(
        !reopened
            .matches_website_icon_account(url, email, "user-42")
            .unwrap()
    );

    engine.lock().unwrap();
    assert!(!matches(url, email, "user-42"));
    engine.unlock_with_user_key(key.to_secret_bytes()).unwrap();
    assert!(matches(url, email, "user-42"));
    stored.user_id = Some("other-id".to_owned());
    engine.storage().save_account(&stored).unwrap();
    assert!(!matches(url, email, "user-42"));
    stored.user_id = Some("user-42".to_owned());
    stored.server_url = None;
    engine.storage().save_account(&stored).unwrap();
    assert!(!matches(url, email, "user-42"));
    let legacy = VaultStorage::open_in_memory().unwrap();
    legacy.save_account(&stored).unwrap();
    let legacy = VaultEngine::new(legacy, test_client(&server)).unwrap();
    legacy.unlock_with_user_key(key.to_secret_bytes()).unwrap();
    assert!(
        !legacy
            .matches_website_icon_account(url, email, "user-42")
            .unwrap()
    );
    engine.sign_out().unwrap();
    assert!(!matches(url, email, "user-42"));
    assert_eq!(server.received_requests().await.unwrap().len(), 0);
}

#[tokio::test]
async fn signing_in_a_different_account_clears_the_previous_cache_with_the_new_account() {
    let server = MockServer::start().await;
    let (engine, _alice_key) =
        setup_synced_engine(&server, "alice-sw@example.com", "pw-alice").await;
    assert_eq!(cached_cipher_ids(&engine).len(), 3);
    assert!(engine.storage().load_profile().unwrap().is_some());

    let bob = login_fixture("bob-sw@example.com", "pw-bob");
    mount_login(&server, &bob.wrapped_user_key, "token-bob").await;
    engine
        .sign_in(
            &bob.email,
            &SecretString::new(bob.password.clone()),
            &test_device(),
            None,
        )
        .await
        .unwrap();

    assert_eq!(cached_account_email(&engine), "bob-sw@example.com");
    assert_eq!(cached_cipher_ids(&engine), Vec::<String>::new());
    assert_eq!(engine.storage().list_folders().unwrap().len(), 0);
    assert!(engine.storage().load_profile().unwrap().is_none());
    assert!(engine.storage().last_sync_at_ms().unwrap().is_none());
    assert_eq!(engine.list_items().unwrap().len(), 0);
    drop(bob.user_key);
}

#[tokio::test]
async fn signing_in_the_same_account_again_keeps_the_cache() {
    let server = MockServer::start().await;
    let (engine, _key) = setup_synced_engine(&server, "same-sw@example.com", "pw-same").await;
    let before = cached_cipher_ids(&engine);
    assert_eq!(before.len(), 3);

    let stored_key = engine
        .storage()
        .load_account()
        .unwrap()
        .unwrap()
        .encrypted_user_key;
    mount_login(&server, &stored_key, "token-again").await;
    engine
        .sign_in(
            "Same-SW@Example.com",
            &SecretString::new("pw-same"),
            &test_device(),
            None,
        )
        .await
        .unwrap();
    assert_eq!(cached_cipher_ids(&engine), before);
}

#[tokio::test]
async fn failed_login_for_another_account_leaves_the_existing_cache_untouched() {
    let server = MockServer::start().await;
    let (engine, _key) = setup_synced_engine(&server, "alice-f@example.com", "pw-alice").await;
    let before = cached_cipher_ids(&engine);

    server.reset().await;
    mount_prelogin(&server).await;
    Mock::given(method("POST"))
        .and(path("/identity/connect/token"))
        .respond_with(ResponseTemplate::new(400).set_body_json(json!({
            "error": "invalid_grant",
            "error_description": "invalid_username_or_password"
        })))
        .mount(&server)
        .await;
    let rejected = engine
        .sign_in(
            "bob-f@example.com",
            &SecretString::new("wrong"),
            &test_device(),
            None,
        )
        .await;
    assert!(rejected.is_err());
    assert_eq!(cached_cipher_ids(&engine), before);
    assert_eq!(cached_account_email(&engine), "alice-f@example.com");

    let other = login_fixture("bob-f@example.com", "other-password");
    mount_login(&server, &other.wrapped_user_key, "token-bob").await;
    let wrong_password = engine
        .sign_in(
            "bob-f@example.com",
            &SecretString::new("pw-bob"),
            &test_device(),
            None,
        )
        .await;
    assert!(matches!(wrong_password, Err(CoreError::Auth(_))));
    assert_eq!(cached_cipher_ids(&engine), before);
    assert_eq!(cached_account_email(&engine), "alice-f@example.com");
    drop(other.user_key);
}

#[tokio::test]
async fn account_switch_rolls_back_the_clear_when_the_first_write_fails() {
    let server = MockServer::start().await;
    let (engine, _key) = setup_synced_engine(&server, "alice-rb@example.com", "pw-alice").await;
    let before = cached_cipher_ids(&engine);

    let bob = login_fixture("bob-rb@example.com", "pw-bob");
    server.reset().await;
    mount_prelogin(&server).await;
    Mock::given(method("POST"))
        .and(path("/identity/connect/token"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "access_token": "jwt-bob",
            "token_type": "Bearer",
            "expires_in": 3600
        })))
        .mount(&server)
        .await;
    let mut broken_sync = sample_server_sync_json(&bob.email, &bob.wrapped_user_key, &bob.user_key);
    broken_sync["ciphers"][0]["id"] = json!("");
    mount_sync(&server, broken_sync).await;

    let result = engine
        .sign_in(
            &bob.email,
            &SecretString::new(bob.password.clone()),
            &test_device(),
            None,
        )
        .await;
    assert!(result.is_err());
    assert_eq!(cached_cipher_ids(&engine), before);
    assert_eq!(cached_account_email(&engine), "alice-rb@example.com");
}

#[tokio::test]
async fn signing_in_to_a_different_server_with_the_same_email_clears_the_cache() {
    let temp = TempVaultDir::new("server-switch");
    let first = MockServer::start().await;
    let email = "same-mail@example.com";
    let fixture = login_fixture(email, "pw-shared");

    {
        let storage = VaultStorage::open(temp.db_path()).unwrap();
        let engine = VaultEngine::new(storage, test_client(&first)).unwrap();
        mount_login(&first, &fixture.wrapped_user_key, "token-first").await;
        mount_sync(
            &first,
            sample_server_sync_json(email, &fixture.wrapped_user_key, &fixture.user_key),
        )
        .await;
        engine
            .sign_in(
                email,
                &SecretString::new(fixture.password.clone()),
                &test_device(),
                None,
            )
            .await
            .unwrap();
        engine.sync().await.unwrap();
        assert_eq!(cached_cipher_ids(&engine).len(), 3);
    }

    let second = MockServer::start().await;
    mount_login(&second, &fixture.wrapped_user_key, "token-second").await;
    let storage = VaultStorage::open(temp.db_path()).unwrap();
    let engine = VaultEngine::new(storage, test_client(&second)).unwrap();
    assert_eq!(cached_cipher_ids(&engine).len(), 3);
    engine
        .sign_in(
            email,
            &SecretString::new(fixture.password.clone()),
            &test_device(),
            None,
        )
        .await
        .unwrap();
    assert_eq!(cached_cipher_ids(&engine), Vec::<String>::new());
}

#[tokio::test]
async fn sync_is_rejected_when_a_local_write_completed_after_it_started() {
    let server = MockServer::start().await;
    let (engine, _key) = setup_synced_engine(&server, "race@example.com", "pw-race").await;
    let before = cached_cipher_ids(&engine);
    assert_eq!(before.len(), 3);

    Mock::given(method("GET"))
        .and(path("/api/sync"))
        .respond_with(
            ResponseTemplate::new(200)
                .set_body_json(json!({
                    "object": "sync",
                    "folders": [],
                    "collections": [],
                    "ciphers": [],
                    "sends": [],
                    "policies": []
                }))
                .set_delay(std::time::Duration::from_millis(400)),
        )
        .mount(&server)
        .await;
    Mock::given(method("POST"))
        .and(path("/api/ciphers"))
        .respond_with(|req: &wiremock::Request| {
            let body: Value = serde_json::from_slice(&req.body).unwrap();
            ResponseTemplate::new(200).set_body_json(json!({
                "object": "cipher",
                "id": "cipher-raced-1",
                "type": body["type"],
                "name": body["name"],
                "login": body["login"],
                "favorite": false,
                "revisionDate": "2026-03-01T00:01:00Z"
            }))
        })
        .mount(&server)
        .await;

    let new_item = NewVaultItem::login(
        "Raced Site",
        VaultLogin {
            username: Some("racer".to_owned()),
            password: Some(SecretString::new("raced-secret")),
            ..VaultLogin::default()
        },
    );
    let (sync_result, create_result) =
        tokio::join!(engine.sync(), engine.create_item(&new_item, None));
    create_result.unwrap();
    assert!(matches!(sync_result, Err(CoreError::Conflict(_))));
    let after = cached_cipher_ids(&engine);
    assert_eq!(after.len(), 4);
    assert!(after.contains(&"cipher-raced-1".to_owned()));

    engine.sync().await.unwrap();
    assert_eq!(cached_cipher_ids(&engine), Vec::<String>::new());
}

#[tokio::test]
async fn sync_refreshes_the_in_memory_account_user_id_used_for_new_ciphers() {
    let server = MockServer::start().await;
    let (engine, _key) = setup_synced_engine(&server, "uid@example.com", "pw-uid").await;

    Mock::given(method("POST"))
        .and(path("/api/ciphers"))
        .respond_with(|req: &wiremock::Request| {
            let body: Value = serde_json::from_slice(&req.body).unwrap();
            assert_eq!(body["encryptedFor"], json!("user-42"));
            ResponseTemplate::new(200).set_body_json(json!({
                "object": "cipher",
                "id": "cipher-uid-1",
                "type": body["type"],
                "name": body["name"],
                "login": body["login"],
                "favorite": false,
                "revisionDate": "2026-03-01T00:01:00Z"
            }))
        })
        .expect(1)
        .mount(&server)
        .await;
    let item = NewVaultItem::login("Uid Site", VaultLogin::default());
    engine.create_item(&item, None).await.unwrap();
}

#[derive(Debug, Clone, Copy)]
enum MutatingCall {
    CreateItem,
    UpdateItem,
    SoftDeleteItem,
    RestoreItem,
    DeleteItem,
    CreateFolder,
    CreatePasskey,
    AssertPasskey,
}

const MUTATING_CALLS: [MutatingCall; 8] = [
    MutatingCall::CreateItem,
    MutatingCall::UpdateItem,
    MutatingCall::SoftDeleteItem,
    MutatingCall::RestoreItem,
    MutatingCall::DeleteItem,
    MutatingCall::CreateFolder,
    MutatingCall::CreatePasskey,
    MutatingCall::AssertPasskey,
];

const EPOCH_PASSWORD: &str = "pw-epoch";

async fn mount_mutation_mocks(server: &MockServer) {
    Mock::given(method("POST"))
        .and(path("/api/ciphers"))
        .respond_with(|req: &wiremock::Request| {
            let mut body: Value = serde_json::from_slice(&req.body).unwrap();
            body["object"] = json!("cipher");
            body["id"] = json!("cipher-new");
            body["revisionDate"] = json!("2026-06-01T00:00:00Z");
            ResponseTemplate::new(200).set_body_json(body)
        })
        .mount(server)
        .await;
    Mock::given(method("PUT"))
        .and(wiremock::matchers::path_regex(r"^/api/ciphers/[^/]+$"))
        .respond_with(|req: &wiremock::Request| {
            let id = req.url.path().rsplit('/').next().unwrap().to_owned();
            let mut body: Value = serde_json::from_slice(&req.body).unwrap();
            body["object"] = json!("cipher");
            body["id"] = json!(id);
            body["revisionDate"] = json!("2026-06-01T00:01:00Z");
            ResponseTemplate::new(200).set_body_json(body)
        })
        .mount(server)
        .await;
    Mock::given(method("PUT"))
        .and(wiremock::matchers::path_regex(
            r"^/api/ciphers/[^/]+/(delete|restore)$",
        ))
        .respond_with(ResponseTemplate::new(200))
        .mount(server)
        .await;
    Mock::given(method("DELETE"))
        .and(wiremock::matchers::path_regex(r"^/api/ciphers/[^/]+$"))
        .respond_with(ResponseTemplate::new(200))
        .mount(server)
        .await;
    Mock::given(method("POST"))
        .and(path("/api/folders"))
        .respond_with(|req: &wiremock::Request| {
            let body: Value = serde_json::from_slice(&req.body).unwrap();
            ResponseTemplate::new(200).set_body_json(json!({
                "object": "folder",
                "id": "folder-new",
                "name": body["name"],
                "revisionDate": "2026-06-01T00:00:00Z"
            }))
        })
        .mount(server)
        .await;
}

async fn engine_ready_for(server: &MockServer, call: MutatingCall) -> (VaultEngine, Vec<u8>) {
    let (engine, _) = setup_synced_engine(server, "epoch@example.com", EPOCH_PASSWORD).await;
    mount_mutation_mocks(server).await;
    let mut credential_id = Vec::new();
    if matches!(call, MutatingCall::AssertPasskey) {
        let created = engine
            .create_passkey(
                &crate::passkey::VaultCreatePasskeySpec {
                    request: example_passkey_request(b"epoch-reg", "https://example.com"),
                    target_item_id: None,
                    item_name: Some("Epoch Passkey".to_owned()),
                    exclude_credential_ids: Vec::new(),
                },
                None,
            )
            .await
            .unwrap();
        let mut stored = engine.get_item("cipher-new").unwrap();
        stored.login.as_mut().unwrap().fido2_credentials[0].counter = Some("4".to_owned());
        engine.update_item(&stored, None).await.unwrap();
        credential_id = created.response.credential_id_raw;
    }
    (engine, credential_id)
}

async fn run_mutating_call(
    engine: &VaultEngine,
    call: MutatingCall,
    credential_id: &[u8],
    expected_epoch: Option<SessionEpoch>,
) -> Result<(), CoreError> {
    use crate::passkey::{
        AssertPasskeyRequest, ClientDataInput, VaultAssertPasskeySpec, VaultCreatePasskeySpec,
    };
    match call {
        MutatingCall::CreateItem => engine
            .create_item(
                &NewVaultItem::login("Epoch Site", VaultLogin::default()),
                expected_epoch,
            )
            .await
            .map(drop),
        MutatingCall::UpdateItem => {
            let mut item = engine.get_item("cipher-login-1")?;
            item.name = "Epoch Renamed".to_owned();
            engine.update_item(&item, expected_epoch).await.map(drop)
        }
        MutatingCall::SoftDeleteItem => {
            engine
                .soft_delete_item("cipher-login-1", expected_epoch)
                .await
        }
        MutatingCall::RestoreItem => engine
            .restore_item("cipher-login-1", expected_epoch)
            .await
            .map(drop),
        MutatingCall::DeleteItem => engine.delete_item("cipher-login-1", expected_epoch).await,
        MutatingCall::CreateFolder => engine
            .create_folder("Epoch Folder", expected_epoch)
            .await
            .map(drop),
        MutatingCall::CreatePasskey => engine
            .create_passkey(
                &VaultCreatePasskeySpec {
                    request: example_passkey_request(b"epoch-create", "https://example.com"),
                    target_item_id: None,
                    item_name: Some("Epoch Passkey".to_owned()),
                    exclude_credential_ids: Vec::new(),
                },
                expected_epoch,
            )
            .await
            .map(drop),
        MutatingCall::AssertPasskey => engine
            .assert_passkey(
                &VaultAssertPasskeySpec {
                    item_id: Some("cipher-new".to_owned()),
                    credential_id: Some(credential_id.to_vec()),
                    request: AssertPasskeyRequest {
                        rp_id: "example.com".to_owned(),
                        client_data: ClientDataInput::BuildFromChallenge {
                            challenge: b"epoch-auth".to_vec(),
                            origin: Some("https://example.com".to_owned()),
                            cross_origin: false,
                        },
                        user_verified: true,
                    },
                },
                expected_epoch,
            )
            .await
            .map(|outcome| assert!(outcome.response.counter_updated)),
    }
}

async fn wait_for_request<F: Future>(guard: &wiremock::MockGuard, request: std::pin::Pin<&mut F>) {
    tokio::select! {
        biased;
        () = guard.wait_until_satisfied() => {}
        _ = request => panic!("request finished before the competing operation"),
        () = tokio::time::sleep(std::time::Duration::from_secs(5)) => panic!("no request received"),
    }
}

async fn delayed(
    server: &MockServer,
    verb: &'static str,
    route: &'static str,
    response: ResponseTemplate,
) -> wiremock::MockGuard {
    Mock::given(method(verb))
        .and(path(route))
        .respond_with(response.set_delay(std::time::Duration::from_millis(100)))
        .expect(1)
        .mount_as_scoped(server)
        .await
}

async fn request_count(server: &MockServer) -> usize {
    server.received_requests().await.unwrap().len()
}

fn relock(engine: &VaultEngine) {
    engine.lock().unwrap();
    engine
        .unlock_with_password(&SecretString::new(EPOCH_PASSWORD))
        .unwrap();
}

#[tokio::test]
async fn mutating_calls_with_an_epoch_from_before_a_lock_fail_before_any_request() {
    for call in MUTATING_CALLS {
        let server = MockServer::start().await;
        let (engine, credential_id) = engine_ready_for(&server, call).await;
        let stale = engine.session_epoch().unwrap();
        relock(&engine);
        let before = request_count(&server).await;

        let result = run_mutating_call(&engine, call, &credential_id, Some(stale)).await;

        assert!(
            matches!(result, Err(CoreError::VaultLocked)),
            "{call:?} returned {result:?}"
        );
        assert_eq!(
            request_count(&server).await,
            before,
            "{call:?} sent a request"
        );
    }
}

#[tokio::test]
async fn mutating_calls_with_the_current_epoch_or_none_reach_the_server() {
    for call in MUTATING_CALLS {
        let server = MockServer::start().await;
        let (engine, credential_id) = engine_ready_for(&server, call).await;
        let current = engine.session_epoch().unwrap();
        let before = request_count(&server).await;
        run_mutating_call(&engine, call, &credential_id, Some(current))
            .await
            .unwrap_or_else(|err| panic!("{call:?} with the current epoch failed: {err:?}"));
        assert!(
            request_count(&server).await > before,
            "{call:?} sent nothing"
        );

        let server = MockServer::start().await;
        let (engine, credential_id) = engine_ready_for(&server, call).await;
        relock(&engine);
        let before = request_count(&server).await;
        run_mutating_call(&engine, call, &credential_id, None)
            .await
            .unwrap_or_else(|err| panic!("{call:?} with no epoch failed: {err:?}"));
        assert!(
            request_count(&server).await > before,
            "{call:?} sent nothing"
        );
    }
}

#[tokio::test]
async fn signed_out_engine_reports_signed_out_for_an_expected_epoch() {
    let server = MockServer::start().await;
    let (engine, _) = setup_synced_engine(&server, "epoch@example.com", EPOCH_PASSWORD).await;
    let stale = engine.session_epoch().unwrap();
    engine.sign_out().unwrap();
    let before = request_count(&server).await;
    assert!(matches!(
        engine.create_folder("Epoch Folder", Some(stale)).await,
        Err(CoreError::SignedOut)
    ));
    assert_eq!(request_count(&server).await, before);
}

fn corrupt_cipher(id: &str, user_key: &UserKey, deleted: bool) -> Cipher {
    let mut value = json!({
        "object": "cipher",
        "id": id,
        "type": 1,
        "name": "not-an-encstring",
        "favorite": false,
        "revisionDate": "2026-01-01T00:00:00Z",
        "login": { "username": enc(user_key, "corrupt-user") }
    });
    if deleted {
        value["deletedDate"] = json!("2026-02-01T00:00:00Z");
    }
    serde_json::from_value(value).unwrap()
}

fn sorted_ids(items: &[VaultItem]) -> Vec<String> {
    let mut ids: Vec<String> = items.iter().map(|item| item.id.clone()).collect();
    ids.sort();
    ids
}

#[tokio::test]
async fn unreadable_ciphers_are_skipped_by_every_list_and_named_by_unreadable_item_ids() {
    let server = MockServer::start().await;
    let (engine, user_key) =
        setup_synced_engine(&server, "skip@example.com", "pw-skip-unreadable").await;
    let readable_before = sorted_ids(&engine.list_all_items().unwrap());
    assert_ne!(readable_before, Vec::<String>::new());
    assert_eq!(engine.unreadable_item_ids().unwrap(), Vec::<String>::new());

    engine
        .storage()
        .upsert_cipher(&corrupt_cipher("corrupt-live", &user_key, false))
        .unwrap();
    engine
        .storage()
        .upsert_cipher(&corrupt_cipher("corrupt-deleted", &user_key, true))
        .unwrap();
    let stored_before = cached_cipher_ids(&engine);

    assert_eq!(
        sorted_ids(&engine.list_all_items().unwrap()),
        readable_before
    );
    assert_eq!(
        sorted_ids(&engine.list_items().unwrap()),
        sorted_ids(
            &engine
                .list_all_items()
                .unwrap()
                .into_iter()
                .filter(|item| item.deleted_date.is_none())
                .collect::<Vec<_>>()
        )
    );
    assert!(
        engine
            .list_deleted_items()
            .unwrap()
            .iter()
            .all(|item| !item.id.starts_with("corrupt-"))
    );
    let mut unreadable = engine.unreadable_item_ids().unwrap();
    unreadable.sort();
    assert_eq!(unreadable, vec!["corrupt-deleted", "corrupt-live"]);

    assert!(matches!(
        engine.get_item("corrupt-live"),
        Err(CoreError::Crypto(_) | CoreError::Serialization(_) | CoreError::InvalidInput(_))
    ));
    assert_eq!(cached_cipher_ids(&engine), stored_before);
    assert!(
        engine
            .storage()
            .get_cipher("corrupt-live")
            .unwrap()
            .is_some()
    );
}

#[tokio::test]
async fn unreadable_cipher_key_is_skipped_like_any_other_unreadable_cipher() {
    let server = MockServer::start().await;
    let (engine, user_key) =
        setup_synced_engine(&server, "skipkey@example.com", "pw-skip-key").await;
    let readable_before = sorted_ids(&engine.list_all_items().unwrap());
    let wrong_key = UserKey::generate().unwrap();
    let cipher: Cipher = serde_json::from_value(json!({
        "object": "cipher",
        "id": "bad-cipher-key",
        "type": 1,
        "name": enc(&user_key, "Looks fine"),
        "favorite": false,
        "revisionDate": "2026-01-01T00:00:00Z",
        "key": enc(&wrong_key, "0123456789012345678901234567890123456789012345678901234567890123")
    }))
    .unwrap();
    engine.storage().upsert_cipher(&cipher).unwrap();

    assert_eq!(
        sorted_ids(&engine.list_all_items().unwrap()),
        readable_before
    );
    assert_eq!(
        engine.unreadable_item_ids().unwrap(),
        vec!["bad-cipher-key".to_owned()]
    );
}

#[tokio::test]
async fn locked_engine_still_fails_every_list_and_unreadable_item_ids() {
    let server = MockServer::start().await;
    let (engine, user_key) =
        setup_synced_engine(&server, "skiplock@example.com", "pw-skip-lock").await;
    engine
        .storage()
        .upsert_cipher(&corrupt_cipher("corrupt-live", &user_key, false))
        .unwrap();
    engine.lock().unwrap();

    assert!(matches!(engine.list_items(), Err(CoreError::VaultLocked)));
    assert!(matches!(
        engine.list_deleted_items(),
        Err(CoreError::VaultLocked)
    ));
    assert!(matches!(
        engine.list_all_items(),
        Err(CoreError::VaultLocked)
    ));
    assert!(matches!(
        engine.unreadable_item_ids(),
        Err(CoreError::VaultLocked)
    ));
}

fn empty_sync_json() -> Value {
    json!({
        "object": "sync",
        "folders": [],
        "collections": [],
        "ciphers": [],
        "sends": [],
        "policies": []
    })
}

async fn mount_revision(server: &MockServer, revision: i64) {
    Mock::given(method("GET"))
        .and(path("/api/accounts/revision-date"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!(revision)))
        .mount(server)
        .await;
}

async fn mount_counted_sync(server: &MockServer, expected: u64) {
    Mock::given(method("GET"))
        .and(path("/api/sync"))
        .respond_with(ResponseTemplate::new(200).set_body_json(empty_sync_json()))
        .expect(expected)
        .mount(server)
        .await;
}

async fn sync_request_count(server: &MockServer) -> usize {
    server
        .received_requests()
        .await
        .unwrap()
        .iter()
        .filter(|req| req.url.path() == "/api/sync")
        .count()
}

#[tokio::test]
async fn sync_if_changed_skips_the_sync_request_only_while_the_stored_revision_matches() {
    let server = MockServer::start().await;
    let (engine, _key) = setup_synced_engine(&server, "rev@example.com", "pw-rev").await;
    assert_eq!(engine.storage().remote_revision_ms().unwrap(), None);

    mount_revision(&server, 100).await;
    mount_counted_sync(&server, 1).await;
    let first = engine.sync_if_changed().await.unwrap();
    assert!(
        matches!(first, SyncIfChangedOutcome::Synced(_)),
        "{first:?}"
    );
    assert_eq!(engine.storage().remote_revision_ms().unwrap(), Some(100));
    server.verify().await;
    server.reset().await;

    let before = engine.last_sync_at_ms().unwrap().unwrap();
    tokio::time::sleep(std::time::Duration::from_millis(5)).await;
    mount_revision(&server, 100).await;
    mount_counted_sync(&server, 0).await;
    let SyncIfChangedOutcome::Unchanged { checked_at_ms } = engine.sync_if_changed().await.unwrap()
    else {
        panic!("expected an unchanged revision to skip the sync");
    };
    assert!(checked_at_ms > before);
    assert_eq!(engine.last_sync_at_ms().unwrap(), Some(checked_at_ms));
    assert_eq!(engine.storage().remote_revision_ms().unwrap(), Some(100));
    server.verify().await;
    server.reset().await;

    mount_revision(&server, 200).await;
    mount_counted_sync(&server, 1).await;
    let changed = engine.sync_if_changed().await.unwrap();
    assert!(
        matches!(changed, SyncIfChangedOutcome::Synced(_)),
        "{changed:?}"
    );
    assert_eq!(engine.storage().remote_revision_ms().unwrap(), Some(200));
    server.verify().await;
}

#[tokio::test]
async fn sync_succeeds_and_stores_no_revision_when_the_revision_request_fails() {
    let server = MockServer::start().await;
    let (engine, _key) = setup_synced_engine(&server, "revfail@example.com", "pw-revfail").await;
    mount_revision(&server, 100).await;
    mount_counted_sync(&server, 1).await;
    engine.sync().await.unwrap();
    assert_eq!(engine.storage().remote_revision_ms().unwrap(), Some(100));
    server.reset().await;

    Mock::given(method("GET"))
        .and(path("/api/accounts/revision-date"))
        .respond_with(ResponseTemplate::new(500))
        .mount(&server)
        .await;
    mount_counted_sync(&server, 2).await;
    engine.sync().await.unwrap();
    assert_eq!(engine.storage().remote_revision_ms().unwrap(), None);

    let outcome = engine.sync_if_changed().await.unwrap();
    assert!(
        matches!(outcome, SyncIfChangedOutcome::Synced(_)),
        "{outcome:?}"
    );
    assert_eq!(engine.storage().remote_revision_ms().unwrap(), None);
    server.verify().await;
}

#[tokio::test]
async fn sync_if_changed_works_on_a_locked_engine() {
    let server = MockServer::start().await;
    let (engine, _key) = setup_synced_engine(&server, "revlock@example.com", "pw-revlock").await;
    engine.lock().unwrap();
    assert_eq!(engine.status(), VaultStatus::Locked);

    mount_revision(&server, 100).await;
    mount_counted_sync(&server, 1).await;
    let synced = engine.sync_if_changed().await.unwrap();
    assert!(
        matches!(synced, SyncIfChangedOutcome::Synced(_)),
        "{synced:?}"
    );
    let unchanged = engine.sync_if_changed().await.unwrap();
    assert!(
        matches!(unchanged, SyncIfChangedOutcome::Unchanged { .. }),
        "{unchanged:?}"
    );
    assert_eq!(engine.status(), VaultStatus::Locked);
    server.verify().await;
}

#[tokio::test]
async fn sync_if_changed_refreshes_an_expired_access_token_once() {
    let server = MockServer::start().await;
    let (engine, _key) = setup_synced_engine(&server, "revauth@example.com", "pw-revauth").await;

    Mock::given(method("GET"))
        .and(path("/api/accounts/revision-date"))
        .and(header("authorization", "Bearer token-access-1"))
        .respond_with(ResponseTemplate::new(401).set_body_json(json!({
            "Message": "Unauthorized"
        })))
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("POST"))
        .and(path("/identity/connect/token"))
        .and(body_string_contains("grant_type=refresh_token"))
        .and(body_string_contains("refresh_token=token-refresh-1"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "access_token": "token-access-2",
            "token_type": "Bearer",
            "expires_in": 3600,
            "refresh_token": "token-refresh-2"
        })))
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/api/accounts/revision-date"))
        .and(header("authorization", "Bearer token-access-2"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!(100)))
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/api/sync"))
        .and(header("authorization", "Bearer token-access-2"))
        .respond_with(ResponseTemplate::new(200).set_body_json(empty_sync_json()))
        .expect(1)
        .mount(&server)
        .await;

    let outcome = engine.sync_if_changed().await.unwrap();
    assert!(
        matches!(outcome, SyncIfChangedOutcome::Synced(_)),
        "{outcome:?}"
    );
    assert_eq!(engine.storage().remote_revision_ms().unwrap(), Some(100));
    assert_eq!(
        engine
            .export_session_for_keystore()
            .unwrap()
            .unwrap()
            .access_token
            .expose_secret(),
        "token-access-2"
    );
    server.verify().await;
}

#[tokio::test]
async fn a_vault_change_between_the_revision_read_and_the_sync_is_synced_again_next_time() {
    let server = MockServer::start().await;
    let (engine, _key) = setup_synced_engine(&server, "revrace@example.com", "pw-revrace").await;

    let remote = std::sync::Arc::new(std::sync::atomic::AtomicI64::new(100));
    let read_remote = std::sync::Arc::clone(&remote);
    Mock::given(method("GET"))
        .and(path("/api/accounts/revision-date"))
        .respond_with(move |_: &wiremock::Request| {
            ResponseTemplate::new(200).set_body_json(json!(read_remote.load(Ordering::SeqCst)))
        })
        .mount(&server)
        .await;
    let other_client = std::sync::Arc::clone(&remote);
    Mock::given(method("GET"))
        .and(path("/api/sync"))
        .respond_with(move |_: &wiremock::Request| {
            let _ = other_client.compare_exchange(100, 200, Ordering::SeqCst, Ordering::SeqCst);
            ResponseTemplate::new(200).set_body_json(empty_sync_json())
        })
        .mount(&server)
        .await;

    let first = engine.sync_if_changed().await.unwrap();
    assert!(
        matches!(first, SyncIfChangedOutcome::Synced(_)),
        "{first:?}"
    );
    assert_eq!(remote.load(Ordering::SeqCst), 200);
    assert_eq!(engine.storage().remote_revision_ms().unwrap(), Some(100));
    assert_eq!(sync_request_count(&server).await, 1);

    let second = engine.sync_if_changed().await.unwrap();
    assert!(
        matches!(second, SyncIfChangedOutcome::Synced(_)),
        "{second:?}"
    );
    assert_eq!(engine.storage().remote_revision_ms().unwrap(), Some(200));
    assert_eq!(sync_request_count(&server).await, 2);

    let third = engine.sync_if_changed().await.unwrap();
    assert!(
        matches!(third, SyncIfChangedOutcome::Unchanged { .. }),
        "{third:?}"
    );
    assert_eq!(sync_request_count(&server).await, 2);
}

const PREVIOUS_BUILD_SYNC_META_UPSERT: &str = "INSERT INTO sync_meta (
        id,
        last_sync_at_ms,
        object_name,
        profile_json,
        domains_json,
        sends_json,
        policies_json,
        extra_json
    ) VALUES (1, ?1, ?2, ?3, ?4, ?5, ?6, ?7)
    ON CONFLICT(id) DO UPDATE SET
        last_sync_at_ms = excluded.last_sync_at_ms,
        object_name = excluded.object_name,
        profile_json = excluded.profile_json,
        domains_json = excluded.domains_json,
        sends_json = excluded.sends_json,
        policies_json = excluded.policies_json,
        extra_json = excluded.extra_json";

#[tokio::test]
async fn a_sync_applied_by_the_previous_build_after_a_revision_was_stored_makes_the_next_check_sync()
 {
    let temp = TempVaultDir::new("previous-build-writer");
    let server = MockServer::start().await;
    let (engine, _key) = setup_synced_engine_on(
        &server,
        "revold@example.com",
        "pw-revold",
        VaultStorage::open(temp.db_path()).unwrap(),
    )
    .await;
    mount_revision(&server, 100).await;
    mount_counted_sync(&server, 1).await;
    engine.sync().await.unwrap();
    assert_eq!(engine.storage().remote_revision_ms().unwrap(), Some(100));
    let ours = engine.last_sync_at_ms().unwrap().unwrap();
    server.verify().await;
    server.reset().await;

    {
        let previous_build = rusqlite::Connection::open(temp.db_path()).unwrap();
        previous_build
            .execute(
                PREVIOUS_BUILD_SYNC_META_UPSERT,
                rusqlite::params![
                    ours + 1,
                    "sync",
                    Option::<String>::None,
                    Option::<String>::None,
                    "[]",
                    "[]",
                    "{}"
                ],
            )
            .unwrap();
    }
    assert_eq!(engine.storage().remote_revision_ms().unwrap(), None);

    mount_revision(&server, 100).await;
    mount_counted_sync(&server, 1).await;
    let outcome = engine.sync_if_changed().await.unwrap();
    assert!(
        matches!(outcome, SyncIfChangedOutcome::Synced(_)),
        "{outcome:?}"
    );
    assert_eq!(engine.storage().remote_revision_ms().unwrap(), Some(100));
    server.verify().await;
}
