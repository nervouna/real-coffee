use super::*;
use crate::api::AuthSession;
use std::pin::pin;
use std::sync::atomic::AtomicBool;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use wiremock::matchers::headers;

const LOGIN: &str = "cipher-login-1";
const CARD: &str = "cipher-card-1";
const FIRST: &str = "/api/ciphers/cipher-login-1";
const SECOND: &str = "/api/ciphers/cipher-card-1";
const REVISION: &str = "2026-02-01T12:00:00Z";
const DELETED: &str = "2026-02-02T12:00:00.123Z";

async fn fixture(server: &MockServer) -> VaultEngine {
    let (engine, _) = setup_synced_engine(server, "trash@example.invalid", EPOCH_PASSWORD).await;
    for id in [LOGIN, CARD] {
        let mut cipher = cached(&engine, id);
        cipher.edit = Some(true);
        cipher.deleted_date = Some(DELETED.to_owned());
        engine.storage().upsert_cipher(&cipher).unwrap();
    }
    engine
}

fn cached(engine: &VaultEngine, id: &str) -> Cipher {
    engine.storage().get_cipher(id).unwrap().unwrap()
}

async fn remove(
    engine: &VaultEngine,
    id: &str,
    cancelled: &TrashCancellation,
) -> Result<TrashOutcome, CoreError> {
    engine
        .delete_trashed_item(
            id,
            REVISION,
            DELETED,
            engine.session_epoch()?,
            cancelled,
            || true,
        )
        .await
}

async fn answer(
    server: &MockServer,
    verb: &'static str,
    route: &'static str,
    response: ResponseTemplate,
) {
    Mock::given(method(verb))
        .and(path(route))
        .and(header("authorization", "Bearer token-access-1"))
        .and(headers("cache-control", vec!["no-cache", "no-store"]))
        .respond_with(response)
        .expect(1)
        .mount(server)
        .await;
}

async fn allow_read(server: &MockServer, engine: &VaultEngine) {
    let response = ResponseTemplate::new(200).set_body_json(cached(engine, LOGIN));
    answer(server, "GET", FIRST, response).await;
}

async fn requests(server: &MockServer) -> Vec<String> {
    server
        .received_requests()
        .await
        .unwrap()
        .iter()
        .map(|request| format!("{} {}", request.method, request.url.path()))
        .collect()
}

#[tokio::test]
async fn trash_membership_includes_unreadable_deleted_rows_but_no_active_rows() {
    let server = MockServer::start().await;
    let (engine, key) =
        setup_synced_engine(&server, "all-trash@example.invalid", EPOCH_PASSWORD).await;
    let epoch = engine.session_epoch().unwrap();
    assert_eq!(engine.trashed_item_ids(epoch).unwrap().len(), 0);
    let storage = engine.storage();
    storage
        .upsert_cipher(&corrupt_cipher("hidden-active", &key, false))
        .unwrap();
    storage
        .upsert_cipher(&corrupt_cipher("hidden-trash", &key, true))
        .unwrap();
    storage.mark_cipher_deleted(CARD, DELETED).unwrap();
    assert_eq!(sorted_ids(&engine.list_deleted_items().unwrap()), [CARD]);
    assert_eq!(
        engine.trashed_item_ids(epoch).unwrap(),
        [CARD, "hidden-trash"]
    );
    storage.clear_cipher_deleted("hidden-trash").unwrap();
    assert_eq!(engine.trashed_item_ids(epoch).unwrap(), [CARD]);
    engine.lock().unwrap();
    assert!(matches!(
        engine.trashed_item_ids(epoch),
        Err(CoreError::VaultLocked)
    ));
    engine
        .unlock_with_password(&SecretString::new(EPOCH_PASSWORD))
        .unwrap();
    assert!(matches!(
        engine.trashed_item_ids(epoch),
        Err(CoreError::VaultLocked)
    ));
    let current = engine.session_epoch().unwrap();
    assert_eq!(engine.trashed_item_ids(current).unwrap(), [CARD]);
    engine.sign_out().unwrap();
    assert!(matches!(
        engine.trashed_item_ids(current),
        Err(CoreError::SignedOut)
    ));
    assert_eq!(request_count(&server).await, 0);
}

#[tokio::test]
async fn trash_membership_refuses_a_different_account_on_the_shared_connection() {
    let dir = TempVaultDir::new("trash-membership");
    let server = MockServer::start().await;
    let storage = VaultStorage::open(dir.db_path()).unwrap();
    let (engine, _) = setup_synced_engine_on(
        &server,
        "membership@example.invalid",
        EPOCH_PASSWORD,
        storage,
    )
    .await;
    let epoch = engine.session_epoch().unwrap();
    let peer = VaultStorage::open(dir.db_path()).unwrap();
    peer.mark_cipher_deleted(LOGIN, DELETED).unwrap();
    assert_eq!(engine.trashed_item_ids(epoch).unwrap(), [LOGIN]);
    let mut replacement = peer.load_account().unwrap().unwrap();
    replacement.user_id = Some("new-owner".to_owned());
    peer.save_account(&replacement).unwrap();
    assert!(matches!(
        engine.trashed_item_ids(epoch),
        Err(CoreError::SignedOut)
    ));
    assert_eq!(request_count(&server).await, 0);
}

#[tokio::test]
async fn a_protected_personal_item_needs_the_same_reprompt_metadata_and_a_fresh_read() {
    let server = MockServer::start().await;
    let engine = fixture(&server).await;
    let flag = TrashCancellation::default();
    let mut item = cached(&engine, LOGIN);
    item.reprompt = Some(1);
    item.extra.insert(
        "permissions".into(),
        json!({"delete": true, "restore": true}),
    );
    let other = cached(&engine, CARD);
    let sync = serde_json::from_value(json!({"ciphers":[item,other]})).unwrap();
    engine.storage().apply_sync(&sync, 42, Some(42)).unwrap();
    assert_eq!(engine.storage().remote_revision_ms().unwrap(), Some(42));
    allow_read(&server, &engine).await;
    answer(&server, "DELETE", FIRST, ResponseTemplate::new(204)).await;
    assert_eq!(
        remove(&engine, LOGIN, &flag).await.unwrap(),
        TrashOutcome::Deleted
    );
    assert_eq!(
        remove(&engine, LOGIN, &flag).await.unwrap(),
        TrashOutcome::Skipped
    );
    assert_eq!(
        requests(&server).await,
        [format!("GET {FIRST}"), format!("DELETE {FIRST}")]
    );
    assert!(engine.storage().get_cipher(LOGIN).unwrap().is_none());
    assert_eq!(cached(&engine, CARD), other);
    assert_eq!(engine.storage().remote_revision_ms().unwrap(), None);
}

#[tokio::test]
async fn malformed_or_stale_trash_targets_never_leave_the_device() {
    let server = MockServer::start().await;
    let engine = fixture(&server).await;
    let flag = TrashCancellation::default();
    let epoch = engine.session_epoch().unwrap();
    for id in [
        "",
        ".",
        "..",
        " /",
        "a/b",
        "b\\c",
        "x\n",
        " padded",
        "missing",
        "cipher-identity-1",
    ] {
        assert_eq!(
            remove(&engine, id, &flag).await.unwrap(),
            TrashOutcome::Skipped
        );
    }
    for (revision, deletion) in [
        ("", DELETED),
        (REVISION, ""),
        ("invalid", DELETED),
        (REVISION, "2026-02-30T00:00:00Z"),
        (REVISION, REVISION),
        (DELETED, DELETED),
    ] {
        let result = engine
            .delete_trashed_item(LOGIN, revision, deletion, epoch, &flag, || true)
            .await
            .unwrap();
        assert_eq!(result, TrashOutcome::Skipped);
    }
    relock(&engine);
    assert!(matches!(
        engine
            .delete_trashed_item(LOGIN, REVISION, DELETED, epoch, &flag, || true)
            .await,
        Err(CoreError::VaultLocked)
    ));
    assert_eq!(request_count(&server).await, 0);
}

#[tokio::test]
async fn missing_changed_restored_denied_and_unverifiable_items_do_not_authorize_deletion() {
    let server = MockServer::start().await;
    let engine = fixture(&server).await;
    let flag = TrashCancellation::default();
    let original = cached(&engine, LOGIN);
    for (field, value) in [
        ("id", json!(CARD)),
        ("revisionDate", json!(DELETED)),
        ("deletedDate", json!(REVISION)),
        ("deletedDate", Value::Null),
        ("revisionDate", Value::Null),
        ("organizationId", json!("other")),
        ("collectionIds", json!(["other"])),
        ("reprompt", json!(1)),
        ("edit", json!(false)),
        ("edit", Value::Null),
        ("permissions", json!({"delete": false, "restore": true})),
        ("permissions", json!({"delete": "true"})),
        ("permissions", json!({"restore": true})),
        ("permissions", Value::Null),
    ] {
        let mut reply = serde_json::to_value(&original).unwrap();
        reply[field] = value;
        answer(
            &server,
            "GET",
            FIRST,
            ResponseTemplate::new(200).set_body_json(reply),
        )
        .await;
        assert_eq!(
            remove(&engine, LOGIN, &flag).await.unwrap(),
            TrashOutcome::Skipped
        );
        assert_eq!(requests(&server).await, [format!("GET {FIRST}")]);
        server.reset().await;
    }
    for (status, expected) in [
        (200_u16, TrashOutcome::Skipped),
        (204, TrashOutcome::Skipped),
        (400, TrashOutcome::Skipped),
        (401, TrashOutcome::Unauthorized),
        (403, TrashOutcome::Skipped),
        (404, TrashOutcome::Skipped),
        (500, TrashOutcome::Failed),
    ] {
        let attempt = TrashCancellation::default();
        answer(&server, "GET", FIRST, ResponseTemplate::new(status)).await;
        assert_eq!(remove(&engine, LOGIN, &attempt).await.unwrap(), expected);
        assert_eq!(requests(&server).await, [format!("GET {FIRST}")]);
        server.reset().await;
    }
    assert_eq!(cached(&engine, LOGIN), original);
}

#[tokio::test]
async fn an_unsuccessful_delete_never_replays_follows_a_redirect_or_refreshes_credentials() {
    let server = MockServer::start().await;
    let engine = fixture(&server).await;
    let original = cached(&engine, LOGIN);
    for (status, expected) in [
        (202_u16, TrashOutcome::Unknown),
        (307, TrashOutcome::Unknown),
        (400, TrashOutcome::Skipped),
        (401, TrashOutcome::Unauthorized),
        (403, TrashOutcome::Skipped),
        (404, TrashOutcome::Skipped),
        (408, TrashOutcome::Unknown),
        (429, TrashOutcome::Failed),
        (500, TrashOutcome::Unknown),
        (504, TrashOutcome::Unknown),
    ] {
        allow_read(&server, &engine).await;
        let response = ResponseTemplate::new(status).insert_header("location", SECOND);
        answer(&server, "DELETE", FIRST, response).await;
        let flag = TrashCancellation::default();
        assert_eq!(remove(&engine, LOGIN, &flag).await.unwrap(), expected);
        assert_eq!(
            requests(&server).await,
            [format!("GET {FIRST}"), format!("DELETE {FIRST}")]
        );
        assert_eq!(cached(&engine, LOGIN), original);
        server.reset().await;
    }
}

#[tokio::test]
async fn losing_shared_authority_during_the_read_prevents_the_delete() {
    let server = MockServer::start().await;
    let engine = fixture(&server).await;
    let epoch = engine.session_epoch().unwrap();
    let read = ResponseTemplate::new(200).set_body_json(cached(&engine, LOGIN));
    let gate = delayed(&server, "GET", FIRST, read).await;
    let cancelled = TrashCancellation::default();
    let current = AtomicBool::new(true);
    let checked = AtomicBool::new(false);
    let check = || {
        checked.store(true, Ordering::Release);
        current.load(Ordering::Acquire)
    };
    let mut pending =
        pin!(engine.delete_trashed_item(LOGIN, REVISION, DELETED, epoch, &cancelled, check));
    wait_for_request(&gate, pending.as_mut()).await;
    assert!(!checked.load(Ordering::Acquire));
    current.store(false, Ordering::Release);
    assert_eq!(pending.await.unwrap(), TrashOutcome::Unauthorized);
    assert!(checked.load(Ordering::Acquire));
    assert_eq!(requests(&server).await, [format!("GET {FIRST}")]);
    assert_eq!(
        cached(&engine, LOGIN).deleted_date.as_deref(),
        Some(DELETED)
    );
}

#[tokio::test]
async fn a_provider_can_cancel_or_change_the_session_or_item_before_submission() {
    let server = MockServer::start().await;
    let engine = Arc::new(fixture(&server).await);
    let epoch = engine.session_epoch().unwrap();
    let cancelled = TrashCancellation::default();
    allow_read(&server, &engine).await;
    let stopped = engine
        .delete_trashed_item(LOGIN, REVISION, DELETED, epoch, &cancelled, || {
            cancelled.cancel();
            true
        })
        .await
        .unwrap();
    assert_eq!(stopped, TrashOutcome::Stopped);
    assert_eq!(requests(&server).await, [format!("GET {FIRST}")]);
    server.reset().await;

    for lock in [false, true] {
        let cancelled = TrashCancellation::default();
        allow_read(&server, &engine).await;
        let other = engine.clone();
        let (start, signal) = std::sync::mpsc::channel();
        let (done, result) = std::sync::mpsc::channel();
        let limit = Duration::from_secs(5);
        let worker = std::thread::spawn(move || {
            signal.recv_timeout(limit).unwrap();
            if lock {
                other.lock().unwrap();
            } else {
                other.storage().clear_cipher_deleted(LOGIN).unwrap();
            }
            done.send(()).unwrap();
        });
        let outcome = engine
            .delete_trashed_item(LOGIN, REVISION, DELETED, epoch, &cancelled, move || {
                start.send(()).unwrap();
                result.recv_timeout(limit).is_ok()
            })
            .await;
        worker.join().unwrap();
        if lock {
            assert!(matches!(outcome, Err(CoreError::VaultLocked)));
        } else {
            assert_eq!(outcome.unwrap(), TrashOutcome::Skipped);
            engine
                .storage()
                .mark_cipher_deleted(LOGIN, DELETED)
                .unwrap();
        }
        assert_eq!(requests(&server).await, [format!("GET {FIRST}")]);
        server.reset().await;
    }
}

#[tokio::test]
async fn stopping_a_read_prevents_the_write_and_stopping_a_write_blocks_the_next_read() {
    for during_write in [false, true] {
        let server = MockServer::start().await;
        let engine = fixture(&server).await;
        let flag = TrashCancellation::default();
        let gate = if during_write {
            allow_read(&server, &engine).await;
            delayed(&server, "DELETE", FIRST, ResponseTemplate::new(204)).await
        } else {
            let response = ResponseTemplate::new(200).set_body_json(cached(&engine, LOGIN));
            delayed(&server, "GET", FIRST, response).await
        };
        let mut pending = pin!(remove(&engine, LOGIN, &flag));
        wait_for_request(&gate, pending.as_mut()).await;
        assert!(matches!(
            remove(&engine, CARD, &flag).await,
            Err(CoreError::Conflict(_))
        ));
        flag.cancel();
        let outcome = pending.await.unwrap();
        assert_eq!(
            outcome,
            if during_write {
                TrashOutcome::Deleted
            } else {
                TrashOutcome::Stopped
            }
        );
        assert_eq!(
            remove(&engine, CARD, &flag).await.unwrap(),
            TrashOutcome::Stopped
        );
        assert_eq!(
            engine.storage().get_cipher(LOGIN).unwrap().is_none(),
            during_write
        );
        assert_eq!(cached(&engine, CARD).deleted_date.as_deref(), Some(DELETED));
        let mut expected = vec![format!("GET {FIRST}")];
        if during_write {
            expected.push(format!("DELETE {FIRST}"));
        }
        assert_eq!(requests(&server).await, expected);
    }
}

fn peer_session() -> AuthSession {
    AuthSession {
        access_token: SecretString::new("synthetic-peer"),
        token_type: "Bearer".to_owned(),
        expires_in: 3600,
        refresh_token: None,
        encrypted_user_key: None,
        private_key: None,
        two_factor_token: None,
        kdf: None,
        extra: serde_json::Map::new(),
    }
}

#[tokio::test]
async fn locking_replacing_tokens_or_signing_out_during_the_read_stops_the_write() {
    let server = MockServer::start().await;
    let engine = fixture(&server).await;
    let read = ResponseTemplate::new(200).set_body_json(cached(&engine, LOGIN));
    {
        let flag = TrashCancellation::default();
        let gate = delayed(&server, "GET", FIRST, read.clone()).await;
        let mut pending = pin!(remove(&engine, LOGIN, &flag));
        wait_for_request(&gate, pending.as_mut()).await;
        relock(&engine);
        assert!(matches!(pending.await, Err(CoreError::VaultLocked)));
    }
    {
        let flag = TrashCancellation::default();
        let gate = delayed(&server, "GET", FIRST, read.clone()).await;
        let mut pending = pin!(remove(&engine, LOGIN, &flag));
        wait_for_request(&gate, pending.as_mut()).await;
        engine.attach_session(&peer_session()).unwrap();
        assert_eq!(pending.await.unwrap(), TrashOutcome::Unauthorized);
    }
    let flag = TrashCancellation::default();
    let gate = delayed(&server, "GET", FIRST, read).await;
    let mut pending = pin!(remove(&engine, LOGIN, &flag));
    wait_for_request(&gate, pending.as_mut()).await;
    engine.sign_out().unwrap();
    assert!(matches!(pending.await, Err(CoreError::SignedOut)));
    assert_eq!(requests(&server).await, vec![format!("GET {FIRST}"); 3]);
}

#[tokio::test]
async fn a_refused_delete_after_token_replacement_stops_before_any_later_read() {
    for (status, expected) in [
        (403_u16, TrashOutcome::Unauthorized),
        (429, TrashOutcome::Unauthorized),
        (504, TrashOutcome::Unknown),
    ] {
        let server = MockServer::start().await;
        let engine = fixture(&server).await;
        let original = cached(&engine, LOGIN);
        let batch = TrashCancellation::default();
        allow_read(&server, &engine).await;
        let gate = delayed(&server, "DELETE", FIRST, ResponseTemplate::new(status)).await;
        let mut pending = pin!(remove(&engine, LOGIN, &batch));
        wait_for_request(&gate, pending.as_mut()).await;
        engine.attach_session(&peer_session()).unwrap();
        assert_eq!(pending.await.unwrap(), expected);
        assert!(batch.is_cancelled());
        assert_eq!(cached(&engine, LOGIN), original);
        assert_eq!(
            remove(&engine, CARD, &batch).await.unwrap(),
            TrashOutcome::Stopped
        );
        assert_eq!(
            requests(&server).await,
            [format!("GET {FIRST}"), format!("DELETE {FIRST}")]
        );
    }
}

#[tokio::test]
async fn changing_tokens_between_items_even_temporarily_invalidates_the_batch() {
    for restore_original in [false, true] {
        let server = MockServer::start().await;
        let engine = fixture(&server).await;
        let batch = TrashCancellation::default();
        let tokens = engine.export_session_for_keystore().unwrap().unwrap();
        allow_read(&server, &engine).await;
        answer(&server, "DELETE", FIRST, ResponseTemplate::new(204)).await;
        assert_eq!(
            remove(&engine, LOGIN, &batch).await.unwrap(),
            TrashOutcome::Deleted
        );
        engine.attach_session(&peer_session()).unwrap();
        if restore_original {
            let mut original = peer_session();
            original.access_token = tokens.access_token;
            original.refresh_token = tokens.refresh_token;
            original.token_type = tokens.token_type;
            original.two_factor_token = tokens.two_factor_token;
            engine.attach_session(&original).unwrap();
        }
        assert_eq!(
            remove(&engine, CARD, &batch).await.unwrap(),
            TrashOutcome::Unauthorized
        );
        assert!(batch.is_cancelled());
        assert_eq!(
            requests(&server).await,
            [format!("GET {FIRST}"), format!("DELETE {FIRST}")]
        );
    }
}

#[tokio::test]
async fn the_same_credentials_on_another_engine_or_unlock_cannot_reuse_a_batch() {
    let server = MockServer::start().await;
    let source = fixture(&server).await;
    let engine = peer_engine(&source, test_client(&server));
    let other = peer_engine(&source, test_client(&server));
    assert_eq!(
        engine.session_epoch().unwrap(),
        other.session_epoch().unwrap()
    );
    Mock::given(method("GET"))
        .and(path(SECOND))
        .and(header("authorization", "Bearer synthetic-peer"))
        .respond_with(ResponseTemplate::new(403))
        .expect(3)
        .mount(&server)
        .await;
    let batch = TrashCancellation::default();
    assert_eq!(
        remove(&engine, CARD, &batch).await.unwrap(),
        TrashOutcome::Skipped
    );
    engine.attach_session(&peer_session()).unwrap();
    assert_eq!(
        remove(&engine, CARD, &batch).await.unwrap(),
        TrashOutcome::Skipped
    );
    assert_eq!(
        remove(&other, CARD, &batch).await.unwrap(),
        TrashOutcome::Unauthorized
    );
    assert!(batch.is_cancelled());

    let next = TrashCancellation::default();
    assert_eq!(
        remove(&engine, CARD, &next).await.unwrap(),
        TrashOutcome::Skipped
    );
    relock(&engine);
    assert_eq!(
        remove(&engine, CARD, &next).await.unwrap(),
        TrashOutcome::Unauthorized
    );
    assert!(next.is_cancelled());
    assert_eq!(requests(&server).await, vec![format!("GET {SECOND}"); 3]);
}

#[tokio::test]
async fn a_confirmed_delete_after_token_replacement_counts_once_and_stops_the_batch() {
    let server = MockServer::start().await;
    let engine = fixture(&server).await;
    let original = cached(&engine, LOGIN);
    allow_read(&server, &engine).await;
    let gate = delayed(&server, "DELETE", FIRST, ResponseTemplate::new(204)).await;
    let flag = TrashCancellation::default();
    let mut pending = pin!(remove(&engine, LOGIN, &flag));
    wait_for_request(&gate, pending.as_mut()).await;
    engine.attach_session(&peer_session()).unwrap();
    assert_eq!(pending.await.unwrap(), TrashOutcome::Deleted);
    assert!(flag.is_cancelled());
    assert_eq!(cached(&engine, LOGIN), original);
    assert_eq!(
        remove(&engine, CARD, &flag).await.unwrap(),
        TrashOutcome::Stopped
    );
    assert_eq!(
        requests(&server).await,
        [format!("GET {FIRST}"), format!("DELETE {FIRST}")]
    );
}

#[tokio::test]
async fn a_late_delete_reply_cannot_commit_across_a_lock_or_a_sign_out() {
    for sign_out in [false, true] {
        let server = MockServer::start().await;
        let engine = fixture(&server).await;
        allow_read(&server, &engine).await;
        let gate = delayed(&server, "DELETE", FIRST, ResponseTemplate::new(204)).await;
        let flag = TrashCancellation::default();
        let mut pending = pin!(remove(&engine, LOGIN, &flag));
        wait_for_request(&gate, pending.as_mut()).await;
        if sign_out {
            engine.sign_out().unwrap();
            assert!(matches!(pending.await, Err(CoreError::SignedOut)));
            assert_eq!(engine.status(), VaultStatus::SignedOut);
            assert!(engine.storage().get_cipher(LOGIN).unwrap().is_none());
        } else {
            relock(&engine);
            assert!(matches!(pending.await, Err(CoreError::VaultLocked)));
            assert_eq!(
                cached(&engine, LOGIN).deleted_date.as_deref(),
                Some(DELETED)
            );
        }
        assert_eq!(
            requests(&server).await,
            [format!("GET {FIRST}"), format!("DELETE {FIRST}")]
        );
    }
}

#[tokio::test]
async fn a_peer_account_switch_or_item_change_prevents_a_write_or_late_cache_removal() {
    for (switch_account, writing) in [(false, false), (false, true), (true, false), (true, true)] {
        let dir = TempVaultDir::new("trash-peer");
        let server = MockServer::start().await;
        let db = VaultStorage::open(dir.db_path()).unwrap();
        let (engine, _) =
            setup_synced_engine_on(&server, "trash@example.invalid", EPOCH_PASSWORD, db).await;
        let peer = VaultStorage::open(dir.db_path()).unwrap();
        let mut original = cached(&engine, LOGIN);
        original.edit = Some(true);
        original.deleted_date = Some(DELETED.to_owned());
        peer.upsert_cipher(&original).unwrap();
        let gate = if writing {
            allow_read(&server, &engine).await;
            delayed(&server, "DELETE", FIRST, ResponseTemplate::new(200)).await
        } else {
            delayed(
                &server,
                "GET",
                FIRST,
                ResponseTemplate::new(200).set_body_json(&original),
            )
            .await
        };
        let flag = TrashCancellation::default();
        let mut pending = pin!(remove(&engine, LOGIN, &flag));
        wait_for_request(&gate, pending.as_mut()).await;
        if switch_account {
            let mut replacement = peer.load_account().unwrap().unwrap();
            replacement.user_id = Some("other".to_owned());
            peer.save_account(&replacement).unwrap();
        } else {
            original.deleted_date = None;
            peer.upsert_cipher(&original).unwrap();
        }
        let result = pending.await;
        if writing {
            assert_eq!(result.unwrap(), TrashOutcome::Unknown);
        } else if switch_account {
            assert!(matches!(result, Err(CoreError::SignedOut)));
        } else {
            assert_eq!(result.unwrap(), TrashOutcome::Skipped);
        }
        assert_eq!(peer.get_cipher(LOGIN).unwrap().as_ref(), Some(&original));
        assert_eq!(request_count(&server).await, if writing { 2 } else { 1 });
    }
}

fn peer_engine(source: &VaultEngine, client: VaultwardenClient) -> VaultEngine {
    let storage = VaultStorage::open_in_memory().unwrap();
    let mut account = source.storage().load_account().unwrap().unwrap();
    account.server_url = Some(client.base_url().as_str().trim_end_matches('/').to_owned());
    storage.save_account(&account).unwrap();
    storage.upsert_cipher(&cached(source, CARD)).unwrap();
    let peer = VaultEngine::new(storage, client).unwrap();
    peer.unlock_with_password(&SecretString::new(EPOCH_PASSWORD))
        .unwrap();
    peer.attach_session(&peer_session()).unwrap();
    peer
}

async fn serve_card(server: &MockServer, initial: Cipher) -> Arc<Mutex<Option<Cipher>>> {
    let remote = Arc::new(Mutex::new(Some(initial)));
    let restore = remote.clone();
    Mock::given(method("PUT"))
        .and(path("/api/ciphers/cipher-card-1/restore"))
        .and(header("authorization", "Bearer synthetic-peer"))
        .respond_with(move |_: &wiremock::Request| {
            let mut state = restore.lock().unwrap();
            let cipher = state.as_mut().unwrap();
            cipher.deleted_date = None;
            cipher.revision_date = Some("2026-02-03T00:00:00Z".to_owned());
            ResponseTemplate::new(200).set_body_json(cipher)
        })
        .expect(1)
        .mount(server)
        .await;
    let trash = remote.clone();
    Mock::given(method("PUT"))
        .and(path("/api/ciphers/cipher-card-1/delete"))
        .and(header("authorization", "Bearer synthetic-peer"))
        .respond_with(move |_: &wiremock::Request| {
            let mut state = trash.lock().unwrap();
            let cipher = state.as_mut().unwrap();
            cipher.revision_date = Some("2026-02-04T00:00:00Z".to_owned());
            cipher.deleted_date = cipher.revision_date.clone();
            ResponseTemplate::new(204)
        })
        .mount(server)
        .await;
    let delete = remote.clone();
    Mock::given(method("DELETE"))
        .and(path(SECOND))
        .and(header("authorization", "Bearer token-access-1"))
        .respond_with(move |_: &wiremock::Request| {
            *delete.lock().unwrap() = None;
            ResponseTemplate::new(204)
        })
        .mount(server)
        .await;
    let sync = remote.clone();
    Mock::given(method("GET"))
        .and(path("/api/sync"))
        .respond_with(move |_: &wiremock::Request| {
            let state = sync.lock().unwrap();
            let body = json!({"ciphers": state.as_slice()});
            ResponseTemplate::new(200).set_body_json(body)
        })
        .expect(1)
        .mount(server)
        .await;
    remote
}

#[tokio::test]
async fn a_restore_or_retrash_while_the_previous_delete_is_in_flight_survives() {
    for retrash in [false, true] {
        let server = MockServer::start().await;
        let engine = fixture(&server).await;
        let peer = peer_engine(&engine, test_client(&server));
        let remote = serve_card(&server, cached(&engine, CARD)).await;
        allow_read(&server, &engine).await;
        let gate = delayed(&server, "DELETE", FIRST, ResponseTemplate::new(204)).await;
        let flag = TrashCancellation::default();
        let mut pending = pin!(remove(&engine, LOGIN, &flag));
        wait_for_request(&gate, pending.as_mut()).await;
        peer.restore_item(CARD, None).await.unwrap();
        let mut expected = vec![
            format!("GET {FIRST}"),
            format!("DELETE {FIRST}"),
            format!("PUT {SECOND}/restore"),
        ];
        if retrash {
            peer.soft_delete_item(CARD, None).await.unwrap();
            expected.push(format!("PUT {SECOND}/delete"));
        }
        assert_eq!(pending.await.unwrap(), TrashOutcome::Deleted);
        assert_eq!(requests(&server).await, expected);
        let read = remote.clone();
        Mock::given(method("GET"))
            .and(path(SECOND))
            .and(header("authorization", "Bearer token-access-1"))
            .respond_with(move |_: &wiremock::Request| {
                ResponseTemplate::new(200).set_body_json(read.lock().unwrap().as_ref().unwrap())
            })
            .expect(1)
            .mount(&server)
            .await;
        assert_eq!(
            remove(&engine, CARD, &flag).await.unwrap(),
            TrashOutcome::Skipped
        );
        expected.push(format!("GET {SECOND}"));
        assert_eq!(requests(&server).await, expected);
        engine.sync().await.unwrap();
        let card = cached(&engine, CARD);
        assert_eq!(card.deleted_date.is_some(), retrash);
        assert_ne!(card.revision_date.as_deref(), Some(REVISION));
        assert_eq!(remote.lock().unwrap().as_ref(), Some(&card));
        assert!(engine.storage().get_cipher(LOGIN).unwrap().is_none());
    }
}

#[tokio::test]
async fn the_unconditional_server_delete_can_remove_a_restore_after_the_last_read() {
    let server = MockServer::start().await;
    let engine = fixture(&server).await;
    let peer = peer_engine(&engine, test_client(&server));
    let remote = serve_card(&server, cached(&engine, CARD)).await;
    let snapshot =
        ResponseTemplate::new(200).set_body_json(remote.lock().unwrap().as_ref().unwrap());
    let gate = delayed(&server, "GET", SECOND, snapshot).await;
    let flag = TrashCancellation::default();
    let mut pending = pin!(remove(&engine, CARD, &flag));
    wait_for_request(&gate, pending.as_mut()).await;
    peer.restore_item(CARD, None).await.unwrap();
    assert!(
        remote
            .lock()
            .unwrap()
            .as_ref()
            .unwrap()
            .deleted_date
            .is_none()
    );
    assert_eq!(pending.await.unwrap(), TrashOutcome::Deleted);
    assert_eq!(
        requests(&server).await,
        [
            format!("GET {SECOND}"),
            format!("PUT {SECOND}/restore"),
            format!("DELETE {SECOND}")
        ]
    );
    assert!(remote.lock().unwrap().is_none());
    engine.sync().await.unwrap();
    assert!(engine.storage().get_cipher(CARD).unwrap().is_none());
}

async fn receive(listener: &TcpListener, verb: &str) -> TcpStream {
    let (stream, _) = listener.accept().await.unwrap();
    let mut reader = BufReader::new(stream);
    let mut line = String::new();
    reader.read_line(&mut line).await.unwrap();
    assert_eq!(line, format!("{verb} {SECOND} HTTP/1.1\r\n"));
    loop {
        line.clear();
        assert_ne!(reader.read_line(&mut line).await.unwrap(), 0);
        if line == "\r\n" {
            return reader.into_inner();
        }
    }
}

async fn hold_delete(listener: &TcpListener, item: &Cipher) -> TcpStream {
    let mut read = receive(listener, "GET").await;
    let body = serde_json::to_string(item).unwrap();
    let response = format!(
        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    read.write_all(response.as_bytes()).await.unwrap();
    read.shutdown().await.unwrap();
    receive(listener, "DELETE").await
}

#[tokio::test]
async fn a_lost_reply_and_a_client_timeout_are_unknown_without_a_second_attempt() {
    let server = MockServer::start().await;
    let source = fixture(&server).await;
    let original = cached(&source, CARD);
    for timeout in [false, true] {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let client = VaultwardenClient::new(ServerUrl::parse_loopback_http(&url).unwrap()).unwrap();
        let engine = peer_engine(&source, client);
        let cancelled = TrashCancellation::default();
        let mut pending = pin!(remove(&engine, CARD, &cancelled));
        let connection = tokio::select! {
            socket = hold_delete(&listener, &original) => socket,
            _ = pending.as_mut() => panic!("delete completed before the server received it"),
            () = tokio::time::sleep(Duration::from_secs(5)) => panic!("missing delete"),
        };
        if timeout {
            tokio::time::pause();
            tokio::time::advance(Duration::from_secs(31)).await;
        } else {
            drop(connection);
        }
        let result = tokio::select! {
            result = pending => result.unwrap(),
            _ = listener.accept() => panic!("a request was replayed"),
            () = tokio::time::sleep(Duration::from_secs(5)) => panic!("delete did not settle"),
        };
        if timeout {
            tokio::time::resume();
        }
        assert_eq!(result, TrashOutcome::Unknown);
        assert_eq!(cached(&engine, CARD), original);
    }
}

#[tokio::test]
async fn credential_replacement_during_trash_sync_rejects_the_old_response() {
    let server = MockServer::start().await;
    let engine = fixture(&server).await;
    let epoch = engine.session_epoch().unwrap();
    let mut response = engine.storage().load_sync_response().unwrap().unwrap();
    response.ciphers.clear();
    let gate = delayed(
        &server,
        "GET",
        "/api/sync",
        ResponseTemplate::new(200).set_body_json(response),
    )
    .await;
    let mut pending = pin!(engine.sync_trash(epoch));
    wait_for_request(&gate, pending.as_mut()).await;
    engine.attach_session(&peer_session()).unwrap();
    assert!(matches!(pending.await, Err(CoreError::SignedOut)));
    assert_eq!(engine.storage().list_ciphers().unwrap().len(), 3);
    assert_eq!(request_count(&server).await, 1);
}

async fn assert_unverified_server_blocks_trash(engine: &VaultEngine, server: &MockServer) {
    let epoch = engine.session_epoch().unwrap();
    let before = request_count(server).await;
    assert!(!engine.has_trash_session());
    assert!(matches!(
        engine.trashed_item_ids(epoch),
        Err(CoreError::SignedOut)
    ));
    assert!(matches!(
        engine.sync_trash(epoch).await,
        Err(CoreError::SignedOut)
    ));
    let batch = TrashCancellation::default();
    assert!(matches!(
        remove(engine, LOGIN, &batch).await,
        Err(CoreError::SignedOut)
    ));
    assert_eq!(request_count(server).await, before);
    assert_eq!(cached(engine, LOGIN).deleted_date.as_deref(), Some(DELETED));
}

async fn saved_trash(server: &MockServer, dir: &TempVaultDir) {
    let storage = VaultStorage::open(dir.db_path()).unwrap();
    let (engine, _) =
        setup_synced_engine_on(server, "upgrade@example.invalid", EPOCH_PASSWORD, storage).await;
    let mut item = cached(&engine, LOGIN);
    item.deleted_date = Some(DELETED.to_owned());
    item.edit = Some(true);
    engine.storage().upsert_cipher(&item).unwrap();
}

#[tokio::test]
async fn an_upgraded_cache_syncs_without_assigning_a_server_until_verified_sign_in() {
    let server = MockServer::start().await;
    let dir = TempVaultDir::new("trash-m6");
    saved_trash(&server, &dir).await;
    rusqlite::Connection::open(dir.db_path())
        .unwrap()
        .execute_batch("ALTER TABLE account_state DROP COLUMN server_url;")
        .unwrap();
    let storage = VaultStorage::open(dir.db_path()).unwrap();
    let original = storage.load_account().unwrap().unwrap();
    assert_eq!(original.server_url, None);
    let snapshot = storage.load_sync_response().unwrap().unwrap();
    let engine = VaultEngine::new(storage, test_client(&server)).unwrap();
    engine.attach_session(&peer_session()).unwrap();
    assert_eq!(engine.status(), VaultStatus::Locked);

    mount_revision(&server, 100).await;
    mount_sync(&server, serde_json::to_value(&snapshot).unwrap()).await;
    assert_eq!(engine.sync().await.unwrap().ciphers, 3);
    assert!(matches!(
        engine.sync_if_changed().await.unwrap(),
        SyncIfChangedOutcome::Unchanged { .. }
    ));
    assert_eq!(sync_request_count(&server).await, 1);
    assert_eq!(
        engine.storage().load_account().unwrap().unwrap().server_url,
        None
    );
    engine
        .unlock_with_password(&SecretString::new(EPOCH_PASSWORD))
        .unwrap();
    assert_unverified_server_blocks_trash(&engine, &server).await;

    server.reset().await;
    mount_revision(&server, 200).await;
    mount_sync(&server, serde_json::to_value(&snapshot).unwrap()).await;
    assert!(matches!(
        engine.sync_if_changed().await.unwrap(),
        SyncIfChangedOutcome::Synced(_)
    ));
    assert_eq!(sync_request_count(&server).await, 1);
    assert_eq!(
        engine.storage().load_account().unwrap().unwrap().server_url,
        None
    );
    assert_unverified_server_blocks_trash(&engine, &server).await;

    mount_login(&server, &original.encrypted_user_key, "token-access-1").await;
    let outcome = engine
        .sign_in(
            &original.email,
            &SecretString::new(EPOCH_PASSWORD),
            &test_device(),
            None,
        )
        .await
        .unwrap();
    assert_eq!(outcome, SignInOutcome::Unlocked);
    assert!(engine.has_trash_session());
    assert_eq!(
        engine.storage().load_account().unwrap().unwrap().server_url,
        Some(server.uri())
    );
    mount_sync(&server, serde_json::to_value(&snapshot).unwrap()).await;
    engine.sync().await.unwrap();
    let epoch = engine.session_epoch().unwrap();
    assert_eq!(engine.trashed_item_ids(epoch).unwrap(), [LOGIN]);
    assert_eq!(engine.sync_trash(epoch).await.unwrap().ciphers, 3);
    server.reset().await;
    allow_read(&server, &engine).await;
    answer(&server, "DELETE", FIRST, ResponseTemplate::new(204)).await;
    let batch = TrashCancellation::default();
    assert_eq!(
        remove(&engine, LOGIN, &batch).await.unwrap(),
        TrashOutcome::Deleted
    );
    assert_eq!(request_count(&server).await, 2);
}

#[tokio::test]
async fn a_known_different_server_blocks_both_normal_and_trash_requests() {
    let bound = MockServer::start().await;
    let other = MockServer::start().await;
    let dir = TempVaultDir::new("trash-wrong-server");
    saved_trash(&bound, &dir).await;
    let storage = VaultStorage::open(dir.db_path()).unwrap();
    let engine = VaultEngine::new(storage, test_client(&other)).unwrap();
    engine.attach_session(&peer_session()).unwrap();
    engine
        .unlock_with_password(&SecretString::new(EPOCH_PASSWORD))
        .unwrap();
    assert!(matches!(engine.sync().await, Err(CoreError::SignedOut)));
    assert!(matches!(
        engine.sync_if_changed().await,
        Err(CoreError::SignedOut)
    ));
    assert_unverified_server_blocks_trash(&engine, &other).await;
    assert_eq!(request_count(&other).await, 0);
    assert_eq!(
        engine.storage().load_account().unwrap().unwrap().server_url,
        Some(bound.uri())
    );
}

#[tokio::test]
async fn trash_session_requires_an_unlocked_matching_server_and_only_the_access_token() {
    let server = MockServer::start().await;
    let dir = TempVaultDir::new("trash-session");
    saved_trash(&server, &dir).await;
    let storage = VaultStorage::open(dir.db_path()).unwrap();
    let engine = VaultEngine::new(storage, test_client(&server)).unwrap();
    engine
        .unlock_with_password(&SecretString::new(EPOCH_PASSWORD))
        .unwrap();
    assert!(!engine.has_trash_session());
    let mut empty = peer_session();
    empty.access_token = SecretString::new("");
    engine.attach_session(&empty).unwrap();
    assert!(!engine.has_trash_session());
    let session = peer_session();
    assert!(session.refresh_token.is_none());
    engine.attach_session(&session).unwrap();
    assert!(engine.has_trash_session());
    engine.lock().unwrap();
    assert!(!engine.has_trash_session());
    engine.sign_out().unwrap();
    assert!(!engine.has_trash_session());
    assert_eq!(request_count(&server).await, 0);
}
