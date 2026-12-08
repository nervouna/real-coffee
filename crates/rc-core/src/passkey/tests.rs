use super::*;
use crate::crypto::UserKey;
use crate::model::{CipherType, NewVaultItem, VaultItem, VaultLogin, VaultLoginUri};
use crate::vault::codec::{decrypt_cipher, encrypt_new_item, encrypt_update_item_at};
use ciborium::value::Value;
use p256::ecdsa::SigningKey as P256SigningKey;
use p256::pkcs8::DecodePrivateKey;
use sha2::{Digest, Sha256};
use uuid::Uuid;

fn sample_create_request(
    rp_id: &str,
    origin: Option<&str>,
    algs: Vec<i64>,
) -> CreatePasskeyRequest {
    CreatePasskeyRequest {
        rp_id: rp_id.to_owned(),
        rp_name: Some("Example App".to_owned()),
        user_handle: SecretBytes::new(b"user-id-bytes-123".to_vec()),
        user_name: "alice@example.com".to_owned(),
        user_display_name: Some("Alice Example".to_owned()),
        client_data: ClientDataInput::BuildFromChallenge {
            challenge: b"create-challenge-32-bytes-long!!".to_vec(),
            origin: Some(origin.map_or_else(|| format!("https://{rp_id}"), str::to_owned)),
            cross_origin: false,
        },
        pub_key_cred_params: algs,
        discoverable: true,
        user_verified: true,
        creation_date: Some("2026-05-01T00:00:00Z".to_owned()),
    }
}

fn cbor_map_get<'a>(map: &'a [(Value, Value)], key: &Value) -> Option<&'a Value> {
    map.iter().find(|(k, _)| k == key).map(|(_, v)| v)
}

fn login_item_with_passkeys(
    id: &str,
    name: &str,
    favorite: bool,
    deleted: bool,
    creds: Vec<VaultFido2Credential>,
) -> VaultItem {
    VaultItem {
        id: id.to_owned(),
        organization_id: None,
        folder_id: None,
        cipher_type: CipherType::LOGIN,
        name: name.to_owned(),
        notes: None,
        favorite,
        reprompt: None,
        fields: Vec::new(),
        login: Some(VaultLogin {
            username: Some("alice@example.com".to_owned()),
            password: None,
            totp: None,
            uris: vec![VaultLoginUri {
                uri: Some("https://example.com".to_owned()),
                match_type: None,
            }],
            password_revision_date: None,
            fido2_credentials: creds,
        }),
        secure_note: None,
        card: None,
        identity: None,
        ssh_key: None,
        password_history: Vec::new(),
        collection_ids: Vec::new(),
        revision_date: Some("2026-05-01T00:00:00Z".to_owned()),
        creation_date: Some("2026-05-01T00:00:00Z".to_owned()),
        deleted_date: deleted.then(|| "2026-05-02T00:00:00Z".to_owned()),
    }
}

#[test]
fn create_es256_passkey_produces_valid_bitwarden_credential_and_cbor_attestation() {
    let req = sample_create_request("example.com", Some("https://login.example.com"), vec![-7]);
    let created = create_passkey(&req).unwrap();

    assert_eq!(created.algorithm, PasskeyAlgorithm::Es256);
    assert_eq!(created.credential.key_type.as_deref(), Some("public-key"));
    assert_eq!(created.credential.key_algorithm.as_deref(), Some("ECDSA"));
    assert_eq!(created.credential.key_curve.as_deref(), Some("P-256"));
    assert_eq!(created.credential.rp_id.as_deref(), Some("example.com"));
    assert_eq!(created.credential.rp_name.as_deref(), Some("Example App"));
    assert_eq!(
        created.credential.user_name.as_deref(),
        Some("alice@example.com")
    );
    assert_eq!(
        created.credential.user_display_name.as_deref(),
        Some("Alice Example")
    );
    assert_eq!(created.credential.counter.as_deref(), Some("0"));
    assert_eq!(created.credential.discoverable.as_deref(), Some("true"));
    assert_eq!(
        created.credential.creation_date.as_deref(),
        Some("2026-05-01T00:00:00Z")
    );

    let uuid_str = created.credential.credential_id.as_deref().unwrap();
    let parsed_uuid = Uuid::parse_str(uuid_str).unwrap();
    assert_eq!(parsed_uuid.as_bytes(), created.credential_id_raw.as_slice());
    assert_eq!(
        created.credential_id_b64,
        encode_base64url(&created.credential_id_raw)
    );

    let key_b64 = created
        .credential
        .key_value
        .as_ref()
        .unwrap()
        .expose_secret();
    let pkcs8_der = decode_base64url(key_b64).unwrap();
    assert!(P256SigningKey::from_pkcs8_der(&pkcs8_der).is_ok());

    let cred_debug = format!("{:?}", created.credential);
    assert!(!cred_debug.contains(key_b64));
    assert!(
        !cred_debug.contains(
            created
                .credential
                .user_handle
                .as_ref()
                .unwrap()
                .expose_secret()
        )
    );

    let client_data: serde_json::Value = serde_json::from_slice(&created.client_data_json).unwrap();
    assert_eq!(client_data["type"], "webauthn.create");
    assert_eq!(
        client_data["challenge"],
        encode_base64url(b"create-challenge-32-bytes-long!!")
    );
    assert_eq!(client_data["origin"], "https://login.example.com");
    assert_eq!(client_data["crossOrigin"], false);
    assert_es256_attestation_cbor(&created);
}

fn assert_es256_attestation_cbor(created: &CreatePasskeyResult) {
    let att_val: Value = ciborium::de::from_reader(created.attestation_object.as_slice()).unwrap();
    let att_map = att_val.as_map().unwrap();
    assert_eq!(
        cbor_map_get(att_map, &Value::Text("fmt".to_owned())).and_then(Value::as_text),
        Some("none")
    );
    let att_stmt = cbor_map_get(att_map, &Value::Text("attStmt".to_owned()))
        .and_then(Value::as_map)
        .unwrap();
    assert_eq!(att_stmt.as_slice(), []);
    let auth_data = cbor_map_get(att_map, &Value::Text("authData".to_owned()))
        .and_then(Value::as_bytes)
        .unwrap();
    assert_eq!(auth_data, &created.authenticator_data);

    let expected_rp_hash = Sha256::digest(b"example.com");
    assert_eq!(&auth_data[..32], expected_rp_hash.as_slice());
    assert_eq!(auth_data[32], 0x5d);
    assert_eq!(&auth_data[33..37], &[0, 0, 0, 0]);
    assert_eq!(&auth_data[37..53], &BITWARDEN_AAGUID);
    assert_eq!(u16::from_be_bytes([auth_data[53], auth_data[54]]), 16);
    assert_eq!(&auth_data[55..71], created.credential_id_raw.as_slice());

    let cose_bytes = &auth_data[71..];
    assert_eq!(cose_bytes, created.public_key_cose.as_slice());
    let cose_val: Value = ciborium::de::from_reader(cose_bytes).unwrap();
    let cose_map = cose_val.as_map().unwrap();
    assert_eq!(
        cbor_map_get(cose_map, &Value::Integer(1.into())).and_then(Value::as_integer),
        Some(2.into())
    );
    assert_eq!(
        cbor_map_get(cose_map, &Value::Integer(3.into())).and_then(Value::as_integer),
        Some((-7).into())
    );
    assert_eq!(
        cbor_map_get(cose_map, &Value::Integer((-1).into())).and_then(Value::as_integer),
        Some(1.into())
    );
    assert_eq!(
        cbor_map_get(cose_map, &Value::Integer((-2).into()))
            .and_then(Value::as_bytes)
            .map(Vec::len),
        Some(32)
    );
    assert_eq!(
        cbor_map_get(cose_map, &Value::Integer((-3).into()))
            .and_then(Value::as_bytes)
            .map(Vec::len),
        Some(32)
    );
}

#[test]
fn create_and_assert_eddsa_passkey_verifies_against_cose_public_key() {
    let req = sample_create_request("example.org", Some("https://example.org"), vec![-257, -8]);
    let created = create_passkey(&req).unwrap();

    assert_eq!(created.algorithm, PasskeyAlgorithm::EdDsa);
    assert_eq!(created.credential.key_algorithm.as_deref(), Some("EdDSA"));
    assert_eq!(created.credential.key_curve.as_deref(), Some("Ed25519"));

    let cose_val: Value = ciborium::de::from_reader(created.public_key_cose.as_slice()).unwrap();
    let cose_map = cose_val.as_map().unwrap();
    assert_eq!(
        cbor_map_get(cose_map, &Value::Integer(1.into())).and_then(Value::as_integer),
        Some(1.into())
    );
    assert_eq!(
        cbor_map_get(cose_map, &Value::Integer(3.into())).and_then(Value::as_integer),
        Some((-8).into())
    );
    assert_eq!(
        cbor_map_get(cose_map, &Value::Integer((-1).into())).and_then(Value::as_integer),
        Some(6.into())
    );
    assert_eq!(
        cbor_map_get(cose_map, &Value::Integer((-2).into()))
            .and_then(Value::as_bytes)
            .map(Vec::len),
        Some(32)
    );

    let assertion = assert_passkey(
        &created.credential,
        &AssertPasskeyRequest {
            rp_id: "example.org".to_owned(),
            client_data: ClientDataInput::BuildFromChallenge {
                challenge: b"assert-challenge-123".to_vec(),
                origin: Some("https://app.example.org".to_owned()),
                cross_origin: false,
            },
            user_verified: true,
        },
    )
    .unwrap();

    assert!(!assertion.counter_updated);
    assert_eq!(assertion.signature.len(), 64);
    assert_eq!(assertion.authenticator_data.len(), 37);
    assert_eq!(assertion.authenticator_data[32], 0x1d);

    let client_hash = Sha256::digest(&assertion.client_data_json);
    let mut signed = assertion.authenticator_data.clone();
    signed.extend_from_slice(&client_hash);
    cose::verify_cose_signature(&created.public_key_cose, &signed, &assertion.signature).unwrap();
}

#[test]
fn assert_es256_passkey_verifies_der_signature_and_handles_counter_increment() {
    let created = create_passkey(&sample_create_request(
        "github.com",
        Some("https://github.com"),
        vec![-7],
    ))
    .unwrap();

    let zero_assert = assert_passkey(
        &created.credential,
        &AssertPasskeyRequest {
            rp_id: "github.com".to_owned(),
            client_data: ClientDataInput::BuildFromChallenge {
                challenge: b"login-challenge-1".to_vec(),
                origin: Some("https://gist.github.com".to_owned()),
                cross_origin: false,
            },
            user_verified: true,
        },
    )
    .unwrap();

    assert!(!zero_assert.counter_updated);
    assert_eq!(zero_assert.credential.counter.as_deref(), Some("0"));
    assert_eq!(&zero_assert.authenticator_data[33..37], &[0, 0, 0, 0]);
    assert_eq!(
        zero_assert
            .user_handle
            .as_ref()
            .map(SecretBytes::expose_secret),
        Some(b"user-id-bytes-123".as_slice())
    );

    let mut signed_zero = zero_assert.authenticator_data.clone();
    signed_zero.extend_from_slice(&Sha256::digest(&zero_assert.client_data_json));
    cose::verify_cose_signature(
        &created.public_key_cose,
        &signed_zero,
        &zero_assert.signature,
    )
    .unwrap();

    let mut tampered = signed_zero.clone();
    tampered[0] ^= 0x01;
    assert!(
        cose::verify_cose_signature(&created.public_key_cose, &tampered, &zero_assert.signature)
            .is_err()
    );

    let mut non_zero_cred = created.credential;
    non_zero_cred.counter = Some("5".to_owned());

    let incremented = assert_passkey(
        &non_zero_cred,
        &AssertPasskeyRequest {
            rp_id: "github.com".to_owned(),
            client_data: ClientDataInput::PrecomputedHash([0xab; 32]),
            user_verified: false,
        },
    )
    .unwrap();

    assert!(incremented.counter_updated);
    assert_eq!(incremented.credential.counter.as_deref(), Some("6"));
    assert_eq!(incremented.authenticator_data[32], 0x19);
    assert_eq!(
        &incremented.authenticator_data[33..37],
        &6_u32.to_be_bytes()
    );
    assert_eq!(incremented.client_data_json.as_slice(), b"");

    let mut signed_inc = incremented.authenticator_data.clone();
    signed_inc.extend_from_slice(&[0xab; 32]);
    cose::verify_cose_signature(
        &created.public_key_cose,
        &signed_inc,
        &incremented.signature,
    )
    .unwrap();

    let wrong_rp = assert_passkey(
        &incremented.credential,
        &AssertPasskeyRequest {
            rp_id: "evil.com".to_owned(),
            client_data: ClientDataInput::PrecomputedHash([0xab; 32]),
            user_verified: true,
        },
    );
    assert!(wrong_rp.is_err());
}

#[test]
fn rp_id_matching_enforces_webauthn_registrable_domain_boundaries() {
    assert!(rp_id::rp_id_matches("example.com", "example.com"));
    assert!(rp_id::rp_id_matches("Example.COM.", "app.example.com"));
    assert!(rp_id::rp_id_matches("bbc.co.uk", "news.bbc.co.uk"));
    assert!(rp_id::rp_id_matches(
        "alice.github.io",
        "docs.alice.github.io"
    ));
    assert!(rp_id::rp_id_matches("localhost", "localhost"));

    assert!(!rp_id::rp_id_matches("app.example.com", "example.com"));
    assert!(!rp_id::rp_id_matches("example.com", "evil-example.com"));
    assert!(!rp_id::rp_id_matches(
        "accounts.example.com",
        "evilaccounts.example.com"
    ));
    assert!(!rp_id::rp_id_matches("co.uk", "bbc.co.uk"));
    assert!(!rp_id::rp_id_matches("github.io", "alice.github.io"));
    assert!(!rp_id::rp_id_matches("localhost", "sub.localhost"));

    assert!(rp_id::validate_rp_id_for_origin("example.com", "https://app.example.com").is_ok());
    assert!(
        rp_id::validate_rp_id_for_origin(
            "evilaccounts.example.com",
            "https://accounts.example.com"
        )
        .is_err()
    );
    assert!(rp_id::validate_rp_id_for_origin("co.uk", "https://bbc.co.uk").is_err());
    assert!(rp_id::validate_rp_id_for_origin("example.com", "http://example.com").is_err());
    assert!(rp_id::validate_rp_id_for_origin("localhost", "http://localhost:3000").is_ok());
}

#[test]
fn find_matching_passkeys_filters_by_rp_allow_list_discoverable_and_deleted() {
    let c_exact =
        create_passkey(&sample_create_request("app.example.com", None, vec![-7])).unwrap();
    let c_parent = create_passkey(&sample_create_request("example.com", None, vec![-8])).unwrap();
    let mut non_disc_req = sample_create_request("example.com", None, vec![-7]);
    non_disc_req.discoverable = false;
    let c_non_disc = create_passkey(&non_disc_req).unwrap();
    let c_deleted = create_passkey(&sample_create_request("example.com", None, vec![-7])).unwrap();
    let c_other = create_passkey(&sample_create_request("other.com", None, vec![-7])).unwrap();

    let items = vec![
        login_item_with_passkeys("1", "Exact", false, false, vec![c_exact.credential]),
        login_item_with_passkeys(
            "2",
            "Parent",
            true,
            false,
            vec![c_parent.credential, c_non_disc.credential],
        ),
        login_item_with_passkeys("3", "Deleted", true, true, vec![c_deleted.credential]),
        login_item_with_passkeys("4", "Other", true, false, vec![c_other.credential]),
    ];

    let matches_sub = find_matching_passkeys(&items, "app.example.com", &[]).unwrap();
    assert_eq!(matches_sub.len(), 1);
    assert_eq!(matches_sub[0].item.id, "1");

    let matches_parent = find_matching_passkeys(&items, "example.com", &[]).unwrap();
    assert_eq!(matches_parent.len(), 1);
    assert_eq!(matches_parent[0].item.id, "2");
    assert_eq!(
        matches_parent[0].credential_id_raw,
        c_parent.credential_id_raw
    );

    assert_eq!(
        find_matching_passkeys(&items, "sub.app.example.com", &[])
            .unwrap()
            .len(),
        0
    );

    let matches_allowed = find_matching_passkeys(
        &items,
        "example.com",
        std::slice::from_ref(&c_non_disc.credential_id_raw),
    )
    .unwrap();
    assert_eq!(matches_allowed.len(), 1);
    assert_eq!(
        matches_allowed[0].credential_id_raw,
        c_non_disc.credential_id_raw
    );
}

#[test]
fn vault_fido2_credential_roundtrips_through_cipher_codec_including_counter_updates() {
    let user_key = UserKey::generate().unwrap();
    let created = create_passkey(&sample_create_request(
        "example.com",
        Some("https://example.com"),
        vec![-7],
    ))
    .unwrap();
    let mut cred = created.credential;
    cred.counter = Some("2".to_owned());

    let new_item = NewVaultItem::login(
        "Example Passkey",
        VaultLogin {
            username: Some("alice@example.com".to_owned()),
            password: None,
            totp: None,
            uris: vec![VaultLoginUri {
                uri: Some("https://example.com".to_owned()),
                match_type: None,
            }],
            password_revision_date: None,
            fido2_credentials: vec![cred],
        },
    );

    let enc_req = encrypt_new_item(&new_item, &user_key).unwrap();
    let mut cipher_json = serde_json::to_value(&enc_req).unwrap();
    cipher_json["id"] = serde_json::json!("cipher-pk-1");
    cipher_json["revisionDate"] = serde_json::json!("2026-05-01T00:00:00Z");
    let mut cipher: crate::model::Cipher = serde_json::from_value(cipher_json).unwrap();
    if let Some(first_cred) = cipher
        .login
        .as_mut()
        .and_then(|l| l.fido2_credentials.as_mut())
        .and_then(|v| v.first_mut())
    {
        first_cred
            .extra
            .insert("futureCredField".to_owned(), serde_json::json!("kept"));
    }

    let mut decrypted = decrypt_cipher(&cipher, &user_key).unwrap();
    let asserted = assert_passkey(
        &decrypted.login.as_ref().unwrap().fido2_credentials[0],
        &AssertPasskeyRequest {
            rp_id: "example.com".to_owned(),
            client_data: ClientDataInput::BuildFromChallenge {
                challenge: b"roundtrip-challenge".to_vec(),
                origin: Some("https://example.com".to_owned()),
                cross_origin: false,
            },
            user_verified: true,
        },
    )
    .unwrap();
    assert!(asserted.counter_updated);
    assert_eq!(asserted.credential.counter.as_deref(), Some("3"));

    decrypted.login.as_mut().unwrap().fido2_credentials[0] = asserted.credential;
    let update_req =
        encrypt_update_item_at(&cipher, &decrypted, &user_key, "2026-05-01T00:05:00Z").unwrap();
    let mut updated_json = serde_json::to_value(&update_req).unwrap();
    updated_json["id"] = serde_json::json!("cipher-pk-1");
    updated_json["revisionDate"] = serde_json::json!("2026-05-01T00:05:00Z");
    let updated_cipher: crate::model::Cipher = serde_json::from_value(updated_json).unwrap();
    assert_eq!(
        updated_cipher
            .login
            .as_ref()
            .unwrap()
            .fido2_credentials
            .as_ref()
            .unwrap()[0]
            .extra
            .get("futureCredField"),
        Some(&serde_json::json!("kept"))
    );

    let redecrypted = decrypt_cipher(&updated_cipher, &user_key).unwrap();
    assert_eq!(
        redecrypted.login.as_ref().unwrap().fido2_credentials[0]
            .counter
            .as_deref(),
        Some("3")
    );
}

#[test]
fn passkey_edge_cases_cover_b64_prefix_presupplied_client_data_and_overflow() {
    let raw_bytes = vec![0x01, 0x02, 0x03, 0xaa, 0xbb, 0xcc];
    let b64_id = format!("b64.{}", encode_base64url(&raw_bytes));
    assert_eq!(parse_credential_id(&b64_id).unwrap(), raw_bytes);

    let client_json =
        br#"{"type":"webauthn.get","challenge":"Y2hhbGxlbmdl","origin":"https://app.example.com"}"#
            .to_vec();
    let created = create_passkey(&sample_create_request("example.com", None, vec![])).unwrap();
    let mut overflow_cred = created.credential.clone();
    overflow_cred.counter = Some(u32::MAX.to_string());
    assert!(matches!(
        assert_passkey(
            &overflow_cred,
            &AssertPasskeyRequest {
                rp_id: "example.com".to_owned(),
                client_data: ClientDataInput::PrecomputedJson(client_json.clone()),
                user_verified: true,
            }
        ),
        Err(CoreError::InvalidInput(_))
    ));

    let asserted = assert_passkey(
        &created.credential,
        &AssertPasskeyRequest {
            rp_id: "example.com".to_owned(),
            client_data: ClientDataInput::PrecomputedJson(client_json.clone()),
            user_verified: true,
        },
    )
    .unwrap();
    assert_eq!(asserted.client_data_json, client_json);

    let unsupported = create_passkey(&sample_create_request("example.com", None, vec![-257]));
    assert!(matches!(unsupported, Err(CoreError::InvalidInput(_))));
}

#[test]
fn webauthn_origin_is_required_for_client_data() {
    for origin in [None, Some(""), Some("   ")] {
        let mut req = sample_create_request("example.com", Some("https://example.com"), vec![-7]);
        req.client_data = ClientDataInput::BuildFromChallenge {
            challenge: b"create-challenge-32-bytes-long!!".to_vec(),
            origin: origin.map(str::to_owned),
            cross_origin: false,
        };
        assert!(matches!(
            create_passkey(&req),
            Err(CoreError::InvalidInput(_))
        ));
    }

    let created = create_passkey(&sample_create_request(
        "example.com",
        Some("https://example.com"),
        vec![-7],
    ))
    .unwrap();
    for json in [
        br#"{"type":"webauthn.get","challenge":"Y2hhbGxlbmdl"}"#.to_vec(),
        br#"{"type":"webauthn.get","challenge":"Y2hhbGxlbmdl","origin":""}"#.to_vec(),
        br#"{"type":"webauthn.get","challenge":"Y2hhbGxlbmdl","origin":5}"#.to_vec(),
    ] {
        let result = assert_passkey(
            &created.credential,
            &AssertPasskeyRequest {
                rp_id: "example.com".to_owned(),
                client_data: ClientDataInput::PrecomputedJson(json),
                user_verified: true,
            },
        );
        assert!(matches!(result, Err(CoreError::InvalidInput(_))));
    }

    let hashed = assert_passkey(
        &created.credential,
        &AssertPasskeyRequest {
            rp_id: "example.com".to_owned(),
            client_data: ClientDataInput::PrecomputedHash([9_u8; 32]),
            user_verified: true,
        },
    );
    assert!(hashed.is_ok());
}

#[test]
fn es256_is_preferred_when_acceptable() {
    let alg_es_then_ed = create_passkey(&sample_create_request("example.com", None, vec![-7, -8]));
    assert_eq!(alg_es_then_ed.unwrap().algorithm, PasskeyAlgorithm::Es256);
    let alg_ed_then_es = create_passkey(&sample_create_request("example.com", None, vec![-8, -7]));
    assert_eq!(alg_ed_then_es.unwrap().algorithm, PasskeyAlgorithm::Es256);
    let alg_ed_only = create_passkey(&sample_create_request("example.com", None, vec![-8]));
    assert_eq!(alg_ed_only.unwrap().algorithm, PasskeyAlgorithm::EdDsa);
    let alg_unknown_then_ed =
        create_passkey(&sample_create_request("example.com", None, vec![-257, -8]));
    assert_eq!(
        alg_unknown_then_ed.unwrap().algorithm,
        PasskeyAlgorithm::EdDsa
    );
}
