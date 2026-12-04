//! Temporary runtime directories and loopback host fixtures.

#![allow(dead_code)]

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

#[cfg(feature = "app")]
use std::sync::Arc;

#[cfg(feature = "app")]
use fqapi_core::endpoints::{Ctx, Server};

static COUNTER: AtomicU64 = AtomicU64::new(0);

/// A temporary directory removed on drop.
pub struct TempDir {
    path: PathBuf,
}

impl TempDir {
    pub fn new(tag: &str) -> Self {
        let n = COUNTER.fetch_add(1, Ordering::SeqCst);
        let path =
            std::env::temp_dir().join(format!("fqapi-core-test-{tag}-{}-{n}", std::process::id()));
        let _ = std::fs::remove_dir_all(&path);
        std::fs::create_dir_all(&path).expect("create temp dir");
        TempDir { path }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    pub fn join(&self, rel: &str) -> PathBuf {
        self.path.join(rel)
    }

    pub fn write(&self, rel: &str, contents: &str) -> PathBuf {
        let full = self.join(rel);
        if let Some(parent) = full.parent() {
            std::fs::create_dir_all(parent).expect("create parent");
        }
        std::fs::write(&full, contents).expect("write test file");
        full
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.path);
    }
}

#[cfg(feature = "app")]
pub fn build_server(dir: &TempDir, src: &[(&str, &str)]) -> Arc<Server> {
    let src_dir = dir.join("src");
    std::fs::create_dir_all(&src_dir).expect("src dir");
    for (rel, contents) in src {
        dir.write(&format!("src/{rel}"), contents);
    }
    Arc::new(Server::new(
        Ctx {
            src_dir: src_dir.to_string_lossy().into_owned(),
        },
        dir.join("novel-wasm"),
    ))
}

#[cfg(feature = "app")]
pub fn loopback_client() -> reqwest::Client {
    let _ = rustls::crypto::ring::default_provider().install_default();
    reqwest::Client::builder()
        .no_proxy()
        .build()
        .expect("loopback HTTP client")
}

/// A running loopback adapter plus the per-launch capability it was started
/// with. The token is random per launch and cannot be recovered from the port,
/// so every test that wants to exercise a device-bound write route has to keep
/// it: those routes answer 401 to anything that carries no capability.
#[cfg(feature = "app")]
pub struct Loopback {
    pub port: u16,
    pub token: String,
    pub task: tokio::task::JoinHandle<()>,
}

#[cfg(feature = "app")]
impl Loopback {
    /// The listener's own origin, for `Host`/`Origin` values.
    pub fn origin(&self) -> String {
        format!("http://127.0.0.1:{}", self.port)
    }

    /// Capability-carrying request target, the form hand-written requests use.
    pub fn scoped_path(&self, path: &str) -> String {
        format!("/_session/{}{}", self.token, path)
    }

    /// A URL carrying the real capability: what a real caller uses.
    pub fn url(&self, path: &str) -> String {
        format!("{}{}", self.origin(), self.scoped_path(path))
    }

    /// A URL carrying an arbitrary capability, for the gate's own tests.
    pub fn url_with(&self, capability: &str, path: &str) -> String {
        format!("{}/_session/{capability}{path}", self.origin())
    }

    /// A URL with no capability at all: what an external reader such as a
    /// Legado book source sends.
    pub fn bare_url(&self, path: &str) -> String {
        format!("{}{path}", self.origin())
    }
}

/// Starts the real loopback adapter on an ephemeral port.
#[cfg(feature = "app")]
pub async fn start_loopback(server: Arc<Server>) -> Loopback {
    start_listener(server, fqapi_core::server::ListenMode::Loopback).await
}

/// Starts the adapter with an explicit listen mode, for the LAN tests.
#[cfg(feature = "app")]
pub async fn start_listener(server: Arc<Server>, mode: fqapi_core::server::ListenMode) -> Loopback {
    let handle = fqapi_core::server::serve(server, 0, mode)
        .await
        .expect("loopback adapter");
    Loopback {
        port: handle.port,
        token: handle.token,
        task: handle.task,
    }
}
