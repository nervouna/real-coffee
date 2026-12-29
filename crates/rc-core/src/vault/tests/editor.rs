use super::*;
use std::collections::BTreeMap;

fn metadata(index: usize) -> BTreeMap<String, Value> {
    BTreeMap::from([("row".to_owned(), json!({"nested": [null, index]}))])
}

async fn editor_fixture(server: &MockServer) -> (VaultEngine, Cipher) {
    let (engine, key) = setup_synced_engine(server, "editor@example.test", EPOCH_PASSWORD).await;
    let mut cipher: Cipher = serde_json::from_value(sample_login_cipher_json(&key)).unwrap();
    let fields = [1, 211, 211, 1, 1, 3]
        .into_iter()
        .enumerate()
        .map(|(index, field_type)| Field {
            name: None,
            value: None,
            field_type,
            linked_id: (field_type == 3).then_some(7),
            extra: metadata(index),
        })
        .collect();
    cipher.fields = Some(fields);
    let uris = (0..6)
        .map(|index| LoginUri {
            uri: (index != 5).then(|| enc(&key, "https://duplicate.example.test")),
            match_type: None,
            uri_checksum: (index != 5).then(|| enc(&key, &index.to_string())),
            extra: metadata(index),
        })
        .collect();
    cipher.login.as_mut().unwrap().uris = Some(uris);
    engine.storage().upsert_cipher(&cipher).unwrap();
    (engine, cipher)
}

async fn echo_update(server: &MockServer, id: &str) {
    let id = id.to_owned();
    Mock::given(method("PUT"))
        .and(path(format!("/api/ciphers/{id}")))
        .respond_with(move |req: &wiremock::Request| {
            let mut body: Value = serde_json::from_slice(&req.body).unwrap();
            body["id"] = Value::String(id.clone());
            ResponseTemplate::new(200).set_body_json(body)
        })
        .mount(server)
        .await;
}

#[tokio::test]
async fn edited_rows_keep_their_own_metadata_and_only_unchanged_uris_keep_checksums() {
    let server = MockServer::start().await;
    let (engine, original) = editor_fixture(&server).await;
    echo_update(&server, &original.id).await;
    let mut item = engine.get_item(&original.id).unwrap();
    let fields = &item.fields;
    let mut renamed = fields[3].clone();
    renamed.name = Some("renamed".to_owned());
    item.fields = vec![
        fields[2].clone(),
        renamed,
        fields[1].clone(),
        fields[5].clone(),
        fields[1].clone(),
    ];
    let uris = &mut item.login.as_mut().unwrap().uris;
    let mut changed = uris[3].clone();
    changed.uri = Some("https://changed.example.test".to_owned());
    let mut moved = uris[2].clone();
    moved.match_type = Some(3);
    *uris = vec![
        uris[1].clone(),
        uris[5].clone(),
        changed,
        moved,
        uris[1].clone(),
    ];

    let saved = engine
        .update_edited_item(
            &item,
            &[Some(2), Some(3), None, Some(5), Some(1)],
            &[None, Some(5), Some(3), Some(2), Some(1)],
            Some(engine.session_epoch().unwrap()),
        )
        .await
        .unwrap();
    let fields_preserved = saved.fields == item.fields;
    assert!(fields_preserved);
    let uris_preserved = saved.login.unwrap().uris == item.login.unwrap().uris;
    assert!(uris_preserved);
    let wire = engine.storage().get_cipher(&original.id).unwrap().unwrap();
    let fields = wire.fields.unwrap();
    for (position, source) in [(0_usize, 2), (1, 3), (3, 5), (4, 1)] {
        let metadata_preserved = fields[position].extra == metadata(source);
        assert!(
            metadata_preserved,
            "unexpected metadata at field index {position}"
        );
    }
    assert!(fields[2].extra.is_empty());
    let before = original.login.unwrap().uris.unwrap();
    let after = wire.login.unwrap().uris.unwrap();
    assert!(after[0].extra.is_empty() && after[0].uri_checksum.is_none());
    assert!(after[1].extra == metadata(5) && after[1].uri.is_none());
    assert!(after[2].extra == metadata(3) && after[2].uri_checksum.is_none());
    assert!(after[3].extra == metadata(2) && after[3].uri_checksum == before[2].uri_checksum);
    assert!(after[4].extra == metadata(1) && after[4].uri_checksum == before[1].uri_checksum);
}

#[tokio::test]
async fn ordinary_updates_preserve_row_metadata_without_editor_sources() {
    let server = MockServer::start().await;
    let (engine, original) = editor_fixture(&server).await;
    echo_update(&server, &original.id).await;
    let mut item = engine.get_item(&original.id).unwrap();
    item.favorite = !item.favorite;
    engine.update_item(&item, None).await.unwrap();
    let wire = engine.storage().get_cipher(&original.id).unwrap().unwrap();
    let fields = wire.fields.unwrap();
    assert_eq!(fields.len(), item.fields.len());
    for (index, field) in fields.iter().enumerate() {
        let metadata_preserved = field.extra == metadata(index);
        assert!(
            metadata_preserved,
            "unexpected metadata at field index {index}"
        );
    }
    let before = original.login.unwrap().uris.unwrap();
    let after = wire.login.unwrap().uris.unwrap();
    assert_eq!(after.len(), before.len());
    for (saved, source) in after.iter().zip(before) {
        assert!(saved.extra == source.extra && saved.uri_checksum == source.uri_checksum);
    }
}

#[tokio::test]
async fn edited_item_rejects_invalid_sources_and_stale_writes_before_any_request() {
    let server = MockServer::start().await;
    let (engine, original) = editor_fixture(&server).await;
    let mut item = engine.get_item(&original.id).unwrap();
    item.fields.truncate(2);
    item.login.as_mut().unwrap().uris.truncate(2);
    let valid = [Some(0), Some(1)];
    let invalid: &[&[Option<u32>]] = &[
        &[None],
        &[None, None, None],
        &[Some(1), Some(1)],
        &[None, Some(6)],
    ];
    for bad in invalid {
        let fields = engine.update_edited_item(&item, bad, &valid, None).await;
        assert!(matches!(fields, Err(CoreError::InvalidInput(_))));
        let uris = engine.update_edited_item(&item, &valid, bad, None).await;
        assert!(matches!(uris, Err(CoreError::InvalidInput(_))));
    }
    let stale = engine.session_epoch().unwrap();
    relock(&engine);
    let locked = engine
        .update_edited_item(&item, &valid, &valid, Some(stale))
        .await;
    assert!(matches!(locked, Err(CoreError::VaultLocked)));
    item.revision_date = Some("stale".to_owned());
    let conflict = engine.update_edited_item(&item, &valid, &valid, None).await;
    assert!(matches!(conflict, Err(CoreError::Conflict(_))));
    assert_eq!(request_count(&server).await, 0);
    let cached = engine.storage().get_cipher(&original.id).unwrap();
    let unchanged = cached.as_ref() == Some(&original);
    assert!(unchanged);
}

#[tokio::test]
async fn legacy_uri_has_one_source_only_when_the_uri_array_is_absent() {
    let server = MockServer::start().await;
    let (engine, mut original) = editor_fixture(&server).await;
    original.fields = None;
    let login = original.login.as_mut().unwrap();
    login.uri = login.uris.take().unwrap().remove(0).uri;
    login.uris = Some(Vec::new());
    engine.storage().upsert_cipher(&original).unwrap();
    let mut item = engine.get_item(&original.id).unwrap();
    let uris = &mut item.login.as_mut().unwrap().uris;
    assert_eq!(uris.len(), 0);
    uris.push(VaultLoginUri {
        uri: None,
        match_type: None,
    });
    let invalid = engine
        .update_edited_item(&item, &[], &[Some(0)], None)
        .await;
    assert!(matches!(invalid, Err(CoreError::InvalidInput(_))));

    original.login.as_mut().unwrap().uris = None;
    engine.storage().upsert_cipher(&original).unwrap();
    let mut item = engine.get_item(&original.id).unwrap();
    let uris = &mut item.login.as_mut().unwrap().uris;
    assert_eq!(uris.len(), 1);
    uris.insert(0, uris[0].clone());
    let invalid = engine
        .update_edited_item(&item, &[], &[None, Some(1)], None)
        .await;
    assert!(matches!(invalid, Err(CoreError::InvalidInput(_))));
    assert_eq!(request_count(&server).await, 0);
    echo_update(&server, &original.id).await;
    let saved = engine
        .update_edited_item(&item, &[], &[None, Some(0)], None)
        .await
        .unwrap();
    let uris_preserved = saved.login.unwrap().uris == item.login.unwrap().uris;
    assert!(uris_preserved);
    let wire = engine.storage().get_cipher(&original.id).unwrap().unwrap();
    let login = wire.login.unwrap();
    assert!(login.uri.is_some());
    assert!(
        login
            .uris
            .unwrap()
            .iter()
            .all(|row| row.extra.is_empty() && row.uri_checksum.is_none())
    );
}
