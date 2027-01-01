use super::*;
use std::pin::pin;

const REVISION: &str = "/api/accounts/revision-date";
const SYNC: &str = "/api/sync";

async fn fixture(server: &MockServer, dir: &TempVaultDir) -> VaultEngine {
    let storage = VaultStorage::open(dir.db_path()).unwrap();
    let (engine, _) = setup_synced_engine_on(
        server,
        "sync-bound@example.invalid",
        EPOCH_PASSWORD,
        storage,
    )
    .await;
    let cached = engine.storage().load_sync_response().unwrap().unwrap();
    engine
        .storage()
        .apply_sync(&cached, 1_000, Some(123))
        .unwrap();
    engine
}

fn change_owner(storage: &VaultStorage) {
    let mut other = storage.load_account().unwrap().unwrap();
    other.user_id = Some("new-owner".to_owned());
    storage.save_account(&other).unwrap();
}

fn assert_preserved(storage: &VaultStorage) {
    let account = storage.load_account().unwrap().unwrap();
    assert_eq!(account.user_id.as_deref(), Some("new-owner"));
    assert_eq!(storage.list_ciphers().unwrap().len(), 3);
    assert_eq!(storage.list_folders().unwrap().len(), 1);
    assert_eq!(storage.last_sync_at_ms().unwrap(), Some(1_000));
    assert_eq!(storage.remote_revision_ms().unwrap(), Some(123));
}

#[tokio::test]
async fn replacing_the_account_before_sync_prevents_any_network_request() {
    let server = MockServer::start().await;
    let dir = TempVaultDir::new("owner-before-sync");
    let engine = fixture(&server, &dir).await;
    let peer = VaultStorage::open(dir.db_path()).unwrap();
    change_owner(&peer);
    assert!(matches!(engine.sync().await, Err(CoreError::SignedOut)));
    engine.lock().unwrap();
    assert!(matches!(
        engine.sync_if_changed().await,
        Err(CoreError::SignedOut)
    ));
    assert_eq!(request_count(&server).await, 0);
    assert_preserved(&peer);
}

#[tokio::test]
async fn a_changed_account_during_revision_lookup_cannot_confirm_fetch_or_refresh() {
    for (conditional, status) in [(true, 200_u16), (false, 200), (true, 401), (false, 500)] {
        let server = MockServer::start().await;
        let dir = TempVaultDir::new("owner-during-revision");
        let engine = fixture(&server, &dir).await;
        let peer = VaultStorage::open(dir.db_path()).unwrap();
        let response = ResponseTemplate::new(status).set_body_json(json!(123));
        let gate = delayed(&server, "GET", REVISION, response).await;
        let mut pending = pin!(async {
            if conditional {
                engine.sync_if_changed().await.map(drop)
            } else {
                engine.sync().await.map(drop)
            }
        });
        wait_for_request(&gate, pending.as_mut()).await;
        change_owner(&peer);
        assert!(matches!(pending.await, Err(CoreError::SignedOut)));
        assert_eq!(request_count(&server).await, 1);
        assert_preserved(&peer);
    }
}

#[tokio::test]
async fn sync_cannot_replace_a_different_account_even_when_the_data_version_matches() {
    for same_connection in [false, true] {
        let server = MockServer::start().await;
        let dir = TempVaultDir::new("owner-during-sync");
        let engine = fixture(&server, &dir).await;
        let peer = VaultStorage::open(dir.db_path()).unwrap();
        let before = engine.storage().data_version().unwrap();
        mount_revision(&server, 456).await;
        let mut empty = empty_sync_json();
        empty["profile"] = json!({"email":"sync-bound@example.invalid","id":"user-42"});
        let gate = delayed(
            &server,
            "GET",
            SYNC,
            ResponseTemplate::new(200).set_body_json(empty),
        )
        .await;
        let mut pending = pin!(engine.sync());
        wait_for_request(&gate, pending.as_mut()).await;
        if same_connection {
            change_owner(engine.storage());
            assert_eq!(engine.storage().data_version().unwrap(), before);
        } else {
            change_owner(&peer);
            assert_ne!(engine.storage().data_version().unwrap(), before);
        }
        assert!(matches!(pending.await, Err(CoreError::SignedOut)));
        assert_eq!(request_count(&server).await, 2);
        assert_preserved(&peer);
    }
}

#[tokio::test]
async fn a_refresh_reply_after_a_peer_switch_does_not_resume_the_sync() {
    let server = MockServer::start().await;
    let dir = TempVaultDir::new("owner-during-refresh");
    let engine = fixture(&server, &dir).await;
    let peer = VaultStorage::open(dir.db_path()).unwrap();
    Mock::given(method("GET"))
        .and(path(REVISION))
        .respond_with(ResponseTemplate::new(401))
        .expect(1)
        .mount(&server)
        .await;
    let reply = ResponseTemplate::new(200).set_body_json(json!({
        "access_token": "synthetic-renewal",
        "token_type": "Bearer",
        "expires_in": 3600
    }));
    let before = engine.export_session_for_keystore().unwrap();
    let gate = delayed(&server, "POST", "/identity/connect/token", reply).await;
    let mut pending = pin!(engine.sync_if_changed());
    wait_for_request(&gate, pending.as_mut()).await;
    change_owner(&peer);
    assert!(matches!(pending.await, Err(CoreError::SignedOut)));
    assert_eq!(request_count(&server).await, 2);
    assert_eq!(engine.export_session_for_keystore().unwrap(), before);
    assert_preserved(&peer);
}
