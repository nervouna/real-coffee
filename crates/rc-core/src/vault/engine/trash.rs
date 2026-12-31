use super::{
    InnerState, ItemWrite, SessionEpoch, VaultEngine, server_identity, signed_in_account,
    unlocked_key_expecting, unlocked_tokens, valid_resource_id,
};
use crate::error::CoreError;
use crate::model::{Cipher, CredentialDate};
use crate::storage::AccountRecord;
use regex::Regex;
use std::sync::LazyLock;
use std::sync::atomic::{AtomicBool, Ordering};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum TrashOutcome {
    Deleted,
    Skipped,
    Failed,
    Unknown,
    Stopped,
    Unauthorized,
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

fn require_authority(guard: &InnerState, write: &ItemWrite) -> Result<(), CoreError> {
    unlocked_key_expecting(guard, Some(write.session))?;
    let (access, refresh) = unlocked_tokens(guard)?;
    if guard.epoch != write.epoch || access != write.access || refresh != write.refresh {
        return Err(CoreError::Auth("trash authorization changed".to_owned()));
    }
    Ok(())
}

impl VaultEngine {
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

    pub async fn delete_trashed_item(
        &self,
        id: &str,
        revision_date: &str,
        deleted_date: &str,
        expected_epoch: SessionEpoch,
        cancelled: &AtomicBool,
        authorization: impl FnOnce() -> bool + Send,
    ) -> Result<TrashOutcome, CoreError> {
        if cancelled.load(Ordering::Acquire) {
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
            .checked_trash_deletion(&target, expected_epoch, cancelled, authorization)
            .await;
        match result {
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
        }
    }

    async fn checked_trash_deletion(
        &self,
        target: &TrashTarget<'_>,
        expected_epoch: SessionEpoch,
        cancelled: &AtomicBool,
        authorization: impl FnOnce() -> bool + Send,
    ) -> Result<TrashOutcome, CoreError> {
        let write = {
            let guard = self.read_state()?;
            self.trash_account(&guard, expected_epoch)?;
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
        if cancelled.load(Ordering::Acquire) {
            return Ok(TrashOutcome::Stopped);
        }
        {
            let guard = self.read_state()?;
            require_authority(&guard, &write)?;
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
        if cancelled.load(Ordering::Acquire) {
            return Ok(TrashOutcome::Stopped);
        }
        {
            let guard = self.read_state()?;
            require_authority(&guard, &write)?;
            self.storage.require_cipher_write(&write.pending)?;
        }
        if cancelled.load(Ordering::Acquire) {
            return Ok(TrashOutcome::Stopped);
        }
        match self
            .client
            .delete_trash_cipher(&write.access, target.id)
            .await
        {
            Ok(()) => self.commit_trash_deletion(&write, cancelled),
            Err(
                error @ CoreError::Api {
                    status: 400..=407 | 409..=499,
                    ..
                },
            ) => Err(error),
            Err(_) => Ok(TrashOutcome::Unknown),
        }
    }

    fn commit_trash_deletion(
        &self,
        write: &ItemWrite,
        cancelled: &AtomicBool,
    ) -> Result<TrashOutcome, CoreError> {
        let guard = self.read_state()?;
        if guard.epoch != write.epoch {
            return Err(CoreError::SignedOut);
        }
        self.record_local_write();
        match require_authority(&guard, write) {
            Ok(()) => {}
            Err(CoreError::Auth(_)) => {
                cancelled.store(true, Ordering::Release);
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
