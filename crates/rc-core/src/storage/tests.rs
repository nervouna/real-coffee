use super::*;
use crate::crypto::{EncString, KdfConfig, UserKey};
use crate::model::{
    Cipher, CipherType, Fido2Credential, Folder, Login, PasswordHistory, Profile, SyncResponse,
};
use serde_json::json;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

static TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);

struct TempDb {
    dir: PathBuf,
    db_path: PathBuf,
}

impl TempDb {
    fn new(label: &str) -> Self {
        let id = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "rc-core-storage-test-{}-{}-{id}",
            std::process::id(),
            label
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let db_path = dir.join("vault.sqlite");
        Self { dir, db_path }
    }

    fn path(&self) -> &Path {
        &self.db_path
    }
}

impl Drop for TempDb {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn enc(key: &UserKey, plaintext: &str) -> String {
    EncString::encrypt(plaintext.as_bytes(), key.as_symmetric_key())
        .unwrap()
        .to_string()
}

fn sample_sync(key: &UserKey, cipher_id: &str, folder_id: &str) -> SyncResponse {
    let mut cipher_extra = BTreeMap::new();
    cipher_extra.insert("futureCipherAttr".to_owned(), json!({ "flag": true }));

    let mut login_extra = BTreeMap::new();
    login_extra.insert("futureLoginAttr".to_owned(), json!("kept-login"));

    let mut fido_extra = BTreeMap::new();
    fido_extra.insert("futureFidoAttr".to_owned(), json!(99));

    let mut folder_extra = BTreeMap::new();
    folder_extra.insert("futureFolderAttr".to_owned(), json!("kept-folder"));

    let mut sync_extra = BTreeMap::new();
    sync_extra.insert("futureSyncAttr".to_owned(), json!("kept-sync"));

    SyncResponse {
        object: Some("sync".to_owned()),
        profile: Some(Profile {
            object: Some("profile".to_owned()),
            id: "user-1".to_owned(),
            name: Some("Alice".to_owned()),
            email: "alice@example.com".to_owned(),
            email_verified: Some(true),
            premium: Some(false),
            master_password_hint: None,
            culture: Some("en-US".to_owned()),
            two_factor_enabled: Some(true),
            key: Some("2.wrapped|user|key".to_owned()),
            private_key: Some("2.wrapped|priv|key".to_owned()),
            security_stamp: Some("stamp-1".to_owned()),
            kdf: Some(1),
            kdf_iterations: Some(3),
            kdf_memory: Some(64),
            kdf_parallelism: Some(4),
            extra: BTreeMap::new(),
        }),
        folders: vec![Folder {
            object: Some("folder".to_owned()),
            id: folder_id.to_owned(),
            name: enc(key, "PLAINTEXT_FOLDER_SECRET"),
            creation_date: Some("2026-01-01T00:00:00Z".to_owned()),
            revision_date: Some("2026-01-02T00:00:00Z".to_owned()),
            extra: folder_extra,
        }],
        collections: Vec::new(),
        ciphers: vec![Cipher {
            object: Some("cipher".to_owned()),
            id: cipher_id.to_owned(),
            organization_id: None,
            folder_id: Some(folder_id.to_owned()),
            cipher_type: CipherType::LOGIN,
            name: enc(key, "PLAINTEXT_ITEM_TITLE_SECRET"),
            notes: Some(enc(key, "PLAINTEXT_NOTES_SECRET")),
            favorite: true,
            reprompt: Some(0),
            fields: None,
            login: Some(Login {
                username: Some(enc(key, "alice_login_user")),
                password: Some(enc(key, "PLAINTEXT_PASSWORD_SUPER_SECRET")),
                totp: Some(enc(key, "PLAINTEXT_TOTP_SEED_SECRET")),
                uri: None,
                uris: None,
                password_revision_date: None,
                fido2_credentials: Some(vec![Fido2Credential {
                    credential_id: Some(enc(key, "cred-id-1")),
                    key_value: Some(enc(key, "PLAINTEXT_FIDO2_PRIVATE_KEY")),
                    extra: fido_extra,
                    ..Fido2Credential::default()
                }]),
                extra: login_extra,
            }),
            secure_note: None,
            card: None,
            identity: None,
            key: None,
            attachments: None,
            collection_ids: None,
            organization_use_totp: None,
            edit: Some(true),
            view_password: Some(true),
            revision_date: Some("2026-02-01T00:00:00Z".to_owned()),
            creation_date: Some("2026-01-01T00:00:00Z".to_owned()),
            deleted_date: None,
            password_history: Some(vec![PasswordHistory {
                password: Some(enc(key, "PLAINTEXT_OLD_PASSWORD_SECRET")),
                last_used_date: Some("2026-01-10T00:00:00Z".to_owned()),
                extra: BTreeMap::new(),
            }]),
            extra: cipher_extra,
        }],
        domains: Some(json!({ "equivalentDomains": [["a.com", "b.com"]] })),
        sends: vec![json!({ "id": "send-1" })],
        policies: vec![json!({ "id": "policy-1" })],
        extra: sync_extra,
    }
}

#[test]
fn sqlite_persists_losslessly_and_never_stores_plaintext_secrets_on_disk() {
    let temp = TempDb::new("no-plaintext");
    let user_key = UserKey::generate().unwrap();
    let verifier = EncString::encrypt(
        b"real-coffee:user-key-verifier:v1",
        user_key.as_symmetric_key(),
    )
    .unwrap()
    .to_string();

    let account = AccountRecord {
        user_id: Some("user-1".to_owned()),
        email: "alice@example.com".to_owned(),
        kdf: KdfConfig::Argon2id {
            iterations: 3,
            memory_mb: 64,
            parallelism: 4,
        },
        encrypted_user_key: "2.wrapped|user|key".to_owned(),
        encrypted_private_key: Some("2.wrapped|priv|key".to_owned()),
        user_key_verifier: Some(verifier.clone()),
    };

    let sync = sample_sync(&user_key, "cipher-1", "folder-1");

    {
        let storage = VaultStorage::open(temp.path()).unwrap();
        storage.save_account(&account).unwrap();
        storage.apply_sync(&sync, 1_770_000_000_000).unwrap();
    }

    let raw_bytes = std::fs::read(temp.path()).unwrap();
    let wal_path = temp.path().with_extension("sqlite-wal");
    let mut disk_bytes = raw_bytes;
    if wal_path.exists() {
        disk_bytes.extend(std::fs::read(wal_path).unwrap());
    }

    for secret in [
        b"PLAINTEXT_FOLDER_SECRET".as_slice(),
        b"PLAINTEXT_ITEM_TITLE_SECRET".as_slice(),
        b"PLAINTEXT_NOTES_SECRET".as_slice(),
        b"PLAINTEXT_PASSWORD_SUPER_SECRET".as_slice(),
        b"PLAINTEXT_TOTP_SEED_SECRET".as_slice(),
        b"PLAINTEXT_FIDO2_PRIVATE_KEY".as_slice(),
        b"PLAINTEXT_OLD_PASSWORD_SECRET".as_slice(),
        user_key.as_bytes().as_slice(),
    ] {
        assert!(
            !disk_bytes.windows(secret.len()).any(|w| w == secret),
            "raw SQLite file on disk contained plaintext secret bytes"
        );
    }

    let reopened = VaultStorage::open(temp.path()).unwrap();
    assert_eq!(reopened.load_account().unwrap(), Some(account));
    assert_eq!(reopened.load_user_key_verifier().unwrap(), Some(verifier));
    assert_eq!(reopened.last_sync_at_ms().unwrap(), Some(1_770_000_000_000));

    let loaded_sync = reopened.load_sync_response().unwrap().unwrap();
    assert_eq!(loaded_sync, sync);
}

#[test]
fn sqlite_sync_update_is_atomic_and_rolls_back_on_error() {
    let storage = VaultStorage::open_in_memory().unwrap();
    let user_key = UserKey::generate().unwrap();

    let initial = sample_sync(&user_key, "cipher-initial", "folder-initial");
    storage.apply_sync(&initial, 1_000).unwrap();

    let mut invalid_sync = sample_sync(&user_key, "cipher-new", "folder-new");
    let mut invalid_cipher = invalid_sync.ciphers[0].clone();
    invalid_cipher.id = String::new();
    invalid_sync.ciphers.push(invalid_cipher);

    assert!(storage.apply_sync(&invalid_sync, 2_000).is_err());

    assert_eq!(storage.last_sync_at_ms().unwrap(), Some(1_000));
    let ciphers = storage.list_ciphers().unwrap();
    assert_eq!(ciphers.len(), 1);
    assert_eq!(ciphers[0].id, "cipher-initial");
    let folders = storage.list_folders().unwrap();
    assert_eq!(folders.len(), 1);
    assert_eq!(folders[0].id, "folder-initial");
}

#[test]
fn sqlite_clear_all_removes_all_cached_records() {
    let storage = VaultStorage::open_in_memory().unwrap();
    let user_key = UserKey::generate().unwrap();

    let account = AccountRecord {
        user_id: Some("user-1".to_owned()),
        email: "alice@example.com".to_owned(),
        kdf: KdfConfig::Pbkdf2 { iterations: 1000 },
        encrypted_user_key: "2.wrapped|user|key".to_owned(),
        encrypted_private_key: None,
        user_key_verifier: Some("2.verifier|ct|mac".to_owned()),
    };
    storage.save_account(&account).unwrap();
    storage
        .apply_sync(&sample_sync(&user_key, "cipher-1", "folder-1"), 5_000)
        .unwrap();

    storage.clear_all().unwrap();

    assert_eq!(storage.load_account().unwrap(), None);
    assert_eq!(storage.load_user_key_verifier().unwrap(), None);
    assert_eq!(storage.last_sync_at_ms().unwrap(), None);
    assert_eq!(storage.list_ciphers().unwrap(), Vec::new());
    assert_eq!(storage.list_folders().unwrap(), Vec::new());
}
