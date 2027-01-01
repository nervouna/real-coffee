mod support;

use rc_core::api::{DeviceType, ServerUrl, VaultwardenClient};
use rc_core::crypto::KdfConfig;
use rc_core::error::CoreError;
use rc_core::model::{NewVaultItem, VaultItem};
use rc_core::secret::SecretString;
use rc_core::storage::VaultStorage;
use rc_core::vault::{DeviceInfo, SignInOutcome, TrashCancellation, TrashOutcome, VaultEngine};
use std::error::Error;
use std::time::{SystemTime, UNIX_EPOCH};
use support::register_user;

type TestResult<T = ()> = Result<T, Box<dyn Error>>;

async fn create_trashed_note(engine: &VaultEngine) -> TestResult<String> {
    let session = Some(engine.session_epoch()?);
    let item = engine
        .create_item(&NewVaultItem::secure_note("Trash fixture", None), session)
        .await?;
    engine.soft_delete_item(&item.id, session).await?;
    Ok(item.id)
}

async fn remove_confirmed_note(
    engine: &VaultEngine,
    item: &VaultItem,
    batch: &TrashCancellation,
    before_write: impl FnOnce() -> bool + Send,
) -> TestResult<TrashOutcome> {
    Ok(engine
        .delete_trashed_item(
            &item.id,
            item.revision_date
                .as_deref()
                .ok_or("missing fixture revision")?,
            item.deleted_date
                .as_deref()
                .ok_or("missing fixture deletion")?,
            engine.session_epoch()?,
            batch,
            before_write,
        )
        .await?)
}

async fn disposable_clients() -> TestResult<(VaultEngine, VaultEngine)> {
    let base = ServerUrl::parse_loopback_http(&std::env::var("RC_VW_URL")?)?;
    if !base.is_loopback_http() {
        return Err("trash check requires the disposable loopback server".into());
    }
    let sequence = SystemTime::now().duration_since(UNIX_EPOCH)?.as_nanos();
    let email = format!("trash-{sequence}@example.com");
    let password = SecretString::new(format!("Fixture-{sequence}!"));
    register_user(
        &base,
        &reqwest::Client::new(),
        &email,
        "Trash Fixture",
        &password,
        KdfConfig::Pbkdf2 {
            iterations: 600_000,
        },
        None,
    )
    .await?;
    let writer = VaultEngine::new(
        VaultStorage::open_in_memory()?,
        VaultwardenClient::new(base.clone())?,
    )?;
    let peer = VaultEngine::new(
        VaultStorage::open_in_memory()?,
        VaultwardenClient::new(base)?,
    )?;
    for (engine, name) in [(&writer, "trash-writer"), (&peer, "trash-peer")] {
        let device = DeviceInfo::new(
            DeviceType::MAC_OS_DESKTOP,
            format!("{name}-{sequence}"),
            name,
        );
        assert_eq!(
            engine.sign_in(&email, &password, &device, None).await?,
            SignInOutcome::Unlocked
        );
    }
    Ok((writer, peer))
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "requires live local Vaultwarden container; run ./scripts/test-e2e.sh --core"]
async fn checked_trash_reconciles_two_clients_on_each_side_of_the_final_read() -> TestResult {
    let (writer, peer) = disposable_clients().await?;
    let first = create_trashed_note(&writer).await?;
    let restored = create_trashed_note(&writer).await?;
    let retrash = create_trashed_note(&writer).await?;
    let late = create_trashed_note(&writer).await?;
    writer.sync().await?;
    peer.sync().await?;
    let queued = writer.get_item(&restored)?;
    let changed = writer.get_item(&retrash)?;
    let batch = TrashCancellation::default();
    let peer_session = Some(peer.session_epoch()?);
    let first_result = remove_confirmed_note(&writer, &writer.get_item(&first)?, &batch, || {
        tokio::task::block_in_place(|| {
            tokio::runtime::Handle::current().block_on(async {
                peer.restore_item(&restored, peer_session).await.is_ok()
                    && peer.restore_item(&retrash, peer_session).await.is_ok()
                    && peer.soft_delete_item(&retrash, peer_session).await.is_ok()
            })
        })
    })
    .await?;
    assert_eq!(first_result, TrashOutcome::Deleted);
    for item in [&queued, &changed] {
        assert_eq!(
            remove_confirmed_note(&writer, item, &batch, || true).await?,
            TrashOutcome::Skipped
        );
    }
    peer.sync().await?;
    assert!(peer.get_item(&restored)?.deleted_date.is_none());
    let new_trash = peer.get_item(&retrash)?;
    assert!(new_trash.deleted_date.is_some());
    assert_ne!(new_trash.revision_date, changed.revision_date);
    let result = remove_confirmed_note(&writer, &writer.get_item(&late)?, &batch, || {
        tokio::task::block_in_place(|| {
            tokio::runtime::Handle::current().block_on(async {
                peer.restore_item(&late, peer_session).await.is_ok()
                    && peer.sync().await.is_ok()
                    && peer
                        .get_item(&late)
                        .is_ok_and(|item| item.deleted_date.is_none())
            })
        })
    })
    .await?;
    assert_eq!(result, TrashOutcome::Deleted);
    peer.sync().await?;
    assert!(matches!(peer.get_item(&first), Err(CoreError::NotFound(_))));
    assert!(matches!(peer.get_item(&late), Err(CoreError::NotFound(_))));
    assert!(peer.get_item(&restored)?.deleted_date.is_none());
    assert_eq!(
        peer.get_item(&retrash)?.revision_date,
        new_trash.revision_date
    );
    let snapshot = writer.sync_trash(writer.session_epoch()?).await?;
    assert_eq!(snapshot.ciphers, 2);
    assert_eq!(
        writer.trashed_item_ids(writer.session_epoch()?)?,
        [retrash.as_str()]
    );
    assert!(writer.get_item(&restored)?.deleted_date.is_none());
    assert_eq!(
        writer.get_item(&retrash)?.revision_date,
        new_trash.revision_date
    );
    assert!(matches!(
        writer.get_item(&first),
        Err(CoreError::NotFound(_))
    ));
    assert!(matches!(
        writer.get_item(&late),
        Err(CoreError::NotFound(_))
    ));
    Ok(())
}
