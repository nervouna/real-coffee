use super::client::BITWARDEN_CLIENT_VERSION;
use super::*;
use crate::crypto::KdfConfig;
use crate::error::CoreError;
use crate::secret::SecretString;
use serde_json::{Value, json};
use std::path::Path;
use wiremock::matchers::{body_json, body_string_contains, header, method, path};
use wiremock::{Mock, MockServer, ResponseTemplate};

fn make_login_request() -> LoginRequest {
    LoginRequest::new(
        "Alice@Example.COM",
        SecretString::new("master-password-hash-b64"),
        DeviceType::MAC_OS_DESKTOP,
        "device-uuid-1234",
        "real-coffee-mac",
    )
}

fn start_client(server: &MockServer) -> VaultwardenClient {
    let url = ServerUrl::parse_loopback_http(&server.uri()).unwrap();
    VaultwardenClient::new(url).unwrap()
}

#[test]
fn server_url_enforces_https_by_default_and_allows_loopback_http_only_explicitly() {
    assert!(ServerUrl::parse("https://vault.example.com").is_ok());
    assert!(ServerUrl::parse("https://vault.example.com:8443/vw/").is_ok());

    for rejected in [
        "http://vault.example.com",
        "http://192.168.1.10:8080",
        "http://127.0.0.1:8080",
        "http://localhost:8080",
        "http://[::1]:8080",
        "ftp://vault.example.com",
        "not-a-url",
        "https://user:pass@vault.example.com",
        "https://vault.example.com/?foo=bar",
        "https://vault.example.com/#frag",
    ] {
        assert!(
            matches!(ServerUrl::parse(rejected), Err(CoreError::InvalidInput(_))),
            "expected ServerUrl::parse to reject {rejected}"
        );
    }

    for loopback in [
        "http://127.0.0.1:18080",
        "http://localhost:18080",
        "http://[::1]:18080",
        "https://vault.example.com",
    ] {
        let parsed = ServerUrl::parse_loopback_http(loopback).unwrap();
        assert_eq!(parsed.is_https(), loopback.starts_with("https://"));
        assert_eq!(parsed.is_loopback_http(), loopback.starts_with("http://"));
    }

    for non_loopback_http in [
        "http://vault.example.com",
        "http://192.168.1.50:8080",
        "http://127.0.0.2:8080",
        "http://localhost.evil.com:8080",
        "http://[::2]:8080",
    ] {
        assert!(
            matches!(
                ServerUrl::parse_loopback_http(non_loopback_http),
                Err(CoreError::InvalidInput(_))
            ),
            "expected parse_loopback_http to reject {non_loopback_http}"
        );
    }

    let subpath = ServerUrl::parse("https://vault.example.com/custom").unwrap();
    let endpoint = subpath
        .endpoint(&["api", "ciphers", "id/with/slash"])
        .unwrap();
    assert_eq!(
        endpoint.as_str(),
        "https://vault.example.com/custom/api/ciphers/id%2Fwith%2Fslash"
    );
}

#[test]
fn debug_formatting_redacts_all_secrets() {
    let req = make_login_request().with_totp(SecretString::new("654321"), true);
    let req_debug = format!("{req:?}");
    assert!(!req_debug.contains("master-password-hash-b64"));
    assert!(!req_debug.contains("654321"));

    let session = AuthSession {
        access_token: SecretString::new("access-jwt-secret"),
        token_type: "Bearer".to_owned(),
        expires_in: 3600,
        refresh_token: Some(SecretString::new("refresh-token-secret")),
        encrypted_user_key: Some("2.iv|ct|mac".to_owned()),
        private_key: None,
        two_factor_token: Some(SecretString::new("remember-token-secret")),
        kdf: None,
        extra: serde_json::Map::new(),
    };
    let session_debug = format!("{session:?}");
    assert!(!session_debug.contains("access-jwt-secret"));
    assert!(!session_debug.contains("refresh-token-secret"));
    assert!(!session_debug.contains("remember-token-secret"));
}

#[tokio::test]
async fn prelogin_returns_pbkdf2_and_argon2id_configs() {
    let server = MockServer::start().await;
    let client = start_client(&server);

    Mock::given(method("POST"))
        .and(path("/identity/accounts/prelogin"))
        .and(body_json(json!({ "email": "alice@example.com" })))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "kdf": 0,
            "kdfIterations": 600_000,
            "kdfMemory": null,
            "kdfParallelism": null
        })))
        .expect(1)
        .mount(&server)
        .await;

    let pbkdf2 = client.prelogin("  Alice@Example.COM ").await.unwrap();
    assert_eq!(
        pbkdf2,
        KdfConfig::Pbkdf2 {
            iterations: 600_000
        }
    );

    server.reset().await;

    Mock::given(method("POST"))
        .and(path("/identity/accounts/prelogin"))
        .and(body_json(json!({ "email": "bob@example.com" })))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "Kdf": 1,
            "KdfIterations": 3,
            "KdfMemory": 64,
            "KdfParallelism": 4
        })))
        .expect(1)
        .mount(&server)
        .await;

    let argon2 = client.prelogin("bob@example.com").await.unwrap();
    assert_eq!(
        argon2,
        KdfConfig::Argon2id {
            iterations: 3,
            memory_mb: 64,
            parallelism: 4
        }
    );

    assert!(matches!(
        client.prelogin("   ").await,
        Err(CoreError::InvalidInput(_))
    ));
}

#[tokio::test]
async fn login_password_success_without_two_factor() {
    let server = MockServer::start().await;
    let client = start_client(&server);

    Mock::given(method("POST"))
        .and(path("/identity/connect/token"))
        .and(body_string_contains("grant_type=password"))
        .and(body_string_contains("username=alice%40example.com"))
        .and(body_string_contains("password=master-password-hash-b64"))
        .and(body_string_contains("scope=api+offline_access"))
        .and(body_string_contains("client_id=desktop"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "access_token": "direct-jwt-access",
            "expires_in": 3600,
            "token_type": "Bearer",
            "refresh_token": "direct-refresh",
            "Key": "2.userkey",
            "Kdf": 1,
            "KdfIterations": 3,
            "KdfMemory": 64,
            "KdfParallelism": 4
        })))
        .expect(1)
        .mount(&server)
        .await;

    let outcome = client.login(&make_login_request()).await.unwrap();
    let session = match outcome {
        LoginOutcome::Authenticated(session) => session,
        LoginOutcome::TwoFactorRequired(_) => panic!("expected authenticated session"),
    };
    assert_eq!(session.access_token, SecretString::new("direct-jwt-access"));
    assert_eq!(
        session.kdf,
        Some(KdfConfig::Argon2id {
            iterations: 3,
            memory_mb: 64,
            parallelism: 4
        })
    );
}

#[tokio::test]
async fn login_password_success_and_totp_2fa_and_remember_token_flow() {
    let server = MockServer::start().await;
    let client = start_client(&server);

    Mock::given(method("POST"))
        .and(path("/identity/connect/token"))
        .and(body_string_contains("grant_type=password"))
        .and(body_string_contains("username=alice%40example.com"))
        .and(body_string_contains("password=master-password-hash-b64"))
        .and(body_string_contains("scope=api+offline_access"))
        .and(body_string_contains("client_id=desktop"))
        .and(body_string_contains("deviceType=7"))
        .and(body_string_contains("deviceIdentifier=device-uuid-1234"))
        .and(body_string_contains("deviceName=real-coffee-mac"))
        .respond_with(ResponseTemplate::new(400).set_body_json(json!({
            "error": "invalid_grant",
            "error_description": "Two factor required.",
            "TwoFactorProviders": [0, 8],
            "TwoFactorProviders2": {
                "0": null,
                "8": null
            },
            "MasterPasswordPolicy": null
        })))
        .expect(1)
        .mount(&server)
        .await;

    let initial = client.login(&make_login_request()).await.unwrap();
    let challenge = match initial {
        LoginOutcome::TwoFactorRequired(challenge) => challenge,
        LoginOutcome::Authenticated(_) => panic!("expected 2FA challenge"),
    };
    assert!(challenge.supports_totp());
    assert!(challenge.supports(TwoFactorProvider::RecoveryCode));

    server.reset().await;

    Mock::given(method("POST"))
        .and(path("/identity/connect/token"))
        .and(body_string_contains("grant_type=password"))
        .and(body_string_contains("twoFactorProvider=0"))
        .and(body_string_contains("twoFactorToken=123456"))
        .and(body_string_contains("twoFactorRemember=1"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "access_token": "jwt-access-1",
            "expires_in": 3600,
            "token_type": "Bearer",
            "refresh_token": "refresh-1",
            "Key": "2.userkey",
            "PrivateKey": "2.privkey",
            "TwoFactorToken": "remember-device-tok-1",
            "ForcePasswordReset": false
        })))
        .expect(1)
        .mount(&server)
        .await;

    let totp_request = make_login_request().with_totp(SecretString::new("123456"), true);
    let totp_outcome = client.login(&totp_request).await.unwrap();
    let session = match totp_outcome {
        LoginOutcome::Authenticated(session) => session,
        LoginOutcome::TwoFactorRequired(_) => panic!("expected authenticated session"),
    };
    assert_eq!(session.access_token, SecretString::new("jwt-access-1"));
    assert_eq!(session.refresh_token, Some(SecretString::new("refresh-1")));
    assert_eq!(session.encrypted_user_key.as_deref(), Some("2.userkey"));
    assert_eq!(session.private_key.as_deref(), Some("2.privkey"));
    assert_eq!(
        session.two_factor_token,
        Some(SecretString::new("remember-device-tok-1"))
    );
    assert_eq!(session.extra.get("ForcePasswordReset"), Some(&json!(false)));

    server.reset().await;

    Mock::given(method("POST"))
        .and(path("/identity/connect/token"))
        .and(body_string_contains("twoFactorProvider=5"))
        .and(body_string_contains("twoFactorToken=remember-device-tok-1"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "access_token": "jwt-access-2",
            "expires_in": 3600,
            "token_type": "Bearer",
            "refresh_token": "refresh-2",
            "Key": "2.userkey"
        })))
        .expect(1)
        .mount(&server)
        .await;

    let remember_req =
        make_login_request().with_remember_token(SecretString::new("remember-device-tok-1"));
    let remember_outcome = client.login(&remember_req).await.unwrap();
    assert!(matches!(
        remember_outcome,
        LoginOutcome::Authenticated(ref s) if s.access_token == SecretString::new("jwt-access-2")
    ));
}

#[tokio::test]
async fn refresh_token_exchanges_token_and_maps_invalid_grant() {
    let server = MockServer::start().await;
    let client = start_client(&server);

    Mock::given(method("POST"))
        .and(path("/identity/connect/token"))
        .and(body_string_contains("grant_type=refresh_token"))
        .and(body_string_contains("refresh_token=old-refresh-token"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "access_token": "new-access-token",
            "expires_in": 3600,
            "token_type": "Bearer",
            "refresh_token": "new-refresh-token",
            "Key": "2.userkey"
        })))
        .expect(1)
        .mount(&server)
        .await;

    let refreshed = client
        .refresh_token(&SecretString::new("old-refresh-token"))
        .await
        .unwrap();
    assert_eq!(
        refreshed.access_token,
        SecretString::new("new-access-token")
    );
    assert_eq!(
        refreshed.refresh_token,
        Some(SecretString::new("new-refresh-token"))
    );

    server.reset().await;

    Mock::given(method("POST"))
        .and(path("/identity/connect/token"))
        .respond_with(ResponseTemplate::new(400).set_body_json(json!({
            "error": "invalid_grant",
            "error_description": "Invalid refresh token."
        })))
        .expect(1)
        .mount(&server)
        .await;

    let err = client
        .refresh_token(&SecretString::new("revoked-token"))
        .await
        .unwrap_err();
    assert!(matches!(err, CoreError::Auth(ref msg) if msg.contains("Invalid refresh token")));

    assert!(matches!(
        client.refresh_token(&SecretString::new("")).await,
        Err(CoreError::InvalidInput(_))
    ));
}

#[tokio::test]
async fn sync_parses_vault_and_preserves_unknown_fields_on_roundtrip() {
    let server = MockServer::start().await;
    let client = start_client(&server);
    let token = SecretString::new("bearer-access-token");

    Mock::given(method("GET"))
        .and(path("/api/sync"))
        .and(header("authorization", "Bearer bearer-access-token"))
        .and(header("bitwarden-client-version", BITWARDEN_CLIENT_VERSION))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "object": "sync",
            "profile": {
                "object": "profile",
                "id": "user-1",
                "email": "alice@example.com",
                "key": "2.userkey",
                "futureProfileFlag": true
            },
            "folders": [{
                "object": "folder",
                "id": "folder-1",
                "name": "2.folder-name",
                "futureFolderField": 42
            }],
            "ciphers": [{
                "object": "cipher",
                "id": "cipher-1",
                "folderId": "folder-1",
                "type": 1,
                "name": "2.cipher-name",
                "favorite": true,
                "login": {
                    "username": "2.user",
                    "password": "2.pass",
                    "futureLoginMeta": "kept"
                },
                "futureCipherField": { "nested": [1, 2] }
            }],
            "futureTopLevel": "preserved"
        })))
        .expect(1)
        .mount(&server)
        .await;

    let sync_resp = client.sync(&token).await.unwrap();
    assert_eq!(sync_resp.folders.len(), 1);
    assert_eq!(sync_resp.ciphers.len(), 1);
    let roundtrip = serde_json::to_value(&sync_resp).unwrap();
    assert_eq!(roundtrip["futureTopLevel"], json!("preserved"));
    assert_eq!(roundtrip["profile"]["futureProfileFlag"], json!(true));
    assert_eq!(roundtrip["folders"][0]["futureFolderField"], json!(42));
    assert_eq!(
        roundtrip["ciphers"][0]["futureCipherField"],
        json!({ "nested": [1, 2] })
    );
    assert_eq!(
        roundtrip["ciphers"][0]["login"]["futureLoginMeta"],
        json!("kept")
    );
}

#[tokio::test]
async fn sync_lists_ssh_key_ciphers_and_preserves_their_unknown_fields() {
    let server = MockServer::start().await;
    let client = start_client(&server);
    let token = SecretString::new("bearer-access-token");

    Mock::given(method("GET"))
        .and(path("/api/sync"))
        .and(header("bitwarden-client-version", BITWARDEN_CLIENT_VERSION))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "object": "sync",
            "ciphers": [{
                "object": "cipher",
                "id": "cipher-ssh-1",
                "type": 5,
                "name": "2.ssh-key-name",
                "notes": "2.ssh-key-notes",
                "favorite": false,
                "sshKey": {
                    "privateKey": "2.ssh-private",
                    "publicKey": "2.ssh-public",
                    "keyFingerprint": "2.ssh-fingerprint"
                }
            }]
        })))
        .expect(1)
        .mount(&server)
        .await;

    let sync_resp = client.sync(&token).await.unwrap();
    assert_eq!(sync_resp.ciphers.len(), 1);
    let cipher = &sync_resp.ciphers[0];
    assert_eq!(cipher.cipher_type, CipherType::SSH_KEY);
    assert_eq!(cipher.name, "2.ssh-key-name");
    assert_eq!(cipher.notes.as_deref(), Some("2.ssh-key-notes"));

    let roundtrip = serde_json::to_value(&sync_resp).unwrap();
    assert_eq!(
        roundtrip["ciphers"][0]["sshKey"],
        json!({
            "privateKey": "2.ssh-private",
            "publicKey": "2.ssh-public",
            "keyFingerprint": "2.ssh-fingerprint"
        })
    );
}

#[test]
fn client_version_matches_the_pinned_interop_cli_version() {
    let manifest = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../scripts/interop/package.json");
    let contents = std::fs::read_to_string(&manifest)
        .unwrap_or_else(|err| panic!("failed to read {}: {err}", manifest.display()));
    let parsed: Value = serde_json::from_str(&contents).unwrap();
    let pinned = parsed["dependencies"]["@bitwarden/cli"]
        .as_str()
        .expect("scripts/interop/package.json pins no @bitwarden/cli version");
    assert_eq!(
        pinned, BITWARDEN_CLIENT_VERSION,
        "BITWARDEN_CLIENT_VERSION in crates/rc-core/src/api/client.rs must match the pinned @bitwarden/cli version"
    );
}

#[tokio::test]
async fn cipher_crud_endpoints_send_expected_requests() {
    let server = MockServer::start().await;
    let client = start_client(&server);
    let token = SecretString::new("bearer-access-token");

    let mut create_req = CipherRequest::new(CipherType::LOGIN, "2.new-cipher");
    create_req.folder_id = Some("folder-1".to_owned());
    create_req.favorite = true;

    Mock::given(method("POST"))
        .and(path("/api/ciphers"))
        .and(header("authorization", "Bearer bearer-access-token"))
        .and(body_json(json!({
            "type": 1,
            "folderId": "folder-1",
            "name": "2.new-cipher",
            "favorite": true
        })))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "object": "cipher",
            "id": "cipher-2",
            "folderId": "folder-1",
            "type": 1,
            "name": "2.new-cipher",
            "favorite": true
        })))
        .expect(1)
        .mount(&server)
        .await;

    let created = client.create_cipher(&token, &create_req).await.unwrap();
    assert_eq!(created.id, "cipher-2");

    let mut update_req = CipherRequest::new(CipherType::LOGIN, "2.updated-cipher");
    update_req.folder_id = None;

    Mock::given(method("PUT"))
        .and(path("/api/ciphers/cipher-2"))
        .and(header("authorization", "Bearer bearer-access-token"))
        .and(body_json(json!({
            "type": 1,
            "folderId": null,
            "name": "2.updated-cipher",
            "favorite": false
        })))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "object": "cipher",
            "id": "cipher-2",
            "folderId": null,
            "type": 1,
            "name": "2.updated-cipher",
            "favorite": false
        })))
        .expect(1)
        .mount(&server)
        .await;

    let updated = client
        .update_cipher(&token, "cipher-2", &update_req)
        .await
        .unwrap();
    assert_eq!(updated.name, "2.updated-cipher");
    assert_eq!(updated.folder_id, None);

    Mock::given(method("PUT"))
        .and(path("/api/ciphers/cipher-2/delete"))
        .and(header("authorization", "Bearer bearer-access-token"))
        .respond_with(ResponseTemplate::new(200))
        .expect(1)
        .mount(&server)
        .await;

    client.soft_delete_cipher(&token, "cipher-2").await.unwrap();

    Mock::given(method("PUT"))
        .and(path("/api/ciphers/cipher-2/restore"))
        .and(header("authorization", "Bearer bearer-access-token"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "object": "cipher",
            "id": "cipher-2",
            "type": 1,
            "name": "2.updated-cipher",
            "favorite": false,
            "deletedDate": null
        })))
        .expect(1)
        .mount(&server)
        .await;

    let restored = client.restore_cipher(&token, "cipher-2").await.unwrap();
    assert_eq!(restored.unwrap().id, "cipher-2");

    Mock::given(method("DELETE"))
        .and(path("/api/ciphers/cipher-2"))
        .and(header("authorization", "Bearer bearer-access-token"))
        .respond_with(ResponseTemplate::new(200))
        .expect(1)
        .mount(&server)
        .await;

    client.delete_cipher(&token, "cipher-2").await.unwrap();
}

#[tokio::test]
async fn folder_crud_endpoints_send_expected_requests() {
    let server = MockServer::start().await;
    let client = start_client(&server);
    let token = SecretString::new("bearer-access-token");

    Mock::given(method("POST"))
        .and(path("/api/folders"))
        .and(header("authorization", "Bearer bearer-access-token"))
        .and(body_json(json!({ "name": "2.work-folder" })))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "object": "folder",
            "id": "folder-9",
            "name": "2.work-folder"
        })))
        .expect(1)
        .mount(&server)
        .await;

    let created_folder = client
        .create_folder(&token, &FolderRequest::new("2.work-folder"))
        .await
        .unwrap();
    assert_eq!(created_folder.id, "folder-9");

    Mock::given(method("PUT"))
        .and(path("/api/folders/folder-9"))
        .and(header("authorization", "Bearer bearer-access-token"))
        .and(body_json(json!({ "name": "2.renamed-folder" })))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "object": "folder",
            "id": "folder-9",
            "name": "2.renamed-folder"
        })))
        .expect(1)
        .mount(&server)
        .await;

    let updated_folder = client
        .update_folder(&token, "folder-9", &FolderRequest::new("2.renamed-folder"))
        .await
        .unwrap();
    assert_eq!(updated_folder.name, "2.renamed-folder");

    Mock::given(method("DELETE"))
        .and(path("/api/folders/folder-9"))
        .and(header("authorization", "Bearer bearer-access-token"))
        .respond_with(ResponseTemplate::new(200))
        .expect(1)
        .mount(&server)
        .await;

    client.delete_folder(&token, "folder-9").await.unwrap();
}

#[tokio::test]
async fn error_mapping_covers_auth_api_serialization_and_validation() {
    let server = MockServer::start().await;
    let client = start_client(&server);
    let token = SecretString::new("bearer-access-token");

    Mock::given(method("POST"))
        .and(path("/identity/connect/token"))
        .respond_with(ResponseTemplate::new(400).set_body_json(json!({
            "error": "invalid_grant",
            "error_description": "Username or password is incorrect. Try again."
        })))
        .expect(1)
        .mount(&server)
        .await;

    let auth_err = client.login(&make_login_request()).await.unwrap_err();
    assert!(matches!(auth_err, CoreError::Auth(ref m) if m.contains("incorrect")));
    assert!(!auth_err.to_string().contains("master-password-hash-b64"));

    server.reset().await;

    Mock::given(method("GET"))
        .and(path("/api/sync"))
        .respond_with(ResponseTemplate::new(401).set_body_json(json!({
            "Message": "Unauthorized"
        })))
        .expect(1)
        .mount(&server)
        .await;

    assert!(matches!(client.sync(&token).await, Err(CoreError::Auth(_))));

    server.reset().await;

    Mock::given(method("DELETE"))
        .and(path("/api/ciphers/missing"))
        .respond_with(ResponseTemplate::new(404).set_body_json(json!({
            "ErrorModel": {
                "Message": "Cipher doesn't exist",
                "Object": "error"
            },
            "Message": "Cipher doesn't exist",
            "Object": "error"
        })))
        .expect(1)
        .mount(&server)
        .await;

    let not_found = client.delete_cipher(&token, "missing").await.unwrap_err();
    assert!(matches!(
        not_found,
        CoreError::Api {
            status: 404,
            ref message
        } if message.contains("Cipher doesn't exist")
    ));

    server.reset().await;

    Mock::given(method("POST"))
        .and(path("/api/folders"))
        .respond_with(ResponseTemplate::new(422).set_body_json(json!({
            "ValidationErrors": {
                "Name": ["The Name field is required."]
            }
        })))
        .expect(1)
        .mount(&server)
        .await;

    let validation_err = client
        .create_folder(&token, &FolderRequest::new(""))
        .await
        .unwrap_err();
    assert!(matches!(
        validation_err,
        CoreError::Api {
            status: 422,
            ref message
        } if message.contains("Name field is required")
    ));

    server.reset().await;

    Mock::given(method("GET"))
        .and(path("/api/sync"))
        .respond_with(ResponseTemplate::new(500).set_body_string("upstream failure"))
        .expect(1)
        .mount(&server)
        .await;

    let server_err = client.sync(&token).await.unwrap_err();
    assert!(matches!(
        server_err,
        CoreError::Api {
            status: 500,
            ref message
        } if message == "upstream failure"
    ));
}

#[tokio::test]
async fn validation_and_serialization_errors_are_mapped() {
    let server = MockServer::start().await;
    let client = start_client(&server);
    let token = SecretString::new("bearer-access-token");

    Mock::given(method("GET"))
        .and(path("/api/sync"))
        .respond_with(ResponseTemplate::new(200).set_body_string("not-json"))
        .expect(1)
        .mount(&server)
        .await;

    assert!(matches!(
        client.sync(&token).await,
        Err(CoreError::Serialization(_))
    ));

    assert!(matches!(
        client.sync(&SecretString::new("")).await,
        Err(CoreError::InvalidInput(_))
    ));
    assert!(matches!(
        client.delete_cipher(&token, "   ").await,
        Err(CoreError::InvalidInput(_))
    ));
    assert!(matches!(
        client.delete_folder(&token, "").await,
        Err(CoreError::InvalidInput(_))
    ));
}

#[tokio::test]
async fn revision_date_returns_the_number_and_gives_up_after_three_seconds() {
    let server = MockServer::start().await;
    let client = start_client(&server);
    Mock::given(method("GET"))
        .and(path("/api/accounts/revision-date"))
        .and(header("authorization", "Bearer access-rev"))
        .respond_with(ResponseTemplate::new(200).set_body_string("1765000000123"))
        .expect(1)
        .mount(&server)
        .await;
    assert_eq!(
        client
            .revision_date(&SecretString::new("access-rev"))
            .await
            .unwrap(),
        1_765_000_000_123
    );

    server.reset().await;
    Mock::given(method("GET"))
        .and(path("/api/accounts/revision-date"))
        .respond_with(
            ResponseTemplate::new(200)
                .set_body_string("1")
                .set_delay(std::time::Duration::from_secs(10)),
        )
        .mount(&server)
        .await;
    let started = std::time::Instant::now();
    let result = client.revision_date(&SecretString::new("access-rev")).await;
    let elapsed = started.elapsed();
    assert!(matches!(result, Err(CoreError::Network(_))), "{result:?}");
    assert!(
        elapsed >= std::time::Duration::from_millis(2_900),
        "{elapsed:?}"
    );
    assert!(elapsed < std::time::Duration::from_secs(6), "{elapsed:?}");
}
