use super::*;
use crate::crypto::KdfConfig;
use crate::secret::SecretString;
use serde_json::json;

fn sample_cipher_json() -> serde_json::Value {
    let fido2_json = json!({
        "credentialId": "2.iv|cred|mac",
        "keyType": "2.iv|ktype|mac",
        "keyAlgorithm": "2.iv|kalg|mac",
        "keyCurve": "2.iv|kcurve|mac",
        "keyValue": "2.iv|kval|mac",
        "rpId": "2.iv|rpid|mac",
        "userHandle": "2.iv|uhandle|mac",
        "userName": "2.iv|uname|mac",
        "counter": "2.iv|cnt|mac",
        "rpName": "2.iv|rpname|mac",
        "userDisplayName": "2.iv|udisp|mac",
        "discoverable": "2.iv|disc|mac",
        "creationDate": "2026-01-20T00:00:00Z",
        "futureFidoExtension": { "backupEligible": true }
    });
    json!({
        "object": "cipher",
        "id": "cipher-1",
        "folderId": "folder-1",
        "type": 1,
        "name": "2.iv|name|mac",
        "notes": "2.iv|notes|mac",
        "favorite": true,
        "reprompt": 0,
        "revisionDate": "2026-02-01T10:00:00Z",
        "creationDate": "2026-01-01T00:00:00Z",
        "deletedDate": null,
        "fields": [
            {
                "name": "2.iv|fname|mac",
                "value": "2.iv|fval|mac",
                "type": 1,
                "linkedId": null,
                "futureFieldTag": "kept"
            }
        ],
        "login": {
            "username": "2.iv|user|mac",
            "password": "2.iv|pass|mac",
            "totp": "2.iv|totp|mac",
            "passwordRevisionDate": "2026-01-15T00:00:00Z",
            "uris": [
                {
                    "uri": "2.iv|uri|mac",
                    "match": 0,
                    "uriChecksum": "2.iv|chk|mac",
                    "futureUriAttr": 7
                }
            ],
            "fido2Credentials": [fido2_json],
            "futureLoginAttr": "preserved-login"
        },
        "passwordHistory": [
            {
                "password": "2.iv|oldpass|mac",
                "lastUsedDate": "2026-01-10T00:00:00Z",
                "futureHistoryReason": "rotated"
            }
        ],
        "sshKey": {
            "privateKey": "2.iv|sshpriv|mac",
            "publicKey": "2.iv|sshpub|mac"
        },
        "futureCipherAttr": { "nested": [1, 2, 3] }
    })
}

fn sample_sync_json() -> serde_json::Value {
    let cipher_json = sample_cipher_json();
    json!({
        "object": "sync",
        "futureSyncTop": { "version": 99 },
        "profile": {
            "object": "profile",
            "id": "user-123",
            "name": "Alice",
            "email": "alice@example.com",
            "emailVerified": true,
            "premium": true,
            "kdf": 1,
            "kdfIterations": 3,
            "kdfMemory": 64,
            "kdfParallelism": 4,
            "key": "2.iv|ct|mac",
            "privateKey": "2.iv|priv|mac",
            "futureProfileFlag": ["a", "b"]
        },
        "folders": [
            {
                "object": "folder",
                "id": "folder-1",
                "name": "2.iv|folder|mac",
                "creationDate": "2026-01-01T00:00:00Z",
                "revisionDate": "2026-01-02T00:00:00Z",
                "futureFolderMeta": 42
            }
        ],
        "collections": [
            {
                "object": "collection",
                "id": "col-1",
                "organizationId": "org-1",
                "name": "2.iv|col|mac",
                "readOnly": false,
                "futureCollectionMeta": true
            }
        ],
        "ciphers": [cipher_json],
        "domains": { "equivalentDomains": [["example.com", "example.org"]] },
        "sends": [{ "id": "send-1", "futureSend": true }],
        "policies": [{ "id": "pol-1", "type": 0 }]
    })
}

#[test]
fn wire_models_roundtrip_unknown_fields_and_fido2_and_password_history() {
    let raw = sample_sync_json();

    let parsed: SyncResponse = serde_json::from_value(raw.clone()).unwrap();
    assert_eq!(parsed.ciphers.len(), 1);
    assert_eq!(parsed.folders.len(), 1);
    assert_eq!(parsed.collections.len(), 1);

    let profile = parsed.profile.as_ref().unwrap();
    assert_eq!(
        profile.kdf_config().unwrap(),
        Some(KdfConfig::Argon2id {
            iterations: 3,
            memory_mb: 64,
            parallelism: 4,
        })
    );

    let login = parsed.ciphers[0].login.as_ref().unwrap();
    let fido2 = login.fido2_credentials.as_ref().unwrap();
    assert_eq!(fido2.len(), 1);
    assert_eq!(fido2[0].credential_id.as_deref(), Some("2.iv|cred|mac"));
    assert_eq!(
        fido2[0].extra.get("futureFidoExtension"),
        Some(&json!({ "backupEligible": true }))
    );

    let history = parsed.ciphers[0].password_history.as_ref().unwrap();
    assert_eq!(history.len(), 1);
    assert_eq!(history[0].password.as_deref(), Some("2.iv|oldpass|mac"));

    let reserialized = serde_json::to_value(&parsed).unwrap();
    assert_eq!(reserialized["futureSyncTop"], json!({ "version": 99 }));
    assert_eq!(
        reserialized["profile"]["futureProfileFlag"],
        json!(["a", "b"])
    );
    assert_eq!(reserialized["folders"][0]["futureFolderMeta"], json!(42));
    assert_eq!(
        reserialized["collections"][0]["futureCollectionMeta"],
        json!(true)
    );
    assert_eq!(
        reserialized["ciphers"][0]["futureCipherAttr"],
        json!({ "nested": [1, 2, 3] })
    );
    assert_eq!(
        reserialized["ciphers"][0]["sshKey"]["privateKey"],
        json!("2.iv|sshpriv|mac")
    );
    assert_eq!(
        reserialized["ciphers"][0]["fields"][0]["futureFieldTag"],
        json!("kept")
    );
    assert_eq!(
        reserialized["ciphers"][0]["login"]["futureLoginAttr"],
        json!("preserved-login")
    );
    assert_eq!(
        reserialized["ciphers"][0]["login"]["uris"][0]["futureUriAttr"],
        json!(7)
    );
    assert_eq!(
        reserialized["ciphers"][0]["login"]["fido2Credentials"][0]["futureFidoExtension"],
        json!({ "backupEligible": true })
    );
    assert_eq!(
        reserialized["ciphers"][0]["passwordHistory"][0]["futureHistoryReason"],
        json!("rotated")
    );
}

#[test]
fn wire_models_roundtrip_card_identity_secure_note_and_null_arrays() {
    let raw = json!({
        "folders": null,
        "collections": null,
        "ciphers": [
            {
                "id": "card-1",
                "type": 3,
                "name": "2.card",
                "card": {
                    "cardholderName": "2.holder",
                    "brand": "2.visa",
                    "number": "2.num",
                    "expMonth": "2.12",
                    "expYear": "2.2030",
                    "code": "2.cvv",
                    "futureCardField": "card-kept"
                }
            },
            {
                "id": "id-1",
                "type": 4,
                "name": "2.identity",
                "identity": {
                    "firstName": "2.alice",
                    "ssn": "2.ssn",
                    "passportNumber": "2.passport",
                    "licenseNumber": "2.license",
                    "futureIdentityField": 9
                }
            },
            {
                "id": "note-1",
                "type": 2,
                "name": "2.note",
                "secureNote": {
                    "type": 0,
                    "futureNoteField": "note-kept"
                }
            }
        ],
        "sends": null,
        "policies": null
    });

    let sync: SyncResponse = serde_json::from_value(raw).unwrap();
    assert_eq!(sync.folders, Vec::new());
    assert_eq!(sync.collections, Vec::new());
    assert_eq!(sync.sends, Vec::<serde_json::Value>::new());
    assert_eq!(sync.policies, Vec::<serde_json::Value>::new());
    assert_eq!(sync.ciphers.len(), 3);

    let value = serde_json::to_value(&sync).unwrap();
    assert_eq!(
        value["ciphers"][0]["card"]["futureCardField"],
        json!("card-kept")
    );
    assert_eq!(
        value["ciphers"][1]["identity"]["futureIdentityField"],
        json!(9)
    );
    assert_eq!(
        value["ciphers"][2]["secureNote"]["futureNoteField"],
        json!("note-kept")
    );
}

#[test]
fn domain_models_redact_all_sensitive_fields_in_debug() {
    let item = VaultItem {
        id: "id-1".to_owned(),
        organization_id: None,
        folder_id: None,
        cipher_type: CipherType::LOGIN,
        name: "Display Title".to_owned(),
        notes: Some(SecretString::new("SECRET_NOTE_BODY")),
        favorite: false,
        reprompt: None,
        fields: vec![
            VaultField::text("PublicField", "public-value"),
            VaultField::hidden("ApiSecret", SecretString::new("SECRET_CUSTOM_FIELD")),
        ],
        login: Some(VaultLogin {
            username: Some("alice".to_owned()),
            password: Some(SecretString::new("SECRET_PASSWORD")),
            totp: Some(SecretString::new("SECRET_TOTP_SEED")),
            uris: vec![VaultLoginUri {
                uri: Some("https://example.com".to_owned()),
                match_type: Some(0),
            }],
            password_revision_date: None,
            fido2_credentials: vec![VaultFido2Credential {
                credential_id: Some("cred-1".to_owned()),
                key_value: Some(SecretString::new("SECRET_FIDO_PRIVATE_KEY")),
                user_handle: Some(SecretString::new("SECRET_USER_HANDLE")),
                ..VaultFido2Credential::default()
            }],
        }),
        secure_note: Some(VaultSecureNote::default()),
        card: Some(VaultCard {
            cardholder_name: Some("Alice".to_owned()),
            brand: Some("Visa".to_owned()),
            number: Some(SecretString::new("SECRET_CARD_4242")),
            exp_month: Some("12".to_owned()),
            exp_year: Some("2030".to_owned()),
            code: Some(SecretString::new("SECRET_CVV_999")),
        }),
        identity: Some(VaultIdentity {
            first_name: Some("Alice".to_owned()),
            ssn: Some(SecretString::new("SECRET_SSN_1234")),
            passport_number: Some(SecretString::new("SECRET_PASSPORT_XYZ")),
            license_number: Some(SecretString::new("SECRET_LICENSE_777")),
            ..VaultIdentity::default()
        }),
        ssh_key: Some(VaultSshKey {
            private_key: Some(SecretString::new("SECRET_SSH_PRIVATE_KEY")),
            public_key: Some("ssh-ed25519 AAAA".to_owned()),
            key_fingerprint: Some("SHA256:abc".to_owned()),
        }),
        password_history: vec![VaultPasswordHistory {
            password: Some(SecretString::new("SECRET_OLD_PASSWORD")),
            last_used_date: Some("2026-01-01T00:00:00Z".to_owned()),
        }],
        collection_ids: Vec::new(),
        revision_date: None,
        creation_date: None,
        deleted_date: None,
    };

    let debug = format!("{item:?}");
    for leaked in [
        "SECRET_NOTE_BODY",
        "SECRET_CUSTOM_FIELD",
        "SECRET_PASSWORD",
        "SECRET_TOTP_SEED",
        "SECRET_FIDO_PRIVATE_KEY",
        "SECRET_USER_HANDLE",
        "SECRET_CARD_4242",
        "SECRET_CVV_999",
        "SECRET_SSN_1234",
        "SECRET_PASSPORT_XYZ",
        "SECRET_LICENSE_777",
        "SECRET_OLD_PASSWORD",
        "SECRET_SSH_PRIVATE_KEY",
    ] {
        assert!(!debug.contains(leaked), "Debug leaked secret: {leaked}");
    }
    assert!(debug.contains("Display Title"));
    assert!(debug.contains("public-value"));
}

fn item_with(cipher_type: CipherType, fields: Vec<VaultField>) -> VaultItem {
    VaultItem {
        id: "item-1".to_owned(),
        organization_id: None,
        folder_id: None,
        cipher_type,
        name: "Item".to_owned(),
        notes: None,
        favorite: false,
        reprompt: None,
        fields,
        login: (cipher_type == CipherType::LOGIN).then(VaultLogin::default),
        secure_note: (cipher_type == CipherType::SECURE_NOTE).then(VaultSecureNote::default),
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

fn marker() -> VaultField {
    VaultField::text("Real Coffee kind", "api-credential")
}

fn marked_login_expiring(name: &str, value: &str) -> VaultItem {
    item_with(
        CipherType::LOGIN,
        vec![marker(), VaultField::text(name, value)],
    )
}

#[test]
fn marker_on_a_login_makes_an_api_credential() {
    assert!(item_with(CipherType::LOGIN, vec![marker()]).is_api_credential());
    assert!(
        item_with(
            CipherType::LOGIN,
            vec![VaultField::text("type", "jwt"), marker()]
        )
        .is_api_credential()
    );
}

#[test]
fn marker_on_a_secure_note_is_not_an_api_credential() {
    assert!(!item_with(CipherType::SECURE_NOTE, vec![marker()]).is_api_credential());
}

#[test]
fn hidden_marker_field_is_not_an_api_credential() {
    let hidden = VaultField::hidden("Real Coffee kind", SecretString::new("api-credential"));
    assert!(!item_with(CipherType::LOGIN, vec![hidden]).is_api_credential());
}

#[test]
fn marker_with_another_value_or_name_is_not_an_api_credential() {
    for field in [
        VaultField::text("Real Coffee kind", "API-Credential"),
        VaultField::text("Real Coffee kind", "api-credential "),
        VaultField::text("Real Coffee kind", "ssh-key"),
        VaultField::text("real coffee kind", "api-credential"),
        VaultField::boolean("Real Coffee kind", "api-credential"),
    ] {
        assert!(!item_with(CipherType::LOGIN, vec![field]).is_api_credential());
    }
    assert!(!item_with(CipherType::LOGIN, Vec::new()).is_api_credential());
}

#[test]
fn expiry_reads_iso_dates() {
    assert_eq!(
        marked_login_expiring("Expires", "2031-04-01").api_credential_expiry(),
        CredentialDate::new(2031, 4, 1)
    );
}

#[test]
fn expiry_reads_the_1pux_importer_date_string() {
    assert_eq!(
        marked_login_expiring("expires", "Tue, 01 Apr 2031 12:01:00 GMT").api_credential_expiry(),
        CredentialDate::new(2031, 4, 1)
    );
    assert_eq!(
        marked_login_expiring("expires", "Fri, 01 Apr 2044 12:01:00 GMT").api_credential_expiry(),
        CredentialDate::new(2044, 4, 1)
    );
    assert_eq!(
        marked_login_expiring("Expires", "Sun, 29 Feb 2032 23:59:59 GMT").api_credential_expiry(),
        CredentialDate::new(2032, 2, 29)
    );
}

#[test]
fn unparseable_expiry_is_no_expiry() {
    for value in [
        "",
        "soon",
        "2031-4-1",
        "2031-04-01T00:00:00Z",
        "2031-02-30",
        "2031-13-01",
        "+031-04-01",
        "2031-04-\u{661}\u{661}",
        "Tue, 01 Foo 2031 12:01:00 GMT",
        "Tue, 31 Apr 2031 12:01:00 GMT",
        "Tue, 01 Apr 2031 12:01:00 PST",
        "Tue, 01 Apr 2031 GMT",
        "01 Apr 2031",
        "\u{65e5}\u{672c}\u{8a9e}\u{65e5}\u{672c}\u{8a9e}",
    ] {
        assert_eq!(
            marked_login_expiring("Expires", value).api_credential_expiry(),
            None,
            "{value:?}"
        );
    }
}

#[test]
fn expires_field_name_matches_case_insensitively() {
    for name in ["Expires", "expires", "EXPIRES", "eXpIrEs"] {
        assert_eq!(
            marked_login_expiring(name, "2030-01-31").api_credential_expiry(),
            CredentialDate::new(2030, 1, 31),
            "{name}"
        );
    }
    assert_eq!(
        marked_login_expiring("Expires at", "2030-01-31").api_credential_expiry(),
        None
    );
}

#[test]
fn expiry_needs_a_text_field_on_an_api_credential() {
    let hidden = item_with(
        CipherType::LOGIN,
        vec![
            marker(),
            VaultField::hidden("Expires", SecretString::new("2030-01-31")),
        ],
    );
    assert_eq!(hidden.api_credential_expiry(), None);
    let unmarked = item_with(
        CipherType::LOGIN,
        vec![VaultField::text("expires", "2030-01-31")],
    );
    assert_eq!(unmarked.api_credential_expiry(), None);
}

#[test]
fn first_expires_field_wins() {
    let item = item_with(
        CipherType::LOGIN,
        vec![
            marker(),
            VaultField::text("Expires", "2030-01-31"),
            VaultField::text("expires", "2040-01-31"),
        ],
    );
    assert_eq!(
        item.api_credential_expiry(),
        CredentialDate::new(2030, 1, 31)
    );
}

#[test]
fn credential_date_validates_orders_and_counts_days() {
    assert_eq!(CredentialDate::new(2031, 2, 29), None);
    assert_eq!(CredentialDate::new(2031, 0, 1), None);
    assert_eq!(CredentialDate::new(2031, 1, 0), None);
    assert_eq!(CredentialDate::new(0, 1, 1), None);
    assert_eq!(CredentialDate::new(10_000, 1, 1), None);
    assert!(CredentialDate::new(2000, 2, 29).is_some());
    assert_eq!(CredentialDate::new(1900, 2, 29), None);

    let start = CredentialDate::new(2030, 12, 31).unwrap();
    let next_year = CredentialDate::new(2031, 1, 1).unwrap();
    let earlier_month = CredentialDate::new(2030, 1, 31).unwrap();
    assert!(start < next_year);
    assert!(earlier_month < start);
    assert_eq!(start.plus_days(1), Some(next_year));
    assert_eq!(next_year.plus_days(-1), Some(start));
    assert_eq!(start.days_until(next_year), 1);
    assert_eq!(next_year.days_until(start), -1);
    assert_eq!(
        CredentialDate::new(2024, 2, 28).unwrap().plus_days(1),
        CredentialDate::new(2024, 2, 29)
    );
    assert_eq!(
        CredentialDate::new(2024, 1, 1)
            .unwrap()
            .days_until(CredentialDate::new(2025, 1, 1).unwrap()),
        366
    );
    assert_eq!(
        CredentialDate::new(2026, 12, 11).unwrap().plus_days(30),
        CredentialDate::new(2027, 1, 10)
    );
    assert_eq!(
        CredentialDate::new(9999, 12, 31).unwrap().plus_days(1),
        None
    );
    assert_eq!(CredentialDate::new(1, 1, 1).unwrap().plus_days(-1), None);
    assert_eq!(start.plus_days(i64::MAX), None);
    assert_eq!(start.year(), 2030);
    assert_eq!(start.month(), 12);
    assert_eq!(start.day(), 31);
}

#[test]
fn credential_date_displays_as_iso_and_parses_back() {
    let date = CredentialDate::new(812, 3, 4).unwrap();
    assert_eq!(date.to_string(), "0812-03-04");
    assert_eq!(CredentialDate::parse("0812-03-04"), Some(date));
}

#[test]
fn api_credential_builder_orders_marker_expiry_then_extra_fields() {
    let login = VaultLogin {
        username: Some("AKIAEXAMPLE".to_owned()),
        password: Some(SecretString::new("rc-core-api-credential-secret")),
        ..VaultLogin::default()
    };
    let extra = vec![
        VaultField::hidden("Session token", SecretString::new("tok")),
        VaultField::text("Account ID", "1234"),
    ];
    let item = NewVaultItem::api_credential(
        "AWS",
        login.clone(),
        CredentialDate::new(2031, 4, 1),
        extra.clone(),
    );
    assert_eq!(item.cipher_type, CipherType::LOGIN);
    assert_eq!(item.name, "AWS");
    assert_eq!(item.login, Some(login.clone()));
    let mut expected = vec![marker(), VaultField::text("Expires", "2031-04-01")];
    expected.extend(extra.clone());
    assert_eq!(item.fields, expected);

    let without_expiry = NewVaultItem::api_credential("AWS", login, None, extra.clone());
    let mut expected = vec![marker()];
    expected.extend(extra);
    assert_eq!(without_expiry.fields, expected);
}
