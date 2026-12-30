use super::*;
use crate::model::{Folder, VaultFolder};
use std::pin::{Pin, pin};
use std::time::Duration;
use wiremock::MockGuard;

const TARGET: &str = "folder-work";
const ENDPOINT: &str = "/api/folders/folder-work";
const LOGIN: &str = "cipher-login-1";

fn cached(engine: &VaultEngine) -> Folder {
    engine.storage().get_folder(TARGET).unwrap().unwrap()
}

async fn wait_for_request<F: Future>(guard: &MockGuard, request: Pin<&mut F>) {
    tokio::select! {
        biased;
        () = guard.wait_until_satisfied() => {}
        _ = request => panic!("request finished before the competing operation"),
        () = tokio::time::sleep(Duration::from_secs(5)) => panic!("no request received"),
    }
}

async fn delayed(
    server: &MockServer,
    verb: &'static str,
    route: &'static str,
    response: ResponseTemplate,
) -> MockGuard {
    Mock::given(method(verb))
        .and(path(route))
        .respond_with(response.set_delay(Duration::from_millis(100)))
        .expect(1)
        .mount_as_scoped(server)
        .await
}

async fn accept_delete(server: &MockServer) {
    Mock::given(method("DELETE"))
        .and(path(ENDPOINT))
        .respond_with(ResponseTemplate::new(204))
        .expect(1)
        .mount(server)
        .await;
}

fn updated_folder(req: &wiremock::Request) -> ResponseTemplate {
    let body: Value = serde_json::from_slice(&req.body).unwrap();
    assert_eq!(body["futureFolderProp"], "work-extra");
    assert!(body["name"].as_str().unwrap().starts_with("2."));
    ResponseTemplate::new(200).set_body_json(json!({
        "id": TARGET,
        "name": body["name"],
        "revisionDate": "2026-04-01T00:00:00Z",
        "newProperty": {"preserve": true}
    }))
}

#[tokio::test]
async fn rename_and_removal_preserve_all_items_and_unrelated_wire_data_on_restart() {
    let dir = TempVaultDir::new("folders");
    let server = MockServer::start().await;
    let db = VaultStorage::open(dir.db_path()).unwrap();
    let (engine, key) =
        setup_synced_engine_on(&server, "folders@example.com", EPOCH_PASSWORD, db).await;
    let folder = engine.get_folder(TARGET).unwrap();
    let mut other = cached(&engine);
    other.id = "other".to_owned();
    engine.storage().upsert_folder(&other).unwrap();
    let mut trashed = corrupt_cipher("opaque", &key, true);
    trashed.folder_id = Some(TARGET.to_owned());
    trashed.collection_ids = Some(vec!["collection".to_owned()]);
    engine.storage().upsert_cipher(&trashed).unwrap();
    let mut expected = engine.storage().list_ciphers().unwrap();

    Mock::given(method("PUT"))
        .and(path(ENDPOINT))
        .respond_with(updated_folder)
        .expect(1)
        .mount(&server)
        .await;
    accept_delete(&server).await;
    let epoch = Some(engine.session_epoch().unwrap());
    let peer = engine.storage().data_version().unwrap();
    let writes = engine.storage().local_change_count().unwrap();
    let renamed = engine
        .rename_folder(&folder, "  Renamed  ", epoch)
        .await
        .unwrap();
    assert_eq!(renamed.id, TARGET);
    assert_eq!(engine.storage().data_version().unwrap(), peer);
    assert_eq!(engine.storage().local_change_count().unwrap(), writes + 1);
    assert_eq!(renamed.name, "Renamed");
    assert_eq!(renamed.creation_date, folder.creation_date);
    let stored = cached(&engine);
    assert_eq!(stored.extra["futureFolderProp"], "work-extra");
    assert_eq!(stored.extra["newProperty"], json!({"preserve":true}));
    assert_eq!(engine.storage().list_ciphers().unwrap(), expected);
    assert!(matches!(
        engine.delete_folder(&folder, epoch).await,
        Err(CoreError::Conflict(_))
    ));
    engine.delete_folder(&renamed, epoch).await.unwrap();
    assert_eq!(engine.storage().data_version().unwrap(), peer);
    assert_eq!(engine.storage().local_change_count().unwrap(), writes + 4);
    assert_eq!(request_count(&server).await, 2);
    for cipher in &mut expected {
        if cipher.folder_id.as_deref() == Some(TARGET) {
            cipher.folder_id = None;
        }
    }
    drop(engine);
    let db = VaultStorage::open(dir.db_path()).unwrap();
    assert_eq!(db.list_folders().unwrap(), [other]);
    assert_eq!(db.list_ciphers().unwrap(), expected);
    let conn = rusqlite::Connection::open(dir.db_path()).unwrap();
    let inconsistent: i64 = conn.query_row(
        "SELECT count(*) FROM ciphers WHERE folder_id IS NOT json_extract(payload_json, '$.folderId')",
        [], |row| row.get(0)
    ).unwrap();
    assert_eq!(inconsistent, 0);
}

#[tokio::test]
async fn confirmed_deletion_tracks_every_member_including_unreadable_trash() {
    let server = MockServer::start().await;
    let (engine, key) = setup_synced_engine(&server, "members@example.com", EPOCH_PASSWORD).await;
    let target = engine.get_folder(TARGET).unwrap();
    let epoch = engine.session_epoch().unwrap();
    let members = || engine.folder_member_versions(TARGET, epoch).unwrap();
    let before = members();
    let mut active = corrupt_cipher("opaque-active", &key, false);
    let mut trash = corrupt_cipher("opaque-trash", &key, true);
    let mut replacement = corrupt_cipher("replacement", &key, false);
    active.folder_id = Some(TARGET.to_owned());
    trash.folder_id = Some(TARGET.to_owned());
    engine.storage().upsert_cipher(&active).unwrap();
    engine.storage().upsert_cipher(&trash).unwrap();
    let first = members();
    assert_eq!(first.len(), before.len() + 2);
    assert!(matches!(
        engine
            .delete_folder_if_unchanged(&target, &before, epoch)
            .await,
        Err(CoreError::Conflict(_))
    ));
    replacement.folder_id = active.folder_id.take();
    engine.storage().upsert_cipher(&active).unwrap();
    engine.storage().upsert_cipher(&replacement).unwrap();
    let second = members();
    assert_eq!(second.len(), first.len());
    assert!(matches!(
        engine
            .delete_folder_if_unchanged(&target, &first, epoch)
            .await,
        Err(CoreError::Conflict(_))
    ));
    trash.favorite = !trash.favorite;
    engine.storage().upsert_cipher(&trash).unwrap();
    assert!(matches!(
        engine
            .delete_folder_if_unchanged(&target, &second, epoch)
            .await,
        Err(CoreError::Conflict(_))
    ));
    assert_eq!(request_count(&server).await, 0);
    let current = members();
    active.favorite = !active.favorite;
    engine.storage().upsert_cipher(&active).unwrap();
    accept_delete(&server).await;
    engine
        .delete_folder_if_unchanged(&target, &current, epoch)
        .await
        .unwrap();
    assert_eq!(members().len(), 0);
    for mut expected in [active, trash, replacement] {
        expected.folder_id = None;
        assert_eq!(
            engine.storage().get_cipher(&expected.id).unwrap(),
            Some(expected)
        );
    }
}

#[tokio::test]
async fn member_changes_during_refresh_or_deletion_prevent_replay_and_stale_detachment() {
    for refreshing in [true, false] {
        let server = MockServer::start().await;
        let (engine, key) = setup_synced_engine(&server, "race@example.com", EPOCH_PASSWORD).await;
        let target = engine.get_folder(TARGET).unwrap();
        let epoch = engine.session_epoch().unwrap();
        let members = engine.folder_member_versions(TARGET, epoch).unwrap();
        let guard = if refreshing {
            expire_token(&server).await;
            delayed(&server, "POST", "/identity/connect/token", refreshed()).await
        } else {
            delayed(&server, "DELETE", ENDPOINT, ResponseTemplate::new(204)).await
        };
        let mut pending = pin!(engine.delete_folder_if_unchanged(&target, &members, epoch));
        wait_for_request(&guard, pending.as_mut()).await;
        let mut added = corrupt_cipher("added", &key, true);
        added.folder_id = Some(TARGET.to_owned());
        engine.storage().upsert_cipher(&added).unwrap();
        assert!(matches!(pending.await, Err(CoreError::Conflict(_))));
        assert_eq!(request_count(&server).await, if refreshing { 2 } else { 1 });
        assert_eq!(engine.storage().get_cipher(&added.id).unwrap(), Some(added));
        assert_eq!(engine.get_folder(TARGET).unwrap(), target);
    }
}

#[tokio::test]
async fn invalid_folder_requests_are_rejected_before_network_access() {
    let server = MockServer::start().await;
    let (engine, _) = setup_synced_engine(&server, "invalid@example.com", EPOCH_PASSWORD).await;
    let folder = engine.get_folder(TARGET).unwrap();
    for id in ["", " ", " folder-work", ".", "..", "a/b", "a\\b", "a\nb"] {
        let invalid = VaultFolder {
            id: id.to_owned(),
            ..folder.clone()
        };
        assert!(matches!(
            engine.delete_folder(&invalid, None).await,
            Err(CoreError::InvalidInput(_))
        ));
        assert!(matches!(
            engine.rename_folder(&invalid, "Next", None).await,
            Err(CoreError::InvalidInput(_))
        ));
    }
    assert!(matches!(
        engine.rename_folder(&folder, "\n  ", None).await,
        Err(CoreError::InvalidInput(_))
    ));
    let mut stale = folder.clone();
    stale.id = "not-present".to_owned();
    assert!(matches!(
        engine.delete_folder(&stale, None).await,
        Err(CoreError::NotFound(_))
    ));
    stale.id.clone_from(&folder.id);
    stale.revision_date = None;
    assert!(matches!(
        engine.rename_folder(&stale, "Next", None).await,
        Err(CoreError::Conflict(_))
    ));
    let epoch = Some(engine.session_epoch().unwrap());
    relock(&engine);
    assert!(matches!(
        engine.rename_folder(&folder, "Next", epoch).await,
        Err(CoreError::VaultLocked)
    ));
    assert!(matches!(
        engine.delete_folder(&folder, epoch).await,
        Err(CoreError::VaultLocked)
    ));
    engine.sign_out().unwrap();
    assert!(matches!(
        engine.delete_folder(&folder, None).await,
        Err(CoreError::SignedOut)
    ));
    assert_eq!(request_count(&server).await, 0);
}

#[tokio::test]
async fn wrong_folder_wrong_name_and_invalid_responses_cannot_modify_the_cache() {
    let server = MockServer::start().await;
    let (engine, key) = setup_synced_engine(&server, "malformed@example.com", EPOCH_PASSWORD).await;
    let before = cached(&engine);
    let target = engine.get_folder(TARGET).unwrap();
    for body in [
        json!({"id":"other","name":enc(&key,"Next")}),
        json!({"id":TARGET,"name":enc(&key,"Different")}),
        json!({"id":TARGET,"name":"invalid"}),
        json!({"id":TARGET}),
    ] {
        let _guard = Mock::given(method("PUT"))
            .and(path(ENDPOINT))
            .respond_with(ResponseTemplate::new(200).set_body_json(body))
            .expect(1)
            .mount_as_scoped(&server)
            .await;
        assert!(engine.rename_folder(&target, "Next", None).await.is_err());
        assert_eq!(cached(&engine), before);
    }
}

#[tokio::test]
async fn deletion_rolls_back_all_relationships_when_the_local_commit_fails_then_sync_recovers() {
    let dir = TempVaultDir::new("folder-rollback");
    let server = MockServer::start().await;
    let db = VaultStorage::open(dir.db_path()).unwrap();
    let (engine, _) =
        setup_synced_engine_on(&server, "rollback@example.com", EPOCH_PASSWORD, db).await;
    let target = engine.get_folder(TARGET).unwrap();
    let mut snapshot = engine.storage().load_sync_response().unwrap().unwrap();
    let conn = rusqlite::Connection::open(dir.db_path()).unwrap();
    conn.execute_batch(
        "CREATE TRIGGER reject_detach BEFORE UPDATE OF folder_id ON ciphers
        BEGIN SELECT RAISE(ABORT, 'test failure'); END;",
    )
    .unwrap();
    accept_delete(&server).await;
    let failure = engine.delete_folder(&target, None).await.unwrap_err();
    assert!(failure.to_string().contains("sync"));
    assert_eq!(
        engine.storage().load_sync_response().unwrap().unwrap(),
        snapshot
    );
    conn.execute_batch("DROP TRIGGER reject_detach").unwrap();
    snapshot.folders.clear();
    snapshot.ciphers[0].folder_id = None;
    Mock::given(method("GET"))
        .and(path("/api/sync"))
        .respond_with(ResponseTemplate::new(200).set_body_json(&snapshot))
        .expect(1)
        .mount(&server)
        .await;
    engine.sync().await.unwrap();
    assert_eq!(
        engine.storage().load_sync_response().unwrap().unwrap(),
        snapshot
    );
}

#[tokio::test]
async fn a_delayed_rename_cannot_recreate_the_deleted_folder() {
    let server = MockServer::start().await;
    let (engine, key) = setup_synced_engine(&server, "overlap@example.com", EPOCH_PASSWORD).await;
    let target = engine.get_folder(TARGET).unwrap();
    let reply =
        ResponseTemplate::new(200).set_body_json(json!({"id":TARGET, "name":enc(&key,"Later")}));
    let guard = delayed(&server, "PUT", ENDPOINT, reply).await;
    accept_delete(&server).await;
    let mut pending = pin!(engine.rename_folder(&target, "Later", None));
    wait_for_request(&guard, pending.as_mut()).await;
    engine.delete_folder(&target, None).await.unwrap();
    assert!(pending.await.is_err());
    assert_eq!(engine.list_folders().unwrap().len(), 0);
    assert!(engine.get_item(LOGIN).unwrap().folder_id.is_none());
}

#[tokio::test]
async fn deletion_does_not_detach_an_item_already_moved_elsewhere() {
    let server = MockServer::start().await;
    let (engine, _) = setup_synced_engine(&server, "move@example.com", EPOCH_PASSWORD).await;
    let target = engine.get_folder(TARGET).unwrap();
    let mut destination = cached(&engine);
    destination.id = "destination".to_owned();
    engine.storage().upsert_folder(&destination).unwrap();
    let guard = delayed(&server, "DELETE", ENDPOINT, ResponseTemplate::new(204)).await;
    let mut pending = pin!(engine.delete_folder(&target, None));
    wait_for_request(&guard, pending.as_mut()).await;
    let mut moved = engine.storage().get_cipher(LOGIN).unwrap().unwrap();
    moved.folder_id = Some(destination.id);
    moved.favorite = !moved.favorite;
    engine.storage().upsert_cipher(&moved).unwrap();
    pending.await.unwrap();
    assert_eq!(engine.storage().get_cipher(LOGIN).unwrap().unwrap(), moved);
    assert_eq!(request_count(&server).await, 1);
}

#[tokio::test]
async fn a_peer_account_switch_blocks_an_outstanding_folder_write() {
    let dir = TempVaultDir::new("folder-account");
    let server = MockServer::start().await;
    let db = VaultStorage::open(dir.db_path()).unwrap();
    let (engine, _) = setup_synced_engine_on(&server, "one@example.com", EPOCH_PASSWORD, db).await;
    let target = engine.get_folder(TARGET).unwrap();
    let guard = delayed(&server, "DELETE", ENDPOINT, ResponseTemplate::new(204)).await;
    let mut pending = pin!(engine.delete_folder(&target, None));
    wait_for_request(&guard, pending.as_mut()).await;
    let peer = VaultStorage::open(dir.db_path()).unwrap();
    let mut replacement = peer.load_account().unwrap().unwrap();
    replacement.email = "two@example.com".to_owned();
    peer.save_account(&replacement).unwrap();
    assert!(pending.await.is_err());
    assert!(engine.rename_folder(&target, "Next", None).await.is_err());
    assert!(peer.get_folder(TARGET).unwrap().is_some());
    assert_eq!(
        peer.get_cipher(LOGIN)
            .unwrap()
            .unwrap()
            .folder_id
            .as_deref(),
        Some(TARGET)
    );
    assert_eq!(request_count(&server).await, 1);
}

fn peer_engine(dir: &TempVaultDir, server: &MockServer) -> VaultEngine {
    let peer = VaultEngine::new(
        VaultStorage::open(dir.db_path()).unwrap(),
        test_client(server),
    )
    .unwrap();
    peer.unlock_with_password(&SecretString::new(EPOCH_PASSWORD))
        .unwrap();
    peer.attach_session(&crate::api::AuthSession {
        access_token: SecretString::new("synthetic"),
        token_type: "Bearer".to_owned(),
        expires_in: 3600,
        refresh_token: None,
        encrypted_user_key: None,
        private_key: None,
        two_factor_token: None,
        kdf: None,
        extra: serde_json::Map::new(),
    })
    .unwrap();
    peer
}

#[tokio::test]
async fn sync_in_flight_cannot_restore_a_folder_removed_on_either_connection() {
    for use_peer in [false, true] {
        let dir = TempVaultDir::new("folder-sync");
        let server = MockServer::start().await;
        let db = VaultStorage::open(dir.db_path()).unwrap();
        let (engine, _) =
            setup_synced_engine_on(&server, "sync@example.com", EPOCH_PASSWORD, db).await;
        let peer = peer_engine(&dir, &server);
        let target = engine.get_folder(TARGET).unwrap();
        let stale = engine.storage().load_sync_response().unwrap().unwrap();
        engine
            .storage()
            .apply_sync(&stale, 1_000, Some(123))
            .unwrap();
        assert_eq!(engine.storage().remote_revision_ms().unwrap(), Some(123));
        let guard = delayed(
            &server,
            "GET",
            "/api/sync",
            ResponseTemplate::new(200).set_body_json(stale),
        )
        .await;
        accept_delete(&server).await;
        let mut sync = pin!(engine.sync());
        wait_for_request(&guard, sync.as_mut()).await;
        let writer = if use_peer { &peer } else { &engine };
        writer.delete_folder(&target, None).await.unwrap();
        assert_eq!(engine.storage().remote_revision_ms().unwrap(), None);
        assert!(matches!(sync.await, Err(CoreError::Conflict(_))));
        assert_eq!(engine.list_folders().unwrap().len(), 0);
        assert!(engine.get_item(LOGIN).unwrap().folder_id.is_none());
    }
}

fn refreshed() -> ResponseTemplate {
    ResponseTemplate::new(200).set_body_json(json!({
        "access_token": "renewed",
        "token_type": "Bearer",
        "expires_in": 3600,
        "refresh_token": "next"
    }))
}

async fn expire_token(server: &MockServer) {
    Mock::given(method("DELETE"))
        .and(path(ENDPOINT))
        .and(header("authorization", "Bearer token-access-1"))
        .respond_with(ResponseTemplate::new(401))
        .expect(1)
        .mount(server)
        .await;
}

#[tokio::test]
async fn a_folder_write_refreshes_once_and_never_retries_denial_or_a_failed_refresh() {
    for (refresh_status, write_status) in [(200_u16, 204_u16), (200, 403), (400, 204)] {
        let server = MockServer::start().await;
        let (engine, _) = setup_synced_engine(&server, "refresh@example.com", EPOCH_PASSWORD).await;
        let folder = engine.get_folder(TARGET).unwrap();
        expire_token(&server).await;
        let response = if refresh_status == 200 {
            refreshed()
        } else {
            ResponseTemplate::new(refresh_status)
        };
        Mock::given(method("POST"))
            .and(path("/identity/connect/token"))
            .and(body_string_contains("grant_type=refresh_token"))
            .respond_with(response)
            .expect(1)
            .mount(&server)
            .await;
        Mock::given(method("DELETE"))
            .and(path(ENDPOINT))
            .and(header("authorization", "Bearer renewed"))
            .respond_with(ResponseTemplate::new(write_status))
            .expect(u64::from(refresh_status == 200))
            .mount(&server)
            .await;
        let success = refresh_status == 200 && write_status == 204;
        assert_eq!(engine.delete_folder(&folder, None).await.is_ok(), success);
        assert_eq!(engine.list_folders().unwrap().is_empty(), success);
        assert_eq!(engine.get_item(LOGIN).unwrap().folder_id.is_none(), success);
    }
}

#[tokio::test]
async fn locking_during_refresh_prevents_resubmission_even_after_unlock() {
    let server = MockServer::start().await;
    let (engine, _) =
        setup_synced_engine(&server, "refresh-lock@example.com", EPOCH_PASSWORD).await;
    let folder = engine.get_folder(TARGET).unwrap();
    expire_token(&server).await;
    let guard = delayed(&server, "POST", "/identity/connect/token", refreshed()).await;
    let mut pending = pin!(engine.delete_folder(&folder, None));
    wait_for_request(&guard, pending.as_mut()).await;
    relock(&engine);
    assert!(matches!(pending.await, Err(CoreError::VaultLocked)));
    assert_eq!(request_count(&server).await, 2);
    assert_eq!(engine.get_folder(TARGET).unwrap(), folder);
}

#[tokio::test]
async fn changes_of_session_invalidate_a_successful_late_reply() {
    for logout in [false, true] {
        let server = MockServer::start().await;
        let (engine, _) = setup_synced_engine(&server, "stale@example.com", EPOCH_PASSWORD).await;
        let folder = engine.get_folder(TARGET).unwrap();
        let guard = delayed(&server, "DELETE", ENDPOINT, ResponseTemplate::new(204)).await;
        let mut pending = pin!(engine.delete_folder(&folder, None));
        wait_for_request(&guard, pending.as_mut()).await;
        if logout {
            engine.sign_out().unwrap();
            assert!(matches!(pending.await, Err(CoreError::SignedOut)));
            assert_eq!(engine.storage().list_ciphers().unwrap().len(), 0);
        } else {
            relock(&engine);
            assert!(matches!(pending.await, Err(CoreError::VaultLocked)));
            assert_eq!(engine.get_folder(TARGET).unwrap(), folder);
        }
        assert_eq!(request_count(&server).await, 1);
    }
}

#[tokio::test]
async fn a_late_item_edit_cannot_reinstate_a_deleted_folder_link() {
    let server = MockServer::start().await;
    let (engine, key) = setup_synced_engine(&server, "late-item@example.com", EPOCH_PASSWORD).await;
    let folder = engine.get_folder(TARGET).unwrap();
    let mut edited = engine.get_item(LOGIN).unwrap();
    edited.name = "Changed".to_owned();
    let mut response = engine.storage().get_cipher(LOGIN).unwrap().unwrap();
    response.name = enc(&key, &edited.name);
    response.revision_date = Some("2026-06-03T00:00:00Z".to_owned());
    let guard = delayed(
        &server,
        "PUT",
        "/api/ciphers/cipher-login-1",
        ResponseTemplate::new(200).set_body_json(&response),
    )
    .await;
    accept_delete(&server).await;
    let mut pending = pin!(engine.update_item(&edited, None));
    wait_for_request(&guard, pending.as_mut()).await;
    engine.delete_folder(&folder, None).await.unwrap();
    let saved = pending.await.unwrap();
    assert!(saved.folder_id.is_none());
    assert_eq!(saved.name, edited.name);
    response.folder_id = None;
    assert_eq!(
        engine.storage().get_cipher(LOGIN).unwrap().unwrap(),
        response
    );
}

#[tokio::test]
async fn unknown_remote_folder_assignment_is_preserved_on_item_response() {
    let server = MockServer::start().await;
    let (engine, _) = setup_synced_engine(&server, "assigned@example.com", EPOCH_PASSWORD).await;
    let mut edited = engine.get_item(LOGIN).unwrap();
    edited.folder_id = Some("remote-only".to_owned());
    let mut response = engine.storage().get_cipher(LOGIN).unwrap().unwrap();
    response.folder_id.clone_from(&edited.folder_id);
    Mock::given(method("PUT"))
        .and(path("/api/ciphers/cipher-login-1"))
        .respond_with(ResponseTemplate::new(200).set_body_json(response))
        .expect(1)
        .mount(&server)
        .await;
    let saved = engine.update_item(&edited, None).await.unwrap();
    assert_eq!(saved.folder_id, edited.folder_id);
    assert_eq!(engine.get_item(LOGIN).unwrap().folder_id, edited.folder_id);
}

#[tokio::test]
async fn an_old_item_response_cannot_overwrite_a_move_or_trash_during_folder_removal() {
    for (destination, trash) in [
        (Some(TARGET), false),
        (Some(TARGET), true),
        (None, false),
        (Some("surviving"), false),
    ] {
        let server = MockServer::start().await;
        let (engine, key) = setup_synced_engine(&server, "late@example.com", EPOCH_PASSWORD).await;
        let target = engine.get_folder(TARGET).unwrap();
        let mut other = cached(&engine);
        other.id = "surviving".to_owned();
        engine.storage().upsert_folder(&other).unwrap();
        let mut edited = engine.get_item(LOGIN).unwrap();
        edited.folder_id = destination.map(str::to_owned);
        let mut newer = engine.storage().get_cipher(LOGIN).unwrap().unwrap();
        let mut reply = newer.clone();
        reply.folder_id.clone_from(&edited.folder_id);
        let guard = delayed(
            &server,
            "PUT",
            "/api/ciphers/cipher-login-1",
            ResponseTemplate::new(200).set_body_json(reply),
        )
        .await;
        accept_delete(&server).await;
        let mut pending = pin!(engine.update_item(&edited, None));
        wait_for_request(&guard, pending.as_mut()).await;
        if trash {
            newer.deleted_date = Some("2026-06-04T00:00:00Z".to_owned());
        } else {
            newer.folder_id = Some("other".to_owned());
            newer.name = enc(&key, "Later move");
        }
        engine.storage().upsert_cipher(&newer).unwrap();
        engine.delete_folder(&target, None).await.unwrap();
        if trash {
            newer.folder_id = None;
        }
        assert!(matches!(pending.await, Err(CoreError::Conflict(_))));
        assert_eq!(engine.storage().get_cipher(LOGIN).unwrap().unwrap(), newer);
    }
}

#[tokio::test]
async fn changing_the_target_during_token_refresh_blocks_the_retried_delete() {
    let server = MockServer::start().await;
    let (engine, key) =
        setup_synced_engine(&server, "stale-refresh@example.com", EPOCH_PASSWORD).await;
    let target = engine.get_folder(TARGET).unwrap();
    expire_token(&server).await;
    let guard = delayed(&server, "POST", "/identity/connect/token", refreshed()).await;
    let mut pending = pin!(engine.delete_folder(&target, None));
    wait_for_request(&guard, pending.as_mut()).await;
    let mut changed = cached(&engine);
    changed.name = enc(&key, "Newer name");
    engine.storage().upsert_folder(&changed).unwrap();
    assert!(matches!(pending.await, Err(CoreError::Conflict(_))));
    assert_eq!(cached(&engine), changed);
    assert_eq!(request_count(&server).await, 2);
}

#[tokio::test]
async fn a_delayed_update_or_restore_cannot_recreate_a_purged_item_without_a_revision() {
    for (restore, destination) in [
        (false, Some(TARGET)),
        (false, None),
        (false, Some("surviving")),
        (true, Some(TARGET)),
        (true, None),
    ] {
        let server = MockServer::start().await;
        let (engine, _) = setup_synced_engine(&server, "purged@example.com", EPOCH_PASSWORD).await;
        let target = engine.get_folder(TARGET).unwrap();
        let mut other = cached(&engine);
        other.id = "surviving".to_owned();
        engine.storage().upsert_folder(&other).unwrap();
        let mut cipher = engine.storage().get_cipher(LOGIN).unwrap().unwrap();
        cipher.revision_date = None;
        let route = if restore {
            cipher.deleted_date = Some("2026-06-01T00:00:00Z".to_owned());
            "/api/ciphers/cipher-login-1/restore"
        } else {
            "/api/ciphers/cipher-login-1"
        };
        engine.storage().upsert_cipher(&cipher).unwrap();
        cipher.deleted_date = None;
        cipher.folder_id = destination.map(str::to_owned);
        let reply = if restore && destination.is_none() {
            ResponseTemplate::new(204)
        } else {
            ResponseTemplate::new(200).set_body_json(cipher)
        };
        let guard = delayed(&server, "PUT", route, reply).await;
        accept_delete(&server).await;
        let mut pending = pin!(async {
            if restore {
                engine.restore_item(LOGIN, None).await
            } else {
                let mut item = engine.get_item(LOGIN)?;
                item.folder_id = destination.map(str::to_owned);
                engine.update_item(&item, None).await
            }
        });
        wait_for_request(&guard, pending.as_mut()).await;
        engine.delete_folder(&target, None).await.unwrap();
        engine.storage().delete_cipher(LOGIN).unwrap();
        assert!(matches!(pending.await, Err(CoreError::Conflict(_))));
        assert!(engine.storage().get_cipher(LOGIN).unwrap().is_none());
    }
}

#[tokio::test]
async fn a_new_item_arriving_after_removal_keeps_its_contents_without_the_link() {
    let server = MockServer::start().await;
    let (engine, key) = setup_synced_engine(&server, "create@example.com", EPOCH_PASSWORD).await;
    let target = engine.get_folder(TARGET).unwrap();
    let mut item = NewVaultItem::secure_note("New note", None);
    item.folder_id = Some(target.id.clone());
    let reply = ResponseTemplate::new(200).set_body_json(json!({
        "id":"new-note","type":2,"folderId":TARGET,"name":enc(&key,"New note"),
        "secureNote":{"type":0},"future":{"keep":true}
    }));
    let guard = delayed(&server, "POST", "/api/ciphers", reply).await;
    accept_delete(&server).await;
    let mut pending = pin!(engine.create_item(&item, None));
    wait_for_request(&guard, pending.as_mut()).await;
    engine.delete_folder(&target, None).await.unwrap();
    let created = pending.await.unwrap();
    assert_eq!(created.name, item.name);
    assert!(created.folder_id.is_none());
    let saved = engine.storage().get_cipher(&created.id).unwrap().unwrap();
    assert!(saved.folder_id.is_none());
    assert_eq!(saved.extra["future"], json!({"keep":true}));
}

#[tokio::test]
async fn a_delayed_item_assignment_cannot_land_in_a_peer_account() {
    let dir = TempVaultDir::new("item-account");
    let server = MockServer::start().await;
    let db = VaultStorage::open(dir.db_path()).unwrap();
    let (engine, key) =
        setup_synced_engine_on(&server, "old@example.com", EPOCH_PASSWORD, db).await;
    let mut item = engine.get_item(LOGIN).unwrap();
    item.folder_id = None;
    let mut cipher = engine.storage().get_cipher(LOGIN).unwrap().unwrap();
    cipher.folder_id = None;
    cipher.name = enc(&key, "Delayed");
    let guard = delayed(
        &server,
        "PUT",
        "/api/ciphers/cipher-login-1",
        ResponseTemplate::new(200).set_body_json(cipher),
    )
    .await;
    let mut pending = pin!(engine.update_item(&item, None));
    wait_for_request(&guard, pending.as_mut()).await;
    let peer = VaultStorage::open(dir.db_path()).unwrap();
    let mut replacement = peer.load_account().unwrap().unwrap();
    replacement.user_id = Some("new-account".to_owned());
    peer.commit_sign_in(&replacement, None, true).unwrap();
    assert!(matches!(pending.await, Err(CoreError::SignedOut)));
    assert_eq!(peer.list_ciphers().unwrap().len(), 0);
}

#[tokio::test]
async fn a_pending_move_to_a_surviving_destination_is_kept_when_its_source_is_removed() {
    for destination in [None, Some("surviving")] {
        let server = MockServer::start().await;
        let (engine, key) =
            setup_synced_engine(&server, "surviving@example.com", EPOCH_PASSWORD).await;
        let target = engine.get_folder(TARGET).unwrap();
        let mut other = cached(&engine);
        other.id = "surviving".to_owned();
        engine.storage().upsert_folder(&other).unwrap();
        let mut edited = engine.get_item(LOGIN).unwrap();
        edited.folder_id = destination.map(str::to_owned);
        edited.name = "Edited".to_owned();
        let mut saved = engine.storage().get_cipher(LOGIN).unwrap().unwrap();
        saved.folder_id.clone_from(&edited.folder_id);
        saved.name = enc(&key, &edited.name);
        let guard = delayed(
            &server,
            "PUT",
            "/api/ciphers/cipher-login-1",
            ResponseTemplate::new(200).set_body_json(&saved),
        )
        .await;
        accept_delete(&server).await;
        let mut pending = pin!(engine.update_item(&edited, None));
        wait_for_request(&guard, pending.as_mut()).await;
        engine.delete_folder(&target, None).await.unwrap();
        let updated = pending.await.unwrap();
        assert_eq!(updated.folder_id, edited.folder_id);
        assert_eq!(engine.storage().get_cipher(LOGIN).unwrap().unwrap(), saved);
    }
}

#[tokio::test]
async fn a_removed_source_blocks_a_new_item_submission_after_refresh() {
    let server = MockServer::start().await;
    let (engine, _) = setup_synced_engine(&server, "unassign@example.com", EPOCH_PASSWORD).await;
    let target = engine.get_folder(TARGET).unwrap();
    let mut edited = engine.get_item(LOGIN).unwrap();
    edited.folder_id = None;
    Mock::given(method("PUT"))
        .and(path("/api/ciphers/cipher-login-1"))
        .respond_with(ResponseTemplate::new(401))
        .expect(1)
        .mount(&server)
        .await;
    let guard = delayed(&server, "POST", "/identity/connect/token", refreshed()).await;
    accept_delete(&server).await;
    let mut pending = pin!(engine.update_item(&edited, None));
    wait_for_request(&guard, pending.as_mut()).await;
    engine.delete_folder(&target, None).await.unwrap();
    assert!(matches!(pending.await, Err(CoreError::Conflict(_))));
    assert_eq!(request_count(&server).await, 3);
}

const NEW_FOLDER: &str = "new-folder";
const NEW_ENDPOINT: &str = "/api/folders/new-folder";

fn new_folder(engine: &VaultEngine) -> Folder {
    Folder {
        id: NEW_FOLDER.to_owned(),
        ..cached(engine)
    }
}

async fn delayed_creation(server: &MockServer, response: &Folder) -> MockGuard {
    delayed(
        server,
        "POST",
        "/api/folders",
        ResponseTemplate::new(200).set_body_json(response),
    )
    .await
}

async fn sync_with_folder(server: &MockServer, engine: &VaultEngine, folder: Folder) {
    let mut snapshot = engine.storage().load_sync_response().unwrap().unwrap();
    snapshot.folders.push(folder);
    Mock::given(method("GET"))
        .and(path("/api/sync"))
        .respond_with(ResponseTemplate::new(200).set_body_json(snapshot))
        .expect(1)
        .mount(server)
        .await;
    engine.sync().await.unwrap();
}

#[tokio::test]
async fn delayed_folder_creation_never_overwrites_a_synced_rename_or_removal() {
    for (peer_write, remove) in [(false, false), (false, true), (true, false), (true, true)] {
        let dir = TempVaultDir::new("folder-create");
        let server = MockServer::start().await;
        let db = VaultStorage::open(dir.db_path()).unwrap();
        let (engine, key) =
            setup_synced_engine_on(&server, "pending@example.com", EPOCH_PASSWORD, db).await;
        let peer = peer_engine(&dir, &server);
        let writer = if peer_write { &peer } else { &engine };
        let created = new_folder(&engine);
        let guard = delayed_creation(&server, &created).await;
        let mut pending = pin!(engine.create_folder("Work", None));
        wait_for_request(&guard, pending.as_mut()).await;
        sync_with_folder(&server, writer, created.clone()).await;
        let target = writer.get_folder(NEW_FOLDER).unwrap();
        if remove {
            Mock::given(method("DELETE"))
                .and(path(NEW_ENDPOINT))
                .respond_with(ResponseTemplate::new(204))
                .expect(1)
                .mount(&server)
                .await;
            writer.delete_folder(&target, None).await.unwrap();
            Mock::given(method("GET"))
                .and(path(NEW_ENDPOINT))
                .respond_with(ResponseTemplate::new(404))
                .expect(1)
                .mount(&server)
                .await;
        } else {
            let renamed = Folder {
                name: enc(&key, "Later"),
                ..created
            };
            Mock::given(method("PUT"))
                .and(path(NEW_ENDPOINT))
                .respond_with(ResponseTemplate::new(200).set_body_json(renamed))
                .expect(1)
                .mount(&server)
                .await;
            writer.rename_folder(&target, "Later", None).await.unwrap();
        }
        let before = engine.storage().list_folders().unwrap();
        assert!(matches!(pending.await, Err(CoreError::Conflict(_))));
        assert_eq!(engine.storage().list_folders().unwrap(), before);
        assert_eq!(
            engine.storage().get_folder(NEW_FOLDER).unwrap().is_none(),
            remove
        );
    }
}

#[tokio::test]
async fn creation_accepts_an_identical_synced_folder_without_an_extra_write_or_readback() {
    let server = MockServer::start().await;
    let (engine, _) = setup_synced_engine(&server, "same@example.com", EPOCH_PASSWORD).await;
    let created = new_folder(&engine);
    let guard = delayed_creation(&server, &created).await;
    let mut pending = pin!(engine.create_folder("Work", None));
    wait_for_request(&guard, pending.as_mut()).await;
    sync_with_folder(&server, &engine, created.clone()).await;
    let writes = engine.storage().local_change_count().unwrap();
    let requests = request_count(&server).await;
    assert_eq!(pending.await.unwrap().id, NEW_FOLDER);
    assert_eq!(engine.storage().local_change_count().unwrap(), writes);
    assert_eq!(request_count(&server).await, requests);
    assert_eq!(
        engine.storage().get_folder(NEW_FOLDER).unwrap(),
        Some(created)
    );
}

#[tokio::test]
async fn creation_rechecks_only_a_missing_folder_after_an_intervening_commit() {
    for (concurrent, use_peer) in [(false, false), (true, false), (true, true)] {
        let dir = TempVaultDir::new("create-unrelated");
        let server = MockServer::start().await;
        let db = VaultStorage::open(dir.db_path()).unwrap();
        let (engine, _) =
            setup_synced_engine_on(&server, "unrelated@example.com", EPOCH_PASSWORD, db).await;
        let peer = VaultStorage::open(dir.db_path()).unwrap();
        let writer = if use_peer { &peer } else { engine.storage() };
        let created = new_folder(&engine);
        let guard = delayed_creation(&server, &created).await;
        let mut pending = pin!(engine.create_folder("Work", None));
        wait_for_request(&guard, pending.as_mut()).await;
        if concurrent {
            writer
                .mark_cipher_deleted(LOGIN, "2026-05-01T00:00:00Z")
                .unwrap();
            Mock::given(method("GET"))
                .and(path(NEW_ENDPOINT))
                .and(header("authorization", "Bearer token-access-1"))
                .respond_with(ResponseTemplate::new(200).set_body_json(&created))
                .expect(1)
                .mount(&server)
                .await;
        }
        assert_eq!(pending.await.unwrap().id, NEW_FOLDER);
        assert_eq!(
            engine.storage().get_folder(NEW_FOLDER).unwrap(),
            Some(created)
        );
        assert_eq!(request_count(&server).await, 1 + usize::from(concurrent));
        assert_eq!(
            engine.list_deleted_items().unwrap().len(),
            usize::from(concurrent)
        );
    }
}

#[tokio::test]
async fn a_folder_confirmation_cannot_survive_another_change_or_a_different_response() {
    for race in [
        "wrong-id",
        "unknown-field",
        "same-connection",
        "peer",
        "account",
        "relock",
    ] {
        let dir = TempVaultDir::new("recheck");
        let server = MockServer::start().await;
        let db = VaultStorage::open(dir.db_path()).unwrap();
        let (engine, _) =
            setup_synced_engine_on(&server, "recheck@example.com", EPOCH_PASSWORD, db).await;
        let peer = VaultStorage::open(dir.db_path()).unwrap();
        let mut created = new_folder(&engine);
        let guard = delayed_creation(&server, &created).await;
        let mut pending = pin!(engine.create_folder("Work", None));
        wait_for_request(&guard, pending.as_mut()).await;
        engine
            .storage()
            .mark_cipher_deleted(LOGIN, "2026-05-01T00:00:00Z")
            .unwrap();
        if race == "wrong-id" {
            created.id = "wrong".to_owned();
        }
        if race == "unknown-field" {
            created
                .extra
                .insert("marker".to_owned(), json!({"changed":true}));
        }
        let read = delayed(
            &server,
            "GET",
            NEW_ENDPOINT,
            ResponseTemplate::new(200).set_body_json(created),
        )
        .await;
        wait_for_request(&read, pending.as_mut()).await;
        match race {
            "same-connection" => engine.storage().clear_cipher_deleted(LOGIN).unwrap(),
            "peer" => peer.clear_cipher_deleted(LOGIN).unwrap(),
            "account" => {
                let mut account = peer.load_account().unwrap().unwrap();
                account.email = "replacement@example.com".to_owned();
                peer.save_account(&account).unwrap();
            }
            "relock" => relock(&engine),
            _ => {}
        }
        assert!(pending.await.is_err());
        assert_eq!(request_count(&server).await, 2);
        assert!(peer.get_folder(NEW_FOLDER).unwrap().is_none());
        assert!(peer.get_folder("wrong").unwrap().is_none());
    }
}

#[tokio::test]
async fn creating_a_folder_revalidates_both_sides_of_refresh() {
    for race in ["before", "during", "account", "success"] {
        let dir = TempVaultDir::new("reauth-create");
        let server = MockServer::start().await;
        let db = VaultStorage::open(dir.db_path()).unwrap();
        let (engine, _) =
            setup_synced_engine_on(&server, "refresh-create@example.com", EPOCH_PASSWORD, db).await;
        let first = Mock::given(method("POST"))
            .and(path("/api/folders"))
            .and(header("authorization", "Bearer token-access-1"))
            .respond_with(ResponseTemplate::new(401).set_delay(Duration::from_millis(100)))
            .expect(1)
            .mount_as_scoped(&server)
            .await;
        let mut pending = pin!(engine.create_folder("Work", None));
        wait_for_request(&first, pending.as_mut()).await;
        if race == "before" {
            relock(&engine);
            assert!(matches!(pending.await, Err(CoreError::VaultLocked)));
            assert_eq!(request_count(&server).await, 1);
            continue;
        }
        let refresh = delayed(&server, "POST", "/identity/connect/token", refreshed()).await;
        wait_for_request(&refresh, pending.as_mut()).await;
        if race == "success" {
            Mock::given(method("POST"))
                .and(path("/api/folders"))
                .and(header("authorization", "Bearer renewed"))
                .respond_with(ResponseTemplate::new(200).set_body_json(new_folder(&engine)))
                .expect(1)
                .mount(&server)
                .await;
            assert_eq!(pending.await.unwrap().id, NEW_FOLDER);
            assert_eq!(request_count(&server).await, 3);
        } else {
            if race == "account" {
                let peer = VaultStorage::open(dir.db_path()).unwrap();
                let mut account = peer.load_account().unwrap().unwrap();
                account.user_id = Some("replacement".to_owned());
                peer.save_account(&account).unwrap();
            } else {
                relock(&engine);
            }
            assert!(pending.await.is_err());
            assert_eq!(request_count(&server).await, 2);
            assert!(engine.storage().get_folder(NEW_FOLDER).unwrap().is_none());
        }
    }
}

#[tokio::test]
async fn restore_reconciles_an_unrequested_link_only_if_the_folder_was_known() {
    for (peer_write, known) in [(false, true), (true, true), (false, false), (true, false)] {
        let dir = TempVaultDir::new("restored-link");
        let server = MockServer::start().await;
        let db = VaultStorage::open(dir.db_path()).unwrap();
        let (engine, _) =
            setup_synced_engine_on(&server, "restore-folder@example.com", EPOCH_PASSWORD, db).await;
        let peer = peer_engine(&dir, &server);
        let writer = if peer_write { &peer } else { &engine };
        let mut original = engine.storage().get_cipher(LOGIN).unwrap().unwrap();
        original.folder_id = None;
        original.deleted_date = Some("2026-03-01T00:00:00Z".to_owned());
        engine.storage().upsert_cipher(&original).unwrap();
        let account = engine.storage().load_account().unwrap().unwrap();
        let _initial = engine
            .storage()
            .prepare_cipher_write(&account, Some(LOGIN), None)
            .unwrap();
        let added = new_folder(&engine);
        writer.storage().upsert_folder(&added).unwrap();
        let destination = writer.get_folder(NEW_FOLDER).unwrap();
        let mut response = original;
        let remote_id = if known { NEW_FOLDER } else { "remote-only" };
        response.folder_id = Some(remote_id.to_owned());
        response.deleted_date = None;
        let guard = delayed(
            &server,
            "PUT",
            "/api/ciphers/cipher-login-1/restore",
            ResponseTemplate::new(200).set_body_json(&response),
        )
        .await;
        let mut pending = pin!(engine.restore_item(LOGIN, None));
        wait_for_request(&guard, pending.as_mut()).await;
        Mock::given(method("DELETE"))
            .and(path(NEW_ENDPOINT))
            .respond_with(ResponseTemplate::new(204))
            .expect(1)
            .mount(&server)
            .await;
        writer.delete_folder(&destination, None).await.unwrap();
        if known {
            response.folder_id = None;
        }
        let restored = pending.await.unwrap();
        assert_eq!(restored.folder_id, response.folder_id);
        assert_eq!(
            engine.storage().get_cipher(LOGIN).unwrap().unwrap(),
            response
        );
        assert_eq!(request_count(&server).await, 2);
    }
}

#[derive(Clone, Copy)]
enum ItemOperation {
    Create,
    Update,
    Restore,
}

impl ItemOperation {
    async fn submit(self, engine: &VaultEngine) -> Result<VaultItem, CoreError> {
        match self {
            Self::Create => {
                engine
                    .create_item(&NewVaultItem::login("Result", VaultLogin::default()), None)
                    .await
            }
            Self::Update => {
                let mut item = engine.get_item(LOGIN)?;
                item.name = "Result".to_owned();
                engine.update_item(&item, None).await
            }
            Self::Restore => engine.restore_item(LOGIN, None).await,
        }
    }
}

#[tokio::test]
async fn synced_item_responses_are_idempotent_only_for_complete_wire_equality() {
    for operation in [
        ItemOperation::Create,
        ItemOperation::Update,
        ItemOperation::Restore,
    ] {
        for (same, use_peer) in [(false, false), (true, false), (true, true)] {
            let dir = TempVaultDir::new("synced-item");
            let server = MockServer::start().await;
            let db = VaultStorage::open(dir.db_path()).unwrap();
            let (engine, key) =
                setup_synced_engine_on(&server, "synced-items@example.com", EPOCH_PASSWORD, db)
                    .await;
            let peer = peer_engine(&dir, &server);
            let writer = if use_peer { &peer } else { &engine };
            let mut response = engine.storage().get_cipher(LOGIN).unwrap().unwrap();
            let (verb, route) = match operation {
                ItemOperation::Create => {
                    response.id = "new-login".to_owned();
                    ("POST", "/api/ciphers")
                }
                ItemOperation::Update => ("PUT", "/api/ciphers/cipher-login-1"),
                ItemOperation::Restore => {
                    engine
                        .storage()
                        .mark_cipher_deleted(LOGIN, "2026-02-01T00:00:00Z")
                        .unwrap();
                    ("PUT", "/api/ciphers/cipher-login-1/restore")
                }
            };
            response.name = enc(&key, "Result");
            let guard = delayed(
                &server,
                verb,
                route,
                ResponseTemplate::new(200).set_body_json(&response),
            )
            .await;
            let mut pending = pin!(operation.submit(&engine));
            wait_for_request(&guard, pending.as_mut()).await;
            let mut synced = engine.storage().load_sync_response().unwrap().unwrap();
            synced.ciphers.retain(|item| item.id != response.id);
            if !same {
                response
                    .extra
                    .insert("later".to_owned(), json!({"nested":[1,2,3]}));
            }
            synced.ciphers.push(response.clone());
            Mock::given(method("GET"))
                .and(path("/api/sync"))
                .respond_with(ResponseTemplate::new(200).set_body_json(synced))
                .expect(1)
                .mount(&server)
                .await;
            writer.sync().await.unwrap();
            let changes = engine.storage().local_change_count().unwrap();
            let result = pending.await;
            if same {
                let saved = result.unwrap();
                assert_eq!(saved.id, response.id);
                assert_eq!(saved.name, "Result");
            } else {
                assert!(matches!(result, Err(CoreError::Conflict(_))));
            }
            assert_eq!(engine.storage().local_change_count().unwrap(), changes);
            assert_eq!(
                engine.storage().get_cipher(&response.id).unwrap().unwrap(),
                response
            );
        }
    }
}

#[tokio::test]
async fn matching_an_unrelated_stored_cipher_does_not_permit_a_wrong_response_id() {
    for operation in [ItemOperation::Update, ItemOperation::Restore] {
        let server = MockServer::start().await;
        let (engine, _) =
            setup_synced_engine(&server, "wrong-item@example.com", EPOCH_PASSWORD).await;
        let wrong = engine
            .storage()
            .get_cipher("cipher-card-1")
            .unwrap()
            .unwrap();
        let route = if matches!(operation, ItemOperation::Restore) {
            engine
                .storage()
                .mark_cipher_deleted(LOGIN, "2026-02-01T00:00:00Z")
                .unwrap();
            "/api/ciphers/cipher-login-1/restore"
        } else {
            "/api/ciphers/cipher-login-1"
        };
        let before = engine.storage().local_change_count().unwrap();
        Mock::given(method("PUT"))
            .and(path(route))
            .respond_with(ResponseTemplate::new(200).set_body_json(wrong))
            .expect(1)
            .mount(&server)
            .await;
        assert!(matches!(
            operation.submit(&engine).await,
            Err(CoreError::Conflict(_))
        ));
        assert_eq!(engine.storage().local_change_count().unwrap(), before);
    }
}

#[tokio::test]
async fn creation_rejects_an_existing_id_without_an_intervening_sync() {
    let server = MockServer::start().await;
    let (engine, _) = setup_synced_engine(&server, "collision@example.com", EPOCH_PASSWORD).await;
    let before = engine.storage().local_change_count().unwrap();
    let item = engine.storage().get_cipher(LOGIN).unwrap().unwrap();
    Mock::given(method("POST"))
        .and(path("/api/ciphers"))
        .respond_with(ResponseTemplate::new(200).set_body_json(item))
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("POST"))
        .and(path("/api/folders"))
        .respond_with(ResponseTemplate::new(200).set_body_json(cached(&engine)))
        .expect(1)
        .mount(&server)
        .await;
    assert!(matches!(
        ItemOperation::Create.submit(&engine).await,
        Err(CoreError::Conflict(_))
    ));
    assert!(matches!(
        engine.create_folder("Work", None).await,
        Err(CoreError::Conflict(_))
    ));
    assert_eq!(engine.storage().local_change_count().unwrap(), before);
    assert_eq!(request_count(&server).await, 2);
}

#[tokio::test]
async fn a_successful_create_reply_cannot_cross_a_relock_or_peer_account_change() {
    for switch in [true, false] {
        let dir = TempVaultDir::new("create-account");
        let server = MockServer::start().await;
        let db = VaultStorage::open(dir.db_path()).unwrap();
        let (engine, _) =
            setup_synced_engine_on(&server, "create-account@example.com", EPOCH_PASSWORD, db).await;
        let guard = delayed_creation(&server, &new_folder(&engine)).await;
        let mut pending = pin!(engine.create_folder("Work", None));
        wait_for_request(&guard, pending.as_mut()).await;
        if switch {
            let peer = VaultStorage::open(dir.db_path()).unwrap();
            let mut account = peer.load_account().unwrap().unwrap();
            account.email = "new@example.com".to_owned();
            peer.commit_sign_in(&account, None, true).unwrap();
            assert!(matches!(pending.await, Err(CoreError::SignedOut)));
        } else {
            relock(&engine);
            assert!(matches!(pending.await, Err(CoreError::VaultLocked)));
        }
        assert!(engine.storage().get_folder(NEW_FOLDER).unwrap().is_none());
        assert_eq!(request_count(&server).await, 1);
    }
}

#[tokio::test]
async fn invalid_creation_responses_are_rejected_before_storage_or_readback() {
    let server = MockServer::start().await;
    let (engine, key) =
        setup_synced_engine(&server, "invalid-create@example.com", EPOCH_PASSWORD).await;
    let before = engine.storage().local_change_count().unwrap();
    for (id, name) in [
        ("../wrong", enc(&key, "Work")),
        (NEW_FOLDER, enc(&key, "Wrong")),
        (NEW_FOLDER, "unreadable".to_owned()),
    ] {
        let _guard = Mock::given(method("POST"))
            .and(path("/api/folders"))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({"id":id,"name":name})))
            .expect(1)
            .mount_as_scoped(&server)
            .await;
        assert!(engine.create_folder("Work", None).await.is_err());
    }
    assert_eq!(engine.storage().local_change_count().unwrap(), before);
    assert_eq!(request_count(&server).await, 3);
}
