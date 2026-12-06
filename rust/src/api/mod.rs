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
        CORE.read().await.as_ref()
            .filter(|core| !core.server.ctx.src_dir.is_empty())
            .map(|core| std::path::PathBuf::from(&core.server.ctx.src_dir))
    } else {
        None
    };
    tokio::task::spawn_blocking(move || {
        crate::novel_wasm::operate_with_asset_cache(
            &root, &action, &arguments, &archive, asset_cache.as_deref(),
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

