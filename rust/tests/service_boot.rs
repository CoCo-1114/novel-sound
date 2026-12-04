//! Standalone plugin storage and boot boundary.
#![cfg(feature = "service")]

mod common;

use common::TempDir;
use fqapi_core::service::{serve, PluginStore};

const STORAGE_KEY: &str = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";

#[tokio::test]
async fn service_uses_a_separate_store_and_refuses_non_loopback_listener() {
    let dir = TempDir::new("service-plugin-boot");
    let plugins = dir.join("plugins");
    let key = dir.write("storage.key", STORAGE_KEY);
    let store = PluginStore::open(&plugins, &key).expect("open plugin directory");
    assert_eq!(store.list().unwrap(), serde_json::json!([]));
    assert!(PluginStore::open(&plugins, &key).is_err());

    let listener = tokio::net::TcpListener::bind("0.0.0.0:0").await.unwrap();
    assert!(serve(listener, store)
        .await
        .unwrap_err()
        .contains("loopback"));
    assert!(PluginStore::open(&plugins, &key).is_ok());
}

#[test]
fn invalid_keys_and_archives_cannot_activate_a_plugin() {
    let dir = TempDir::new("service-plugin-invalid");
    let plugins = dir.join("plugins");
    let key = dir.write("storage.key", "invalid key");
    assert!(PluginStore::open(&plugins, &key).is_err());

    let key = dir.write("storage.key", STORAGE_KEY);
    let store = PluginStore::open(&plugins, &key).unwrap();
    let invalid = dir.write("invalid.zip", "invalid zip");
    assert!(store.inspect(&invalid).is_err());
    assert!(store.install(&invalid, None).is_err());
    assert!(store.remove("example").is_err());
    assert!(store.post("../example", "/v1/auth/clear", b"{}").is_err());
    assert_eq!(store.list().unwrap(), serde_json::json!([]));
}
