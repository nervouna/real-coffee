use crate::error::FfiError;
use crate::types::{
    FfiAssertPasskeyOutcome, FfiAssertPasskeyRequest, FfiCreatePasskeyOutcome,
    FfiCreatePasskeyRequest, FfiSessionTokens, FfiSignInOutcome, FfiSyncIfChangedOutcome,
    FfiSyncSummary, FfiTrashOutcome, FfiTwoFactorProvider, FfiVaultFolder, FfiVaultItem,
    FfiVaultPasskeyEntry, FfiVaultProfile, FfiVaultStatus, NewFfiVaultItem,
};
use rc_core::api::{
    AuthSession, DeviceType, ServerUrl, TwoFactorAuth, TwoFactorProvider, VaultwardenClient,
};
use rc_core::error::CoreError;
use rc_core::model::{NewVaultItem, VaultItem};
use rc_core::passkey::{VaultAssertPasskeySpec, VaultCreatePasskeySpec};
use rc_core::secret::{SecretBytes, SecretString};
use rc_core::storage::VaultStorage;
use rc_core::vault::{DeviceInfo, SessionEpoch, TrashCancellation, VaultEngine};
use serde_json::Map;
use std::future::Future;
use std::sync::Arc;

#[uniffi::export(callback_interface)]
pub trait FfiTrashAuthorization: Send + Sync {
    fn is_current(&self) -> bool;
}

#[derive(Default, uniffi::Object)]
pub struct FfiTrashCancellation {
    batch: TrashCancellation,
}

#[uniffi::export]
impl FfiTrashCancellation {
    #[uniffi::constructor]
    #[must_use]
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    pub fn cancel(&self) {
        self.batch.cancel();
    }

    #[must_use]
    pub fn is_cancelled(&self) -> bool {
        self.batch.is_cancelled()
    }
}

#[derive(uniffi::Object)]
pub struct FfiVaultEngine {
    runtime: tokio::runtime::Runtime,
    engine: VaultEngine,
    device: DeviceInfo,
}

impl std::fmt::Debug for FfiVaultEngine {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("FfiVaultEngine")
            .field("status", &self.engine.status())
            .finish_non_exhaustive()
    }
}

impl FfiVaultEngine {
    fn block_on<F, T>(&self, future: F) -> Result<T, FfiError>
    where
        F: Future<Output = Result<T, CoreError>> + Send,
        T: Send,
    {
        if tokio::runtime::Handle::try_current().is_ok() {
            std::thread::scope(|scope| {
                scope
                    .spawn(|| self.runtime.block_on(future))
                    .join()
                    .map_err(|_| FfiError::Storage {
                        message: "async worker thread panicked".to_owned(),
                    })?
                    .map_err(FfiError::from)
            })
        } else {
            self.runtime.block_on(future).map_err(FfiError::from)
        }
    }
}

const fn default_device_type() -> DeviceType {
    if cfg!(target_os = "ios") {
        DeviceType::IOS
    } else {
        DeviceType::MAC_OS_DESKTOP
    }
}

fn build_engine(
    db_path: String,
    base_url: String,
    device_type: DeviceType,
    device_id: String,
    device_name: String,
) -> Result<Arc<FfiVaultEngine>, FfiError> {
    if db_path.trim().is_empty() {
        return Err(FfiError::InvalidInput {
            message: "database path cannot be empty".to_owned(),
        });
    }
    if device_id.trim().is_empty() {
        return Err(FfiError::InvalidInput {
            message: "device_id cannot be empty".to_owned(),
        });
    }
    if device_name.trim().is_empty() {
        return Err(FfiError::InvalidInput {
            message: "device_name cannot be empty".to_owned(),
        });
    }

    let server_url = ServerUrl::parse_loopback_http(&base_url)?;
    let storage = if db_path == ":memory:" {
        VaultStorage::open_in_memory()?
    } else {
        VaultStorage::open(&db_path)?
    };
    let client = VaultwardenClient::new(server_url)?;
    let engine = VaultEngine::new(storage, client)?;
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .map_err(|err| FfiError::Storage {
            message: format!("failed to initialize async runtime: {err}"),
        })?;

    Ok(Arc::new(FfiVaultEngine {
        runtime,
        engine,
        device: DeviceInfo::new(device_type, device_id, device_name),
    }))
}

#[uniffi::export]
pub fn new_engine(
    db_path: String,
    base_url: String,
    device_id: String,
    device_name: String,
) -> Result<Arc<FfiVaultEngine>, FfiError> {
    build_engine(
        db_path,
        base_url,
        default_device_type(),
        device_id,
        device_name,
    )
}

#[uniffi::export]
pub fn new_engine_with_device_type(
    db_path: String,
    base_url: String,
    device_type: u8,
    device_id: String,
    device_name: String,
) -> Result<Arc<FfiVaultEngine>, FfiError> {
    build_engine(
        db_path,
        base_url,
        DeviceType(device_type),
        device_id,
        device_name,
    )
}

#[uniffi::export]
impl FfiVaultEngine {
    pub fn session_epoch(&self) -> Result<u64, FfiError> {
        Ok(self.engine.session_epoch()?.into())
    }

    #[must_use]
    pub fn status(&self) -> FfiVaultStatus {
        FfiVaultStatus::from(self.engine.status())
    }

    #[must_use]
    pub fn matches_website_icon_account(
        &self,
        base_url: String,
        email: String,
        user_id: String,
        device_id: String,
    ) -> bool {
        if self.device.device_identifier != device_id {
            return false;
        }
        let Ok(server) = ServerUrl::parse_loopback_http(&base_url) else {
            return false;
        };
        self.engine
            .matches_website_icon_account(&server, &email, &user_id)
            .unwrap_or(false)
    }

    pub fn sign_in(
        &self,
        email: String,
        master_password: String,
        two_factor_code_opt: Option<String>,
        two_factor_provider_opt: Option<FfiTwoFactorProvider>,
        remember: bool,
    ) -> Result<FfiSignInOutcome, FfiError> {
        let password = SecretString::from(master_password);
        let two_factor = match (two_factor_code_opt, two_factor_provider_opt) {
            (Some(code), provider_opt) => Some(TwoFactorAuth::new(
                provider_opt.map_or(TwoFactorProvider::Authenticator, TwoFactorProvider::from),
                SecretString::from(code),
                remember,
            )),
            (None, Some(_)) => {
                return Err(FfiError::InvalidInput {
                    message: "two_factor_code is required when two_factor_provider is specified"
                        .to_owned(),
                });
            }
            (None, None) => None,
        };
        let outcome =
            self.block_on(
                self.engine
                    .sign_in(&email, &password, &self.device, two_factor),
            )?;
        FfiSignInOutcome::try_from(outcome)
    }

    pub fn unlock_with_password(&self, master_password: String) -> Result<(), FfiError> {
        let password = SecretString::from(master_password);
        self.engine
            .unlock_with_password(&password)
            .map_err(FfiError::from)
    }

    pub fn verify_master_password(&self, master_password: String) -> Result<(), FfiError> {
        let password = SecretString::from(master_password);
        self.engine
            .verify_master_password(&password)
            .map_err(FfiError::from)
    }

    pub fn export_user_key_for_keystore(&self) -> Result<Vec<u8>, FfiError> {
        let key = self.engine.export_user_key_for_keystore()?;
        Ok(key.expose_secret().to_vec())
    }

    pub fn unlock_with_user_key(&self, bytes: Vec<u8>) -> Result<(), FfiError> {
        let secret = SecretBytes::from(bytes);
        self.engine
            .unlock_with_user_key(secret)
            .map_err(FfiError::from)
    }

    pub fn lock(&self) -> Result<(), FfiError> {
        self.engine.lock().map_err(FfiError::from)
    }

    pub fn sign_out(&self) -> Result<(), FfiError> {
        self.engine.sign_out().map_err(FfiError::from)
    }

    pub fn sync(&self) -> Result<FfiSyncSummary, FfiError> {
        let summary = self.block_on(self.engine.sync())?;
        Ok(FfiSyncSummary::from(summary))
    }

    pub fn sync_trash(&self, expected_epoch: u64) -> Result<FfiSyncSummary, FfiError> {
        let summary = self.block_on(self.engine.sync_trash(expected_epoch.into()))?;
        Ok(FfiSyncSummary::from(summary))
    }

    pub fn sync_if_changed(&self) -> Result<FfiSyncIfChangedOutcome, FfiError> {
        let outcome = self.block_on(self.engine.sync_if_changed())?;
        Ok(FfiSyncIfChangedOutcome::from(outcome))
    }

    pub fn last_sync_at_ms(&self) -> Result<Option<i64>, FfiError> {
        self.engine.last_sync_at_ms().map_err(FfiError::from)
    }

    pub fn profile(&self) -> Result<Option<FfiVaultProfile>, FfiError> {
        let profile = self.engine.profile()?;
        Ok(profile.as_ref().map(FfiVaultProfile::from))
    }

    pub fn list_items(&self) -> Result<Vec<FfiVaultItem>, FfiError> {
        let items = self.engine.list_items()?;
        Ok(items.iter().map(FfiVaultItem::from).collect())
    }

    pub fn list_deleted_items(&self) -> Result<Vec<FfiVaultItem>, FfiError> {
        let items = self.engine.list_deleted_items()?;
        Ok(items.iter().map(FfiVaultItem::from).collect())
    }

    #[must_use]
    pub fn has_trash_session(&self) -> bool {
        self.engine.has_trash_session()
    }

    pub fn trashed_item_ids(&self, expected_epoch: u64) -> Result<Vec<String>, FfiError> {
        Ok(self.engine.trashed_item_ids(expected_epoch.into())?)
    }

    #[must_use]
    pub fn peer_data_version(&self) -> Option<i64> {
        self.engine.storage().data_version().ok()
    }

    #[must_use]
    pub fn local_change_count(&self) -> Option<u64> {
        self.engine.storage().local_change_count().ok()
    }

    pub fn list_all_items(&self) -> Result<Vec<FfiVaultItem>, FfiError> {
        let items = self.engine.list_all_items()?;
        Ok(items.iter().map(FfiVaultItem::from).collect())
    }

    pub fn get_item(&self, id: String) -> Result<FfiVaultItem, FfiError> {
        let item = self.engine.get_item(&id)?;
        Ok(FfiVaultItem::from(&item))
    }

    pub fn ssh_private_key(
        &self,
        id: String,
        expected_epoch: Option<u64>,
    ) -> Result<Option<String>, FfiError> {
        let key = self
            .engine
            .ssh_private_key(&id, expected_epoch.map(SessionEpoch::from))?;
        Ok(key.map(|secret| secret.expose_secret().to_owned()))
    }

    pub fn list_folders(&self) -> Result<Vec<FfiVaultFolder>, FfiError> {
        let folders = self.engine.list_folders()?;
        Ok(folders.iter().map(FfiVaultFolder::from).collect())
    }

    pub fn get_folder(&self, id: String) -> Result<FfiVaultFolder, FfiError> {
        let folder = self.engine.get_folder(&id)?;
        Ok(FfiVaultFolder::from(&folder))
    }

    pub fn create_item(
        &self,
        item: NewFfiVaultItem,
        expected_epoch: Option<u64>,
    ) -> Result<FfiVaultItem, FfiError> {
        let core_item = NewVaultItem::from(item);
        let created = self.block_on(
            self.engine
                .create_item(&core_item, expected_epoch.map(SessionEpoch::from)),
        )?;
        Ok(FfiVaultItem::from(&created))
    }

    pub fn update_item(
        &self,
        item: FfiVaultItem,
        expected_epoch: Option<u64>,
    ) -> Result<FfiVaultItem, FfiError> {
        let core_item = VaultItem::from(item);
        let updated = self.block_on(
            self.engine
                .update_item(&core_item, expected_epoch.map(SessionEpoch::from)),
        )?;
        Ok(FfiVaultItem::from(&updated))
    }

    pub fn update_edited_item(
        &self,
        item: FfiVaultItem,
        field_sources: Vec<Option<u32>>,
        uri_sources: Vec<Option<u32>>,
        expected_epoch: Option<u64>,
    ) -> Result<FfiVaultItem, FfiError> {
        let core_item = VaultItem::from(item);
        let updated = self.block_on(self.engine.update_edited_item(
            &core_item,
            &field_sources,
            &uri_sources,
            expected_epoch.map(SessionEpoch::from),
        ))?;
        Ok(FfiVaultItem::from(&updated))
    }

    pub fn soft_delete_item(
        &self,
        id: String,
        expected_epoch: Option<u64>,
    ) -> Result<(), FfiError> {
        self.block_on(
            self.engine
                .soft_delete_item(&id, expected_epoch.map(SessionEpoch::from)),
        )
    }

    pub fn restore_item(
        &self,
        id: String,
        expected_epoch: Option<u64>,
    ) -> Result<FfiVaultItem, FfiError> {
        let restored = self.block_on(
            self.engine
                .restore_item(&id, expected_epoch.map(SessionEpoch::from)),
        )?;
        Ok(FfiVaultItem::from(&restored))
    }

    pub fn delete_item(&self, id: String, expected_epoch: Option<u64>) -> Result<(), FfiError> {
        self.block_on(
            self.engine
                .delete_item(&id, expected_epoch.map(SessionEpoch::from)),
        )
    }

    pub fn delete_trashed_item(
        &self,
        id: String,
        revision_date: String,
        deleted_date: String,
        expected_epoch: u64,
        cancellation: Arc<FfiTrashCancellation>,
        authorization: Box<dyn FfiTrashAuthorization>,
    ) -> Result<FfiTrashOutcome, FfiError> {
        self.block_on(self.engine.delete_trashed_item(
            &id,
            &revision_date,
            &deleted_date,
            SessionEpoch::from(expected_epoch),
            &cancellation.batch,
            || authorization.is_current(),
        ))
        .map(FfiTrashOutcome::from)
    }

    pub fn create_folder(
        &self,
        name: String,
        expected_epoch: Option<u64>,
    ) -> Result<FfiVaultFolder, FfiError> {
        let created = self.block_on(
            self.engine
                .create_folder(&name, expected_epoch.map(SessionEpoch::from)),
        )?;
        Ok(FfiVaultFolder::from(&created))
    }

    pub fn rename_folder(
        &self,
        folder: FfiVaultFolder,
        name: String,
        expected_epoch: Option<u64>,
    ) -> Result<FfiVaultFolder, FfiError> {
        let renamed = self.block_on(self.engine.rename_folder(
            &folder.into(),
            &name,
            expected_epoch.map(SessionEpoch::from),
        ))?;
        Ok(FfiVaultFolder::from(&renamed))
    }

    pub fn delete_folder(
        &self,
        folder: FfiVaultFolder,
        expected_epoch: Option<u64>,
    ) -> Result<(), FfiError> {
        self.block_on(
            self.engine
                .delete_folder(&folder.into(), expected_epoch.map(SessionEpoch::from)),
        )
    }

    pub fn folder_member_versions(
        &self,
        folder_id: String,
        expected_epoch: u64,
    ) -> Result<Vec<Vec<u8>>, FfiError> {
        Ok(self
            .engine
            .folder_member_versions(&folder_id, expected_epoch.into())?)
    }

    pub fn delete_folder_if_unchanged(
        &self,
        folder: FfiVaultFolder,
        members: Vec<Vec<u8>>,
        expected_epoch: u64,
    ) -> Result<(), FfiError> {
        self.block_on(self.engine.delete_folder_if_unchanged(
            &folder.into(),
            &members,
            expected_epoch.into(),
        ))
    }

    pub fn attach_session(&self, tokens: FfiSessionTokens) -> Result<(), FfiError> {
        if tokens.access_token.trim().is_empty() {
            return Err(FfiError::InvalidInput {
                message: "access token cannot be empty".to_owned(),
            });
        }
        let token_type = if tokens.token_type.trim().is_empty() {
            "Bearer".to_owned()
        } else {
            tokens.token_type
        };
        let session = AuthSession {
            access_token: SecretString::from(tokens.access_token),
            token_type,
            expires_in: 0,
            refresh_token: tokens.refresh_token.map(SecretString::from),
            encrypted_user_key: None,
            private_key: None,
            two_factor_token: tokens.two_factor_token.map(SecretString::from),
            kdf: None,
            extra: Map::new(),
        };
        self.engine.attach_session(&session).map_err(FfiError::from)
    }

    pub fn export_session_for_keystore(&self) -> Result<Option<FfiSessionTokens>, FfiError> {
        let tokens = self.engine.export_session_for_keystore()?;
        Ok(tokens.map(FfiSessionTokens::from))
    }

    pub fn list_passkeys_for_rp(
        &self,
        rp_id: String,
        allow_credential_ids: Vec<Vec<u8>>,
    ) -> Result<Vec<FfiVaultPasskeyEntry>, FfiError> {
        let entries = self
            .engine
            .list_passkeys_for_rp(&rp_id, &allow_credential_ids)?;
        Ok(entries.iter().map(FfiVaultPasskeyEntry::from).collect())
    }

    pub fn create_passkey(
        &self,
        request: FfiCreatePasskeyRequest,
        expected_epoch: Option<u64>,
    ) -> Result<FfiCreatePasskeyOutcome, FfiError> {
        let spec = VaultCreatePasskeySpec::try_from(request)?;
        let outcome = self.block_on(
            self.engine
                .create_passkey(&spec, expected_epoch.map(SessionEpoch::from)),
        )?;
        Ok(FfiCreatePasskeyOutcome::from(&outcome))
    }

    pub fn assert_passkey(
        &self,
        request: FfiAssertPasskeyRequest,
        expected_epoch: Option<u64>,
    ) -> Result<FfiAssertPasskeyOutcome, FfiError> {
        let spec = VaultAssertPasskeySpec::try_from(request)?;
        let outcome = self.block_on(
            self.engine
                .assert_passkey(&spec, expected_epoch.map(SessionEpoch::from)),
        )?;
        Ok(FfiAssertPasskeyOutcome::from(&outcome))
    }
}
