use crate::dispatch::SecretJson;
use crate::dispatch_json;
use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use rc_core::crypto::{EncString, KdfConfig, UserKey, derive_master_key, stretch_master_key};
use rc_core::secret::SecretString;
use serde_json::{Value, json};

fn invoke(method: &str, params: &Value) -> Value {
    let payload = json!({
        "method": method,
        "params": params,
    });
    let raw = dispatch_json(&payload.to_string());
    serde_json::from_str(&raw).unwrap()
}

fn enc(key: &UserKey, plaintext: &str) -> String {
    EncString::encrypt(plaintext.as_bytes(), key.as_symmetric_key())
        .unwrap()
        .to_string()
}

fn sample_sync_json(user_key: &UserKey) -> Value {
    json!({
        "object": "sync",
        "futureSyncProp": "kept",
        "profile": {
            "object": "profile",
            "id": "user-1",
            "name": "Alice",
            "email": "alice@example.com",
            "emailVerified": true,
            "premium": true,
            "kdf": 0,
            "kdfIterations": 600_000,
            "key": "2.wrapped|key|mac"
        },
        "folders": [
            {
                "object": "folder",
                "id": "folder-1",
                "name": enc(user_key, "Work"),
                "creationDate": "2026-01-01T00:00:00Z",
                "revisionDate": "2026-01-02T00:00:00Z"
            }
        ],
        "collections": [],
        "ciphers": [
            {
                "object": "cipher",
                "id": "cipher-1",
                "folderId": "folder-1",
                "type": 1,
                "name": enc(user_key, "GitHub"),
                "notes": enc(user_key, "Initial note"),
                "favorite": true,
                "reprompt": 0,
                "revisionDate": "2026-02-01T12:00:00Z",
                "creationDate": "2026-01-01T00:00:00Z",
                "fields": [
                    {
                        "name": enc(user_key, "Token"),
                        "value": enc(user_key, "ghp_secret"),
                        "type": 1,
                        "linkedId": null,
                        "futureFieldProp": "field-extra-kept"
                    }
                ],
                "login": {
                    "username": enc(user_key, "octocat"),
                    "password": enc(user_key, "OLD_PASSWORD_123"),
                    "totp": enc(user_key, "GEZDGNBVGY3TQOJQ"),
                    "passwordRevisionDate": "2026-01-20T00:00:00Z",
                    "uris": [
                        {
                            "uri": enc(user_key, "https://github.com/login"),
                            "match": 0,
                            "uriChecksum": enc(user_key, "sum-1"),
                            "futureUriProp": "uri-extra-kept"
                        }
                    ],
                    "fido2Credentials": [
                        {
                            "credentialId": enc(user_key, "cred-1"),
                            "keyValue": enc(user_key, "priv-key"),
                            "futurePasskeyMeta": { "transports": ["internal"] }
                        }
                    ],
                    "futureLoginProp": "login-extra-kept"
                },
                "passwordHistory": [
                    {
                        "password": enc(user_key, "OLDER_PW"),
                        "lastUsedDate": "2026-01-05T00:00:00Z",
                        "futureHistoryMeta": "history-kept"
                    }
                ],
                "futureCipherProp": "cipher-extra-kept"
            }
        ]
    })
}

#[test]
fn version_returns_package_version() {
    let resp = invoke("version", &json!({}));
    assert_eq!(resp["ok"], json!(true));
    assert_eq!(resp["result"]["version"], json!(rc_core::version()));

    let no_params: Value = serde_json::from_str(&dispatch_json(r#"{"method":"version"}"#)).unwrap();
    assert_eq!(no_params["ok"], json!(true));
    assert_eq!(no_params["result"]["version"], json!(rc_core::version()));
}

#[test]
fn derive_login_proof_supports_pbkdf2_and_argon2id_and_matches_golden_vectors() {
    let pbkdf2 = invoke(
        "deriveLoginProof",
        &json!({
            "email": "  Alice.Example@Bitwarden.COM \n",
            "masterPassword": "correct horse battery staple",
            "kdf": { "type": "pbkdf2", "iterations": 5000 }
        }),
    );
    assert_eq!(pbkdf2["ok"], json!(true));
    assert_eq!(
        pbkdf2["result"]["masterPasswordHash"],
        json!("fQv7aTY1M8PdzmmzAnCfcsxc3xUXI5Ea0nlHraNhoWY=")
    );
    let stretched = STANDARD
        .decode(pbkdf2["result"]["stretchedKey"].as_str().unwrap())
        .unwrap();
    assert_eq!(stretched.len(), 64);

    let argon2 = invoke(
        "deriveLoginProof",
        &json!({
            "email": "  Bob@Example.ORG  ",
            "masterPassword": "argon2-master-password",
            "kdf": { "kdf": 1, "kdfIterations": 2, "kdfMemory": 16, "kdfParallelism": 2 }
        }),
    );
    assert_eq!(argon2["ok"], json!(true));
    assert_eq!(
        argon2["result"]["masterPasswordHash"],
        json!("s/xKrfetpFm1gmb9qeQLVDAgjrHr4kM3+TbCQVLCBdU=")
    );
}

#[test]
fn unlock_with_keys_decrypts_user_key_and_validates_verifier() {
    let pw = SecretString::new("unlock-test-password");
    let kdf = KdfConfig::Pbkdf2 { iterations: 5000 };
    let mk = derive_master_key(&pw, "alice@example.com", kdf).unwrap();
    let stretched = stretch_master_key(&mk).unwrap();
    let user_key = UserKey::generate().unwrap();
    let protected = user_key.encrypt(&stretched).unwrap().to_string();

    let unlocked = invoke(
        "unlockWithKeys",
        &json!({
            "stretchedKey": STANDARD.encode(stretched.as_bytes()),
            "protectedKey": protected
        }),
    );
    assert_eq!(unlocked["ok"], json!(true));
    let returned_uk = unlocked["result"]["userKey"].as_str().unwrap();
    assert_eq!(returned_uk, STANDARD.encode(user_key.as_bytes()));
    let verifier = unlocked["result"]["verifier"].as_str().unwrap();
    assert!(verifier.starts_with("2."));
    assert_eq!(unlocked["result"]["state"]["userKey"], json!(returned_uk));
    assert_eq!(unlocked["result"]["state"]["verifier"], json!(verifier));

    let re_verified = invoke(
        "unlockWithKeys",
        &json!({
            "stretchedKey": STANDARD.encode(stretched.as_bytes()),
            "protectedKey": protected,
            "verifier": verifier
        }),
    );
    assert_eq!(re_verified["ok"], json!(true));

    let wrong_user_key = UserKey::generate().unwrap();
    let wrong_protected = wrong_user_key.encrypt(&stretched).unwrap().to_string();
    let mismatch = invoke(
        "unlockWithKeys",
        &json!({
            "stretchedKey": STANDARD.encode(stretched.as_bytes()),
            "protectedKey": wrong_protected,
            "verifier": verifier
        }),
    );
    assert_eq!(mismatch["ok"], json!(false));
    assert_eq!(mismatch["error"]["code"], json!("auth"));
}

#[test]
fn decrypt_sync_payload_and_encrypt_new_item_work() {
    let user_key = UserKey::generate().unwrap();
    let user_key_b64 = STANDARD.encode(user_key.as_bytes());
    let sync_json = sample_sync_json(&user_key);

    let decrypted = invoke(
        "decryptSyncPayload",
        &json!({
            "userKey": user_key_b64,
            "sync": sync_json
        }),
    );
    assert_eq!(decrypted["ok"], json!(true));
    assert_eq!(
        decrypted["result"]["profile"]["email"],
        json!("alice@example.com")
    );
    assert_eq!(decrypted["result"]["folders"][0]["name"], json!("Work"));
    assert_eq!(decrypted["result"]["items"][0]["name"], json!("GitHub"));
    assert_eq!(
        decrypted["result"]["items"][0]["login"]["username"],
        json!("octocat")
    );
    assert_eq!(
        decrypted["result"]["items"][0]["login"]["password"],
        json!("OLD_PASSWORD_123")
    );

    let created_req = invoke(
        "encryptNewItem",
        &json!({
            "userKey": user_key_b64,
            "item": {
                "cipherType": 1,
                "folderId": "folder-1",
                "name": "Example",
                "favorite": false,
                "login": {
                    "username": "user@example.com",
                    "password": "NEW_ITEM_PASSWORD",
                    "uris": [{ "uri": "https://example.com", "matchType": 0 }]
                }
            }
        }),
    );
    assert_eq!(created_req["ok"], json!(true));
    assert_eq!(created_req["result"]["cipherRequest"]["type"], json!(1));
    assert_ne!(
        created_req["result"]["cipherRequest"]["name"],
        json!("Example")
    );
}

#[test]
fn encrypt_update_item_preserves_unknown_fields_and_password_history() {
    let user_key = UserKey::generate().unwrap();
    let user_key_b64 = STANDARD.encode(user_key.as_bytes());
    let sync_json = sample_sync_json(&user_key);
    let decrypted = invoke(
        "decryptSyncPayload",
        &json!({
            "userKey": user_key_b64,
            "sync": sync_json
        }),
    );
    assert_eq!(decrypted["ok"], json!(true));

    let mut updated_item = decrypted["result"]["items"][0].clone();
    updated_item["login"]["password"] = json!("ROTATED_PASSWORD_456");

    let updated_req = invoke(
        "encryptUpdateItem",
        &json!({
            "userKey": user_key_b64,
            "existingCipher": sync_json["ciphers"][0],
            "item": updated_item,
            "nowUnixSecs": 1_770_000_000_u64
        }),
    );
    assert_eq!(updated_req["ok"], json!(true));
    let req_obj = &updated_req["result"]["cipherRequest"];
    assert_eq!(req_obj["futureCipherProp"], json!("cipher-extra-kept"));
    assert_eq!(
        req_obj["login"]["futureLoginProp"],
        json!("login-extra-kept")
    );
    assert_eq!(
        req_obj["login"]["uris"][0]["futureUriProp"],
        json!("uri-extra-kept")
    );
    assert!(req_obj["login"]["uris"][0]["uriChecksum"].is_string());
    assert_eq!(
        req_obj["login"]["fido2Credentials"][0]["futurePasskeyMeta"],
        json!({ "transports": ["internal"] })
    );
    assert_eq!(
        req_obj["fields"][0]["futureFieldProp"],
        json!("field-extra-kept")
    );
    assert_eq!(
        req_obj["passwordHistory"][0]["futureHistoryMeta"],
        json!("history-kept")
    );
    assert_eq!(req_obj["passwordHistory"].as_array().unwrap().len(), 2);
    assert_eq!(
        req_obj["lastKnownRevisionDate"],
        json!("2026-02-01T12:00:00Z")
    );
    assert_eq!(
        req_obj["login"]["passwordRevisionDate"],
        json!("2026-02-02T02:40:00Z")
    );
}

#[test]
fn uri_matching_and_search_items_work() {
    let github = json!({
        "id": "1",
        "cipherType": 1,
        "name": "GitHub",
        "favorite": false,
        "login": {
            "username": "octo",
            "uris": [{ "uri": "https://github.com/login", "matchType": 0 }]
        }
    });
    let gitlab = json!({
        "id": "2",
        "cipherType": 1,
        "name": "GitLab",
        "favorite": true,
        "login": {
            "username": "tanuki",
            "uris": [{ "uri": "https://gitlab.com/users/sign_in", "matchType": 0 }]
        }
    });
    let items = json!([gitlab, github]);

    let matched = invoke(
        "matchingItems",
        &json!({
            "targetUri": "https://gist.github.com/octocat",
            "items": items
        }),
    );
    assert_eq!(matched["ok"], json!(true));
    assert_eq!(matched["result"]["items"].as_array().unwrap().len(), 1);
    assert_eq!(matched["result"]["items"][0]["id"], json!("1"));

    let searched = invoke(
        "searchItems",
        &json!({
            "items": items,
            "query": "git",
            "contextUri": "https://gist.github.com/",
            "frecency": {
                "1": { "useCount": 5, "lastUsedUnixSecs": 1_700_000_000 }
            },
            "nowUnixSecs": 1_700_000_100
        }),
    );
    assert_eq!(searched["ok"], json!(true));
    assert_eq!(searched["result"]["hits"].as_array().unwrap().len(), 2);
    assert_eq!(searched["result"]["hits"][0]["item"]["id"], json!("1"));
    assert_eq!(searched["result"]["hits"][0]["domainMatched"], json!(true));
}

#[test]
fn totp_and_generators_work() {
    let totp = invoke(
        "generateTotp",
        &json!({
            "rawSecret": "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ",
            "timestampSecs": 59
        }),
    );
    assert_eq!(totp["ok"], json!(true));
    assert_eq!(totp["result"]["code"], json!("287082"));
    assert_eq!(totp["result"]["period"], json!(30));
    assert_eq!(totp["result"]["remainingSecs"], json!(1));

    let pw = invoke(
        "generatePassword",
        &json!({
            "length": 20,
            "uppercase": { "enabled": true, "minCount": 2 },
            "lowercase": { "enabled": true, "minCount": 2 },
            "digits": { "enabled": true, "minCount": 2 },
            "symbols": { "enabled": true, "minCount": 2 },
            "excludeAmbiguous": true
        }),
    );
    assert_eq!(pw["ok"], json!(true));
    assert_eq!(pw["result"]["password"].as_str().unwrap().len(), 20);

    let phrase = invoke(
        "generatePassphrase",
        &json!({
            "wordCount": 4,
            "separator": ".",
            "capitalize": true,
            "includeNumber": true
        }),
    );
    assert_eq!(phrase["ok"], json!(true));
    assert_eq!(
        phrase["result"]["passphrase"]
            .as_str()
            .unwrap()
            .split('.')
            .count(),
        4
    );
}

#[test]
fn watchtower_operations_work() {
    let report = invoke(
        "analyzeVault",
        &json!({
            "items": [
                {
                    "id": "a",
                    "cipherType": 1,
                    "name": "Weak A",
                    "login": { "username": "alice", "password": "password" }
                },
                {
                    "id": "b",
                    "cipherType": 1,
                    "name": "Weak B",
                    "login": { "username": "bob", "password": "password" }
                }
            ]
        }),
    );
    assert_eq!(report["ok"], json!(true));
    assert_eq!(report["result"]["report"]["totalLogins"], json!(2));
    assert_eq!(
        report["result"]["report"]["weakPasswords"]
            .as_array()
            .unwrap()
            .len(),
        2
    );
    assert_eq!(
        report["result"]["report"]["reusedPasswordGroups"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    assert_eq!(report["result"]["report"]["reusedItemCount"], json!(2));
}

#[test]
fn passkey_create_list_assert_and_counter_persistence_work() {
    let user_key = UserKey::generate().unwrap();
    let user_key_b64 = STANDARD.encode(user_key.as_bytes());
    let challenge_b64 = rc_core::passkey::encode_base64url(b"wasm-unit-challenge");
    let user_handle_b64 = rc_core::passkey::encode_base64url(b"wasm-user-handle-42");

    let created = invoke(
        "createPasskey",
        &json!({
            "rpId": "example.com",
            "rpName": "Example",
            "userHandle": user_handle_b64,
            "userName": "alice@example.com",
            "userDisplayName": "Alice",
            "challenge": challenge_b64,
            "origin": "https://login.example.com",
            "pubKeyCredParams": [-7],
            "nowUnixSecs": 1_770_000_000_u64,
            "userKey": user_key_b64
        }),
    );
    assert_eq!(created["ok"], json!(true));
    assert_eq!(created["result"]["algorithm"], json!(-7));
    assert_eq!(created["result"]["credential"]["counter"], json!("0"));
    assert!(
        created["result"]["cipherRequest"]["name"]
            .as_str()
            .unwrap()
            .starts_with("2.")
    );

    let mut cipher_json = created["result"]["cipherRequest"].clone();
    cipher_json["id"] = json!("cipher-wasm-pk-1");
    cipher_json["revisionDate"] = json!("2026-05-01T00:00:00Z");

    let decrypted = invoke(
        "decryptSyncPayload",
        &json!({
            "userKey": user_key_b64,
            "sync": { "object": "sync", "folders": [], "collections": [], "ciphers": [cipher_json] }
        }),
    );
    assert_eq!(decrypted["ok"], json!(true));
    let mut items = decrypted["result"]["items"].clone();
    items[0]["login"]["fido2Credentials"][0]["counter"] = json!("3");

    let listed = invoke(
        "listPasskeysForRp",
        &json!({
            "items": items,
            "rpId": "app.example.com"
        }),
    );
    assert_eq!(listed["ok"], json!(true));
    assert_eq!(listed["result"]["passkeys"].as_array().unwrap().len(), 0);

    let listed = invoke(
        "listPasskeysForRp",
        &json!({
            "items": items,
            "rpId": "example.com"
        }),
    );
    assert_eq!(listed["ok"], json!(true));
    assert_eq!(listed["result"]["passkeys"].as_array().unwrap().len(), 1);
    let raw_id = listed["result"]["passkeys"][0]["rawId"]
        .as_str()
        .unwrap()
        .to_owned();

    let auth_challenge = rc_core::passkey::encode_base64url(b"wasm-auth-challenge");
    let asserted = invoke(
        "assertPasskey",
        &json!({
            "items": items,
            "rpId": "example.com",
            "credentialId": raw_id,
            "challenge": auth_challenge,
            "origin": "https://app.example.com",
            "existingCipher": cipher_json,
            "userKey": user_key_b64,
            "nowUnixSecs": 1_770_000_100_u64
        }),
    );
    assert_eq!(asserted["ok"], json!(true));
    assert_eq!(asserted["result"]["counterUpdated"], json!(true));
    assert_eq!(asserted["result"]["credential"]["counter"], json!("4"));
    assert_eq!(
        asserted["result"]["updatedItem"]["login"]["fido2Credentials"][0]["counter"],
        json!("4")
    );
    assert!(
        asserted["result"]["cipherRequest"]["login"]["fido2Credentials"][0]["counter"].is_string()
    );

    let verified = invoke(
        "verifyPasskeySignature",
        &json!({
            "publicKeyCose": created["result"]["publicKeyCose"],
            "authenticatorData": asserted["result"]["authenticatorData"],
            "clientDataJson": asserted["result"]["clientDataJson"],
            "signature": asserted["result"]["signature"]
        }),
    );
    assert_eq!(verified["ok"], json!(true));
    assert_eq!(verified["result"]["valid"], json!(true));
}

#[test]
fn errors_never_leak_secrets_or_keys() {
    let canary_pw = "CANARY_MASTER_PASSWORD_SECRET_999";
    let canary_key = "CANARY_STRETCHED_KEY_SECRET_888!";
    let canary_totp = "CANARY_TOTP_SECRET_0189";
    let canary_passkey_key = "CANARY_PASSKEY_PRIV_777";

    let bad_inputs = [
        format!(
            r#"{{"method":"deriveLoginProof","params":{{"email":"a@b.com","masterPassword":"{canary_pw}","kdf":"bad"}}}}"#
        ),
        format!(
            r#"{{"method":"unlockWithKeys","params":{{"stretchedKey":"{canary_key}","protectedKey":"not-enc"}}}}"#
        ),
        format!(
            r#"{{"method":"decryptSyncPayload","params":{{"userKey":"{canary_key}","sync":"not-json"}}}}"#
        ),
        format!(
            r#"{{"method":"generateTotp","params":{{"rawSecret":"{canary_totp}","timestampSecs":59}}}}"#
        ),
        format!(
            r#"{{"method":"assertPasskey","params":{{"rpId":"example.com","challenge":"Y2hhbGxlbmdl","credential":{{"credentialId":"a2e10494-af23-400c-8146-23234e1830ed","keyType":"public-key","keyAlgorithm":"ECDSA","keyCurve":"P-256","keyValue":"{canary_passkey_key}","rpId":"example.com"}}}}}}"#
        ),
        format!(r#"not valid json with "{canary_pw}" and "{canary_key}""#),
    ];

    for raw in bad_inputs {
        let resp_raw = dispatch_json(&raw);
        let resp: Value = serde_json::from_str(&resp_raw).unwrap();
        assert_eq!(resp["ok"], json!(false));
        assert!(!resp_raw.contains(canary_pw));
        assert!(!resp_raw.contains(canary_key));
        assert!(!resp_raw.contains(canary_totp));
        assert!(!resp_raw.contains(canary_passkey_key));
    }
}

#[test]
fn derive_login_proof_refuses_weak_kdf_parameters() {
    for kdf in [
        json!({ "type": "pbkdf2", "iterations": 4999 }),
        json!({ "type": "argon2id", "iterations": 1, "memoryMb": 16, "parallelism": 1 }),
        json!({ "type": "argon2id", "iterations": 2, "memoryMb": 8, "parallelism": 1 }),
        json!({ "kdf": 0, "kdfIterations": 1 }),
    ] {
        let resp = invoke(
            "deriveLoginProof",
            &json!({ "email": "a@b.com", "masterPassword": "pw", "kdf": kdf }),
        );
        assert_eq!(resp["ok"], json!(false));
    }
    let resp = invoke(
        "deriveLoginProof",
        &json!({
            "email": "a@b.com",
            "masterPassword": "pw",
            "kdf": { "type": "pbkdf2", "iterations": 5000 }
        }),
    );
    assert_eq!(resp["ok"], json!(true));
}

#[test]
fn passkey_requests_reject_client_data_hash_and_missing_origin() {
    let user_handle_b64 = rc_core::passkey::encode_base64url(b"wasm-user-handle-42");
    let challenge_b64 = rc_core::passkey::encode_base64url(b"wasm-unit-challenge");
    let hash_b64 = rc_core::passkey::encode_base64url(&[7_u8; 32]);

    let with_hash = invoke(
        "createPasskey",
        &json!({
            "rpId": "example.com",
            "userHandle": user_handle_b64,
            "userName": "alice@example.com",
            "clientDataHash": hash_b64,
            "origin": "https://example.com",
            "pubKeyCredParams": [-7]
        }),
    );
    assert_eq!(with_hash["ok"], json!(false));

    let without_origin = invoke(
        "createPasskey",
        &json!({
            "rpId": "example.com",
            "userHandle": user_handle_b64,
            "userName": "alice@example.com",
            "challenge": challenge_b64,
            "pubKeyCredParams": [-7]
        }),
    );
    assert_eq!(without_origin["ok"], json!(false));

    let asserted = invoke(
        "assertPasskey",
        &json!({
            "rpId": "example.com",
            "credential": {
                "credentialId": "a2e10494-af23-400c-8146-23234e1830ed",
                "keyType": "public-key",
                "keyAlgorithm": "ECDSA",
                "keyCurve": "P-256",
                "keyValue": "AAAA",
                "rpId": "example.com"
            },
            "clientDataHash": hash_b64
        }),
    );
    assert_eq!(asserted["ok"], json!(false));
    assert!(
        asserted["error"]["message"]
            .as_str()
            .unwrap_or_default()
            .contains("clientDataHash")
    );
}

#[test]
fn create_passkey_excluded_credential_on_target_item_is_detected() {
    let user_key = UserKey::generate().unwrap();
    let user_key_b64 = STANDARD.encode(user_key.as_bytes());
    let user_handle_b64 = rc_core::passkey::encode_base64url(b"wasm-user-handle-42");
    let challenge_b64 = rc_core::passkey::encode_base64url(b"wasm-unit-challenge");

    let created = invoke(
        "createPasskey",
        &json!({
            "rpId": "example.com",
            "userHandle": user_handle_b64,
            "userName": "alice@example.com",
            "challenge": challenge_b64,
            "origin": "https://example.com",
            "pubKeyCredParams": [-7],
            "nowUnixSecs": 1_770_000_000_u64,
            "userKey": user_key_b64
        }),
    );
    assert_eq!(created["ok"], json!(true));
    let credential_id = created["result"]["id"].as_str().unwrap().to_owned();

    let mut cipher_json = created["result"]["cipherRequest"].clone();
    cipher_json["id"] = json!("cipher-wasm-pk-1");
    cipher_json["revisionDate"] = json!("2026-05-01T00:00:00Z");
    let decrypted = invoke(
        "decryptSyncPayload",
        &json!({
            "userKey": user_key_b64,
            "sync": { "object": "sync", "folders": [], "collections": [], "ciphers": [cipher_json] }
        }),
    );
    let target_item = decrypted["result"]["items"][0].clone();

    let excluded = invoke(
        "createPasskey",
        &json!({
            "rpId": "example.com",
            "userHandle": user_handle_b64,
            "userName": "alice@example.com",
            "challenge": challenge_b64,
            "origin": "https://example.com",
            "pubKeyCredParams": [-7],
            "excludeCredentials": [credential_id],
            "targetItem": target_item
        }),
    );
    assert_eq!(excluded["ok"], json!(false));
    assert_eq!(excluded["error"]["code"], json!("conflict"));

    let other_rp = invoke(
        "createPasskey",
        &json!({
            "rpId": "other.example.com",
            "userHandle": user_handle_b64,
            "userName": "alice@example.com",
            "challenge": challenge_b64,
            "origin": "https://other.example.com",
            "pubKeyCredParams": [-7],
            "excludeCredentials": [credential_id],
            "targetItem": target_item
        }),
    );
    assert_eq!(other_rp["ok"], json!(true));
}

#[test]
fn secret_json_redacts_debug_and_roundtrips_through_serde() {
    let secret = SecretJson::from_bytes_base64(&[1, 2, 3, 4, 5]);
    assert_eq!(format!("{secret:?}"), "[REDACTED]");
    assert_eq!(&*secret, "AQIDBAU=");
    let json = serde_json::to_string(&secret).unwrap();
    assert_eq!(json, "\"AQIDBAU=\"");
    let parsed: SecretJson = serde_json::from_str(&json).unwrap();
    assert_eq!(&*parsed, "AQIDBAU=");
}

fn marked_login(id: &str, name: &str, expiry: Option<&str>) -> Value {
    let mut fields = vec![json!({
        "name": "Real Coffee kind",
        "fieldType": 0,
        "value": "api-credential"
    })];
    if let Some(expiry) = expiry {
        fields.push(json!({ "name": "Expires", "fieldType": 0, "value": expiry }));
    }
    json!({
        "id": id,
        "cipherType": 1,
        "name": name,
        "fields": fields,
        "login": {
            "username": "svc",
            "password": "tok",
            "uris": [{ "uri": "https://api.example.com", "matchType": 0 }]
        }
    })
}

fn items_through_search(items: &Value) -> Value {
    let searched = invoke("searchItems", &json!({ "items": items, "query": "" }));
    assert_eq!(searched["ok"], json!(true));
    let hits = searched["result"]["hits"].as_array().unwrap();
    Value::Array(hits.iter().map(|hit| hit["item"].clone()).collect())
}

#[test]
fn item_json_carries_api_credential_markers() {
    let plain = json!({
        "id": "p",
        "cipherType": 1,
        "name": "Plain",
        "login": {
            "username": "u",
            "password": "pw",
            "uris": [{ "uri": "https://api.example.com", "matchType": 0 }]
        }
    });
    let items = items_through_search(&json!([
        marked_login("m", "Marked", Some("2026-12-31")),
        marked_login("n", "NoExpiry", None),
        plain
    ]));
    let by_id = |id: &str| {
        items
            .as_array()
            .unwrap()
            .iter()
            .find(|item| item["id"] == json!(id))
            .unwrap()
            .clone()
    };
    assert_eq!(by_id("m")["isApiCredential"], json!(true));
    assert_eq!(by_id("m")["apiCredentialExpiry"], json!("2026-12-31"));
    assert_eq!(by_id("n")["isApiCredential"], json!(true));
    assert_eq!(by_id("n")["apiCredentialExpiry"], Value::Null);
    assert_eq!(by_id("p")["isApiCredential"], json!(false));
    assert_eq!(by_id("p")["apiCredentialExpiry"], Value::Null);
}

#[test]
fn incoming_derived_api_credential_fields_are_ignored() {
    let forged = json!({
        "id": "f",
        "cipherType": 1,
        "name": "Forged",
        "isApiCredential": true,
        "apiCredentialExpiry": "2026-01-01",
        "login": {
            "username": "u",
            "password": "pw",
            "uris": [{ "uri": "https://api.example.com", "matchType": 0 }]
        }
    });
    let items = items_through_search(&json!([forged]));
    assert_eq!(items[0]["isApiCredential"], json!(false));
    assert_eq!(items[0]["apiCredentialExpiry"], Value::Null);
}

#[test]
fn new_api_credential_builder_round_trips() {
    let built = invoke(
        "newApiCredential",
        &json!({
            "name": "Stripe",
            "login": {
                "username": "svc",
                "password": "tok",
                "uris": [{ "uri": "https://api.example.com", "matchType": 0 }]
            },
            "expiry": "2027-03-04",
            "extraFields": [{ "name": "Scope", "fieldType": 0, "value": "read" }]
        }),
    );
    assert_eq!(built["ok"], json!(true));
    let mut item = built["result"]["item"].clone();
    assert_eq!(item["name"], json!("Stripe"));
    assert_eq!(item["cipherType"], json!(1));
    item["id"] = json!("built");
    let items = items_through_search(&json!([item]));
    assert_eq!(items[0]["isApiCredential"], json!(true));
    assert_eq!(items[0]["apiCredentialExpiry"], json!("2027-03-04"));
    assert!(
        items[0]["fields"]
            .as_array()
            .unwrap()
            .iter()
            .any(|f| f["name"] == json!("Scope") && f["value"] == json!("read"))
    );
}

#[test]
fn new_api_credential_builder_without_expiry_and_with_bad_expiry() {
    let login = json!({ "username": "svc", "password": "tok" });
    let built = invoke(
        "newApiCredential",
        &json!({ "name": "NoExpiry", "login": login }),
    );
    assert_eq!(built["ok"], json!(true));
    let mut item = built["result"]["item"].clone();
    item["id"] = json!("x");
    item["login"]["uris"] = json!([{ "uri": "https://api.example.com", "matchType": 0 }]);
    let items = items_through_search(&json!([item]));
    assert_eq!(items[0]["isApiCredential"], json!(true));
    assert_eq!(items[0]["apiCredentialExpiry"], Value::Null);

    for bad in ["2027-02-30", "tomorrow", ""] {
        let rejected = invoke(
            "newApiCredential",
            &json!({ "name": "Bad", "login": login, "expiry": bad }),
        );
        assert_eq!(rejected["ok"], json!(false), "{bad}");
    }
}

#[test]
fn analyze_vault_with_today_lists_expiring_credentials() {
    let items = json!([
        marked_login("soon", "Soon", Some("2026-12-20")),
        marked_login("later", "Later", Some("2027-12-20")),
        marked_login("past", "Past", Some("2026-12-01"))
    ]);
    let report = invoke(
        "analyzeVault",
        &json!({ "items": items, "today": "2026-12-11" }),
    );
    assert_eq!(report["ok"], json!(true));
    let expiring = report["result"]["report"]["expiringCredentials"]
        .as_array()
        .unwrap();
    let ids: Vec<&str> = expiring
        .iter()
        .map(|entry| entry["itemId"].as_str().unwrap())
        .collect();
    assert_eq!(ids, ["past", "soon"]);
    assert_eq!(expiring[1]["itemName"], json!("Soon"));
    assert_eq!(expiring[1]["username"], json!("svc"));
    assert_eq!(expiring[1]["expiry"], json!("2026-12-20"));
}

#[test]
fn analyze_vault_without_today_has_no_expiring_credentials() {
    let items = json!([marked_login("soon", "Soon", Some("2026-12-20"))]);
    let report = invoke("analyzeVault", &json!({ "items": items }));
    assert_eq!(report["ok"], json!(true));
    assert_eq!(report["result"]["report"]["expiringCredentials"], json!([]));
}

#[test]
fn analyze_vault_refuses_invalid_today() {
    for bad in ["2026-13-01", "today", ""] {
        let report = invoke("analyzeVault", &json!({ "items": [], "today": bad }));
        assert_eq!(report["ok"], json!(false), "{bad}");
    }
}
