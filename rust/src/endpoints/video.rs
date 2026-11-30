//! Local video caching and MP4 range serving.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock, Weak};
#[cfg(any(test, legacy_catalog_handlers))]
use std::time::Duration;

#[cfg(test)]
use base64::Engine;
use once_cell::sync::Lazy;
#[cfg(any(test, legacy_catalog_handlers))]
use tokio::io::AsyncWriteExt;

#[cfg(any(test, legacy_catalog_handlers))]
use crate::endpoints::base::UA_WINDOWS_BROWSER;
#[cfg(any(test, legacy_catalog_handlers))]
use crate::endpoints::video_resolver::unsigned_get;
#[cfg(any(test, legacy_catalog_handlers))]
use crate::endpoints::Ctx;

type CacheLocks = HashMap<PathBuf, Weak<tokio::sync::Mutex<()>>>;
static VIDEO_CACHE_LOCKS: Lazy<Mutex<CacheLocks>> = Lazy::new(|| Mutex::new(HashMap::new()));
#[cfg(any(test, legacy_catalog_handlers))]
static VIDEO_DOWNLOADS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(2);

fn cache_entry_lock(path: &Path) -> Arc<tokio::sync::Mutex<()>> {
    let key = std::path::absolute(path).unwrap_or_else(|_| path.to_path_buf());
    let mut locks = VIDEO_CACHE_LOCKS.lock().unwrap_or_else(|e| e.into_inner());
    locks.retain(|_, lock| lock.strong_count() > 0);
    if let Some(lock) = locks.get(&key).and_then(Weak::upgrade) {
        return lock;
    }
    let lock = Arc::new(tokio::sync::Mutex::new(()));
    locks.insert(key, Arc::downgrade(&lock));
    lock
}

// ---------------------------------------------------------------------------
// HTTP + on-disk cache
// ---------------------------------------------------------------------------

/// Hard per-file bound for a single downloaded / cached video. A short-drama
/// episode is far below this; the cap only stops a lying `Content-Length`
/// or an endless body from filling the disk or memory.
#[cfg(any(test, legacy_catalog_handlers))]
const MAX_VIDEO_DOWNLOAD_BYTES: u64 = 2 * 1024 * 1024 * 1024;

/// Total timeout for one video download, matching the 15 s the shared
/// upstream transport applies to the old whole-body download.
#[cfg(any(test, legacy_catalog_handlers))]
const VIDEO_DOWNLOAD_TIMEOUT: Duration = Duration::from_secs(15);

/// A plain reqwest client for streaming video downloads. The shared upstream
/// transport (`upstream/http.rs`) only exposes a whole-body API, so the
/// download path keeps its own client; it sends the same unsigned GET with
/// the same User-Agent as `unsigned_get` (no signing, no device headers).
/// Rotates with the core's outbound policy so downloads never reuse an old proxy pool.
#[cfg(any(test, legacy_catalog_handlers))]
fn streaming_client() -> Option<reqwest::Client> {
    static CLIENT: crate::network::ClientCache<reqwest::Client> =
        crate::network::ClientCache::new();
    CLIENT
        .get(|policy| {
            let _ = rustls::crypto::ring::default_provider().install_default();
            policy
                .configure(reqwest::Client::builder())
                .timeout(VIDEO_DOWNLOAD_TIMEOUT)
                .build()
                .map_err(|e| format!("build streaming client: {e}"))
        })
        .ok()
}

/// Streams a video body to `part_path` chunk by chunk, never holding the
/// whole file in memory. Enforces the per-file cap from `Content-Length`
/// when present and from the running byte count while streaming. Leaves a
/// partial file behind on error; the caller deletes it.
#[cfg(any(test, legacy_catalog_handlers))]
async fn stream_download_to_file(
    url: &str,
    user_agent: &str,
    part_path: &Path,
) -> Result<u64, String> {
    stream_download_to_file_with_cap(url, user_agent, part_path, MAX_VIDEO_DOWNLOAD_BYTES).await
}

#[cfg(any(test, legacy_catalog_handlers))]
pub(crate) async fn stream_download_to_file_with_cap(
    url: &str,
    user_agent: &str,
    part_path: &Path,
    cap_bytes: u64,
) -> Result<u64, String> {
    let client = streaming_client().ok_or_else(|| "streaming client unavailable".to_string())?;
    let mut resp = client
        .get(url)
        .timeout(crate::upstream::budget::cap_timeout(VIDEO_DOWNLOAD_TIMEOUT))
        .header(reqwest::header::USER_AGENT, user_agent)
        .send()
        .await
        .map_err(|e| format!("download video: {e}"))?;
    // The whole-body path rejects anything but 200; keep that contract.
    if resp.status() != reqwest::StatusCode::OK {
        return Err(format!("download video: HTTP {}", resp.status()));
    }
    if let Some(len) = resp.content_length() {
        if len > cap_bytes {
            return Err(format!(
                "download video: content-length {len} exceeds cap {cap_bytes}"
            ));
        }
    }
    let mut file = tokio::fs::File::create(part_path)
        .await
        .map_err(|e| e.to_string())?;
    let mut total: u64 = 0;
    loop {
        match resp.chunk().await {
            Ok(Some(bytes)) => {
                total = total
                    .checked_add(bytes.len() as u64)
                    .ok_or_else(|| "download video: size overflow".to_string())?;
                if total > cap_bytes {
                    return Err(format!(
                        "download video: streamed {total} bytes exceeds cap {cap_bytes}"
                    ));
                }
                file.write_all(&bytes).await.map_err(|e| e.to_string())?;
            }
            Ok(None) => break,
            Err(e) => return Err(format!("download video: {e}")),
        }
    }
    file.flush().await.map_err(|e| e.to_string())?;
    Ok(total)
}

/// Downloads the MP4, saves it to src/, and returns the served path.
#[cfg(any(test, legacy_catalog_handlers))]
pub(super) async fn download_and_save(
    ctx: &Ctx,
    video_id: &str,
    video_url: &str,
    content_key: &[u8],
) -> Result<String, String> {
    let src_dir = if ctx.src_dir.is_empty() {
        "src".to_string()
    } else {
        ctx.src_dir.clone()
    };
    tokio::fs::create_dir_all(&src_dir)
        .await
        .map_err(|e| e.to_string())?;

    let mut ext = ".mp4".to_string();
    if let Some(idx) = video_url.rfind('.') {
        if idx > 0 {
            let candidate = video_url[idx..].to_lowercase();
            if candidate.len() <= 5
                && (candidate == ".mp4" || candidate == ".m4s" || candidate == ".ts")
            {
                ext = candidate;
            }
        }
    }

    let filename = format!("{video_id}{ext}");
    let fp = Path::new(&src_dir).join(&filename);
    let guard = cache_entry_lock(&fp).lock_owned().await;

    if let Ok(info) = tokio::fs::metadata(&fp).await {
        if info.len() > 0 {
            // The cache keeps the downloaded bytes exactly as they arrived
            // (CENC-encrypted when the source is encrypted); the serve path
            // decrypts ranges on demand. All this path has to do is keep the
            // key sidecar in place — which also repairs a sidecar lost to a
            // crash between the download's rename and its sidecar write.
            // The moov/sidecar reads are blocking file I/O, so they run on
            // the blocking pool instead of an async worker.
            let cache_path = fp.clone();
            let cache_key = content_key.to_vec();
            tokio::task::spawn_blocking(move || {
                let _guard = guard;
                if !cache_key.is_empty()
                    && cache_cenc_state(&cache_path) == CacheCencState::Encrypted
                    && read_key_sidecar(&cache_path).as_deref() != Some(cache_key.as_slice())
                {
                    write_key_sidecar(&cache_path, &cache_key)?;
                }
                Ok::<(), String>(())
            })
            .await
            .map_err(|e| e.to_string())??;
            return Ok(format!("/src/{filename}"));
        }
    }

    // Cache hits do not queue behind unrelated downloads. Same-file callers
    // share the entry lock; different misses use a small global IO budget.
    let download_slot = VIDEO_DOWNLOADS.acquire().await.map_err(|e| e.to_string())?;
    let part_path = PathBuf::from(format!("{}.part", fp.display()));
    let _ = tokio::fs::remove_file(&part_path).await;

    if streaming_client().is_some() {
        // Streaming download: the body is written chunk by chunk and never
        // held whole in memory (P1-9). The entry lock keeps the cache file
        // and its key sidecar serialized for the same video.
        // The streaming client bypasses `UpstreamClient::do_request`, so
        // apply the mock-origin rewrite here; without it the download
        // would go to the real upstream instead of the mock server and
        // the codec-gate download tests would never see the request.
        let download_url = ctx.up.effective_url(video_url);
        if let Err(err) =
            stream_download_to_file(&download_url, UA_WINDOWS_BROWSER, &part_path).await
        {
            let _ = tokio::fs::remove_file(&part_path).await;
            return Err(err);
        }
    } else {
        // No TLS provider installed in this process (unit-test embedding
        // without the upstream transport): fall back to the shared
        // whole-body download instead of failing outright. The per-file
        // video cap still bounds the read.
        let data = unsigned_get(
            ctx,
            video_url,
            UA_WINDOWS_BROWSER,
            MAX_VIDEO_DOWNLOAD_BYTES as usize,
        )
        .await
        .ok_or_else(|| "download video: request failed".to_string())?;
        if data.len() as u64 > MAX_VIDEO_DOWNLOAD_BYTES {
            return Err(format!(
                "download video: {} bytes exceeds cap {MAX_VIDEO_DOWNLOAD_BYTES}",
                data.len()
            ));
        }
        tokio::fs::write(&part_path, &data)
            .await
            .map_err(|e| e.to_string())?;
    }

    // The bytes on disk stay exactly as downloaded — encrypted when the
    // source is CENC (P1-7). The key sidecar is what lets the serve path
    // decrypt ranges on demand, now and in later processes; if it cannot be
    // written the entry would be undecodable, so fail the download instead
    // of leaving a dead cache file behind.
    let key_path = fp.clone();
    let key = content_key.to_vec();
    tokio::task::spawn_blocking(move || {
        // Finalization owns both guards even if the request is cancelled.
        let _guard = guard;
        let _download_slot = download_slot;
        if let Err(err) = std::fs::rename(&part_path, &key_path) {
            let _ = std::fs::remove_file(&part_path);
            return Err(err.to_string());
        }
        if !key.is_empty() && cache_cenc_state(&key_path) == CacheCencState::Encrypted {
            if let Err(err) = write_key_sidecar(&key_path, &key) {
                let _ = std::fs::remove_file(&key_path);
                return Err(err);
            }
        }
        Ok(())
    })
    .await
    .map_err(|e| e.to_string())??;
    // Eviction walks the whole cache directory, so it must not run on the
    // request path; schedule it instead of awaiting it.
    schedule_prune_src_cache(&src_dir, fp);

    Ok(format!("/src/{filename}"))
}

const MAX_VIDEO_CACHE_BYTES: i64 = 512 * 1024 * 1024;

struct CacheEntry {
    path: PathBuf,
    size: u64,
    when: std::time::SystemTime,
}

/// Serializes background prune passes: at most one runs at a time, and a
/// request that arrives while one is running does not queue another.
static PRUNE_LOCK: Lazy<tokio::sync::Mutex<()>> = Lazy::new(|| tokio::sync::Mutex::new(()));

/// Requests a cache-eviction pass off the request path.
///
/// The pass walks the whole `src_dir` and stats every candidate, so it must
/// not run on an async worker or hold up the response; it is spawned and
/// never awaited. At most one pass runs at a time; a request that arrives
/// while a pass is in flight is skipped (the next download schedules again).
pub(crate) fn schedule_prune_src_cache(src_dir: &str, keep: PathBuf) {
    schedule_prune_src_cache_with_budget(src_dir, keep, MAX_VIDEO_CACHE_BYTES);
}

fn schedule_prune_src_cache_with_budget(src_dir: &str, keep: PathBuf, max_bytes: i64) {
    let src_dir = src_dir.to_string();
    tokio::spawn(async move {
        let Ok(_guard) = PRUNE_LOCK.try_lock() else {
            return;
        };
        let outcome = tokio::task::spawn_blocking(move || {
            prune_src_cache_with_budget(&src_dir, &keep, max_bytes)
        })
        .await;
        if let Err(err) = outcome {
            log::warn!("cache prune task failed: {err}");
        }
    });
}

/// Removes the oldest completed cached files once the cache exceeds the
/// limit. Videos and manga images share `src_dir`, so both count toward the
/// same budget: manga images are the content-addressed `img_<sha256>.<ext>`
/// files, and they are evictable like videos (re-downloadable on demand).
/// In-flight downloads (`.part` / `.tmp`) are never counted or deleted.
fn prune_src_cache_with_budget(src_dir: &str, keep: &Path, max_bytes: i64) {
    let Ok(entries) = std::fs::read_dir(src_dir) else {
        return;
    };
    let entries: Vec<(String, PathBuf)> = entries
        .flatten()
        .map(|entry| {
            (
                entry.file_name().to_string_lossy().into_owned(),
                entry.path(),
            )
        })
        .collect();
    let names: HashSet<&str> = entries.iter().map(|(name, _)| name.as_str()).collect();
    // Key sidecars (`<video>.key`, P1-7) belong to their video entry: one
    // whose video (or in-flight `.part`) is gone can never serve again.
    for (name, path) in &entries {
        if let Some(stem) = name.strip_suffix(".key") {
            if !names.contains(stem) && !names.contains(format!("{stem}.part").as_str()) {
                let video = Path::new(src_dir).join(stem);
                let Ok(_guard) = cache_entry_lock(&video).try_lock_owned() else {
                    continue;
                };
                // The directory snapshot may predate another download's commit.
                if !video.exists() && !Path::new(src_dir).join(format!("{stem}.part")).exists() {
                    let _ = std::fs::remove_file(path);
                }
            }
        }
    }
    let mut items: Vec<CacheEntry> = Vec::new();
    let mut total: i64 = 0;
    for entry in entries.iter().map(|(name, _)| name) {
        let name = entry.as_str();
        if name.ends_with(".part") || name.ends_with(".tmp") {
            continue;
        }
        let ext = Path::new(name)
            .extension()
            .map(|e| e.to_string_lossy().to_lowercase())
            .unwrap_or_default();
        let is_video = ext == "mp4" || ext == "m4s" || ext == "ts";
        // Manga images are written as `img_<sha256>.<jpg|png|gif|webp>`; the
        // `img_` prefix keeps unrelated files out of the eviction set.
        let is_manga_image = name.starts_with("img_")
            && (ext == "jpg" || ext == "png" || ext == "gif" || ext == "webp");
        if !is_video && !is_manga_image {
            continue;
        }
        let path = Path::new(src_dir).join(name);
        let Ok(meta) = std::fs::metadata(&path) else {
            continue;
        };
        if !meta.is_file() || meta.len() == 0 {
            continue;
        }
        let when = meta.modified().unwrap_or(std::time::UNIX_EPOCH);
        total += meta.len() as i64;
        items.push(CacheEntry {
            path,
            size: meta.len(),
            when,
        });
    }
    if total <= max_bytes {
        return;
    }
    items.sort_by_key(|a| a.when);
    for item in items {
        if total <= max_bytes {
            continue;
        }
        if item.path.as_path() == keep {
            continue;
        }
        let Ok(_guard) = cache_entry_lock(&item.path).try_lock_owned() else {
            continue;
        };
        if std::fs::remove_file(&item.path).is_ok() {
            // A video's key sidecar (P1-7) is part of the entry, not a
            // separate cache citizen.
            let _ = std::fs::remove_file(key_sidecar_path(&item.path));
            total -= item.size as i64;
        }
    }
}

// ---------------------------------------------------------------------------
// Encrypted on-disk video cache (P1-7)
//
// Downloaded bytes are stored exactly as they arrived — CENC-encrypted when
// the source is encrypted — and the decrypted view exists only in memory, one
// served range at a time. The per-video content key (derived from `spade_a`
// during source resolution, never persisted before) travels in a sidecar
// file next to the cache entry: `<name>.mp4.key`, hex encoded. The cache
// directory is app-private; the sidecar is what lets a later process serve a
// cached file without re-resolving the source, and `download_and_save`'s
// cache-hit path rewrites it if it ever goes missing.
// ---------------------------------------------------------------------------

/// Upper bound for the `moov` box read at serve/migration time, matching the
/// native player core's SP_MAX_MOOV_BYTES. A larger moov is treated as
/// undetectable rather than read without bound.
const MAX_MOOV_BYTES: u64 = 16 * 1024 * 1024;

fn key_sidecar_path(fp: &Path) -> PathBuf {
    PathBuf::from(format!("{}.key", fp.display()))
}

#[cfg(any(test, legacy_catalog_handlers))]
fn write_key_sidecar(fp: &Path, content_key: &[u8]) -> Result<(), String> {
    let sidecar = key_sidecar_path(fp);
    let tmp = PathBuf::from(format!("{}.tmp", sidecar.display()));
    std::fs::write(&tmp, hex::encode(content_key)).map_err(|e| e.to_string())?;
    std::fs::rename(&tmp, &sidecar).map_err(|e| e.to_string())
}

fn read_key_sidecar(fp: &Path) -> Option<Vec<u8>> {
    let raw = std::fs::read_to_string(key_sidecar_path(fp)).ok()?;
    let key = hex::decode(raw.trim()).ok()?;
    if key.len() == 16 || key.len() == 24 || key.len() == 32 {
        Some(key)
    } else {
        None
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum CacheCencState {
    /// The file's `moov` carries an encrypted sample entry (encv/enca).
    Encrypted,
    /// The file parses as MP4 and no track is encrypted: either an
    /// originally-clear download or a plaintext file left by the pre-P1-7
    /// in-place decrypt. The two are indistinguishable from the bytes.
    Clear,
    /// No readable `moov` (truncated, not MP4, moov over the cap): nothing
    /// can be concluded, so callers leave the file alone.
    Unknown,
}

/// Locates the top-level `moov` box by walking box headers only.
fn locate_moov(file: &mut std::fs::File, len: u64) -> Option<(u64, u64)> {
    use std::io::{Read, Seek, SeekFrom};
    let mut off = 0u64;
    while off + 8 <= len {
        file.seek(SeekFrom::Start(off)).ok()?;
        let mut hdr = [0u8; 16];
        file.read_exact(&mut hdr[..8]).ok()?;
        let size32 = u32::from_be_bytes(hdr[..4].try_into().ok()?);
        let (size, header) = if size32 == 1 {
            file.read_exact(&mut hdr[8..16]).ok()?;
            (u64::from_be_bytes(hdr[8..16].try_into().ok()?), 16u64)
        } else if size32 == 0 {
            (len - off, 8u64)
        } else {
            (size32 as u64, 8u64)
        };
        if size < header || off + size > len {
            return None;
        }
        if &hdr[4..8] == b"moov" {
            return Some((off, size));
        }
        off += size;
    }
    None
}

/// Reads exactly the `moov` box bytes and its file offset.
fn read_moov_bytes(path: &Path) -> Option<(u64, Vec<u8>)> {
    use std::io::{Read, Seek, SeekFrom};
    let mut file = std::fs::File::open(path).ok()?;
    let len = file.metadata().ok()?.len();
    let (off, size) = locate_moov(&mut file, len)?;
    if size > MAX_MOOV_BYTES {
        return None;
    }
    file.seek(SeekFrom::Start(off)).ok()?;
    let mut buf = vec![0u8; size as usize];
    file.read_exact(&mut buf).ok()?;
    Some((off, buf))
}

fn cache_cenc_state(path: &Path) -> CacheCencState {
    match read_moov_bytes(path) {
        Some((_, moov)) => {
            if mp4_needs_cenc_decrypt(&moov) {
                CacheCencState::Encrypted
            } else {
                CacheCencState::Clear
            }
        }
        None => CacheCencState::Unknown,
    }
}

/// Per-file CENC index cache: range requests from a player arrive in
/// bursts, and re-reading the moov for each one would be wasteful. Keyed by
/// path and invalidated by (length, mtime), which a re-download changes.
type CencIndexCache =
    std::sync::Mutex<HashMap<PathBuf, (u64, std::time::SystemTime, Arc<CencIndex>)>>;

static CENC_INDEX_CACHE: OnceLock<CencIndexCache> = OnceLock::new();

fn cenc_index_for_file(path: &Path) -> Result<Option<Arc<CencIndex>>, String> {
    let meta = std::fs::metadata(path).map_err(|e| e.to_string())?;
    let len = meta.len();
    let modified = meta.modified().unwrap_or(std::time::UNIX_EPOCH);
    let cache = CENC_INDEX_CACHE.get_or_init(|| std::sync::Mutex::new(HashMap::new()));
    if let Ok(guard) = cache.lock() {
        if let Some((cached_len, cached_mtime, index)) = guard.get(path) {
            if *cached_len == len && *cached_mtime == modified {
                return Ok(Some(index.clone()));
            }
        }
    }
    let Some((moov_off, moov)) = read_moov_bytes(path) else {
        return Ok(None);
    };
    let Some(index) = build_cenc_index(&moov, moov_off, len)? else {
        return Ok(None);
    };
    let index = Arc::new(index);
    if let Ok(mut guard) = cache.lock() {
        guard.insert(path.to_path_buf(), (len, modified, index.clone()));
    }
    Ok(Some(index))
}

/// Serves one `/src/*` request for a CENC-encrypted cache file, decrypting
/// only the requested range. Returns `None` for anything that is not an
/// encrypted MP4 with a sidecar key question to answer — the caller falls
/// back to the plain static file path (clear MP4s, manga images, ...).
pub(crate) async fn serve_src_file(
    src_dir: &str,
    rest: &str,
    req: &crate::dispatch::Request,
) -> Option<crate::dispatch::Response> {
    use crate::dispatch::{Response, ResponseBody};
    let root = Path::new(src_dir);
    let path = crate::static_files::resolve_confined(root, rest).await?;
    if path.extension().and_then(|e| e.to_str()) != Some("mp4") {
        return None;
    }
    if cache_cenc_state(&path) != CacheCencState::Encrypted {
        return None;
    }
    // The file is encrypted: serving the raw bytes would hand the player
    // undecodable data with a success status, so a missing key is an
    // explicit error instead. Re-resolving the source rewrites the sidecar
    // through the cache-hit path in `download_and_save`.
    let Some(key) = read_key_sidecar(&path) else {
        return Some(Response::json(
            503,
            &serde_json::json!({
                "success": false,
                "error": "cached video key missing; re-resolve the source",
            }),
        ));
    };
    let index = match cenc_index_for_file(&path) {
        Ok(Some(index)) => index,
        Ok(None) => return None,
        Err(err) => {
            return Some(Response::json(
                500,
                &serde_json::json!({ "success": false, "error": err }),
            ));
        }
    };
    let meta = std::fs::metadata(&path).ok()?;
    let total = meta.len();
    let content_type = crate::dispatch::mime_for(&path).to_string();
    let range = crate::static_files::parse_range(req.header("range"), total);
    let is_head = req.method.eq_ignore_ascii_case("HEAD");
    let (status, offset, length, extra) = match range {
        crate::static_files::ByteRange::Full => (200u16, 0u64, total, Vec::new()),
        crate::static_files::ByteRange::Partial { start, end } => (
            206u16,
            start,
            end - start + 1,
            vec![(
                "content-range".to_string(),
                format!("bytes {start}-{end}/{total}"),
            )],
        ),
        crate::static_files::ByteRange::Unsatisfiable => {
            return Some(Response {
                status: 416,
                content_type,
                headers: vec![
                    ("accept-ranges".to_string(), "bytes".to_string()),
                    ("content-range".to_string(), format!("bytes */{total}")),
                    ("content-length".to_string(), "0".to_string()),
                ],
                body: ResponseBody::Bytes(Vec::new()),
            });
        }
    };
    let mut headers = vec![
        ("accept-ranges".to_string(), "bytes".to_string()),
        ("content-length".to_string(), length.to_string()),
    ];
    headers.extend(extra);
    let body = if is_head {
        ResponseBody::Bytes(Vec::new())
    } else {
        ResponseBody::FileDecrypted {
            path,
            offset,
            length,
            total,
            index,
            key,
        }
    };
    Some(Response {
        status,
        content_type,
        headers,
        body,
    })
}

// ---------------------------------------------------------------------------
// One-time migration: plaintext video cache cleanup (P1-7 follow-up)
//
// Versions before the streaming-decrypt change decrypted cached videos in
// place, so an upgraded install can hold plaintext MP4s in the cache
// directory. The user-facing decision (2026-10-25) is to remove them
// automatically on the first launch of the new version. The sweep is scoped
// to the Rust cache directory (`<runtime>/src`) and to completed `.mp4` /
// `.m4s` entries whose moov proves them clear; the user's offline downloads
// live in a different directory (`offline-video`, managed by the Dart
// download store) and are never touched. Best-effort throughout: failures
// are logged and retried on the next launch via the pending list, and
// nothing here may fail core init.
// ---------------------------------------------------------------------------

const CACHE_FORMAT_MARKER: &str = ".cachefmt-v2";
const CACHE_FORMAT_PENDING: &str = ".cachefmt-v2-pending";

pub(crate) fn migrate_plaintext_video_cache(src_dir: &Path) {
    let marker = src_dir.join(CACHE_FORMAT_MARKER);
    let pending_path = src_dir.join(CACHE_FORMAT_PENDING);
    let first_run = !marker.exists();

    let mut targets: Vec<PathBuf> = Vec::new();
    if first_run {
        let entries = match std::fs::read_dir(src_dir) {
            Ok(entries) => entries,
            Err(err) => {
                log::warn!("p17 migration: cannot scan {}: {err}", src_dir.display());
                return;
            }
        };
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            if name.ends_with(".part") || name.ends_with(".tmp") {
                continue;
            }
            let ext = Path::new(&name)
                .extension()
                .map(|e| e.to_string_lossy().to_lowercase())
                .unwrap_or_default();
            // `.ts` entries never passed through the MP4 CENC decrypt, so
            // they are out of scope even though they are clear by nature.
            if ext != "mp4" && ext != "m4s" {
                continue;
            }
            if entry.metadata().map(|m| m.is_file()).unwrap_or(false) {
                targets.push(entry.path());
            }
        }
    } else if let Ok(list) = std::fs::read_to_string(&pending_path) {
        // Later launches only retry the names a previous run failed to
        // remove; each one is re-tested below, so a name since reused by an
        // encrypted cache entry is kept.
        targets = list
            .lines()
            .map(str::trim)
            .filter(|line| !line.is_empty())
            .map(|line| src_dir.join(line))
            .collect();
    } else {
        return;
    }

    let mut failed: Vec<String> = Vec::new();
    let mut removed = 0usize;
    for path in &targets {
        // Only a file that provably parses as a clear MP4 is removed. An
        // encrypted entry is the new cache format and stays; an unreadable
        // one cannot be told apart from user data and also stays (the
        // regular LRU prune ages it out).
        if cache_cenc_state(path) != CacheCencState::Clear {
            continue;
        }
        match std::fs::remove_file(path) {
            Ok(()) => {
                removed += 1;
                let _ = std::fs::remove_file(key_sidecar_path(path));
            }
            Err(err) => {
                log::warn!(
                    "p17 migration: cannot remove plaintext cache {}: {err}",
                    path.display()
                );
                if let Some(name) = path.file_name().and_then(|n| n.to_str()) {
                    failed.push(name.to_string());
                }
            }
        }
    }
    if removed > 0 {
        log::info!("p17 migration: removed {removed} plaintext video cache file(s)");
    }
    if first_run {
        let _ = std::fs::write(&marker, b"2\n");
    }
    if failed.is_empty() {
        let _ = std::fs::remove_file(&pending_path);
    } else {
        let _ = std::fs::write(&pending_path, failed.join("\n"));
    }
}

// ---------------------------------------------------------------------------
// MP4 CENC decryption
// ---------------------------------------------------------------------------

fn u16_be(data: &[u8], off: usize) -> u16 {
    if off + 2 > data.len() {
        return 0;
    }
    u16::from_be_bytes([data[off], data[off + 1]])
}

fn u32_be(data: &[u8], off: usize) -> u32 {
    if off + 4 > data.len() {
        return 0;
    }
    u32::from_be_bytes([data[off], data[off + 1], data[off + 2], data[off + 3]])
}

fn u64_be(data: &[u8], off: usize) -> u64 {
    if off + 8 > data.len() {
        return 0;
    }
    let mut b = [0u8; 8];
    b.copy_from_slice(&data[off..off + 8]);
    u64::from_be_bytes(b)
}

#[derive(Clone, Copy)]
struct Mp4Box {
    off: usize,
    size: usize,
    header: usize,
    typ: [u8; 4],
}

fn iter_boxes(data: &[u8], start: usize, end: usize) -> Vec<Mp4Box> {
    let end = end.min(data.len());
    let mut boxes = Vec::new();
    let mut off = start;
    while off + 8 <= end {
        let mut size = u32_be(data, off) as usize;
        let mut typ = [0u8; 4];
        typ.copy_from_slice(&data[off + 4..off + 8]);
        let mut header = 8usize;
        if size == 1 {
            if off + 16 > end {
                break;
            }
            let size64 = u64_be(data, off + 8);
            if size64 > isize::MAX as u64 {
                break;
            }
            size = size64 as usize;
            header = 16;
        } else if size == 0 {
            size = end - off;
        }
        if size < header || off + size > end {
            break;
        }
        boxes.push(Mp4Box {
            off,
            size,
            header,
            typ,
        });
        off += size;
    }
    boxes
}

fn box_children_start(typ: &[u8; 4], off: usize, header: usize) -> Option<usize> {
    match typ {
        b"moov" | b"trak" | b"mdia" | b"minf" | b"stbl" | b"dinf" | b"edts" | b"udta" => {
            Some(off + header)
        }
        b"stsd" => Some(off + header + 8),
        b"encv" | b"avc1" | b"hvc1" | b"hev1" => Some(off + header + 78),
        b"enca" | b"mp4a" => Some(off + header + 28),
        _ => None,
    }
}

fn collect_track_boxes(data: &[u8], start: usize, end: usize) -> HashMap<[u8; 4], Vec<Mp4Box>> {
    let mut found: HashMap<[u8; 4], Vec<Mp4Box>> = HashMap::new();
    walk_boxes(data, start, end, &mut found);
    found
}

fn walk_boxes(
    data: &[u8],
    child_start: usize,
    child_end: usize,
    found: &mut HashMap<[u8; 4], Vec<Mp4Box>>,
) {
    for b in iter_boxes(data, child_start, child_end) {
        found.entry(b.typ).or_default().push(b);
        if let Some(nested_start) = box_children_start(&b.typ, b.off, b.header) {
            if nested_start < b.off + b.size {
                walk_boxes(data, nested_start, b.off + b.size, found);
            }
        }
    }
}

fn mp4_track_boxes(data: &[u8]) -> Vec<HashMap<[u8; 4], Vec<Mp4Box>>> {
    let mut tracks = Vec::new();
    for b in iter_boxes(data, 0, data.len()) {
        if b.typ != *b"moov" {
            continue;
        }
        for child in iter_boxes(data, b.off + b.header, b.off + b.size) {
            if child.typ == *b"trak" {
                tracks.push(collect_track_boxes(
                    data,
                    child.off + child.header,
                    child.off + child.size,
                ));
            }
        }
    }
    tracks
}

fn mp4_needs_cenc_decrypt(data: &[u8]) -> bool {
    for boxes in mp4_track_boxes(data) {
        if boxes.get(b"encv").is_some_and(|v| !v.is_empty())
            || boxes.get(b"enca").is_some_and(|v| !v.is_empty())
        {
            return true;
        }
    }
    false
}

// ---------------------------------------------------------------------------
// CENC index: everything needed to turn a byte range of the encrypted file
// into the same range of the decrypted view, without touching the rest of
// the file. Built from the `moov` box alone (sample data is never read), so
// the serve path can decrypt on demand per Range request (P1-7) — the same
// shape the native player core uses for offline files (sp_mp4_index).
// ---------------------------------------------------------------------------

/// A length-preserving header rewrite (sample-entry type, `sinf` -> `free`),
/// expressed as replacement bytes at an absolute file offset.
#[derive(Debug, Clone)]
pub struct CencPatch {
    pub off: u64,
    pub bytes: Vec<u8>,
}

/// One encrypted byte run inside a sample. `base` is the number of encrypted
/// bytes preceding this run *within the same sample*: the CENC CTR keystream
/// is continuous across a sample's encrypted runs (clear subsample parts do
/// not consume keystream), so a run's keystream starts at `counter0` advanced
/// by `base` bytes.
#[derive(Debug, Clone)]
pub struct CencEncRange {
    pub off: u64,
    pub size: u64,
    pub counter0: [u8; 16],
    pub base: u64,
}

#[derive(Debug, Clone, Default)]
pub struct CencIndex {
    /// Sorted by `off`.
    pub patches: Vec<CencPatch>,
    /// Sorted by `off`; ranges never overlap in a well-formed file.
    pub ranges: Vec<CencEncRange>,
}

/// Builds the index from a byte slice holding either a whole MP4 or exactly
/// its `moov` box. `base_off` is the file offset the slice starts at (0 for a
/// whole file, the moov offset for a moov-only slice); sample-data offsets
/// come from `stco`/`co64` values and are absolute either way. Returns `None`
/// when no track carries an encrypted sample entry.
fn build_cenc_index(
    data: &[u8],
    base_off: u64,
    file_len: u64,
) -> Result<Option<CencIndex>, String> {
    let mut index = CencIndex::default();
    let mut any_encrypted_entry = false;
    for boxes in mp4_track_boxes(data) {
        if boxes.get(b"encv").is_some_and(|v| !v.is_empty())
            || boxes.get(b"enca").is_some_and(|v| !v.is_empty())
        {
            any_encrypted_entry = true;
        }
        collect_sample_entry_patches(data, &boxes, base_off, &mut index.patches);
        let senc_boxes = boxes.get(b"senc").cloned().unwrap_or_default();
        let stsz_boxes = boxes.get(b"stsz").cloned().unwrap_or_default();
        let stsc_boxes = boxes.get(b"stsc").cloned().unwrap_or_default();
        if senc_boxes.is_empty() || stsz_boxes.is_empty() || stsc_boxes.is_empty() {
            continue;
        }
        let chunk_box = if let Some(b) = boxes.get(b"stco").and_then(|v| v.first()) {
            *b
        } else if let Some(b) = boxes.get(b"co64").and_then(|v| v.first()) {
            *b
        } else {
            continue;
        };

        let sample_sizes = parse_stsz(data, stsz_boxes[0]);
        let chunk_offsets = parse_chunk_offsets(data, chunk_box);
        let stsc_entries = parse_stsc(data, stsc_boxes[0]);
        let samples = sample_offsets(&stsc_entries, &chunk_offsets, &sample_sizes);
        let mut iv_size = track_iv_size(data, &boxes);
        if iv_size == 0 {
            iv_size = 8;
        }
        let senc_entries = parse_senc(data, senc_boxes[0], iv_size);
        let n = samples.len().min(senc_entries.len());
        for i in 0..n {
            let sample = samples[i];
            let entry = &senc_entries[i];
            if sample.size == 0 {
                continue;
            }
            // The whole-file decrypt only touches the keystream when the
            // sample actually has encrypted bytes; keep that tolerance so a
            // corrupt IV size on a clear sample cannot fail the whole file.
            let needs_keystream =
                entry.subsamples.is_empty() || entry.subsamples.iter().any(|s| s.encrypted > 0);
            if needs_keystream && entry.iv.len() != 8 && entry.iv.len() != 16 {
                return Err(format!("unsupported CENC IV size: {}", entry.iv.len()));
            }
            let mut counter0 = [0u8; 16];
            counter0[..entry.iv.len().min(16)].copy_from_slice(&entry.iv[..entry.iv.len().min(16)]);
            let mut base: u64 = 0;
            if !entry.subsamples.is_empty() {
                let mut pos = sample.off;
                for sub in &entry.subsamples {
                    pos += sub.clear;
                    if sub.encrypted > 0 {
                        let (off, size) = (pos as u64, sub.encrypted as u64);
                        // Mirror the whole-file decrypt: a run reaching past
                        // the end of the file is skipped and consumes no
                        // keystream.
                        if off + size <= file_len {
                            index.ranges.push(CencEncRange {
                                off,
                                size,
                                counter0,
                                base,
                            });
                            base += size;
                        }
                    }
                    pos += sub.encrypted;
                }
            } else {
                let (off, size) = (sample.off as u64, sample.size as u64);
                if off + size <= file_len {
                    index.ranges.push(CencEncRange {
                        off,
                        size,
                        counter0,
                        base: 0,
                    });
                }
            }
        }
    }
    if !any_encrypted_entry {
        return Ok(None);
    }
    index.patches.sort_by_key(|p| p.off);
    index.ranges.sort_by_key(|r| r.off);
    Ok(Some(index))
}

/// The codec an encrypted sample entry stood for, read from its `sinf/frma`.
///
/// `encv`/`enca` are generic wrappers: the real four-character code lives in
/// the protection scheme's `frma`. Rewriting every `encv` to `hvc1` mislabels
/// VVC (`vvc1`) and bytevc2 (`bvc2`) tracks, which then no longer decode.
fn sample_entry_format(data: &[u8], entry: &Mp4Box) -> Option<[u8; 4]> {
    let child_start = box_children_start(&entry.typ, entry.off, entry.header)?;
    for child in iter_boxes(data, child_start, entry.off + entry.size) {
        if child.typ != *b"sinf" {
            continue;
        }
        for grand in iter_boxes(data, child.off + child.header, child.off + child.size) {
            if grand.typ != *b"frma" || grand.off + 12 > data.len() {
                continue;
            }
            let mut format = [0u8; 4];
            format.copy_from_slice(&data[grand.off + 8..grand.off + 12]);
            // A four-character code is printable ASCII; anything else means the
            // box is damaged, and the caller's default is safer than copying it.
            if format.iter().all(|b| (0x20..=0x7e).contains(b)) {
                return Some(format);
            }
        }
    }
    None
}

/// Records the rewrites `rewrite_encrypted_sample_entries` used to apply in
/// place (encv -> its `sinf/frma` codec, enca -> mp4a, `sinf` blanked into a
/// `free` box) as offset patches instead, so the file on disk keeps its
/// original bytes.
fn collect_sample_entry_patches(
    data: &[u8],
    boxes: &HashMap<[u8; 4], Vec<Mp4Box>>,
    base_off: u64,
    out: &mut Vec<CencPatch>,
) {
    for (typ, fallback) in [(b"encv", b"hvc1"), (b"enca", b"mp4a")] {
        let Some(list) = boxes.get(typ) else {
            continue;
        };
        for b in list {
            if b.off + 8 <= data.len() {
                let replacement = sample_entry_format(data, b).unwrap_or(*fallback);
                out.push(CencPatch {
                    off: base_off + (b.off + 4) as u64,
                    bytes: replacement.to_vec(),
                });
            }
            let Some(child_start) = box_children_start(typ, b.off, b.header) else {
                continue;
            };
            for child in iter_boxes(data, child_start, b.off + b.size) {
                if child.typ == *b"sinf" {
                    let mut header = Vec::with_capacity(8);
                    header.extend_from_slice(&8u32.to_be_bytes());
                    header.extend_from_slice(b"free");
                    out.push(CencPatch {
                        off: base_off + child.off as u64,
                        bytes: header,
                    });
                    let start = child.off + 8;
                    let end = (child.off + child.size).min(data.len());
                    if start < end {
                        out.push(CencPatch {
                            off: base_off + start as u64,
                            bytes: vec![0u8; end - start],
                        });
                    }
                    break;
                }
            }
        }
    }
}

/// Advances a big-endian 128-bit CTR counter by `blocks` blocks.
fn ctr_counter_plus(counter0: &[u8; 16], blocks: u64) -> [u8; 16] {
    let hi = u64::from_be_bytes(counter0[0..8].try_into().expect("counter hi"));
    let lo = u64::from_be_bytes(counter0[8..16].try_into().expect("counter lo"));
    let (lo, carry) = lo.overflowing_add(blocks);
    let hi = hi.wrapping_add(carry as u64);
    let mut out = [0u8; 16];
    out[0..8].copy_from_slice(&hi.to_be_bytes());
    out[8..16].copy_from_slice(&lo.to_be_bytes());
    out
}

/// Turns `buf` — the file bytes starting at absolute offset `buf_off` — into
/// the decrypted view of the same range: header patches applied, sample data
/// XORed with the keystream at the correct per-sample position. This is the
/// single transform behind the one-shot decrypt, the FFI body materialisation
/// and the loopback streaming body, so all three agree byte for byte.
pub(crate) fn apply_cenc_index(
    buf: &mut [u8],
    buf_off: u64,
    index: &CencIndex,
    content_key: &[u8],
) -> Result<(), String> {
    if content_key.len() != 16 && content_key.len() != 24 && content_key.len() != 32 {
        return Err("invalid CENC content key length".to_string());
    }
    let buf_start = buf_off;
    let buf_end = buf_off + buf.len() as u64;
    for patch in &index.patches {
        let patch_end = patch.off + patch.bytes.len() as u64;
        let s = patch.off.max(buf_start);
        let e = patch_end.min(buf_end);
        if s < e {
            let src = &patch.bytes[(s - patch.off) as usize..(e - patch.off) as usize];
            buf[(s - buf_start) as usize..(e - buf_start) as usize].copy_from_slice(src);
        }
    }
    for range in &index.ranges {
        let range_end = range.off + range.size;
        let s = range.off.max(buf_start);
        let e = range_end.min(buf_end);
        if s >= e {
            continue;
        }
        // Keystream position of byte `s` within the sample's encrypted
        // stream; CTR blocks are generated per 16 bytes from there.
        let mut stream_pos = range.base + (s - range.off);
        let mut pos = s;
        while pos < e {
            let counter = ctr_counter_plus(&range.counter0, stream_pos / 16);
            let keystream = aes_encrypt_block(content_key, &counter)?;
            let block_off = (stream_pos % 16) as usize;
            let take = (16 - block_off).min((e - pos) as usize);
            let dst = (pos - buf_start) as usize;
            for i in 0..take {
                buf[dst + i] ^= keystream[block_off + i];
            }
            pos += take as u64;
            stream_pos += take as u64;
        }
    }
    Ok(())
}

/// Whole-file in-place decrypt, kept as the reference transform the serve
/// path is validated against: it produces exactly the bytes the per-range
/// path serves. Only tests call it now — production never decrypts a whole
/// file — so it is compiled for tests only.
#[cfg(test)]
fn decrypt_cenc_mp4(data: &mut [u8], content_key: &[u8]) -> Result<(), String> {
    if content_key.len() != 16 && content_key.len() != 24 && content_key.len() != 32 {
        return Err("invalid CENC content key length".to_string());
    }
    let Some(index) = build_cenc_index(data, 0, data.len() as u64)? else {
        return Ok(());
    };
    apply_cenc_index(data, 0, &index, content_key)
}
/// hostile box with a huge `sample_count` can OOM the process.
const MAX_STSZ_SAMPLES: usize = 10_000_000;

fn parse_stsz(data: &[u8], b: Mp4Box) -> Vec<usize> {
    let mut p = b.off + 12;
    if p + 8 > data.len() {
        return Vec::new();
    }
    let sample_size = u32_be(data, p) as usize;
    let sample_count = u32_be(data, p + 4) as usize;
    p += 8;
    let mut out = Vec::new();
    if sample_size != 0 {
        // Fixed-size branch: the box carries no per-sample entries, so
        // `sample_count` alone must be checked against the file. The
        // declared samples must fit inside the file (they live in its
        // `mdat`), and the count itself is capped.
        if sample_count > MAX_STSZ_SAMPLES {
            return Vec::new();
        }
        match sample_count.checked_mul(sample_size) {
            Some(total) if total <= data.len() => {}
            _ => return Vec::new(),
        }
        for _ in 0..sample_count {
            out.push(sample_size);
        }
        return out;
    }
    let mut i = 0;
    while i < sample_count && p + i * 4 + 4 <= data.len() {
        out.push(u32_be(data, p + i * 4) as usize);
        i += 1;
    }
    out
}

fn parse_chunk_offsets(data: &[u8], b: Mp4Box) -> Vec<usize> {
    let mut p = b.off + 12;
    if p + 4 > data.len() {
        return Vec::new();
    }
    let entry_count = u32_be(data, p) as usize;
    p += 4;
    let mut out = Vec::new();
    if b.typ == *b"co64" {
        let mut i = 0;
        while i < entry_count && p + i * 8 + 8 <= data.len() {
            out.push(u64_be(data, p + i * 8) as usize);
            i += 1;
        }
        return out;
    }
    let mut i = 0;
    while i < entry_count && p + i * 4 + 4 <= data.len() {
        out.push(u32_be(data, p + i * 4) as usize);
        i += 1;
    }
    out
}

#[derive(Clone, Copy)]
struct StscEntry {
    first_chunk: usize,
    samples_per_chunk: usize,
}

fn parse_stsc(data: &[u8], b: Mp4Box) -> Vec<StscEntry> {
    let mut p = b.off + 12;
    if p + 4 > data.len() {
        return Vec::new();
    }
    let entry_count = u32_be(data, p) as usize;
    p += 4;
    let mut out = Vec::new();
    let mut i = 0;
    while i < entry_count && p + i * 12 + 12 <= data.len() {
        out.push(StscEntry {
            first_chunk: u32_be(data, p + i * 12) as usize,
            samples_per_chunk: u32_be(data, p + i * 12 + 4) as usize,
        });
        i += 1;
    }
    out
}

#[derive(Clone, Copy)]
struct SampleRange {
    off: usize,
    size: usize,
}

fn sample_offsets(
    stsc_entries: &[StscEntry],
    chunk_offsets: &[usize],
    sample_sizes: &[usize],
) -> Vec<SampleRange> {
    let mut offsets = Vec::new();
    let mut sample_index = 0usize;
    let mut stsc_index = 0usize;
    for (chunk_index, &chunk_off) in chunk_offsets.iter().enumerate() {
        let one_based_chunk = chunk_index + 1;
        while stsc_index + 1 < stsc_entries.len()
            && stsc_entries[stsc_index + 1].first_chunk <= one_based_chunk
        {
            stsc_index += 1;
        }
        if stsc_index >= stsc_entries.len() {
            break;
        }
        let mut off = chunk_off;
        for _ in 0..stsc_entries[stsc_index].samples_per_chunk {
            if sample_index >= sample_sizes.len() {
                return offsets;
            }
            let size = sample_sizes[sample_index];
            offsets.push(SampleRange { off, size });
            off += size;
            sample_index += 1;
        }
    }
    offsets
}

fn track_iv_size(data: &[u8], boxes: &HashMap<[u8; 4], Vec<Mp4Box>>) -> usize {
    if let Some(list) = boxes.get(b"tenc") {
        for b in list {
            if b.size >= 32 && b.off + 16 <= data.len() {
                return data[b.off + 15] as usize;
            }
        }
    }
    0
}

struct SubsampleRange {
    clear: usize,
    encrypted: usize,
}

struct SencEntry {
    iv: Vec<u8>,
    subsamples: Vec<SubsampleRange>,
}

fn parse_senc(data: &[u8], b: Mp4Box, iv_size: usize) -> Vec<SencEntry> {
    if b.off + 16 > data.len() {
        return Vec::new();
    }
    let flags =
        (data[b.off + 9] as i32) << 16 | (data[b.off + 10] as i32) << 8 | data[b.off + 11] as i32;
    let sample_count = u32_be(data, b.off + 12) as usize;
    let mut p = b.off + 16;
    let mut end = b.off + b.size;
    if end > data.len() {
        end = data.len();
    }
    let mut entries = Vec::new();
    for _ in 0..sample_count {
        if p + iv_size > end {
            break;
        }
        let iv = data[p..p + iv_size].to_vec();
        p += iv_size;
        let mut subsamples = Vec::new();
        if flags & 0x02 != 0 {
            if p + 2 > end {
                break;
            }
            let subsample_count = u16_be(data, p) as usize;
            p += 2;
            for _ in 0..subsample_count {
                if p + 6 > end {
                    break;
                }
                subsamples.push(SubsampleRange {
                    clear: u16_be(data, p) as usize,
                    encrypted: u32_be(data, p + 2) as usize,
                });
                p += 6;
            }
        }
        entries.push(SencEntry { iv, subsamples });
    }
    entries
}

fn aes_encrypt_block(key: &[u8], block: &[u8; 16]) -> Result<[u8; 16], String> {
    use aes::cipher::generic_array::GenericArray;
    use aes::cipher::{BlockEncrypt, KeyInit};
    let mut b = GenericArray::clone_from_slice(block);
    match key.len() {
        16 => {
            let cipher =
                aes::Aes128::new_from_slice(key).map_err(|_| "invalid AES key".to_string())?;
            cipher.encrypt_block(&mut b);
        }
        24 => {
            let cipher =
                aes::Aes192::new_from_slice(key).map_err(|_| "invalid AES key".to_string())?;
            cipher.encrypt_block(&mut b);
        }
        32 => {
            let cipher =
                aes::Aes256::new_from_slice(key).map_err(|_| "invalid AES key".to_string())?;
            cipher.encrypt_block(&mut b);
        }
        n => return Err(format!("invalid AES key length {n}")),
    }
    let mut out = [0u8; 16];
    out.copy_from_slice(&b);
    Ok(out)
}

#[cfg(test)]
mod cenc_sample_fixture;
#[cfg(test)]
mod unsigned_get_cap;
