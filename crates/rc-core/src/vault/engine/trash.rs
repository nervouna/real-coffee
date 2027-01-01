use super::{
    InnerState, ItemWrite, SessionEpoch, SessionState, SyncSummary, VaultEngine, server_identity,
    signed_in_account, sync_account_with_profile, unlocked_key_expecting, unlocked_tokens,
    valid_resource_id,
};
use crate::error::CoreError;
use crate::model::{Cipher, CredentialDate};
use crate::storage::AccountRecord;
use regex::Regex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, LazyLock, OnceLock};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum TrashOutcome {
    Deleted,
    Skipped,
    Failed,
    Unknown,
    Stopped,
    Unauthorized,
}

#[derive(Default)]
pub struct TrashCancellation {
    stopped: AtomicBool,
    authority: OnceLock<Arc<()>>,
}

impl TrashCancellation {
    pub fn cancel(&self) {
        self.stopped.store(true, Ordering::Release);
    }

    #[must_use]
    pub fn is_cancelled(&self) -> bool {
        self.stopped.load(Ordering::Acquire)
    }

    fn require_current(&self, state: &InnerState) -> Result<(), CoreError> {
        let original = self.authority.get_or_init(|| state.trash_authority.clone());
        if !Arc::ptr_eq(original, &state.trash_authority) {
            return Err(CoreError::Auth("trash authorization changed".to_owned()));
        }
        Ok(())
    }
}

struct ActiveDeletion<'a>(&'a AtomicBool);

impl Drop for ActiveDeletion<'_> {
    fn drop(&mut self) {
        self.0.store(false, Ordering::Release);
    }
}

struct TrashTarget<'a> {
    id: &'a str,
    revision: &'a str,
    deletion: &'a str,
}

impl TrashTarget<'_> {
    fn matches(&self, cipher: &Cipher) -> bool {
        cipher.id == self.id
            && cipher.revision_date.as_deref() == Some(self.revision)
            && cipher.deleted_date.as_deref() == Some(self.deletion)
            && cipher.organization_id.is_none()
            && cipher.collection_ids.as_ref().is_none_or(Vec::is_empty)
            && cipher.edit != Some(false)
            && cipher.extra.get("permissions").is_none_or(|permissions| {
                permissions
                    .get("delete")
                    .and_then(serde_json::Value::as_bool)
                    == Some(true)
            })
    }
}

fn valid_timestamp(value: &str) -> bool {
    static TIME: LazyLock<Option<Regex>> = LazyLock::new(|| {
        Regex::new(concat!(
            r"^(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]+)?",
            r"(?:Z|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])$"
        ))
        .ok()
    });
    let Some((day, time)) = value.split_once('T') else {
        return false;
    };
    day.len() == 10
        && CredentialDate::parse(day).is_some()
        && TIME.as_ref().is_some_and(|pattern| pattern.is_match(time))
}

fn require_authority(
    guard: &InnerState,
    write: &ItemWrite,
    batch: &TrashCancellation,
) -> Result<(), CoreError> {
    unlocked_key_expecting(guard, Some(write.session))?;
    batch.require_current(guard)?;
    let (access, refresh) = unlocked_tokens(guard)?;
    if guard.epoch != write.epoch || access != write.access || refresh != write.refresh {
        return Err(CoreError::Auth("trash authorization changed".to_owned()));
    }
    Ok(())
}

impl VaultEngine {
    #[must_use]
    pub fn has_trash_session(&self) -> bool {
        let Ok(guard) = self.read_state() else {
            return false;
        };
        let SessionState::Unlocked {
            auth: Some(auth), ..
        } = &guard.session
        else {
            return false;
        };
        !auth.access_token.is_empty()
            && self
                .trash_account(&guard, SessionEpoch(guard.session_epoch))
                .is_ok()
    }

    fn trash_account<'a>(
        &self,
        guard: &'a InnerState,
        expected_epoch: SessionEpoch,
    ) -> Result<&'a AccountRecord, CoreError> {
        unlocked_key_expecting(guard, Some(expected_epoch))?;
        let account = signed_in_account(guard)?;
        if account.server_url.as_deref() != Some(server_identity(self.client.base_url()).as_str()) {
            return Err(CoreError::SignedOut);
        }
        Ok(account)
    }

    pub fn trashed_item_ids(&self, expected_epoch: SessionEpoch) -> Result<Vec<String>, CoreError> {
        let guard = self.read_state()?;
        let account = self.trash_account(&guard, expected_epoch)?;
        self.storage.trashed_item_ids(account)
    }

    pub async fn sync_trash(&self, expected_epoch: SessionEpoch) -> Result<SyncSummary, CoreError> {
        let (pending, authority) = {
            let guard = self.read_state()?;
            self.trash_account(&guard, expected_epoch)?;
            (self.capture_sync(&guard)?, guard.trash_authority.clone())
        };
        let response = self.client.sync_trash(&pending.access).await?;
        let profile = response.profile.as_ref().ok_or(CoreError::SignedOut)?;
        let mut account = pending.account.clone();
        sync_account_with_profile(&mut account, profile)?;
        let mut guard = self.write_state()?;
        self.trash_account(&guard, expected_epoch)?;
        if account != pending.account || !Arc::ptr_eq(&authority, &guard.trash_authority) {
            return Err(CoreError::SignedOut);
        }
        self.apply_sync(&mut guard, &pending, &response, None)
    }

    pub async fn delete_trashed_item(
        &self,
        id: &str,
        revision_date: &str,
        deleted_date: &str,
        expected_epoch: SessionEpoch,
        batch: &TrashCancellation,
        authorization: impl FnOnce() -> bool + Send,
    ) -> Result<TrashOutcome, CoreError> {
        if batch.is_cancelled() {
            return Ok(TrashOutcome::Stopped);
        }
        if !valid_resource_id(id)
            || !valid_timestamp(revision_date)
            || !valid_timestamp(deleted_date)
        {
            return Ok(TrashOutcome::Skipped);
        }
        if self.deleting_trash.swap(true, Ordering::AcqRel) {
            return Err(CoreError::Conflict(
                "trash deletion already running".to_owned(),
            ));
        }
        let _active = ActiveDeletion(&self.deleting_trash);
        let target = TrashTarget {
            id,
            revision: revision_date,
            deletion: deleted_date,
        };
        let result = self
            .checked_trash_deletion(&target, expected_epoch, batch, authorization)
            .await;
        let outcome = match result {
            Err(
                CoreError::NotFound(_)
                | CoreError::Conflict(_)
                | CoreError::Serialization(_)
                | CoreError::Api {
                    status: 400 | 403 | 404 | 410,
                    ..
                },
            ) => Ok(TrashOutcome::Skipped),
            Err(
                CoreError::Auth(_)
                | CoreError::Api {
                    status: 401 | 407, ..
                },
            ) => Ok(TrashOutcome::Unauthorized),
            Err(CoreError::Network(_) | CoreError::Api { .. }) => Ok(TrashOutcome::Failed),
            other => other,
        };
        if matches!(
            outcome,
            Err(_) | Ok(TrashOutcome::Unauthorized | TrashOutcome::Unknown)
        ) {
            batch.cancel();
        }
        outcome
    }

    async fn checked_trash_deletion(
        &self,
        target: &TrashTarget<'_>,
        expected_epoch: SessionEpoch,
        batch: &TrashCancellation,
        authorization: impl FnOnce() -> bool + Send,
    ) -> Result<TrashOutcome, CoreError> {
        let write = {
            let guard = self.read_state()?;
            self.trash_account(&guard, expected_epoch)?;
            batch.require_current(&guard)?;
            self.prepare_item_write(&guard, Some(target.id), None)?
        };
        let original = write.pending.original()?;
        if !target.matches(original) {
            return Ok(TrashOutcome::Skipped);
        }
        let read = self
            .client
            .read_trash_cipher(&write.access, target.id)
            .await;
        if batch.is_cancelled() {
            return Ok(TrashOutcome::Stopped);
        }
        {
            let guard = self.read_state()?;
            require_authority(&guard, &write, batch)?;
            self.storage.check_account(signed_in_account(&guard)?)?;
            let remote = read?;
            if !target.matches(&remote)
                || remote.edit != Some(true)
                || remote.reprompt.unwrap_or(0) != original.reprompt.unwrap_or(0)
            {
                return Ok(TrashOutcome::Skipped);
            }
        }
        if !authorization() {
            return Ok(TrashOutcome::Unauthorized);
        }
        if batch.is_cancelled() {
            return Ok(TrashOutcome::Stopped);
        }
        {
            let guard = self.read_state()?;
            require_authority(&guard, &write, batch)?;
            self.storage.require_cipher_write(&write.pending)?;
        }
        if batch.is_cancelled() {
            return Ok(TrashOutcome::Stopped);
        }
        let Err(error) = self
            .client
            .delete_trash_cipher(&write.access, target.id)
            .await
        else {
            return self.commit_trash_deletion(&write, batch);
        };
        let guard = self.read_state()?;
        let authority = require_authority(&guard, &write, batch)
            .and_then(|()| self.storage.check_account(signed_in_account(&guard)?));
        match error {
            CoreError::Api {
                status: 400..=407 | 409..=499,
                ..
            } => {
                authority?;
                Err(error)
            }
            _ => Ok(TrashOutcome::Unknown),
        }
    }

    fn commit_trash_deletion(
        &self,
        write: &ItemWrite,
        batch: &TrashCancellation,
    ) -> Result<TrashOutcome, CoreError> {
        let guard = self.read_state()?;
        if guard.epoch != write.epoch {
            return Err(CoreError::SignedOut);
        }
        self.record_local_write();
        match require_authority(&guard, write, batch) {
            Ok(()) => {}
            Err(CoreError::Auth(_)) => {
                batch.cancel();
                return Ok(TrashOutcome::Deleted);
            }
            Err(error) => return Err(error),
        }
        if self
            .storage
            .delete_unchanged_cipher(&write.pending)
            .is_err()
        {
            return Ok(TrashOutcome::Unknown);
        }
        Ok(TrashOutcome::Deleted)
    }
}
