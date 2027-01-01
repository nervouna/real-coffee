use crate::crypto::KdfConfig;
use crate::error::CoreError;
use crate::model::{Cipher, Collection, Folder, Profile, SyncResponse};
use rusqlite::{Connection, OptionalExtension, Transaction, TransactionBehavior, params};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

const SCHEMA_SQL: &str = "
CREATE TABLE IF NOT EXISTS account_state (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    user_id TEXT,
    email TEXT NOT NULL,
    kdf_type INTEGER NOT NULL,
    kdf_iterations INTEGER NOT NULL,
    kdf_memory INTEGER,
    kdf_parallelism INTEGER,
    encrypted_user_key TEXT NOT NULL,
    encrypted_private_key TEXT,
    user_key_verifier TEXT,
    server_url TEXT
);

CREATE TABLE IF NOT EXISTS sync_meta (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    last_sync_at_ms INTEGER NOT NULL,
    object_name TEXT,
    profile_json TEXT,
    domains_json TEXT,
    sends_json TEXT NOT NULL,
    policies_json TEXT NOT NULL,
    extra_json TEXT NOT NULL,
    remote_revision_ms INTEGER,
    remote_revision_sync_at_ms INTEGER
);

CREATE TABLE IF NOT EXISTS ciphers (
    id TEXT PRIMARY KEY CHECK (length(id) > 0),
    folder_id TEXT,
    organization_id TEXT,
    cipher_type INTEGER NOT NULL,
    revision_date TEXT,
    deleted_date TEXT,
    payload_json TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS folders (
    id TEXT PRIMARY KEY CHECK (length(id) > 0),
    revision_date TEXT,
    payload_json TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS collections (
    id TEXT PRIMARY KEY CHECK (length(id) > 0),
    organization_id TEXT,
    payload_json TEXT NOT NULL
);
";

trait SqliteResultExt<T> {
    fn map_sqlite(self) -> Result<T, CoreError>;
}

impl<T> SqliteResultExt<T> for Result<T, rusqlite::Error> {
    fn map_sqlite(self) -> Result<T, CoreError> {
        self.map_err(|err| CoreError::Storage(format!("sqlite error: {err}")))
    }
}

trait JsonResultExt<T> {
    fn map_json(self) -> Result<T, CoreError>;
}

impl<T> JsonResultExt<T> for Result<T, serde_json::Error> {
    fn map_json(self) -> Result<T, CoreError> {
        self.map_err(|err| CoreError::Serialization(format!("cached JSON error: {err}")))
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AccountRecord {
    pub user_id: Option<String>,
    pub email: String,
    pub kdf: KdfConfig,
    pub encrypted_user_key: String,
    pub encrypted_private_key: Option<String>,
    pub user_key_verifier: Option<String>,
    pub server_url: Option<String>,
}

pub(crate) struct CipherWrite {
    account: AccountRecord,
    original: Option<Box<Cipher>>,
    destination: Option<String>,
    version: StorageVersion,
    known_folders: Arc<BTreeSet<String>>,
}

impl CipherWrite {
    pub(crate) fn original(&self) -> Result<&Cipher, CoreError> {
        self.original
            .as_deref()
            .ok_or_else(|| CoreError::NotFound("item not found".to_owned()))
    }

    fn require_original(&self, current: Option<&Cipher>) -> Result<(), CoreError> {
        if current != self.original.as_deref() {
            return Err(CoreError::Conflict(
                "item changed locally; sync again".to_owned(),
            ));
        }
        Ok(())
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) struct StorageVersion {
    peer: i64,
    local: u64,
}

impl StorageVersion {
    fn read(conn: &Connection) -> Result<Self, CoreError> {
        Ok(Self {
            peer: read_data_version(conn)?,
            local: conn.total_changes(),
        })
    }
}

struct FolderIndex {
    peer: i64,
    ids: Arc<BTreeSet<String>>,
}

pub struct VaultStorage {
    conn: Mutex<Connection>,
    folder_index: Mutex<Option<FolderIndex>>,
}

impl std::fmt::Debug for VaultStorage {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("VaultStorage").finish_non_exhaustive()
    }
}

impl VaultStorage {
    pub fn open(path: impl AsRef<Path>) -> Result<Self, CoreError> {
        let conn = Connection::open(path).map_sqlite()?;
        configure_connection(&conn, true)?;
        Ok(Self {
            conn: Mutex::new(conn),
            folder_index: Mutex::new(None),
        })
    }

    pub fn open_in_memory() -> Result<Self, CoreError> {
        let conn = Connection::open_in_memory().map_sqlite()?;
        configure_connection(&conn, false)?;
        Ok(Self {
            conn: Mutex::new(conn),
            folder_index: Mutex::new(None),
        })
    }

    fn lock_conn(&self) -> Result<MutexGuard<'_, Connection>, CoreError> {
        self.conn
            .lock()
            .map_err(|_| CoreError::Storage("sqlite connection lock poisoned".to_owned()))
    }

    fn folder_index(&self) -> Result<MutexGuard<'_, Option<FolderIndex>>, CoreError> {
        self.folder_index
            .lock()
            .map_err(|_| CoreError::Storage("folder index lock poisoned".to_owned()))
    }

    fn folder_ids(&self, conn: &Connection, peer: i64) -> Result<Arc<BTreeSet<String>>, CoreError> {
        let mut index = self.folder_index()?;
        if let Some(cached) = index.as_ref()
            && cached.peer == peer
        {
            return Ok(Arc::clone(&cached.ids));
        }
        let ids = conn
            .prepare("SELECT id FROM folders")
            .map_sqlite()?
            .query_map([], |row| row.get(0))
            .map_sqlite()?
            .collect::<Result<BTreeSet<String>, _>>()
            .map_sqlite()?;
        let ids = Arc::new(ids);
        *index = Some(FolderIndex {
            peer,
            ids: Arc::clone(&ids),
        });
        Ok(ids)
    }

    pub fn save_account(&self, account: &AccountRecord) -> Result<(), CoreError> {
        let conn = self.lock_conn()?;
        upsert_account(&conn, account)
    }

    pub fn commit_sign_in(
        &self,
        account: &AccountRecord,
        initial_sync: Option<(&SyncResponse, i64)>,
        reset_cache: bool,
    ) -> Result<(), CoreError> {
        let mut conn = self.lock_conn()?;
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_sqlite()?;
        if reset_cache {
            clear_all_tables(&tx)?;
        }
        *self.folder_index()? = None;
        upsert_account(&tx, account)?;
        if let Some((sync, synced_at_ms)) = initial_sync {
            save_sync_meta(&tx, sync, synced_at_ms, None)?;
            replace_ciphers(&tx, &sync.ciphers)?;
            replace_folders(&tx, &sync.folders)?;
            replace_collections(&tx, &sync.collections)?;
        }
        tx.commit().map_sqlite()?;
        Ok(())
    }

    pub fn load_account(&self) -> Result<Option<AccountRecord>, CoreError> {
        let conn = self.lock_conn()?;
        conn.query_row(
            "SELECT
                user_id,
                email,
                kdf_type,
                kdf_iterations,
                kdf_memory,
                kdf_parallelism,
                encrypted_user_key,
                encrypted_private_key,
                user_key_verifier,
                server_url
            FROM account_state
            WHERE id = 1",
            [],
            |row| {
                Ok((
                    row.get::<_, Option<String>>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, i64>(2)?,
                    row.get::<_, i64>(3)?,
                    row.get::<_, Option<i64>>(4)?,
                    row.get::<_, Option<i64>>(5)?,
                    row.get::<_, String>(6)?,
                    row.get::<_, Option<String>>(7)?,
                    row.get::<_, Option<String>>(8)?,
                    row.get::<_, Option<String>>(9)?,
                ))
            },
        )
        .optional()
        .map_sqlite()?
        .map(
            |(
                user_id,
                email,
                kdf_type,
                kdf_iterations,
                kdf_memory,
                kdf_parallelism,
                encrypted_user_key,
                encrypted_private_key,
                user_key_verifier,
                server_url,
            )| {
                let kdf = decode_kdf(kdf_type, kdf_iterations, kdf_memory, kdf_parallelism)?;
                Ok(AccountRecord {
                    user_id,
                    email,
                    kdf,
                    encrypted_user_key,
                    encrypted_private_key,
                    user_key_verifier,
                    server_url,
                })
            },
        )
        .transpose()
    }

    pub fn load_user_key_verifier(&self) -> Result<Option<String>, CoreError> {
        let conn = self.lock_conn()?;
        let row = conn
            .query_row(
                "SELECT user_key_verifier FROM account_state WHERE id = 1",
                [],
                |r| r.get::<_, Option<String>>(0),
            )
            .optional()
            .map_sqlite()?;
        Ok(row.flatten())
    }

    pub fn set_user_key_verifier(&self, verifier: &str) -> Result<(), CoreError> {
        let conn = self.lock_conn()?;
        let updated = conn
            .execute(
                "UPDATE account_state SET user_key_verifier = ?1 WHERE id = 1",
                params![verifier],
            )
            .map_sqlite()?;
        if updated == 0 {
            return Err(CoreError::SignedOut);
        }
        Ok(())
    }

    pub fn apply_sync(
        &self,
        sync: &SyncResponse,
        synced_at_ms: i64,
        remote_revision_ms: Option<i64>,
    ) -> Result<(), CoreError> {
        self.apply_sync_at_version(
            sync,
            synced_at_ms,
            remote_revision_ms,
            self.data_version()?,
            None,
        )
    }

    pub(crate) fn apply_sync_at_version(
        &self,
        sync: &SyncResponse,
        synced_at_ms: i64,
        remote_revision_ms: Option<i64>,
        expected_version: i64,
        expected_account: Option<&AccountRecord>,
    ) -> Result<(), CoreError> {
        let mut conn = self.lock_conn()?;
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_sqlite()?;

        if let Some(account) = expected_account {
            require_account(&tx, account)?;
        }
        if read_data_version(&tx)? != expected_version {
            return Err(CoreError::Conflict(
                "another connection modified the vault while syncing; sync again".to_owned(),
            ));
        }
        *self.folder_index()? = None;
        save_sync_meta(&tx, sync, synced_at_ms, remote_revision_ms)?;
        if let Some(profile) = &sync.profile {
            update_account_from_profile(&tx, profile)?;
        }
        replace_ciphers(&tx, &sync.ciphers)?;
        replace_folders(&tx, &sync.folders)?;
        replace_collections(&tx, &sync.collections)?;

        tx.commit().map_sqlite()?;
        Ok(())
    }

    pub fn last_sync_at_ms(&self) -> Result<Option<i64>, CoreError> {
        let conn = self.lock_conn()?;
        conn.query_row(
            "SELECT last_sync_at_ms FROM sync_meta WHERE id = 1",
            [],
            |row| row.get::<_, i64>(0),
        )
        .optional()
        .map_sqlite()
    }

    pub fn remote_revision_ms(&self) -> Result<Option<i64>, CoreError> {
        let conn = self.lock_conn()?;
        let row = conn
            .query_row(
                "SELECT remote_revision_ms FROM sync_meta
                WHERE id = 1 AND remote_revision_sync_at_ms = last_sync_at_ms",
                [],
                |row| row.get::<_, Option<i64>>(0),
            )
            .optional()
            .map_sqlite()?;
        Ok(row.flatten())
    }

    pub fn confirm_remote_revision(
        &self,
        remote_revision_ms: i64,
        checked_at_ms: i64,
    ) -> Result<bool, CoreError> {
        self.confirm_revision_for_account(None, remote_revision_ms, checked_at_ms)
    }

    pub(crate) fn confirm_revision_for_account(
        &self,
        expected_account: Option<&AccountRecord>,
        remote_revision_ms: i64,
        checked_at_ms: i64,
    ) -> Result<bool, CoreError> {
        let mut conn = self.lock_conn()?;
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_sqlite()?;
        if let Some(account) = expected_account {
            require_account(&tx, account)?;
        }
        let updated = tx
            .execute(
                "UPDATE sync_meta
                SET last_sync_at_ms = ?1, remote_revision_sync_at_ms = ?1
                WHERE id = 1
                    AND remote_revision_ms = ?2
                    AND remote_revision_sync_at_ms = last_sync_at_ms",
                params![checked_at_ms, remote_revision_ms],
            )
            .map_sqlite()?;
        tx.commit().map_sqlite()?;
        Ok(updated == 1)
    }

    pub fn load_profile(&self) -> Result<Option<Profile>, CoreError> {
        let conn = self.lock_conn()?;
        let row = conn
            .query_row("SELECT profile_json FROM sync_meta WHERE id = 1", [], |r| {
                r.get::<_, Option<String>>(0)
            })
            .optional()
            .map_sqlite()?;
        row.flatten()
            .map(|json| serde_json::from_str(&json).map_json())
            .transpose()
    }

    pub fn load_sync_response(&self) -> Result<Option<SyncResponse>, CoreError> {
        let conn = self.lock_conn()?;
        let meta = conn
            .query_row(
                "SELECT object_name, profile_json, domains_json, sends_json, policies_json, extra_json
                FROM sync_meta
                WHERE id = 1",
                [],
                |row| {
                    Ok((
                        row.get::<_, Option<String>>(0)?,
                        row.get::<_, Option<String>>(1)?,
                        row.get::<_, Option<String>>(2)?,
                        row.get::<_, String>(3)?,
                        row.get::<_, String>(4)?,
                        row.get::<_, String>(5)?,
                    ))
                },
            )
            .optional()
            .map_sqlite()?;

        let Some((object, profile_json, domains_json, sends_json, policies_json, extra_json)) =
            meta
        else {
            return Ok(None);
        };

        let profile: Option<Profile> = profile_json
            .map(|raw| serde_json::from_str(&raw).map_json())
            .transpose()?;
        let domains: Option<Value> = domains_json
            .map(|raw| serde_json::from_str(&raw).map_json())
            .transpose()?;
        let sends: Vec<Value> = serde_json::from_str(&sends_json).map_json()?;
        let policies: Vec<Value> = serde_json::from_str(&policies_json).map_json()?;
        let extra: BTreeMap<String, Value> = serde_json::from_str(&extra_json).map_json()?;

        let folders =
            load_json_rows::<Folder>(&conn, "SELECT payload_json FROM folders ORDER BY rowid ASC")?;
        let collections = load_json_rows::<Collection>(
            &conn,
            "SELECT payload_json FROM collections ORDER BY rowid ASC",
        )?;
        let ciphers =
            load_json_rows::<Cipher>(&conn, "SELECT payload_json FROM ciphers ORDER BY rowid ASC")?;

        Ok(Some(SyncResponse {
            object,
            profile,
            folders,
            collections,
            ciphers,
            domains,
            sends,
            policies,
            extra,
        }))
    }

    pub(crate) fn check_account(&self, account: &AccountRecord) -> Result<(), CoreError> {
        let conn = self.lock_conn()?;
        require_account(&conn, account)
    }

    pub(crate) fn account_data_version(&self, account: &AccountRecord) -> Result<i64, CoreError> {
        let mut conn = self.lock_conn()?;
        let tx = conn.transaction().map_sqlite()?;
        require_account(&tx, account)?;
        let version = read_data_version(&tx)?;
        tx.commit().map_sqlite()?;
        Ok(version)
    }

    pub fn data_version(&self) -> Result<i64, CoreError> {
        let conn = self.lock_conn()?;
        read_data_version(&conn)
    }

    pub fn local_change_count(&self) -> Result<u64, CoreError> {
        Ok(self.lock_conn()?.total_changes())
    }

    pub fn list_ciphers(&self) -> Result<Vec<Cipher>, CoreError> {
        let conn = self.lock_conn()?;
        load_json_rows(&conn, "SELECT payload_json FROM ciphers ORDER BY rowid ASC")
    }

    pub(crate) fn trashed_item_ids(
        &self,
        account: &AccountRecord,
    ) -> Result<Vec<String>, CoreError> {
        let mut conn = self.lock_conn()?;
        let tx = conn.transaction().map_sqlite()?;
        require_account(&tx, account)?;
        let ids = tx
            .prepare("SELECT id FROM ciphers WHERE deleted_date IS NOT NULL ORDER BY id")
            .map_sqlite()?
            .query_map([], |row| row.get(0))
            .map_sqlite()?
            .collect::<Result<Vec<String>, _>>()
            .map_sqlite()?;
        tx.commit().map_sqlite()?;
        Ok(ids)
    }

    pub fn get_cipher(&self, id: &str) -> Result<Option<Cipher>, CoreError> {
        let conn = self.lock_conn()?;
        Self::read_cipher(&conn, id)
    }

    fn read_cipher(conn: &Connection, id: &str) -> Result<Option<Cipher>, CoreError> {
        let raw = conn
            .query_row(
                "SELECT payload_json FROM ciphers WHERE id = ?1",
                params![id],
                |row| row.get::<_, String>(0),
            )
            .optional()
            .map_sqlite()?;
        raw.map(|json| serde_json::from_str(&json).map_json())
            .transpose()
    }

    pub fn upsert_cipher(&self, cipher: &Cipher) -> Result<(), CoreError> {
        let conn = self.lock_conn()?;
        Self::write_cipher(&conn, cipher)
    }

    pub(crate) fn prepare_cipher_write(
        &self,
        account: &AccountRecord,
        id: Option<&str>,
        destination: Option<&str>,
    ) -> Result<CipherWrite, CoreError> {
        let mut conn = self.lock_conn()?;
        let tx = conn.transaction().map_sqlite()?;
        require_account(&tx, account)?;
        let original = if let Some(id) = id {
            let item = Self::read_cipher(&tx, id)?
                .ok_or_else(|| CoreError::NotFound("item not found".to_owned()))?;
            Some(Box::new(item))
        } else {
            None
        };
        let version = StorageVersion::read(&tx)?;
        let known_folders = self.folder_ids(&tx, version.peer)?;
        tx.commit().map_sqlite()?;
        Ok(CipherWrite {
            account: account.clone(),
            original,
            destination: destination.map(str::to_owned),
            version,
            known_folders,
        })
    }

    pub(crate) fn require_cipher_write(&self, write: &CipherWrite) -> Result<(), CoreError> {
        let mut conn = self.lock_conn()?;
        let tx = conn.transaction().map_sqlite()?;
        require_account(&tx, &write.account)?;
        let source = if let Some(original) = &write.original {
            let current = Self::read_cipher(&tx, &original.id)?;
            write.require_original(current.as_ref())?;
            original.folder_id.as_ref()
        } else {
            None
        };
        for folder in [source, write.destination.as_ref()].into_iter().flatten() {
            if write.known_folders.contains(folder) && !folder_exists(&tx, folder)? {
                return Err(CoreError::Conflict(
                    "item folder was removed; sync again".to_owned(),
                ));
            }
        }
        tx.commit().map_sqlite()
    }

    pub(crate) fn save_cipher_response(
        &self,
        mut write: CipherWrite,
        mut cipher: Cipher,
    ) -> Result<Cipher, CoreError> {
        let mut conn = self.lock_conn()?;
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_sqlite()?;
        require_account(&tx, &write.account)?;
        if write
            .original
            .as_ref()
            .is_some_and(|original| original.id != cipher.id)
        {
            return Err(CoreError::Conflict(
                "unexpected item ID; sync again".to_owned(),
            ));
        }
        let current = Self::read_cipher(&tx, &cipher.id)?;
        if write.original.is_none()
            && current.is_some()
            && StorageVersion::read(&tx)? == write.version
        {
            return Err(CoreError::Conflict(
                "created item ID already in use; sync again".to_owned(),
            ));
        }
        let detached = detach_removed_folder(&tx, &write.known_folders, &mut cipher)?;
        if detached || current.as_ref() != Some(&cipher) {
            if let Some(original) = &mut write.original {
                detach_removed_folder(&tx, &write.known_folders, original)?;
            }
            write.require_original(current.as_ref())?;
            Self::write_cipher(&tx, &cipher)?;
        }
        tx.commit().map_sqlite()?;
        Ok(cipher)
    }

    fn write_cipher(conn: &Connection, cipher: &Cipher) -> Result<(), CoreError> {
        let payload_json = serde_json::to_string(cipher).map_json()?;
        conn.execute(
            "INSERT INTO ciphers (
                id,
                folder_id,
                organization_id,
                cipher_type,
                revision_date,
                deleted_date,
                payload_json
            ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
            ON CONFLICT(id) DO UPDATE SET
                folder_id = excluded.folder_id,
                organization_id = excluded.organization_id,
                cipher_type = excluded.cipher_type,
                revision_date = excluded.revision_date,
                deleted_date = excluded.deleted_date,
                payload_json = excluded.payload_json",
            params![
                cipher.id,
                cipher.folder_id,
                cipher.organization_id,
                i64::from(cipher.cipher_type.0),
                cipher.revision_date,
                cipher.deleted_date,
                payload_json,
            ],
        )
        .map_sqlite()?;
        Ok(())
    }

    pub fn mark_cipher_deleted(&self, id: &str, deleted_date: &str) -> Result<(), CoreError> {
        self.set_cipher_deleted_date(id, Some(deleted_date.to_owned()))
    }

    pub fn clear_cipher_deleted(&self, id: &str) -> Result<(), CoreError> {
        self.set_cipher_deleted_date(id, None)
    }

    fn set_cipher_deleted_date(
        &self,
        id: &str,
        deleted_date: Option<String>,
    ) -> Result<(), CoreError> {
        let mut conn = self.lock_conn()?;
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_sqlite()?;
        let raw = tx
            .query_row(
                "SELECT payload_json FROM ciphers WHERE id = ?1",
                params![id],
                |row| row.get::<_, String>(0),
            )
            .optional()
            .map_sqlite()?
            .ok_or_else(|| CoreError::NotFound(format!("cipher {id} not found")))?;

        let mut cipher: Cipher = serde_json::from_str(&raw).map_json()?;
        cipher.deleted_date = deleted_date;
        let updated_json = serde_json::to_string(&cipher).map_json()?;
        tx.execute(
            "UPDATE ciphers SET deleted_date = ?1, payload_json = ?2 WHERE id = ?3",
            params![cipher.deleted_date, updated_json, id],
        )
        .map_sqlite()?;
        tx.commit().map_sqlite()?;
        Ok(())
    }

    pub(crate) fn delete_unchanged_cipher(&self, write: &CipherWrite) -> Result<(), CoreError> {
        let mut conn = self.lock_conn()?;
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_sqlite()?;
        require_account(&tx, &write.account)?;
        let id = &write.original()?.id;
        let current = Self::read_cipher(&tx, id)?;
        write.require_original(current.as_ref())?;
        let deleted = tx
            .execute("DELETE FROM ciphers WHERE id = ?1", params![id])
            .map_sqlite()?;
        if deleted != 1 {
            return Err(CoreError::Conflict("trash item not removed".to_owned()));
        }
        invalidate_remote_revision(&tx)?;
        tx.commit().map_sqlite()
    }

    pub fn delete_cipher(&self, id: &str) -> Result<(), CoreError> {
        let conn = self.lock_conn()?;
        conn.execute("DELETE FROM ciphers WHERE id = ?1", params![id])
            .map_sqlite()?;
        Ok(())
    }

    pub fn list_folders(&self) -> Result<Vec<Folder>, CoreError> {
        let conn = self.lock_conn()?;
        load_json_rows(&conn, "SELECT payload_json FROM folders ORDER BY rowid ASC")
    }

    pub fn get_folder(&self, id: &str) -> Result<Option<Folder>, CoreError> {
        let conn = self.lock_conn()?;
        Self::read_folder(&conn, id)
    }

    fn read_folder(conn: &Connection, id: &str) -> Result<Option<Folder>, CoreError> {
        let raw = conn
            .query_row(
                "SELECT payload_json FROM folders WHERE id = ?1",
                params![id],
                |row| row.get::<_, String>(0),
            )
            .optional()
            .map_sqlite()?;
        raw.map(|json| serde_json::from_str(&json).map_json())
            .transpose()
    }

    pub fn upsert_folder(&self, folder: &Folder) -> Result<(), CoreError> {
        let conn = self.lock_conn()?;
        *self.folder_index()? = None;
        let payload_json = serde_json::to_string(folder).map_json()?;
        conn.execute(
            "INSERT INTO folders (id, revision_date, payload_json)
            VALUES (?1, ?2, ?3)
            ON CONFLICT(id) DO UPDATE SET
                revision_date = excluded.revision_date,
                payload_json = excluded.payload_json",
            params![folder.id, folder.revision_date, payload_json],
        )
        .map_sqlite()?;
        Ok(())
    }

    pub(crate) fn folder_write_version(
        &self,
        account: &AccountRecord,
    ) -> Result<StorageVersion, CoreError> {
        let mut conn = self.lock_conn()?;
        let tx = conn.transaction().map_sqlite()?;
        require_account(&tx, account)?;
        let version = StorageVersion::read(&tx)?;
        tx.commit().map_sqlite()?;
        Ok(version)
    }

    pub(crate) fn save_created_folder(
        &self,
        account: &AccountRecord,
        created: &Folder,
        expected: StorageVersion,
    ) -> Result<Option<StorageVersion>, CoreError> {
        let mut conn = self.lock_conn()?;
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_sqlite()?;
        require_account(&tx, account)?;
        let version = StorageVersion::read(&tx)?;
        if let Some(current) = Self::read_folder(&tx, &created.id)? {
            if version == expected || current != *created {
                return Err(CoreError::Conflict(
                    "created folder ID already in use; sync again".to_owned(),
                ));
            }
            tx.commit().map_sqlite()?;
            return Ok(None);
        }
        if version != expected {
            tx.commit().map_sqlite()?;
            return Ok(Some(version));
        }
        let payload = serde_json::to_string(created).map_json()?;
        *self.folder_index()? = None;
        tx.execute(
            "INSERT INTO folders (id, revision_date, payload_json) VALUES (?1, ?2, ?3)",
            params![created.id, created.revision_date, payload],
        )
        .map_sqlite()?;
        tx.commit().map_sqlite()?;
        Ok(None)
    }

    pub(crate) fn folder_member_versions(
        &self,
        account: &AccountRecord,
        id: &str,
    ) -> Result<Vec<Vec<u8>>, CoreError> {
        let mut conn = self.lock_conn()?;
        let tx = conn.transaction().map_sqlite()?;
        require_account(&tx, account)?;
        let members = read_folder_members(&tx, id)?;
        tx.commit().map_sqlite()?;
        Ok(members)
    }

    pub(crate) fn folder_for_write(
        &self,
        account: &AccountRecord,
        id: &str,
        expected_members: Option<&[Vec<u8>]>,
    ) -> Result<Folder, CoreError> {
        let mut conn = self.lock_conn()?;
        let tx = conn.transaction().map_sqlite()?;
        require_account(&tx, account)?;
        let folder = Self::read_folder(&tx, id)?;
        require_folder_members(&tx, id, expected_members)?;
        tx.commit().map_sqlite()?;
        folder.ok_or_else(|| CoreError::NotFound("folder not found".to_owned()))
    }

    pub(crate) fn commit_folder_change(
        &self,
        account: &AccountRecord,
        original: &Folder,
        renamed: Option<&Folder>,
        expected_members: Option<&[Vec<u8>]>,
    ) -> Result<(), CoreError> {
        let mut conn = self.lock_conn()?;
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_sqlite()?;
        require_account(&tx, account)?;
        if Self::read_folder(&tx, &original.id)?.as_ref() != Some(original) {
            return Err(CoreError::Conflict(
                "folder changed locally; sync again".to_owned(),
            ));
        }
        require_folder_members(&tx, &original.id, expected_members)?;

        let changed = if let Some(folder) = renamed {
            let payload = serde_json::to_string(folder).map_json()?;
            tx.execute(
                "UPDATE folders SET revision_date = ?1, payload_json = ?2 WHERE id = ?3",
                params![folder.revision_date, payload, original.id],
            )
            .map_sqlite()?
        } else {
            *self.folder_index()? = None;
            let deleted = tx
                .execute("DELETE FROM folders WHERE id = ?1", params![original.id])
                .map_sqlite()?;
            tx.execute(
                "UPDATE ciphers SET folder_id = NULL,
                 payload_json = json_set(payload_json, '$.folderId', NULL) WHERE folder_id = ?1",
                params![original.id],
            )
            .map_sqlite()?;
            deleted
        };
        if changed != 1 {
            return Err(CoreError::Conflict(
                "folder not updated; sync again".to_owned(),
            ));
        }
        invalidate_remote_revision(&tx)?;
        tx.commit().map_sqlite()
    }

    pub fn clear_all(&self) -> Result<(), CoreError> {
        let mut conn = self.lock_conn()?;
        *self.folder_index()? = None;
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_sqlite()?;
        clear_all_tables(&tx)?;
        tx.commit().map_sqlite()?;
        Ok(())
    }
}

fn invalidate_remote_revision(tx: &Transaction<'_>) -> Result<(), CoreError> {
    tx.execute(
        "UPDATE sync_meta SET remote_revision_ms = NULL, remote_revision_sync_at_ms = NULL
             WHERE remote_revision_ms IS NOT NULL OR remote_revision_sync_at_ms IS NOT NULL",
        [],
    )
    .map_sqlite()?;
    Ok(())
}

fn read_data_version(conn: &Connection) -> Result<i64, CoreError> {
    conn.query_row("PRAGMA data_version", [], |row| row.get(0))
        .map_sqlite()
}

fn detach_removed_folder(
    conn: &Connection,
    known: &BTreeSet<String>,
    cipher: &mut Cipher,
) -> Result<bool, CoreError> {
    if let Some(folder) = &cipher.folder_id
        && known.contains(folder)
        && !folder_exists(conn, folder)?
    {
        cipher.folder_id = None;
        return Ok(true);
    }
    Ok(false)
}

fn read_folder_members(conn: &Connection, id: &str) -> Result<Vec<Vec<u8>>, CoreError> {
    let mut statement = conn
        .prepare("SELECT id, payload_json FROM ciphers WHERE folder_id = ?1 ORDER BY id")
        .map_sqlite()?;
    statement
        .query_map(params![id], |row| {
            let member: String = row.get(0)?;
            let encrypted: String = row.get(1)?;
            let mut version = Sha256::new();
            version.update(member.len().to_be_bytes());
            version.update(member.as_bytes());
            version.update(encrypted.as_bytes());
            Ok(version.finalize().to_vec())
        })
        .map_sqlite()?
        .collect::<Result<_, _>>()
        .map_sqlite()
}

fn require_folder_members(
    conn: &Connection,
    id: &str,
    expected: Option<&[Vec<u8>]>,
) -> Result<(), CoreError> {
    if let Some(expected) = expected
        && read_folder_members(conn, id)? != expected
    {
        return Err(CoreError::Conflict(
            "folder items changed; sync again".to_owned(),
        ));
    }
    Ok(())
}

fn folder_exists(conn: &Connection, id: &str) -> Result<bool, CoreError> {
    conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM folders WHERE id = ?1)",
        params![id],
        |row| row.get(0),
    )
    .map_sqlite()
}

fn require_account(conn: &Connection, account: &AccountRecord) -> Result<(), CoreError> {
    let valid = conn
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM account_state
             WHERE id = 1 AND user_id IS ?1 AND email = ?2
             AND server_url IS ?3 AND encrypted_user_key = ?4)",
            params![
                account.user_id,
                account.email,
                account.server_url,
                account.encrypted_user_key
            ],
            |row| row.get::<_, bool>(0),
        )
        .map_sqlite()?;
    if !valid {
        return Err(CoreError::SignedOut);
    }
    Ok(())
}

fn clear_all_tables(conn: &Connection) -> Result<(), CoreError> {
    conn.execute_batch(
        "DELETE FROM ciphers;
         DELETE FROM folders;
         DELETE FROM collections;
         DELETE FROM sync_meta;
         DELETE FROM account_state;",
    )
    .map_sqlite()
}

fn upsert_account(conn: &Connection, account: &AccountRecord) -> Result<(), CoreError> {
    let (kdf_type, kdf_iterations, kdf_memory, kdf_parallelism) = encode_kdf(account.kdf);
    conn.execute(
        "INSERT INTO account_state (
            id,
            user_id,
            email,
            kdf_type,
            kdf_iterations,
            kdf_memory,
            kdf_parallelism,
            encrypted_user_key,
            encrypted_private_key,
            user_key_verifier,
            server_url
        ) VALUES (1, ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
        ON CONFLICT(id) DO UPDATE SET
            user_id = excluded.user_id,
            email = excluded.email,
            kdf_type = excluded.kdf_type,
            kdf_iterations = excluded.kdf_iterations,
            kdf_memory = excluded.kdf_memory,
            kdf_parallelism = excluded.kdf_parallelism,
            encrypted_user_key = excluded.encrypted_user_key,
            encrypted_private_key = excluded.encrypted_private_key,
            user_key_verifier = COALESCE(excluded.user_key_verifier, account_state.user_key_verifier),
            server_url = excluded.server_url",
        params![
            account.user_id,
            account.email,
            kdf_type,
            kdf_iterations,
            kdf_memory,
            kdf_parallelism,
            account.encrypted_user_key,
            account.encrypted_private_key,
            account.user_key_verifier,
            account.server_url,
        ],
    )
    .map_sqlite()?;
    Ok(())
}

fn save_sync_meta(
    tx: &Transaction<'_>,
    sync: &SyncResponse,
    synced_at_ms: i64,
    remote_revision_ms: Option<i64>,
) -> Result<(), CoreError> {
    let remote_revision_sync_at_ms = remote_revision_ms.map(|_| synced_at_ms);
    let profile_json = sync
        .profile
        .as_ref()
        .map(serde_json::to_string)
        .transpose()
        .map_json()?;
    let domains_json = sync
        .domains
        .as_ref()
        .map(serde_json::to_string)
        .transpose()
        .map_json()?;
    let sends_json = serde_json::to_string(&sync.sends).map_json()?;
    let policies_json = serde_json::to_string(&sync.policies).map_json()?;
    let extra_json = serde_json::to_string(&sync.extra).map_json()?;

    tx.execute(
        "INSERT INTO sync_meta (
            id,
            last_sync_at_ms,
            object_name,
            profile_json,
            domains_json,
            sends_json,
            policies_json,
            extra_json,
            remote_revision_ms,
            remote_revision_sync_at_ms
        ) VALUES (1, ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
        ON CONFLICT(id) DO UPDATE SET
            last_sync_at_ms = excluded.last_sync_at_ms,
            object_name = excluded.object_name,
            profile_json = excluded.profile_json,
            domains_json = excluded.domains_json,
            sends_json = excluded.sends_json,
            policies_json = excluded.policies_json,
            extra_json = excluded.extra_json,
            remote_revision_ms = excluded.remote_revision_ms,
            remote_revision_sync_at_ms = excluded.remote_revision_sync_at_ms",
        params![
            synced_at_ms,
            sync.object,
            profile_json,
            domains_json,
            sends_json,
            policies_json,
            extra_json,
            remote_revision_ms,
            remote_revision_sync_at_ms,
        ],
    )
    .map_sqlite()?;
    Ok(())
}

fn replace_ciphers(tx: &Transaction<'_>, ciphers: &[Cipher]) -> Result<(), CoreError> {
    tx.execute("DELETE FROM ciphers", []).map_sqlite()?;
    let mut stmt = tx
        .prepare(
            "INSERT INTO ciphers (
                id,
                folder_id,
                organization_id,
                cipher_type,
                revision_date,
                deleted_date,
                payload_json
            ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
        )
        .map_sqlite()?;
    for cipher in ciphers {
        let payload_json = serde_json::to_string(cipher).map_json()?;
        stmt.execute(params![
            cipher.id,
            cipher.folder_id,
            cipher.organization_id,
            i64::from(cipher.cipher_type.0),
            cipher.revision_date,
            cipher.deleted_date,
            payload_json,
        ])
        .map_sqlite()?;
    }
    Ok(())
}

fn replace_folders(tx: &Transaction<'_>, folders: &[Folder]) -> Result<(), CoreError> {
    tx.execute("DELETE FROM folders", []).map_sqlite()?;
    let mut stmt = tx
        .prepare("INSERT INTO folders (id, revision_date, payload_json) VALUES (?1, ?2, ?3)")
        .map_sqlite()?;
    for folder in folders {
        let payload_json = serde_json::to_string(folder).map_json()?;
        stmt.execute(params![folder.id, folder.revision_date, payload_json])
            .map_sqlite()?;
    }
    Ok(())
}

fn replace_collections(tx: &Transaction<'_>, collections: &[Collection]) -> Result<(), CoreError> {
    tx.execute("DELETE FROM collections", []).map_sqlite()?;
    let mut stmt = tx
        .prepare("INSERT INTO collections (id, organization_id, payload_json) VALUES (?1, ?2, ?3)")
        .map_sqlite()?;
    for collection in collections {
        let payload_json = serde_json::to_string(collection).map_json()?;
        stmt.execute(params![
            collection.id,
            collection.organization_id,
            payload_json
        ])
        .map_sqlite()?;
    }
    Ok(())
}

fn configure_connection(conn: &Connection, file_backed: bool) -> Result<(), CoreError> {
    conn.busy_timeout(Duration::from_secs(5)).map_sqlite()?;
    conn.pragma_update(None, "secure_delete", "ON")
        .map_sqlite()?;
    if file_backed {
        let _ = conn
            .query_row("PRAGMA journal_mode = WAL", [], |row| {
                row.get::<_, String>(0)
            })
            .map_sqlite()?;
    }
    conn.execute_batch(SCHEMA_SQL).map_sqlite()?;
    migrate_account_server_url(conn)?;
    migrate_sync_meta_remote_revision(conn)
}

const SYNC_META_REMOTE_REVISION_COLUMNS: [&str; 2] =
    ["remote_revision_ms", "remote_revision_sync_at_ms"];

fn sync_meta_has_column(conn: &Connection, column: &str) -> Result<bool, CoreError> {
    conn.prepare("SELECT 1 FROM pragma_table_info('sync_meta') WHERE name = ?1")
        .map_sqlite()?
        .exists(params![column])
        .map_sqlite()
}

fn migrate_sync_meta_remote_revision(conn: &Connection) -> Result<(), CoreError> {
    let mut complete = true;
    for column in SYNC_META_REMOTE_REVISION_COLUMNS {
        complete &= sync_meta_has_column(conn, column)?;
    }
    if complete {
        return Ok(());
    }
    conn.execute_batch("BEGIN IMMEDIATE").map_sqlite()?;
    let result = SYNC_META_REMOTE_REVISION_COLUMNS
        .iter()
        .try_for_each(|column| {
            if sync_meta_has_column(conn, column)? {
                return Ok(());
            }
            conn.execute_batch(&format!(
                "ALTER TABLE sync_meta ADD COLUMN {column} INTEGER"
            ))
            .map_sqlite()
        });
    match result {
        Ok(()) => conn.execute_batch("COMMIT").map_sqlite(),
        Err(err) => {
            let _ = conn.execute_batch("ROLLBACK");
            Err(err)
        }
    }
}

fn migrate_account_server_url(conn: &Connection) -> Result<(), CoreError> {
    let has_column = conn
        .prepare("SELECT 1 FROM pragma_table_info('account_state') WHERE name = 'server_url'")
        .map_sqlite()?
        .exists([])
        .map_sqlite()?;
    if !has_column {
        conn.execute_batch("ALTER TABLE account_state ADD COLUMN server_url TEXT")
            .map_sqlite()?;
    }
    Ok(())
}

fn update_account_from_profile(tx: &Transaction<'_>, profile: &Profile) -> Result<(), CoreError> {
    let kdf = profile.kdf_config()?;
    if let Some(kdf_config) = kdf {
        let (kdf_type, kdf_iterations, kdf_memory, kdf_parallelism) = encode_kdf(kdf_config);
        tx.execute(
            "UPDATE account_state
            SET
                user_id = ?1,
                email = ?2,
                kdf_type = ?3,
                kdf_iterations = ?4,
                kdf_memory = ?5,
                kdf_parallelism = ?6,
                encrypted_user_key = COALESCE(?7, encrypted_user_key),
                encrypted_private_key = COALESCE(?8, encrypted_private_key)
            WHERE id = 1",
            params![
                profile.id,
                profile.email,
                kdf_type,
                kdf_iterations,
                kdf_memory,
                kdf_parallelism,
                profile.key,
                profile.private_key,
            ],
        )
        .map_sqlite()?;
    } else {
        tx.execute(
            "UPDATE account_state
            SET
                user_id = ?1,
                email = ?2,
                encrypted_user_key = COALESCE(?3, encrypted_user_key),
                encrypted_private_key = COALESCE(?4, encrypted_private_key)
            WHERE id = 1",
            params![profile.id, profile.email, profile.key, profile.private_key],
        )
        .map_sqlite()?;
    }
    Ok(())
}

fn load_json_rows<T: serde::de::DeserializeOwned>(
    conn: &Connection,
    sql: &str,
) -> Result<Vec<T>, CoreError> {
    let mut stmt = conn.prepare(sql).map_sqlite()?;
    let rows = stmt
        .query_map([], |row| row.get::<_, String>(0))
        .map_sqlite()?;
    let mut items = Vec::new();
    for row in rows {
        let json = row.map_sqlite()?;
        let item: T = serde_json::from_str(&json).map_json()?;
        items.push(item);
    }
    Ok(items)
}

fn encode_kdf(kdf: KdfConfig) -> (i64, i64, Option<i64>, Option<i64>) {
    match kdf {
        KdfConfig::Pbkdf2 { iterations } => (
            i64::from(KdfConfig::PBKDF2_TYPE),
            i64::from(iterations),
            None,
            None,
        ),
        KdfConfig::Argon2id {
            iterations,
            memory_mb,
            parallelism,
        } => (
            i64::from(KdfConfig::ARGON2ID_TYPE),
            i64::from(iterations),
            Some(i64::from(memory_mb)),
            Some(i64::from(parallelism)),
        ),
    }
}

fn decode_kdf(
    kdf_type: i64,
    kdf_iterations: i64,
    kdf_memory: Option<i64>,
    kdf_parallelism: Option<i64>,
) -> Result<KdfConfig, CoreError> {
    let kdf_type_u8 = u8::try_from(kdf_type)
        .map_err(|_| CoreError::Storage("invalid stored KDF type".to_owned()))?;
    let iterations = u32::try_from(kdf_iterations)
        .map_err(|_| CoreError::Storage("invalid stored KDF iterations".to_owned()))?;
    let memory = kdf_memory
        .map(u32::try_from)
        .transpose()
        .map_err(|_| CoreError::Storage("invalid stored KDF memory".to_owned()))?;
    let parallelism = kdf_parallelism
        .map(u32::try_from)
        .transpose()
        .map_err(|_| CoreError::Storage("invalid stored KDF parallelism".to_owned()))?;
    KdfConfig::from_prelogin(kdf_type_u8, iterations, memory, parallelism)
}
