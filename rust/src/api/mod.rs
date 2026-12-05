//! flutter_rust_bridge surface - the public entry point of the Rust core.
//!
//! Architecture decision and consequences:
//! .agents/notes/implemented/architecture/2026-09-23-rust-native-core-migration.md
//! Behaviour contract: docs/migration/rust-migration-contracts.md
//!
//! Flutter calls [request] for every backend call; the loopback HTTP adapter
//! (`server.rs`) serves the same routes plus `/src/*` resources to external
//! HTTP clients. Requests carry an id so they can be cancelled: cancelling
//! drops the in-flight dispatch future, which tears down the awaiting reqwest
//! call, any retry backoff and any not-yet-submitted write. A write that the
//! filesystem has already accepted is not rolled back - Tokio file I/O is not
//! cancellable once submitted - so cancellation is a "stop the work", not a
//! transaction.

use std::collections::HashMap;
use std::future::Future;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use once_cell::sync::Lazy;
use tokio::sync::RwLock;
use tokio_util::sync::CancellationToken;

use crate::config::Config;
use crate::dispatch::Response;
use crate::endpoints::{Ctx, Server};

#[derive(Debug, Clone)]
pub struct BridgeResponse {
    pub status: u16,
    pub content_type: String,
    pub body: Vec<u8>,
}

struct Core {
    generation: u64,
    server: Arc<Server>,
    port: u16,
    token: String,
    task: Option<tokio::task::JoinHandle<()>>,
}

static CORE: Lazy<RwLock<Option<Arc<Core>>>> = Lazy::new(|| RwLock::new(None));
/// Serializes the whole initialization and shutdown state machine. Concurrent
/// `init` callers therefore share one startup and all observe `"running"`
/// instead of racing for the listening port.
static INIT_LOCK: Lazy<tokio::sync::Mutex<()>> = Lazy::new(|| tokio::sync::Mutex::new(()));
static GENERATION: AtomicU64 = AtomicU64::new(0);
/// In-flight calls keyed by request id. Each entry remembers the core
/// generation it belongs to, so cleanup after a restart can only remove its own
/// entry and never a newer core's registration.
static INFLIGHT: Lazy<Mutex<HashMap<String, (u64, CancellationToken)>>> =
    Lazy::new(|| Mutex::new(HashMap::new()));
/// Ids cancelled before their `request` registered. Bounded so a caller that
/// cancels junk ids cannot grow memory without limit.
static PRE_CANCELLED: Lazy<Mutex<Vec<String>>> = Lazy::new(|| Mutex::new(Vec::new()));
const PRE_CANCELLED_LIMIT: usize = 256;

/// Supplies the secure-storage key used to encrypt private plugin state.
pub fn set_device_pool_key(key: Vec<u8>) -> Result<(), String> {
    crate::pool_crypto::provision_pool_key(key)
}

pub fn version() -> String {
    format!("fqapi_core {}", env!("CARGO_PKG_VERSION"))
}

/// Resolves the runtime root for configuration and cached resources.
fn resolve_runtime_dir(config_path: &str, explicit: &str) -> PathBuf {
    if !explicit.is_empty() {
        return std::fs::canonicalize(explicit).unwrap_or_else(|_| PathBuf::from(explicit));
    }
    let abs = std::fs::canonicalize(config_path).unwrap_or_else(|_| PathBuf::from(config_path));
    let parent = abs.parent().map(|p| p.to_path_buf()).unwrap_or_default();
    if parent
        .file_name()
        .map(|n| n.eq_ignore_ascii_case("config"))
        .unwrap_or(false)
    {
        return parent.parent().map(|p| p.to_path_buf()).unwrap_or(parent);
    }
    parent
}

/// Idempotent initialization. A second call while running returns `"running"`.
///
/// The fixture arguments remain in the bridge signature for existing callers.
pub async fn init(
    config_path: String,
    pool_path: String,
    filter_path: String,
    runtime_dir: String,
    port: u16,
    lan_share: bool,
    mock_upstream_origin: String,
) -> Result<String, String> {
    // The shipping core has no console, and an Android app cannot read its own
    // logcat (READ_LOGS is a system permission), so logs go to a rotating file
    // beside the runtime files *and* to logcat. Desktop/test builds never
    // install a logger, where the `log` macros compile to no-ops.
    #[cfg(target_os = "android")]
    {
        crate::core_log::install(&resolve_runtime_dir(&config_path, &runtime_dir));
        log::info!("core init: port={port} lan_share={lan_share} config={config_path}");
    }
    let _ = (pool_path, filter_path);
    if !mock_upstream_origin.trim().is_empty() {
        return Err("当前应用构建不支持模拟上游".into());
    }
    let mode = if lan_share {
        crate::server::ListenMode::Lan
    } else {
        crate::server::ListenMode::Loopback
    };
    init_core(config_path, runtime_dir, port, mode).await
}

async fn init_core(
    config_path: String,
    runtime_dir: String,
    port: u16,
    mode: crate::server::ListenMode,
) -> Result<String, String> {
    let _guard = INIT_LOCK.lock().await;
    {
        let guard = CORE.read().await;
        if guard.is_some() {
            return Ok("running".to_string());
        }
    }

    let cfg = Config::load(&config_path)?;
    crate::network::apply(&cfg.network_proxy)?;
    let root = resolve_runtime_dir(&config_path, &runtime_dir);
    let src_dir = root.join("src");
    let _ = std::fs::create_dir_all(&src_dir);
    // P1-7 one-time sweep: remove plaintext video cache files left by the
    // old in-place decrypt (see endpoints::video). Best-effort and quick —
    // it must never block or fail startup.
    crate::endpoints::video::migrate_plaintext_video_cache(&src_dir);

    let novel_root = root.parent().unwrap_or(&root).join("novel-wasm");
    let ctx = Ctx {
        src_dir: src_dir.to_string_lossy().into_owned(),
    };
    let server = Arc::new(Server::new(ctx, novel_root));

    // `port == 0` binds an ephemeral loopback port (host tests and any caller
    // that does not care which port is used); the Flutter transport passes the
    // port declared in `config.json` (the single source of truth) explicitly.
    // The loopback adapter is always part of the core because resource URLs
    // (`/src/...`) depend on it.
    let (actual_port, token, task) = match crate::server::serve(server.clone(), port, mode).await {
        Ok(handle) => (handle.port, handle.token, Some(handle.task)),
        Err(e) => return Err(e),
    };

    // The generation is read after the resource is fully built, so a stale
    // shutdown (which takes the same lock and bumps the counter) can never
    // retire this core.
    let generation = GENERATION.fetch_add(1, Ordering::SeqCst) + 1;
    let mut guard = CORE.write().await;
    *guard = Some(Arc::new(Core {
        generation,
        server,
        port: actual_port,
        token,
        task,
    }));
    Ok("running".to_string())
}

/// Stops the loopback adapter and drops the core.
///
/// Waits for an in-flight initialization first, so a shutdown issued during
/// `init` tears down the core that `init` just created rather than leaving it
/// running. Safe to call repeatedly.
pub async fn shutdown() -> Result<(), String> {
    let _guard = INIT_LOCK.lock().await;
    GENERATION.fetch_add(1, Ordering::SeqCst);
    let core = { CORE.write().await.take() };
    if let Some(core) = core {
        core.server.lifetime.cancel();
        if let Some(task) = &core.task {
            task.abort();
        }
    }
    // Cancel every in-flight call so a late result cannot be published.
    let tokens: Vec<CancellationToken> = match INFLIGHT.lock() {
        Ok(mut m) => m.drain().map(|(_, (_, t))| t).collect(),
        Err(_) => Vec::new(),
    };
    for token in tokens {
        token.cancel();
    }
    Ok(())
}

/// Runs ZIP management and source calls on the native application host.
pub async fn novel_zip_operate(
    support_dir: String,
    action: String,
    arguments: String,
    archive: Vec<u8>,
) -> Result<Vec<u8>, String> {
    let root = std::path::PathBuf::from(support_dir).join("novel-wasm");
    let asset_cache = if action == "request" {
        CORE.read()
            .await
            .as_ref()
            .filter(|core| !core.server.ctx.src_dir.is_empty())
            .map(|core| std::path::PathBuf::from(&core.server.ctx.src_dir))
    } else {
        None
    };
    tokio::task::spawn_blocking(move || {
        crate::novel_wasm::operate_with_asset_cache(
            &root,
            &action,
            &arguments,
            &archive,
            asset_cache.as_deref(),
        )
    })
    .await
    .map_err(|_| "书源运行环境不可用".to_string())?
}

/// Returns `"running"` when the core is live and `"starting"` otherwise.
pub async fn status() -> String {
    let guard = CORE.read().await;
    match guard.as_ref() {
        Some(_) => "running".to_string(),
        None => "starting".to_string(),
    }
}

/// Base URL of the loopback adapter, for resource URLs (`absoluteUrl`).
pub async fn base_url() -> String {
    let guard = CORE.read().await;
    match guard.as_ref() {
        Some(core) if core.port != 0 => format!("http://127.0.0.1:{}", core.port),
        _ => String::new(),
    }
}
/// Per-launch capability of the loopback adapter.
///
/// Every request the adapter accepts must carry it: as a `/_session/<cap>`
/// path prefix, an `Authorization: Bearer` header, or the session cookie the
/// entry URL sets. `base_url()` deliberately stays capability-free - the same
/// value is the FFI path root, and FFI calls never cross the socket. URLs
/// handed to HTTP clients instead (`/src/...`) must carry the prefix.
pub async fn session_capability() -> String {
    let guard = CORE.read().await;
    match guard.as_ref() {
        Some(core) => core.token.clone(),
        None => String::new(),
    }
}

/// Generation of the live core (0 when stopped). Used by the host tests to
/// prove that a stale shutdown or request cleanup cannot affect a newer core;
/// it is test-only so it never reaches the bridge or the release build.
#[cfg(test)]
pub(crate) async fn core_generation() -> u64 {
    let guard = CORE.read().await;
    match guard.as_ref() {
        Some(core) => core.generation,
        None => 0,
    }
}

/// The single entry point for every backend call from Flutter.
///
/// `timeout_ms <= 0` means "no deadline". Cancellation and timeout cover both
/// dispatch and response materialization (including asynchronous file reads).
pub async fn request(
    request_id: String,
    method: String,
    path: String,
    query: String,
    body: Vec<u8>,
    timeout_ms: i64,
) -> Result<BridgeResponse, String> {
    let (server, generation) = {
        let guard = CORE.read().await;
        match guard.as_ref() {
            Some(core) => (core.server.clone(), core.generation),
            None => return Err("backend not initialized".to_string()),
        }
    };

    // A cancel that arrived before this call registered is honoured here.
    if !request_id.is_empty() && take_pre_cancelled(&request_id) {
        return Ok(cancelled_response());
    }

    let token = server.lifetime.child_token();
    if !request_id.is_empty() {
        if let Ok(mut m) = INFLIGHT.lock() {
            m.insert(request_id.clone(), (generation, token.clone()));
        }
        // Re-check: a cancel racing the insert must not be lost.
        if take_pre_cancelled(&request_id) {
            token.cancel();
        }
    }
    // Dart side is released by Drop, so an unwinding panic cannot strand it.
    let _inflight = InflightRegistration::new(&request_id, generation);

    let req = crate::dispatch::Request {
        method: if method.is_empty() {
            "GET".to_string()
        } else {
            method
        },
        path,
        query,
        body,
        headers: Vec::new(),
    };

    let deadline = if timeout_ms > 0 {
        Some(Duration::from_millis(timeout_ms as u64))
    } else {
        None
    };
    let outcome = race_dispatch(&token, deadline, async {
        let response = crate::dispatch::dispatch_in_process(&server, &req).await;
        let status = response.status;
        let content_type = response.content_type.clone();
        let body = response.into_bytes().await?;
        Ok::<BridgeResponse, String>(BridgeResponse {
            status,
            content_type,
            body,
        })
    })
    .await;

    if !request_id.is_empty() {
        release_inflight(&request_id, generation);
    }

    match outcome {
        RaceOutcome::Cancelled => Ok(cancelled_response()),
        RaceOutcome::TimedOut => Ok(timeout_response()),
        RaceOutcome::Done(response) => response,
    }
}

/// Cancels an in-flight `request`. Returns true when a call was registered.
///
/// An unknown id is remembered as pre-cancelled so a cancel that beats the
/// request's own registration still takes effect.
pub fn cancel(request_id: String) -> bool {
    if request_id.is_empty() {
        return false;
    }
    // Cancelling is generation-agnostic: a caller that holds an id wants that
    // call stopped regardless of which core owns it now.
    let existing = match INFLIGHT.lock() {
        Ok(mut m) => m.remove(&request_id),
        Err(_) => None,
    };
    match existing {
        Some((_, token)) => {
            token.cancel();
            true
        }
        None => {
            if let Ok(mut pre) = PRE_CANCELLED.lock() {
                if !pre.contains(&request_id) {
                    if pre.len() >= PRE_CANCELLED_LIMIT {
                        pre.remove(0);
                    }
                    pre.push(request_id);
                }
            }
            false
        }
    }
}

/// Removes the in-flight entry only when it still belongs to `generation`.
///
/// After a shutdown/re-init cycle an old request's cleanup must not touch the
/// registration made by the new core.
/// Removes its `INFLIGHT` entry when dropped, however the call leaves.
///
/// Releasing was an explicit call after the dispatch returned, so a panic
/// inside a handler (which flutter_rust_bridge catches and turns into an error)
/// left the registration behind forever - and `cancel()` would then report a
/// dead entry as live.
struct InflightRegistration {
    request_id: String,
    generation: u64,
}

impl InflightRegistration {
    fn new(request_id: &str, generation: u64) -> Self {
        Self {
            request_id: request_id.to_string(),
            generation,
        }
    }
}

impl Drop for InflightRegistration {
    fn drop(&mut self) {
        if !self.request_id.is_empty() {
            release_inflight(&self.request_id, self.generation);
        }
    }
}

fn release_inflight(request_id: &str, generation: u64) {
    if let Ok(mut m) = INFLIGHT.lock() {
        let mine = m
            .get(request_id)
            .map(|(owner, _)| *owner == generation)
            .unwrap_or(false);
        if mine {
            m.remove(request_id);
        }
    }
}

fn take_pre_cancelled(request_id: &str) -> bool {
    match PRE_CANCELLED.lock() {
        Ok(mut pre) => match pre.iter().position(|id| id == request_id) {
            Some(idx) => {
                pre.remove(idx);
                true
            }
            None => false,
        },
        Err(_) => false,
    }
}

fn cancelled_response() -> BridgeResponse {
    BridgeResponse {
        status: 499,
        content_type: "application/json; charset=utf-8".to_string(),
        body: br#"{"success":false,"error":"cancelled"}"#.to_vec(),
    }
}

fn timeout_response() -> BridgeResponse {
    BridgeResponse {
        status: 504,
        content_type: "application/json; charset=utf-8".to_string(),
        body: br#"{"success":false,"error":"timeout"}"#.to_vec(),
    }
}

/// Result of racing one dispatch against its cancellation token and deadline.
#[derive(Debug)]
pub(crate) enum RaceOutcome<T = Response> {
    Done(T),
    Cancelled,
    TimedOut,
}

/// Races a dispatch future against cancellation and the total deadline.
///
/// Dropping the work future is what makes cancellation real: the awaiting
/// reqwest request, the retry backoff and any not-yet-submitted write are all
/// abandoned with it.
pub(crate) async fn race_dispatch<F>(
    token: &CancellationToken,
    deadline: Option<Duration>,
    work: F,
) -> RaceOutcome<F::Output>
where
    F: Future,
{
    tokio::pin!(work);
    let outcome = match deadline {
        Some(limit) => tokio::select! {
            biased;
            _ = token.cancelled() => RaceOutcome::Cancelled,
            r = crate::request_budget::within(limit, &mut work) => match r {
                Ok(resp) => RaceOutcome::Done(resp),
                Err(_) => RaceOutcome::TimedOut,
            },
        },
        None => tokio::select! {
            biased;
            _ = token.cancelled() => RaceOutcome::Cancelled,
            resp = &mut work => RaceOutcome::Done(resp),
        },
    };
    // A synchronous result may finish after shutdown without yielding again.
    if token.is_cancelled() {
        RaceOutcome::Cancelled
    } else {
        outcome
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::server::ListenMode;
    use std::sync::atomic::AtomicBool;

    fn dummy_response() -> Response {
        Response::text(200, "text/plain", b"ok".to_vec())
    }

    #[tokio::test]
    async fn race_reports_cancellation_for_a_pending_dispatch() {
        let token = CancellationToken::new();
        let handle = token.clone();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(10)).await;
            handle.cancel();
        });
        let outcome = race_dispatch(&token, None, async {
            tokio::time::sleep(Duration::from_secs(30)).await;
            dummy_response()
        })
        .await;
        assert!(matches!(outcome, RaceOutcome::Cancelled));
    }

    #[tokio::test]
    async fn race_reports_timeout_for_a_slow_dispatch() {
        let token = CancellationToken::new();
        let outcome = race_dispatch(&token, Some(Duration::from_millis(10)), async {
            tokio::time::sleep(Duration::from_secs(30)).await;
            dummy_response()
        })
        .await;
        assert!(matches!(outcome, RaceOutcome::TimedOut));
    }

    #[tokio::test]
    async fn race_returns_the_response_when_nothing_intervenes() {
        let token = CancellationToken::new();
        let outcome = race_dispatch(&token, Some(Duration::from_secs(5)), async {
            dummy_response()
        })
        .await;
        match outcome {
            RaceOutcome::Done(resp) => assert_eq!(resp.status, 200),
            other => panic!("unexpected outcome: {other:?}"),
        }
    }

    #[tokio::test]
    async fn race_covers_response_materialization_after_dispatch_finishes() {
        let token = CancellationToken::new();
        let handle = token.clone();
        let dispatch_finished = Arc::new(AtomicBool::new(false));
        let finished = Arc::clone(&dispatch_finished);
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(10)).await;
            handle.cancel();
        });
        let outcome = race_dispatch(&token, None, async move {
            let response = dummy_response();
            finished.store(true, Ordering::SeqCst);
            // Represents Response::into_bytes() waiting on an asynchronous file read.
            tokio::time::sleep(Duration::from_secs(30)).await;
            Ok::<Response, String>(response)
        })
        .await;
        assert!(dispatch_finished.load(Ordering::SeqCst));
        assert!(matches!(outcome, RaceOutcome::Cancelled));
    }

    #[tokio::test]
    async fn cancel_of_an_unregistered_id_is_remembered_and_consumed_once() {
        let _guard = CORE_TEST_LOCK.lock().await;
        let id = "pre-cancel-test-id".to_string();
        assert!(!cancel(id.clone()), "nothing was registered yet");
        assert!(take_pre_cancelled(&id));
        assert!(!take_pre_cancelled(&id), "consumed exactly once");
    }

    #[tokio::test]
    async fn cancel_of_a_registered_id_cancels_its_token() {
        let _guard = CORE_TEST_LOCK.lock().await;
        let token = CancellationToken::new();
        let id = "registered-cancel-test-id".to_string();
        INFLIGHT
            .lock()
            .unwrap()
            .insert(id.clone(), (1, token.clone()));
        assert!(cancel(id.clone()));
        assert!(token.is_cancelled());
    }

    #[tokio::test]
    async fn release_inflight_only_removes_its_own_generation() {
        // INFLIGHT is process-wide, so this must not run next to a test that
        // calls shutdown() (which drains it).
        let _guard = CORE_TEST_LOCK.lock().await;
        let token = CancellationToken::new();
        let id = "generation-owned-id".to_string();
        INFLIGHT.lock().unwrap().insert(id.clone(), (7, token));
        release_inflight(&id, 8);
        assert!(
            INFLIGHT.lock().unwrap().contains_key(&id),
            "cleanup from a newer generation must not remove another core's entry"
        );
        release_inflight(&id, 7);
        assert!(!INFLIGHT.lock().unwrap().contains_key(&id));
    }

    #[tokio::test]
    async fn shutdown_cancels_inflight_work_from_the_retired_core() {
        let _guard = CORE_TEST_LOCK.lock().await;
        shutdown().await.unwrap();
        let dir = runtime_dir("inflight-restart");
        let (cfg, runtime, port) = init_args(&dir);
        init_core(cfg.clone(), runtime.clone(), port, ListenMode::Loopback)
            .await
            .unwrap();

        let token = CancellationToken::new();
        let generation = core_generation().await;
        let request_id = "old-core-request";
        INFLIGHT
            .lock()
            .unwrap()
            .insert(request_id.into(), (generation, token.clone()));
        let pending = tokio::spawn(async move {
            let _registration = InflightRegistration::new(request_id, generation);
            race_dispatch(&token, None, std::future::pending::<Response>()).await
        });

        shutdown().await.unwrap();
        init_core(cfg, runtime, port, ListenMode::Loopback)
            .await
            .unwrap();
        assert!(core_generation().await > generation);
        let outcome = tokio::time::timeout(Duration::from_secs(2), pending)
            .await
            .expect("retired core cancelled its work")
            .unwrap();
        assert!(matches!(outcome, RaceOutcome::Cancelled));
        assert!(health_ok(&base_url().await, &session_capability().await).await);

        shutdown().await.unwrap();
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn request_without_a_core_fails_closed() {
        // This asserts on the absence of a core, which is process wide state
        // that the init-based tests in this module set and tear down. Without
        // the same guard they use, one of those can be mid-run in parallel and
        // the request succeeds instead of failing closed.
        let _guard = CORE_TEST_LOCK.lock().await;
        let _ = shutdown().await;
        let err = request(
            "no-core".to_string(),
            "GET".to_string(),
            "/health".to_string(),
            String::new(),
            Vec::new(),
            0,
        )
        .await
        .unwrap_err();
        assert_eq!(err, "backend not initialized");
    }

    // --- F3: initialization state machine ---------------------------------

    static CORE_TEST_LOCK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

    fn runtime_dir(tag: &str) -> PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let path = std::env::temp_dir().join(format!(
            "fqapi-core-init-{tag}-{}-{nanos}",
            std::process::id()
        ));
        std::fs::create_dir_all(path.join("config")).expect("config dir");
        std::fs::write(path.join("config/config.json"), r#"{"port":0}"#).expect("config json");
        path
    }

    fn init_args(dir: &std::path::Path) -> (String, String, u16) {
        (
            dir.join("config/config.json")
                .to_string_lossy()
                .into_owned(),
            dir.to_string_lossy().into_owned(),
            0,
        )
    }

    #[tokio::test]
    async fn app_novel_routes_require_an_installed_plugin() {
        use crate::dispatch::{dispatch, dispatch_in_process, Request};
        use sha2::{Digest, Sha256};
        let dir = runtime_dir("source-plugin-only");
        let plugin_root = dir.join("novel-wasm");
        let server = Arc::new(Server::new(
            Ctx {
                src_dir: String::new(),
            },
            plugin_root.clone(),
        ));
        let loopback = crate::server::serve(server.clone(), 0, ListenMode::Loopback)
            .await
            .unwrap();
        let _ = rustls::crypto::ring::default_provider().install_default();
        let client = reqwest::Client::builder().no_proxy().build().unwrap();
        let base = format!(
            "http://127.0.0.1:{}/_session/{}",
            loopback.port, loopback.token
        );

        let route = |path: &str, query: &str| Request {
            method: "GET".into(),
            path: path.into(),
            query: query.into(),
            ..Request::default()
        };
        let routes = [
            ("/api/v1/search/catalog", "q=sample"),
            ("/api/v1/search", "tab_type=2&query=sample"),
            ("/api/v1/search", "tab_type=11&query=sample"),
            ("/api/v1/recommend/homepage", "tab_type=25"),
            ("/api/v1/recommend/homepage", "tab_type=5"),
            ("/api/v1/recommend/series-feed", "cell_id=7"),
            ("/api/v1/series/42", ""),
            ("/api/v1/manga/42", "book_id=7"),
            ("/api/v1/videos/episode123", "mode=stream"),
            ("/api/v1/books/42/detail", ""),
            ("/api/v1/books/42/directory/novel", ""),
            ("/api/v1/chapters/7/novel", ""),
            ("/api/v1/audio/books/42", ""),
        ];
        for (path, query) in routes {
            assert_eq!(
                dispatch_in_process(&server, &route(path, query))
                    .await
                    .status,
                503,
                "{path}"
            );
            assert_eq!(
                client
                    .get(format!("{base}{path}?{query}"))
                    .send()
                    .await
                    .unwrap()
                    .status(),
                503,
                "{path}"
            );
        }
        for path in ["/api/v1/account/history", "/api/v1/account/library"] {
            let public = format!("http://127.0.0.1:{}{path}", loopback.port);
            let denied = client
                .post(public)
                .body(r#"{"use_current_session":true}"#)
                .send()
                .await
                .unwrap();
            assert_eq!(denied.status(), 401, "{path}");
            let scoped = client
                .post(format!("{base}{path}"))
                .body(r#"{"use_current_session":true}"#)
                .send()
                .await
                .unwrap();
            assert_eq!(scoped.status(), 503, "{path}");
            assert_eq!(scoped.headers()["cache-control"], "no-store");
        }

        std::fs::create_dir_all(&plugin_root).unwrap();
        let publisher = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
        let key = hex::encode(Sha256::digest(publisher.as_bytes()));
        std::fs::write(plugin_root.join("example.publisher"), publisher).unwrap();
        let zip = plugin_root.join(format!("example-{key}.zip"));
        std::fs::write(&zip, b"corrupt test package").unwrap();
        for (path, query) in routes {
            assert_eq!(
                dispatch(&server, &route(path, query)).await.status,
                503,
                "{path}"
            );
        }
        crate::novel_wasm::operate(&plugin_root, "uninstall", r#"{"sourceId":"example"}"#, &[])
            .unwrap();
        assert!(!zip.exists());
        for (path, query) in routes {
            assert_eq!(
                dispatch(&server, &route(path, query)).await.status,
                503,
                "{path}"
            );
        }
        loopback.task.abort();
        let _ = std::fs::remove_dir_all(dir);
    }

    async fn health_ok(base: &str, capability: &str) -> bool {
        let _ = rustls::crypto::ring::default_provider().install_default();
        let client = reqwest::Client::builder()
            .timeout(Duration::from_secs(3))
            .build()
            .expect("client");
        match client
            .get(format!("{base}/_session/{capability}/health"))
            .send()
            .await
        {
            Ok(resp) => resp.status().as_u16() == 200,
            Err(_) => false,
        }
    }

    /// The review's reproducer: 8 concurrent initializations used to leave 1
    /// winner and 7 "address already in use" failures.
    #[tokio::test]
    async fn concurrent_initialization_all_observe_running() {
        let _guard = CORE_TEST_LOCK.lock().await;
        let _ = shutdown().await;
        let dir = runtime_dir("concurrent");

        let mut handles = Vec::new();
        for _ in 0..8 {
            let (cfg, runtime, port) = init_args(&dir);
            handles.push(tokio::spawn(async move {
                init_core(cfg, runtime, port, ListenMode::Loopback).await
            }));
        }
        for handle in handles {
            let result = handle.await.expect("join").expect("init must succeed");
            assert_eq!(result, "running");
        }

        assert!(core_generation().await > 0);
        assert_eq!(status().await, "running");
        let base = base_url().await;
        let capability = session_capability().await;
        assert!(base.starts_with("http://127.0.0.1:"), "base url {base:?}");
        assert!(
            health_ok(&base, &capability).await,
            "the published core must serve /health"
        );

        shutdown().await.expect("shutdown");
        assert_eq!(core_generation().await, 0);
        assert_eq!(status().await, "starting");
        // The port is released *and* the capability is retired, so the stale
        // pair cannot answer even if another listener took the port.
        assert!(
            !health_ok(&base, &capability).await,
            "shutdown must release the port"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn restart_gets_a_new_generation_and_a_working_port() {
        let _guard = CORE_TEST_LOCK.lock().await;
        let _ = shutdown().await;
        let dir = runtime_dir("restart");

        let (cfg, runtime, port) = init_args(&dir);
        init_core(cfg, runtime, port, ListenMode::Loopback)
            .await
            .expect("first init");
        let first_generation = core_generation().await;
        let first_base = base_url().await;
        let first_capability = session_capability().await;

        shutdown().await.expect("shutdown");
        assert_eq!(core_generation().await, 0);

        let (cfg, runtime, port) = init_args(&dir);
        init_core(cfg, runtime, port, ListenMode::Loopback)
            .await
            .expect("second init");
        let second_generation = core_generation().await;
        assert!(
            second_generation > first_generation,
            "a restarted core must have a newer generation ({second_generation} vs {first_generation})"
        );
        assert!(health_ok(&base_url().await, &session_capability().await).await);

        // A stale cleanup for the previous core must not disturb the new one.
        assert!(!cancel("stale-request-from-previous-core".to_string()));
        assert_eq!(status().await, "running");
        assert!(health_ok(&base_url().await, &session_capability().await).await);

        // The previous launch's capability must be dead: the new core has its
        // own, so a stale URL cannot answer even if the port is reused.
        assert!(!health_ok(&first_base, &first_capability).await);
        shutdown().await.expect("shutdown");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn shutdown_and_init_serialise_without_leaking_a_listener() {
        let _guard = CORE_TEST_LOCK.lock().await;
        let _ = shutdown().await;
        let dir = runtime_dir("serialise");

        let (cfg, runtime, port) = init_args(&dir);
        init_core(cfg, runtime, port, ListenMode::Loopback)
            .await
            .expect("init");

        let shutdown_future = shutdown();
        let (cfg, runtime, port) = init_args(&dir);
        let init_future = init_core(cfg, runtime, port, ListenMode::Loopback);
        let (stopped, started) = tokio::join!(shutdown_future, init_future);
        stopped.expect("shutdown");
        started.expect("init");

        // Whichever order the lock granted, the result is a fully formed core
        // or a fully stopped one - never a half-bound listener.
        if core_generation().await > 0 {
            assert_eq!(status().await, "running");
            assert!(health_ok(&base_url().await, &session_capability().await).await);
        } else {
            assert_eq!(status().await, "starting");
            assert!(base_url().await.is_empty());
        }
        shutdown().await.expect("shutdown");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
