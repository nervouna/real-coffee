use crate::api::{
    AuthSession, DeviceType, LoginOutcome, LoginRequest, ServerUrl, TwoFactorAuth,
    TwoFactorChallenge, VaultwardenClient,
};
use crate::crypto::{
    EncString, KdfConfig, MasterKey, UserKey, derive_master_key, derive_master_password_hash,
    normalize_email, stretch_master_key,
};
use crate::error::CoreError;
use crate::model::{
    Cipher, CipherRequest, Folder, FolderRequest, NewVaultItem, Profile, SyncResponse, VaultFolder,
    VaultItem, VaultProfile,
};
use crate::passkey::{
    VaultAssertPasskeyOutcome, VaultAssertPasskeySpec, VaultCreatePasskeyOutcome,
    VaultCreatePasskeySpec, VaultPasskeyEntry, apply_asserted_passkey_to_item,
    assert_passkey as core_assert_passkey, attach_passkey_to_item, build_login_item_for_passkey,
    create_passkey as core_create_passkey, find_matching_passkeys, rp_id::normalize_rp_id,
    select_passkey_in_items,
};
use crate::secret::{SecretBytes, SecretString};
use crate::storage::{AccountRecord, CipherWrite, StorageVersion, VaultStorage};
use crate::vault::codec::{
    ItemEditSources, build_user_key_verifier, decrypt_cipher, decrypt_folder,
    encrypt_folder_request, encrypt_new_item, encrypt_update_item_with_sources, profile_to_domain,
    verify_user_key_against_verifier,
};
use crate::vault::now_utc_iso8601;
use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use serde_json::Value;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, RwLock, RwLockReadGuard, RwLockWriteGuard};
use std::time::{SystemTime, UNIX_EPOCH};
use subtle::ConstantTimeEq;

mod trash;
pub use trash::{TrashCancellation, TrashOutcome};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VaultStatus {
    SignedOut,
    Locked,
    Unlocked,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeviceInfo {
    pub device_type: DeviceType,
    pub device_identifier: String,
    pub device_name: String,
}

impl DeviceInfo {
    #[must_use]
    pub fn new(
        device_type: DeviceType,
        device_identifier: impl Into<String>,
        device_name: impl Into<String>,
    ) -> Self {
        Self {
            device_type,
            device_identifier: device_identifier.into(),
            device_name: device_name.into(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SignInOutcome {
    Unlocked,
    TwoFactorRequired(TwoFactorChallenge),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SyncSummary {
    pub ciphers: usize,
    pub folders: usize,
    pub collections: usize,
    pub synced_at_ms: i64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SyncIfChangedOutcome {
    Unchanged { checked_at_ms: i64 },
    Synced(SyncSummary),
}

#[derive(Clone, PartialEq, Eq)]
pub struct SessionTokens {
    pub access_token: SecretString,
    pub token_type: String,
    pub refresh_token: Option<SecretString>,
    pub two_factor_token: Option<SecretString>,
}

impl std::fmt::Debug for SessionTokens {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("SessionTokens")
            .field("access_token", &self.access_token)
            .field("token_type", &self.token_type)
            .field("refresh_token", &self.refresh_token)
            .field("two_factor_token", &self.two_factor_token)
            .finish()
    }
}

#[derive(Clone, PartialEq, Eq)]
struct AuthTokens {
    access_token: SecretString,
    token_type: String,
    refresh_token: Option<SecretString>,
    two_factor_token: Option<SecretString>,
}

impl AuthTokens {
    fn from_session(session: &AuthSession) -> Self {
        Self {
            access_token: session.access_token.clone(),
            token_type: session.token_type.clone(),
            refresh_token: session.refresh_token.clone(),
            two_factor_token: session.two_factor_token.clone(),
        }
    }

    fn to_session_tokens(&self) -> SessionTokens {
        SessionTokens {
            access_token: self.access_token.clone(),
            token_type: self.token_type.clone(),
            refresh_token: self.refresh_token.clone(),
            two_factor_token: self.two_factor_token.clone(),
        }
    }
}

enum SessionState {
    SignedOut,
    Locked {
        account: AccountRecord,
        auth: Option<AuthTokens>,
    },
    Unlocked {
        account: AccountRecord,
        auth: Option<AuthTokens>,
        user_key: UserKey,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct SessionEpoch(u64);

impl From<u64> for SessionEpoch {
    fn from(value: u64) -> Self {
        Self(value)
    }
}

impl From<SessionEpoch> for u64 {
    fn from(value: SessionEpoch) -> Self {
        value.0
    }
}

struct InnerState {
    epoch: u64,
    session_epoch: u64,
    trash_authority: Arc<()>,
    session: SessionState,
}

struct PendingSync {
    epoch: u64,
    account: AccountRecord,
    access: SecretString,
    refresh: Option<SecretString>,
    local_writes: u64,
    data_version: i64,
}

struct ItemWrite {
    epoch: u64,
    session: SessionEpoch,
    access: SecretString,
    refresh: Option<SecretString>,
    pending: CipherWrite,
}

struct FolderAuthority {
    epoch: u64,
    session: SessionEpoch,
    account: AccountRecord,
}

impl FolderAuthority {
    fn capture(state: &InnerState, client: &VaultwardenClient) -> Result<Self, CoreError> {
        let account = signed_in_account(state)?;
        if account.server_url.as_deref() != Some(server_identity(client.base_url()).as_str()) {
            return Err(CoreError::SignedOut);
        }
        Ok(Self {
            epoch: state.epoch,
            session: SessionEpoch(state.session_epoch),
            account: account.clone(),
        })
    }

    fn key<'a>(&self, state: &'a InnerState) -> Result<&'a UserKey, CoreError> {
        if state.epoch != self.epoch {
            return Err(CoreError::SignedOut);
        }
        unlocked_key_expecting(state, Some(self.session))
    }
}

struct FolderWrite {
    authority: FolderAuthority,
    original: Folder,
    rename: Option<FolderRequest>,
}

impl FolderWrite {
    async fn submit(
        &self,
        client: &VaultwardenClient,
        token: &SecretString,
    ) -> Result<Option<Folder>, CoreError> {
        if let Some(request) = &self.rename {
            client
                .update_folder(token, &self.original.id, request)
                .await
                .map(Some)
        } else {
            client.delete_folder(token, &self.original.id).await?;
            Ok(None)
        }
    }
}

pub struct VaultEngine {
    storage: VaultStorage,
    client: VaultwardenClient,
    state: RwLock<InnerState>,
    write_generation: AtomicU64,
    deleting_trash: AtomicBool,
}

impl std::fmt::Debug for VaultEngine {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("VaultEngine")
            .field("status", &self.status())
            .finish_non_exhaustive()
    }
}

impl VaultEngine {
    pub fn new(storage: VaultStorage, client: VaultwardenClient) -> Result<Self, CoreError> {
        let initial_session = match storage.load_account()? {
            Some(account) => SessionState::Locked {
                account,
                auth: None,
            },
            None => SessionState::SignedOut,
        };
        Ok(Self {
            storage,
            client,
            state: RwLock::new(InnerState {
                epoch: 0,
                session_epoch: 0,
                trash_authority: Arc::new(()),
                session: initial_session,
            }),
            write_generation: AtomicU64::new(0),
            deleting_trash: AtomicBool::new(false),
        })
    }

    #[must_use]
    pub fn storage(&self) -> &VaultStorage {
        &self.storage
    }

    #[must_use]
    pub fn client(&self) -> &VaultwardenClient {
        &self.client
    }

    #[must_use]
    pub fn status(&self) -> VaultStatus {
        let Ok(guard) = self.state.read() else {
            return VaultStatus::SignedOut;
        };
        match guard.session {
            SessionState::SignedOut => VaultStatus::SignedOut,
            SessionState::Locked { .. } => VaultStatus::Locked,
            SessionState::Unlocked { .. } => VaultStatus::Unlocked,
        }
    }

    pub fn session_epoch(&self) -> Result<SessionEpoch, CoreError> {
        Ok(SessionEpoch(self.read_state()?.session_epoch))
    }

    pub fn matches_website_icon_account(
        &self,
        server: &ServerUrl,
        email: &str,
        user_id: &str,
    ) -> Result<bool, CoreError> {
        let guard = self.read_state()?;
        let SessionState::Unlocked { account, .. } = &guard.session else {
            return Ok(false);
        };
        if email.trim().is_empty()
            || user_id.trim().is_empty()
            || self.client.base_url() != server
            || account.server_url.as_deref() != Some(server_identity(server).as_str())
            || account.user_id.as_deref() != Some(user_id)
            || normalize_email(&account.email) != normalize_email(email)
        {
            return Ok(false);
        }
        let Some(stored) = self.storage.load_account()? else {
            return Ok(false);
        };
        Ok(same_account(&stored, account) && stored.user_id == account.user_id)
    }

    fn read_state(&self) -> Result<RwLockReadGuard<'_, InnerState>, CoreError> {
        self.state
            .read()
            .map_err(|_| CoreError::Storage("vault session lock poisoned".to_owned()))
    }

    fn write_state(&self) -> Result<RwLockWriteGuard<'_, InnerState>, CoreError> {
        self.state
            .write()
            .map_err(|_| CoreError::Storage("vault session lock poisoned".to_owned()))
    }

    pub async fn sign_in(
        &self,
        email: &str,
        master_password: &SecretString,
        device: &DeviceInfo,
        two_factor: Option<TwoFactorAuth>,
    ) -> Result<SignInOutcome, CoreError> {
        let normalized_email = normalize_email(email);
        if normalized_email.is_empty() {
            return Err(CoreError::InvalidInput("email cannot be empty".to_owned()));
        }
        if master_password.is_empty() {
            return Err(CoreError::InvalidInput(
                "master password cannot be empty".to_owned(),
            ));
        }

        let kdf = self.client.prelogin(&normalized_email).await?;
        let master_key = derive_master_key(master_password, &normalized_email, kdf)?;
        let password_hash = derive_master_password_hash(&master_key, master_password);

        let mut login_req = LoginRequest::new(
            &normalized_email,
            password_hash,
            device.device_type,
            &device.device_identifier,
            &device.device_name,
        );
        if let Some(tf) = two_factor {
            login_req = login_req.with_two_factor(tf);
        }

        let session = match self.client.login(&login_req).await? {
            LoginOutcome::TwoFactorRequired(challenge) => {
                return Ok(SignInOutcome::TwoFactorRequired(challenge));
            }
            LoginOutcome::Authenticated(session) => session,
        };

        let resolved_kdf = session.kdf.unwrap_or(kdf);
        let effective_master_key = if resolved_kdf == kdf {
            master_key
        } else {
            derive_master_key(master_password, &normalized_email, resolved_kdf)?
        };

        if session.encrypted_user_key.is_some() {
            self.finish_sign_in_with_master_key(
                normalized_email,
                resolved_kdf,
                &session,
                None,
                &effective_master_key,
                None,
            )?;
            return Ok(SignInOutcome::Unlocked);
        }

        let sync_response = self.client.sync(&session.access_token).await?;
        let profile = sync_response.profile.as_ref().ok_or_else(|| {
            CoreError::Auth("server response missing encrypted user key and profile".to_owned())
        })?;
        let mut merged_session = session;
        merged_session.encrypted_user_key.clone_from(&profile.key);
        merged_session.private_key.clone_from(&profile.private_key);
        let user_id = Some(profile.id.clone());

        self.finish_sign_in_with_master_key(
            normalized_email,
            resolved_kdf,
            &merged_session,
            user_id,
            &effective_master_key,
            Some(&sync_response),
        )?;
        Ok(SignInOutcome::Unlocked)
    }

    pub fn establish_session(
        &self,
        email: &str,
        kdf: KdfConfig,
        session: &AuthSession,
        master_password: &SecretString,
    ) -> Result<(), CoreError> {
        let normalized_email = normalize_email(email);
        if normalized_email.is_empty() {
            return Err(CoreError::InvalidInput("email cannot be empty".to_owned()));
        }
        if master_password.is_empty() {
            return Err(CoreError::InvalidInput(
                "master password cannot be empty".to_owned(),
            ));
        }
        let master_key = derive_master_key(master_password, &normalized_email, kdf)?;
        self.finish_sign_in_with_master_key(normalized_email, kdf, session, None, &master_key, None)
    }

    fn finish_sign_in_with_master_key(
        &self,
        email: String,
        kdf: KdfConfig,
        session: &AuthSession,
        user_id: Option<String>,
        master_key: &MasterKey,
        initial_sync: Option<&SyncResponse>,
    ) -> Result<(), CoreError> {
        let encrypted_user_key = session
            .encrypted_user_key
            .as_ref()
            .filter(|s| !s.is_empty())
            .ok_or_else(|| CoreError::Auth("missing encrypted user key".to_owned()))?
            .clone();

        let stretched = stretch_master_key(master_key)?;
        let parsed_key = EncString::parse(&encrypted_user_key)
            .map_err(|err| CoreError::Auth(format!("invalid encrypted user key: {err}")))?;
        let user_key = UserKey::decrypt(&parsed_key, &stretched)
            .map_err(|_| CoreError::Auth("invalid master password".to_owned()))?;

        let resolved_user_id =
            user_id.or_else(|| extract_jwt_subject(session.access_token.expose_secret()));
        let verifier = build_user_key_verifier(&user_key)?;
        let mut account = AccountRecord {
            user_id: resolved_user_id,
            email,
            kdf,
            encrypted_user_key,
            encrypted_private_key: session.private_key.clone(),
            user_key_verifier: Some(verifier),
            server_url: Some(server_identity(self.client.base_url())),
        };
        if let Some(profile) = initial_sync.and_then(|sync| sync.profile.as_ref()) {
            sync_account_with_profile(&mut account, profile)?;
        }
        let auth = AuthTokens::from_session(session);

        let mut guard = self.write_state()?;
        let reset_cache = self
            .storage
            .load_account()?
            .is_none_or(|cached| !same_account(&cached, &account));
        self.storage.commit_sign_in(
            &account,
            initial_sync.map(|sync| (sync, now_epoch_ms())),
            reset_cache,
        )?;
        self.record_local_write();
        guard.epoch = guard.epoch.wrapping_add(1);
        guard.session_epoch = guard.session_epoch.wrapping_add(1);
        guard.trash_authority = Arc::new(());
        guard.session = SessionState::Unlocked {
            account,
            auth: Some(auth),
            user_key,
        };
        Ok(())
    }

    pub fn attach_session(&self, session: &AuthSession) -> Result<(), CoreError> {
        let mut guard = self.write_state()?;
        let new_auth = AuthTokens::from_session(session);
        match &mut guard.session {
            SessionState::SignedOut => Err(CoreError::SignedOut),
            SessionState::Locked { auth, .. } | SessionState::Unlocked { auth, .. } => {
                if auth.as_ref() != Some(&new_auth) {
                    *auth = Some(new_auth);
                    guard.trash_authority = Arc::new(());
                }
                Ok(())
            }
        }
    }

    pub fn export_session_for_keystore(&self) -> Result<Option<SessionTokens>, CoreError> {
        let guard = self.read_state()?;
        match &guard.session {
            SessionState::SignedOut => Err(CoreError::SignedOut),
            SessionState::Locked { auth, .. } | SessionState::Unlocked { auth, .. } => {
                Ok(auth.as_ref().map(AuthTokens::to_session_tokens))
            }
        }
    }

    pub fn unlock_with_password(&self, master_password: &SecretString) -> Result<(), CoreError> {
        if master_password.is_empty() {
            return Err(CoreError::InvalidInput(
                "master password cannot be empty".to_owned(),
            ));
        }

        let mut guard = self.write_state()?;
        let (account, auth) = match &guard.session {
            SessionState::SignedOut => return Err(CoreError::SignedOut),
            SessionState::Locked { account, auth }
            | SessionState::Unlocked { account, auth, .. } => (account.clone(), auth.clone()),
        };

        let user_key = decrypt_user_key_with_password(&account, master_password)?
            .ok_or_else(|| CoreError::Auth("invalid master password".to_owned()))?;

        let mut updated_account = account;
        if let Some(verifier) = self.storage.load_user_key_verifier()? {
            verify_user_key_against_verifier(&user_key, &verifier)?;
            updated_account.user_key_verifier = Some(verifier);
        } else {
            let verifier = build_user_key_verifier(&user_key)?;
            self.storage.set_user_key_verifier(&verifier)?;
            updated_account.user_key_verifier = Some(verifier);
        }

        guard.session = SessionState::Unlocked {
            account: updated_account,
            auth,
            user_key,
        };
        Ok(())
    }

    pub fn verify_master_password(&self, master_password: &SecretString) -> Result<(), CoreError> {
        let (epoch, account) = {
            let guard = self.read_state()?;
            match &guard.session {
                SessionState::SignedOut => return Err(CoreError::SignedOut),
                SessionState::Locked { .. } => return Err(CoreError::VaultLocked),
                SessionState::Unlocked { account, .. } => (guard.epoch, account.clone()),
            }
        };
        if master_password.is_empty() {
            return Err(CoreError::InvalidMasterPassword);
        }
        let candidate = decrypt_user_key_with_password(&account, master_password)?;
        let guard = self.read_state()?;
        let SessionState::Unlocked { user_key, .. } = &guard.session else {
            return Err(CoreError::VaultLocked);
        };
        if guard.epoch != epoch {
            return Err(CoreError::VaultLocked);
        }
        match candidate {
            Some(candidate) if bool::from(candidate.as_bytes().ct_eq(user_key.as_bytes())) => {
                Ok(())
            }
            _ => Err(CoreError::InvalidMasterPassword),
        }
    }

    pub fn export_user_key_for_keystore(&self) -> Result<SecretBytes, CoreError> {
        let guard = self.read_state()?;
        match &guard.session {
            SessionState::SignedOut => Err(CoreError::SignedOut),
            SessionState::Locked { .. } => Err(CoreError::VaultLocked),
            SessionState::Unlocked { user_key, .. } => Ok(user_key.to_secret_bytes()),
        }
    }

    pub fn unlock_with_user_key(&self, user_key_bytes: SecretBytes) -> Result<(), CoreError> {
        let candidate_key = UserKey::from_secret_bytes(&user_key_bytes)?;
        drop(user_key_bytes);
        let mut guard = self.write_state()?;
        let (account, auth) = match &guard.session {
            SessionState::SignedOut => return Err(CoreError::SignedOut),
            SessionState::Locked { account, auth }
            | SessionState::Unlocked { account, auth, .. } => (account.clone(), auth.clone()),
        };

        let verifier = self
            .storage
            .load_user_key_verifier()?
            .ok_or_else(|| CoreError::Auth("no user key verifier stored".to_owned()))?;
        verify_user_key_against_verifier(&candidate_key, &verifier)?;

        let mut updated_account = account;
        updated_account.user_key_verifier = Some(verifier);
        guard.session = SessionState::Unlocked {
            account: updated_account,
            auth,
            user_key: candidate_key,
        };
        Ok(())
    }

    pub fn lock(&self) -> Result<(), CoreError> {
        let mut guard = self.write_state()?;
        guard.session_epoch = guard.session_epoch.wrapping_add(1);
        guard.trash_authority = Arc::new(());
        let prev = std::mem::replace(&mut guard.session, SessionState::SignedOut);
        match prev {
            SessionState::Unlocked {
                account,
                auth,
                user_key,
            } => {
                drop(user_key);
                guard.session = SessionState::Locked { account, auth };
                Ok(())
            }
            SessionState::Locked { account, auth } => {
                guard.session = SessionState::Locked { account, auth };
                Ok(())
            }
            SessionState::SignedOut => Err(CoreError::SignedOut),
        }
    }

    pub fn sign_out(&self) -> Result<(), CoreError> {
        let mut guard = self.write_state()?;
        guard.epoch = guard.epoch.wrapping_add(1);
        guard.session_epoch = guard.session_epoch.wrapping_add(1);
        guard.trash_authority = Arc::new(());
        let prev = std::mem::replace(&mut guard.session, SessionState::SignedOut);
        drop(prev);
        self.storage.clear_all()?;
        Ok(())
    }

    fn begin_sync(&self) -> Result<PendingSync, CoreError> {
        let guard = self.read_state()?;
        self.capture_sync(&guard)
    }

    fn capture_sync(&self, guard: &InnerState) -> Result<PendingSync, CoreError> {
        let account = signed_in_account(guard)?;
        if let Some(server) = account.server_url.as_deref()
            && server != server_identity(self.client.base_url())
        {
            return Err(CoreError::SignedOut);
        }
        let auth = match &guard.session {
            SessionState::SignedOut => return Err(CoreError::SignedOut),
            SessionState::Locked { auth, .. } | SessionState::Unlocked { auth, .. } => {
                auth.as_ref().ok_or_else(|| {
                    CoreError::Auth("missing access token; sign in required".to_owned())
                })?
            }
        };
        Ok(PendingSync {
            epoch: guard.epoch,
            account: account.clone(),
            access: auth.access_token.clone(),
            refresh: auth.refresh_token.clone(),
            local_writes: self.write_generation.load(Ordering::SeqCst),
            data_version: self.storage.account_data_version(account)?,
        })
    }

    fn check_sync_account(&self, pending: &PendingSync) -> Result<(), CoreError> {
        let guard = self.read_state()?;
        if guard.epoch != pending.epoch {
            return Err(CoreError::SignedOut);
        }
        self.storage.check_account(&pending.account)
    }

    pub async fn sync(&self) -> Result<SyncSummary, CoreError> {
        let mut pending = self.begin_sync()?;
        let revision = self.read_remote_revision(&mut pending).await?;
        self.sync_with_revision(pending, revision).await
    }

    pub async fn sync_if_changed(&self) -> Result<SyncIfChangedOutcome, CoreError> {
        let mut pending = self.begin_sync()?;
        let revision = self.read_remote_revision(&mut pending).await?;
        if let Some(remote) = revision {
            let checked_at_ms = now_epoch_ms();
            let guard = self.write_state()?;
            if guard.epoch != pending.epoch || matches!(guard.session, SessionState::SignedOut) {
                return Err(CoreError::SignedOut);
            }
            if self.storage.confirm_revision_for_account(
                Some(&pending.account),
                remote,
                checked_at_ms,
            )? {
                return Ok(SyncIfChangedOutcome::Unchanged { checked_at_ms });
            }
        }
        self.sync_with_revision(pending, revision)
            .await
            .map(SyncIfChangedOutcome::Synced)
    }

    async fn refresh_sync_access(&self, pending: &mut PendingSync) -> Result<(), CoreError> {
        self.check_sync_account(pending)?;
        pending.access = self
            .refresh_for_account(
                pending.epoch,
                pending.refresh.take(),
                Some(&pending.account),
            )
            .await?;
        self.check_sync_account(pending)
    }

    async fn read_remote_revision(
        &self,
        pending: &mut PendingSync,
    ) -> Result<Option<i64>, CoreError> {
        match self.client.revision_date(&pending.access).await {
            Ok(revision) => Ok(Some(revision)),
            Err(CoreError::Auth(_)) if pending.refresh.is_some() => {
                self.refresh_sync_access(pending).await?;
                Ok(self.client.revision_date(&pending.access).await.ok())
            }
            Err(_) => Ok(None),
        }
    }

    async fn sync_with_revision(
        &self,
        mut pending: PendingSync,
        revision: Option<i64>,
    ) -> Result<SyncSummary, CoreError> {
        self.check_sync_account(&pending)?;
        let sync_response = match self.client.sync(&pending.access).await {
            Ok(resp) => resp,
            Err(CoreError::Auth(_)) if pending.refresh.is_some() => {
                self.refresh_sync_access(&mut pending).await?;
                self.client.sync(&pending.access).await?
            }
            Err(err) => return Err(err),
        };

        let mut guard = self.write_state()?;
        self.apply_sync(&mut guard, &pending, &sync_response, revision)
    }

    fn apply_sync(
        &self,
        guard: &mut InnerState,
        pending: &PendingSync,
        sync_response: &SyncResponse,
        revision: Option<i64>,
    ) -> Result<SyncSummary, CoreError> {
        let synced_at_ms = now_epoch_ms();
        if guard.epoch != pending.epoch || matches!(guard.session, SessionState::SignedOut) {
            return Err(CoreError::SignedOut);
        }
        if self.write_generation.load(Ordering::SeqCst) != pending.local_writes {
            return Err(CoreError::Conflict(
                "a local change completed while syncing; sync again".to_owned(),
            ));
        }
        self.storage.apply_sync_at_version(
            sync_response,
            synced_at_ms,
            revision,
            pending.data_version,
            Some(&pending.account),
        )?;
        if let Some(profile) = &sync_response.profile {
            match &mut guard.session {
                SessionState::Locked { account, .. } | SessionState::Unlocked { account, .. } => {
                    let previous = account.clone();
                    sync_account_with_profile(account, profile)?;
                    if *account != previous {
                        guard.trash_authority = Arc::new(());
                    }
                }
                SessionState::SignedOut => {}
            }
        }
        Ok(SyncSummary {
            ciphers: sync_response.ciphers.len(),
            folders: sync_response.folders.len(),
            collections: sync_response.collections.len(),
            synced_at_ms,
        })
    }

    pub fn last_sync_at_ms(&self) -> Result<Option<i64>, CoreError> {
        let guard = self.read_state()?;
        if matches!(guard.session, SessionState::SignedOut) {
            return Err(CoreError::SignedOut);
        }
        self.storage.last_sync_at_ms()
    }

    pub fn profile(&self) -> Result<Option<VaultProfile>, CoreError> {
        let guard = self.read_state()?;
        if matches!(guard.session, SessionState::SignedOut) {
            return Err(CoreError::SignedOut);
        }
        self.storage
            .load_profile()?
            .as_ref()
            .map(profile_to_domain)
            .transpose()
    }

    pub fn list_items(&self) -> Result<Vec<VaultItem>, CoreError> {
        self.list_filtered_items(|item| item.deleted_date.is_none())
    }

    pub fn list_deleted_items(&self) -> Result<Vec<VaultItem>, CoreError> {
        self.list_filtered_items(|item| item.deleted_date.is_some())
    }

    pub fn list_all_items(&self) -> Result<Vec<VaultItem>, CoreError> {
        self.list_filtered_items(|_| true)
    }

    fn list_filtered_items(
        &self,
        predicate: impl Fn(&VaultItem) -> bool,
    ) -> Result<Vec<VaultItem>, CoreError> {
        let guard = self.read_state()?;
        let user_key = unlocked_key(&guard)?;
        let ciphers = self.storage.list_ciphers()?;
        let mut items = Vec::with_capacity(ciphers.len());
        for cipher in &ciphers {
            if let Some(item) = decrypt_readable_cipher(cipher, user_key)?
                && predicate(&item)
            {
                items.push(item);
            }
        }
        Ok(items)
    }

    pub fn unreadable_item_ids(&self) -> Result<Vec<String>, CoreError> {
        let guard = self.read_state()?;
        let user_key = unlocked_key(&guard)?;
        let ciphers = self.storage.list_ciphers()?;
        let mut ids = Vec::new();
        for cipher in &ciphers {
            if decrypt_readable_cipher(cipher, user_key)?.is_none() {
                ids.push(cipher.id.clone());
            }
        }
        Ok(ids)
    }

    pub fn get_item(&self, item_id: &str) -> Result<VaultItem, CoreError> {
        let guard = self.read_state()?;
        let user_key = unlocked_key(&guard)?;
        let cipher = self
            .storage
            .get_cipher(item_id)?
            .ok_or_else(|| CoreError::NotFound(format!("cipher {item_id} not found")))?;
        decrypt_cipher(&cipher, user_key)
    }

    pub fn ssh_private_key(
        &self,
        item_id: &str,
        expected_epoch: Option<SessionEpoch>,
    ) -> Result<Option<SecretString>, CoreError> {
        let guard = self.read_state()?;
        let user_key = unlocked_key_expecting(&guard, expected_epoch)?;
        let cipher = self
            .storage
            .get_cipher(item_id)?
            .ok_or_else(|| CoreError::NotFound(format!("cipher {item_id} not found")))?;
        Ok(decrypt_cipher(&cipher, user_key)?
            .ssh_key
            .and_then(|ssh_key| ssh_key.private_key))
    }

    pub fn list_folders(&self) -> Result<Vec<VaultFolder>, CoreError> {
        let guard = self.read_state()?;
        let user_key = unlocked_key(&guard)?;
        let folders = self.storage.list_folders()?;
        let mut out = Vec::with_capacity(folders.len());
        for folder in &folders {
            out.push(decrypt_folder(folder, user_key)?);
        }
        Ok(out)
    }

    pub fn get_folder(&self, folder_id: &str) -> Result<VaultFolder, CoreError> {
        let guard = self.read_state()?;
        let user_key = unlocked_key(&guard)?;
        let folder = self
            .storage
            .get_folder(folder_id)?
            .ok_or_else(|| CoreError::NotFound(format!("folder {folder_id} not found")))?;
        decrypt_folder(&folder, user_key)
    }

    fn prepare_item_write(
        &self,
        state: &InnerState,
        id: Option<&str>,
        destination: Option<&str>,
    ) -> Result<ItemWrite, CoreError> {
        let (access, refresh) = unlocked_tokens(state)?;
        let pending =
            self.storage
                .prepare_cipher_write(signed_in_account(state)?, id, destination)?;
        Ok(ItemWrite {
            epoch: state.epoch,
            session: SessionEpoch(state.session_epoch),
            access,
            refresh,
            pending,
        })
    }

    async fn refresh_for_item_write(&self, write: &ItemWrite) -> Result<SecretString, CoreError> {
        let validate = || {
            let guard = self.read_state()?;
            unlocked_key_expecting(&guard, Some(write.session))?;
            self.storage.require_cipher_write(&write.pending)
        };
        validate()?;
        let token = self
            .refresh_access_token(write.epoch, write.refresh.clone())
            .await?;
        validate()?;
        Ok(token)
    }

    fn commit_item_write(
        &self,
        write: ItemWrite,
        response: Cipher,
    ) -> Result<VaultItem, CoreError> {
        let guard = self.read_state()?;
        if guard.epoch != write.epoch {
            return Err(CoreError::SignedOut);
        }
        self.record_local_write();
        let saved = self.storage.save_cipher_response(write.pending, response)?;
        let key = unlocked_key_expecting(&guard, Some(write.session))?;
        decrypt_cipher(&saved, key)
    }

    pub async fn create_item(
        &self,
        item: &NewVaultItem,
        expected_epoch: Option<SessionEpoch>,
    ) -> Result<VaultItem, CoreError> {
        let (write, request) = {
            let guard = self.read_state()?;
            let user_key = unlocked_key_expecting(&guard, expected_epoch)?;
            let write = self.prepare_item_write(&guard, None, item.folder_id.as_deref())?;
            let mut req = encrypt_new_item(item, user_key)?;
            if req.encrypted_for.is_none() {
                req.encrypted_for = unlocked_user_id(&guard);
            }
            (write, req)
        };

        let created = match self.client.create_cipher(&write.access, &request).await {
            Ok(cipher) => cipher,
            Err(CoreError::Auth(_)) if write.refresh.is_some() => {
                let refreshed = self.refresh_for_item_write(&write).await?;
                self.client.create_cipher(&refreshed, &request).await?
            }
            Err(err) => return Err(err),
        };

        self.commit_item_write(write, created)
    }

    pub async fn update_item(
        &self,
        item: &VaultItem,
        expected_epoch: Option<SessionEpoch>,
    ) -> Result<VaultItem, CoreError> {
        self.update_item_with_sources(item, None, expected_epoch)
            .await
    }

    pub async fn update_edited_item(
        &self,
        item: &VaultItem,
        field_sources: &[Option<u32>],
        uri_sources: &[Option<u32>],
        expected_epoch: Option<SessionEpoch>,
    ) -> Result<VaultItem, CoreError> {
        let sources = ItemEditSources {
            fields: field_sources,
            uris: uri_sources,
        };
        self.update_item_with_sources(item, Some(sources), expected_epoch)
            .await
    }

    async fn update_item_with_sources(
        &self,
        item: &VaultItem,
        sources: Option<ItemEditSources<'_>>,
        expected_epoch: Option<SessionEpoch>,
    ) -> Result<VaultItem, CoreError> {
        let (write, request) = {
            let guard = self.read_state()?;
            let user_key = unlocked_key_expecting(&guard, expected_epoch)?;
            let write =
                self.prepare_item_write(&guard, Some(&item.id), item.folder_id.as_deref())?;
            let existing = write.pending.original()?;

            if existing.revision_date != item.revision_date {
                return Err(CoreError::Conflict(
                    "cipher revision date does not match cached state; sync and retry".to_owned(),
                ));
            }

            let mut req: CipherRequest = encrypt_update_item_with_sources(
                existing,
                item,
                user_key,
                &now_utc_iso8601(),
                sources,
            )?;
            if req.encrypted_for.is_none() {
                req.encrypted_for = unlocked_user_id(&guard);
            }
            (write, req)
        };

        let updated = match self
            .client
            .update_cipher(&write.access, &item.id, &request)
            .await
        {
            Ok(cipher) => cipher,
            Err(CoreError::Auth(_)) if write.refresh.is_some() => {
                let refreshed = self.refresh_for_item_write(&write).await?;
                self.client
                    .update_cipher(&refreshed, &item.id, &request)
                    .await
                    .map_err(map_conflict_error)?
            }
            Err(err) => return Err(map_conflict_error(err)),
        };

        self.commit_item_write(write, updated)
    }

    pub async fn soft_delete_item(
        &self,
        item_id: &str,
        expected_epoch: Option<SessionEpoch>,
    ) -> Result<(), CoreError> {
        let (epoch, access_token, refresh_token) = {
            let guard = self.read_state()?;
            let _ = unlocked_key_expecting(&guard, expected_epoch)?;
            let (access_token, refresh_token) = unlocked_tokens(&guard)?;
            if self.storage.get_cipher(item_id)?.is_none() {
                return Err(CoreError::NotFound(format!("cipher {item_id} not found")));
            }
            (guard.epoch, access_token, refresh_token)
        };

        match self.client.soft_delete_cipher(&access_token, item_id).await {
            Ok(()) => {}
            Err(CoreError::Auth(_)) if refresh_token.is_some() => {
                let refreshed = self.refresh_access_token(epoch, refresh_token).await?;
                self.client.soft_delete_cipher(&refreshed, item_id).await?;
            }
            Err(err) => return Err(err),
        }

        let guard = self.read_state()?;
        if guard.epoch != epoch {
            return Err(CoreError::SignedOut);
        }
        self.storage
            .mark_cipher_deleted(item_id, &now_utc_iso8601())?;
        self.record_local_write();
        Ok(())
    }

    pub async fn restore_item(
        &self,
        item_id: &str,
        expected_epoch: Option<SessionEpoch>,
    ) -> Result<VaultItem, CoreError> {
        let write = {
            let guard = self.read_state()?;
            let _ = unlocked_key_expecting(&guard, expected_epoch)?;
            self.prepare_item_write(&guard, Some(item_id), None)?
        };

        let restored = match self.client.restore_cipher(&write.access, item_id).await {
            Ok(cipher) => cipher,
            Err(CoreError::Auth(_)) if write.refresh.is_some() => {
                let refreshed = self.refresh_for_item_write(&write).await?;
                self.client.restore_cipher(&refreshed, item_id).await?
            }
            Err(err) => return Err(err),
        };

        let cipher = if let Some(cipher) = restored {
            cipher
        } else {
            let mut cipher = write.pending.original()?.clone();
            cipher.deleted_date = None;
            cipher
        };
        self.commit_item_write(write, cipher)
    }

    pub async fn delete_item(
        &self,
        item_id: &str,
        expected_epoch: Option<SessionEpoch>,
    ) -> Result<(), CoreError> {
        let (epoch, access_token, refresh_token) = {
            let guard = self.read_state()?;
            let _ = unlocked_key_expecting(&guard, expected_epoch)?;
            let (access_token, refresh_token) = unlocked_tokens(&guard)?;
            if self.storage.get_cipher(item_id)?.is_none() {
                return Err(CoreError::NotFound(format!("cipher {item_id} not found")));
            }
            (guard.epoch, access_token, refresh_token)
        };

        match self.client.delete_cipher(&access_token, item_id).await {
            Ok(()) => {}
            Err(CoreError::Auth(_)) if refresh_token.is_some() => {
                let refreshed = self.refresh_access_token(epoch, refresh_token).await?;
                self.client.delete_cipher(&refreshed, item_id).await?;
            }
            Err(err) => return Err(err),
        }

        let guard = self.read_state()?;
        if guard.epoch != epoch {
            return Err(CoreError::SignedOut);
        }
        self.storage.delete_cipher(item_id)?;
        self.record_local_write();
        Ok(())
    }

    pub async fn create_folder(
        &self,
        name: &str,
        expected_epoch: Option<SessionEpoch>,
    ) -> Result<VaultFolder, CoreError> {
        let (authority, mut access, refresh, request, mut version) = {
            let guard = self.read_state()?;
            let user_key = unlocked_key_expecting(&guard, expected_epoch)?;
            let (access, refresh) = unlocked_tokens(&guard)?;
            let authority = FolderAuthority::capture(&guard, &self.client)?;
            let request = encrypt_folder_request(name, user_key)?;
            let version = self.storage.folder_write_version(&authority.account)?;
            (authority, access, refresh, request, version)
        };

        let created = match self.client.create_folder(&access, &request).await {
            Ok(folder) => folder,
            Err(CoreError::Auth(_)) if refresh.is_some() => {
                self.current_folder_version(&authority)?;
                access = self.refresh_access_token(authority.epoch, refresh).await?;
                version = self.current_folder_version(&authority)?;
                self.client.create_folder(&access, &request).await?
            }
            Err(err) => return Err(err),
        };

        let (result, recheck) = {
            let guard = self.read_state()?;
            let key = authority.key(&guard)?;
            if !valid_resource_id(&created.id) {
                return Err(CoreError::Conflict(
                    "invalid created folder ID; sync again".to_owned(),
                ));
            }
            let result = decrypt_folder(&created, key).map_err(|_| {
                CoreError::Serialization("unreadable created folder; sync again".to_owned())
            })?;
            if result.name != name.trim() {
                return Err(CoreError::Conflict(
                    "unexpected created folder name; sync again".to_owned(),
                ));
            }
            let recheck = self.save_created_folder(&authority, &created, version)?;
            (result, recheck)
        };
        if let Some(version) = recheck {
            let remote = self
                .client
                .get_folder(&access, &created.id)
                .await
                .map_err(|_| {
                    CoreError::Conflict("could not confirm created folder; sync again".to_owned())
                })?;
            let guard = self.read_state()?;
            authority.key(&guard)?;
            if remote != created
                || self
                    .save_created_folder(&authority, &created, version)?
                    .is_some()
            {
                return Err(CoreError::Conflict(
                    "created folder changed; sync again".to_owned(),
                ));
            }
        }
        Ok(result)
    }

    fn current_folder_version(
        &self,
        authority: &FolderAuthority,
    ) -> Result<StorageVersion, CoreError> {
        let guard = self.read_state()?;
        authority.key(&guard)?;
        self.storage.folder_write_version(&authority.account)
    }

    fn save_created_folder(
        &self,
        authority: &FolderAuthority,
        created: &Folder,
        version: StorageVersion,
    ) -> Result<Option<StorageVersion>, CoreError> {
        let recheck = self
            .storage
            .save_created_folder(&authority.account, created, version);
        self.record_local_write();
        recheck.map_err(|error| match error {
            CoreError::SignedOut | CoreError::Conflict(_) => error,
            _ => CoreError::Storage("folder created on server; sync again".to_owned()),
        })
    }

    pub async fn rename_folder(
        &self,
        folder: &VaultFolder,
        name: &str,
        expected_epoch: Option<SessionEpoch>,
    ) -> Result<VaultFolder, CoreError> {
        self.change_folder(folder, Some(name), None, expected_epoch)
            .await?
            .ok_or_else(|| {
                CoreError::Serialization("missing renamed folder; sync again".to_owned())
            })
    }

    pub async fn delete_folder(
        &self,
        folder: &VaultFolder,
        expected_epoch: Option<SessionEpoch>,
    ) -> Result<(), CoreError> {
        self.change_folder(folder, None, None, expected_epoch)
            .await
            .map(drop)
    }

    pub fn folder_member_versions(
        &self,
        id: &str,
        expected_epoch: SessionEpoch,
    ) -> Result<Vec<Vec<u8>>, CoreError> {
        let guard = self.read_state()?;
        unlocked_key_expecting(&guard, Some(expected_epoch))?;
        let authority = FolderAuthority::capture(&guard, &self.client)?;
        if !valid_resource_id(id) {
            return Err(CoreError::InvalidInput("invalid folder ID".to_owned()));
        }
        self.storage.folder_member_versions(&authority.account, id)
    }

    pub async fn delete_folder_if_unchanged(
        &self,
        folder: &VaultFolder,
        members: &[Vec<u8>],
        expected_epoch: SessionEpoch,
    ) -> Result<(), CoreError> {
        self.change_folder(folder, None, Some(members), Some(expected_epoch))
            .await
            .map(drop)
    }

    fn prepare_folder_write(
        &self,
        folder: &VaultFolder,
        name: Option<&str>,
        expected_members: Option<&[Vec<u8>]>,
        expected_epoch: Option<SessionEpoch>,
    ) -> Result<(FolderWrite, SecretString, Option<SecretString>), CoreError> {
        let guard = self.read_state()?;
        let key = unlocked_key_expecting(&guard, expected_epoch)?;
        let (access, refresh) = unlocked_tokens(&guard)?;
        let authority = FolderAuthority::capture(&guard, &self.client)?;
        let id = folder.id.as_str();
        if !valid_resource_id(id) {
            return Err(CoreError::InvalidInput("invalid folder ID".to_owned()));
        }
        let original = self
            .storage
            .folder_for_write(&authority.account, id, expected_members)?;
        if decrypt_folder(&original, key)? != *folder {
            return Err(CoreError::Conflict("folder changed; sync again".to_owned()));
        }
        let rename = if let Some(name) = name {
            let mut request = encrypt_folder_request(name, key)?;
            request.extra.clone_from(&original.extra);
            Some(request)
        } else {
            None
        };
        let write = FolderWrite {
            authority,
            original,
            rename,
        };
        Ok((write, access, refresh))
    }

    fn require_current_folder(
        &self,
        write: &FolderWrite,
        expected_members: Option<&[Vec<u8>]>,
    ) -> Result<(), CoreError> {
        let guard = self.read_state()?;
        write.authority.key(&guard)?;
        if self.storage.folder_for_write(
            &write.authority.account,
            &write.original.id,
            expected_members,
        )? != write.original
        {
            return Err(CoreError::Conflict("folder changed; sync again".to_owned()));
        }
        Ok(())
    }

    async fn change_folder(
        &self,
        folder: &VaultFolder,
        name: Option<&str>,
        expected_members: Option<&[Vec<u8>]>,
        expected_epoch: Option<SessionEpoch>,
    ) -> Result<Option<VaultFolder>, CoreError> {
        let (write, access, refresh) =
            self.prepare_folder_write(folder, name, expected_members, expected_epoch)?;
        let response = match write.submit(&self.client, &access).await {
            Err(CoreError::Auth(_)) if refresh.is_some() => {
                self.require_current_folder(&write, expected_members)?;
                let token = self
                    .refresh_access_token(write.authority.epoch, refresh)
                    .await?;
                self.require_current_folder(&write, expected_members)?;
                write.submit(&self.client, &token).await
            }
            result => result,
        };
        let guard = self.read_state()?;
        if guard.epoch != write.authority.epoch {
            return Err(CoreError::SignedOut);
        }
        let mut updated = match response {
            Ok(value) => value,
            Err(CoreError::Serialization(_)) => {
                self.record_local_write();
                return Err(CoreError::Serialization(
                    "invalid folder response; sync again".to_owned(),
                ));
            }
            Err(error) => return Err(map_conflict_error(error)),
        };
        self.record_local_write();
        let key = write.authority.key(&guard)?;
        let result = if let Some(saved) = &mut updated {
            if saved.id != folder.id {
                return Err(CoreError::Conflict(
                    "unexpected folder ID; sync again".to_owned(),
                ));
            }
            if saved.object.is_none() {
                saved.object.clone_from(&write.original.object);
            }
            if saved.creation_date.is_none() {
                saved
                    .creation_date
                    .clone_from(&write.original.creation_date);
            }
            for (field, value) in &write.original.extra {
                saved
                    .extra
                    .entry(field.clone())
                    .or_insert_with(|| value.clone());
            }
            let renamed = decrypt_folder(saved, key).map_err(|_| {
                CoreError::Serialization("unreadable folder response; sync again".to_owned())
            })?;
            if Some(renamed.name.as_str()) != name.map(str::trim) {
                return Err(CoreError::Conflict(
                    "unexpected folder name; sync again".to_owned(),
                ));
            }
            Some(renamed)
        } else {
            None
        };
        self.storage
            .commit_folder_change(
                &write.authority.account,
                &write.original,
                updated.as_ref(),
                expected_members,
            )
            .map_err(|error| match error {
                CoreError::SignedOut => CoreError::SignedOut,
                CoreError::Storage(_) => {
                    CoreError::Storage("folder changed on server; sync again".to_owned())
                }
                _ => CoreError::Conflict("folder changed on server; sync again".to_owned()),
            })?;
        Ok(result)
    }

    pub fn list_passkeys_for_rp(
        &self,
        rp_id: &str,
        allow_credential_ids: &[Vec<u8>],
    ) -> Result<Vec<VaultPasskeyEntry>, CoreError> {
        let items = self.list_items()?;
        let matches = find_matching_passkeys(&items, rp_id, allow_credential_ids)?;
        Ok(matches
            .into_iter()
            .map(|matched| VaultPasskeyEntry {
                item_id: matched.item.id.clone(),
                item_name: matched.item.name.clone(),
                username: matched.item.login.as_ref().and_then(|l| l.username.clone()),
                credential_index: matched.credential_index,
                credential: matched.credential.clone(),
                credential_id_raw: matched.credential_id_raw,
                credential_id_b64: matched.credential_id_b64,
            })
            .collect())
    }

    pub async fn create_passkey(
        &self,
        spec: &VaultCreatePasskeySpec,
        expected_epoch: Option<SessionEpoch>,
    ) -> Result<VaultCreatePasskeyOutcome, CoreError> {
        let mut items = self.list_items()?;
        let norm_rp_id = normalize_rp_id(&spec.request.rp_id)?;
        if let Some(target_item_id) = spec.target_item_id.as_deref() {
            let target = self.get_item(target_item_id)?;
            items.retain(|item| item.id != target.id);
            items.push(target);
        }
        if !spec.exclude_credential_ids.is_empty()
            && !find_matching_passkeys(&items, &norm_rp_id, &spec.exclude_credential_ids)?
                .is_empty()
        {
            return Err(CoreError::Conflict(
                "passkey already exists for excluded credential".to_owned(),
            ));
        }

        let mut request = spec.request.clone();
        if request.creation_date.is_none() {
            request.creation_date = Some(now_utc_iso8601());
        }
        let response = core_create_passkey(&request)?;

        let item = if let Some(target_item_id) = spec.target_item_id.as_deref() {
            let existing = self.get_item(target_item_id)?;
            let updated = attach_passkey_to_item(&existing, &response, &request.user_name)?;
            self.update_item(&updated, expected_epoch).await?
        } else {
            let new_item =
                build_login_item_for_passkey(&request, &response, spec.item_name.as_deref())?;
            self.create_item(&new_item, expected_epoch).await?
        };

        Ok(VaultCreatePasskeyOutcome { item, response })
    }

    pub async fn assert_passkey(
        &self,
        spec: &VaultAssertPasskeySpec,
        expected_epoch: Option<SessionEpoch>,
    ) -> Result<VaultAssertPasskeyOutcome, CoreError> {
        let items = self.list_items()?;
        let (item, cred_idx, cred) = select_passkey_in_items(
            &items,
            &spec.request.rp_id,
            spec.item_id.as_deref(),
            spec.credential_id.as_deref(),
        )?;
        let response = core_assert_passkey(cred, &spec.request)?;
        let saved_item = if response.counter_updated {
            let next_item = apply_asserted_passkey_to_item(item, cred_idx, &response)?;
            self.update_item(&next_item, expected_epoch).await?
        } else {
            item.clone()
        };
        Ok(VaultAssertPasskeyOutcome {
            item: saved_item,
            response,
        })
    }

    fn record_local_write(&self) {
        self.write_generation.fetch_add(1, Ordering::SeqCst);
    }

    async fn refresh_access_token(
        &self,
        epoch: u64,
        refresh_token: Option<SecretString>,
    ) -> Result<SecretString, CoreError> {
        self.refresh_for_account(epoch, refresh_token, None).await
    }

    async fn refresh_for_account(
        &self,
        epoch: u64,
        refresh_token: Option<SecretString>,
        expected: Option<&AccountRecord>,
    ) -> Result<SecretString, CoreError> {
        let refresh = refresh_token
            .ok_or_else(|| CoreError::Auth("missing refresh token; sign in required".to_owned()))?;
        let new_session = self.client.refresh_token(&refresh).await?;
        let new_access = new_session.access_token.clone();
        let mut new_auth = AuthTokens::from_session(&new_session);

        let mut guard = self.write_state()?;
        if guard.epoch != epoch {
            return Err(CoreError::SignedOut);
        }
        if let Some(account) = expected {
            self.storage.check_account(account)?;
        }
        match &mut guard.session {
            SessionState::SignedOut => return Err(CoreError::SignedOut),
            SessionState::Locked { auth, .. } | SessionState::Unlocked { auth, .. } => {
                if new_auth.two_factor_token.is_none() {
                    new_auth.two_factor_token =
                        auth.as_ref().and_then(|prev| prev.two_factor_token.clone());
                }
                *auth = Some(new_auth);
                guard.trash_authority = Arc::new(());
            }
        }
        Ok(new_access)
    }
}

fn decrypt_user_key_with_password(
    account: &AccountRecord,
    master_password: &SecretString,
) -> Result<Option<UserKey>, CoreError> {
    let master_key = derive_master_key(master_password, &account.email, account.kdf)?;
    let stretched = stretch_master_key(&master_key)?;
    let parsed_key = EncString::parse(&account.encrypted_user_key)?;
    Ok(UserKey::decrypt(&parsed_key, &stretched).ok())
}

fn decrypt_readable_cipher(
    cipher: &crate::model::Cipher,
    user_key: &UserKey,
) -> Result<Option<VaultItem>, CoreError> {
    match decrypt_cipher(cipher, user_key) {
        Ok(item) => Ok(Some(item)),
        Err(CoreError::Crypto(_) | CoreError::Serialization(_) | CoreError::InvalidInput(_)) => {
            Ok(None)
        }
        Err(
            err @ (CoreError::Network(_)
            | CoreError::Auth(_)
            | CoreError::Api { .. }
            | CoreError::Storage(_)
            | CoreError::VaultLocked
            | CoreError::SignedOut
            | CoreError::Conflict(_)
            | CoreError::NotFound(_)
            | CoreError::InvalidMasterPassword),
        ) => Err(err),
    }
}

fn signed_in_account(guard: &InnerState) -> Result<&AccountRecord, CoreError> {
    match &guard.session {
        SessionState::SignedOut => Err(CoreError::SignedOut),
        SessionState::Locked { account, .. } | SessionState::Unlocked { account, .. } => {
            Ok(account)
        }
    }
}

fn unlocked_key(guard: &InnerState) -> Result<&UserKey, CoreError> {
    match &guard.session {
        SessionState::SignedOut => Err(CoreError::SignedOut),
        SessionState::Locked { .. } => Err(CoreError::VaultLocked),
        SessionState::Unlocked { user_key, .. } => Ok(user_key),
    }
}

fn unlocked_key_expecting(
    guard: &InnerState,
    expected_epoch: Option<SessionEpoch>,
) -> Result<&UserKey, CoreError> {
    let user_key = unlocked_key(guard)?;
    match expected_epoch {
        Some(SessionEpoch(expected)) if expected != guard.session_epoch => {
            Err(CoreError::VaultLocked)
        }
        _ => Ok(user_key),
    }
}

fn unlocked_tokens(guard: &InnerState) -> Result<(SecretString, Option<SecretString>), CoreError> {
    match &guard.session {
        SessionState::SignedOut => Err(CoreError::SignedOut),
        SessionState::Locked { .. } => Err(CoreError::VaultLocked),
        SessionState::Unlocked { auth, .. } => {
            let tokens = auth.as_ref().ok_or_else(|| {
                CoreError::Auth("missing access token; sign in required".to_owned())
            })?;
            Ok((tokens.access_token.clone(), tokens.refresh_token.clone()))
        }
    }
}

fn unlocked_user_id(guard: &InnerState) -> Option<String> {
    match &guard.session {
        SessionState::Unlocked { account, .. } => account.user_id.clone(),
        SessionState::SignedOut | SessionState::Locked { .. } => None,
    }
}

fn valid_resource_id(id: &str) -> bool {
    !matches!(id, "" | "." | "..")
        && id.trim() == id
        && !id.contains(['/', '\\'])
        && !id.chars().any(char::is_control)
}

fn server_identity(url: &ServerUrl) -> String {
    url.as_str().trim_end_matches('/').to_owned()
}

fn same_account(cached: &AccountRecord, candidate: &AccountRecord) -> bool {
    match (&cached.server_url, &candidate.server_url) {
        (Some(cached_server), Some(candidate_server)) => {
            cached_server == candidate_server
                && normalize_email(&cached.email) == normalize_email(&candidate.email)
        }
        _ => false,
    }
}

fn sync_account_with_profile(
    account: &mut AccountRecord,
    profile: &Profile,
) -> Result<(), CoreError> {
    account.user_id = Some(profile.id.clone());
    account.email.clone_from(&profile.email);
    if let Some(kdf) = profile.kdf_config()? {
        account.kdf = kdf;
    }
    if let Some(key) = &profile.key {
        account.encrypted_user_key.clone_from(key);
    }
    if profile.private_key.is_some() {
        account
            .encrypted_private_key
            .clone_from(&profile.private_key);
    }
    Ok(())
}

fn extract_jwt_subject(token: &str) -> Option<String> {
    let mut parts = token.split('.');
    let _header = parts.next()?;
    let payload_b64 = parts.next()?;
    let _sig = parts.next()?;
    if parts.next().is_some() {
        return None;
    }
    let decoded = URL_SAFE_NO_PAD.decode(payload_b64).ok()?;
    let json: Value = serde_json::from_slice(&decoded).ok()?;
    json.get("sub")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
}

fn map_conflict_error(err: CoreError) -> CoreError {
    match err {
        CoreError::Api { status, message }
            if status == 409 || (status == 400 && is_conflict_text(&message)) =>
        {
            CoreError::Conflict(message)
        }
        other => other,
    }
}

fn is_conflict_text(message: &str) -> bool {
    let lower = message.to_ascii_lowercase();
    lower.contains("out of date") || lower.contains("revision") || lower.contains("conflict")
}

fn now_epoch_ms() -> i64 {
    let millis = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis();
    i64::try_from(millis).unwrap_or(i64::MAX)
}
