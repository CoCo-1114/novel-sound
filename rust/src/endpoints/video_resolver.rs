//! Resolves source playback metadata for the video player.

use std::collections::{HashMap, HashSet};
use std::io::Write;
use std::sync::{Arc, Mutex};
use std::time::Duration;

#[cfg(test)]
use base64::Engine;
use futures::future::BoxFuture;
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha512};
use tokio::time::Instant;

use crate::endpoints::media_model::{
    audio_b64_decode, decode_video_model_str, derive_spade_content_key,
};
use crate::endpoints::util::default_val;
use crate::endpoints::{Ctx, Params, Server};
use crate::error::{ApiError, ApiResult};
use crate::upstream::UpstreamRequest;

/// The spade derivation constant table from video.go.
const SPADE_CONSTANTS: [u8; 64] = [
    77, 212, 194, 230, 184, 49, 98, 9, 14, 82, 179, 199, 166, 115, 59, 164, 28, 178, 70, 43, 130,
    154, 181, 138, 25, 107, 57, 219, 87, 23, 117, 36, 244, 155, 175, 127, 8, 232, 214, 141, 38,
    167, 46, 55, 193, 169, 90, 47, 31, 5, 165, 24, 146, 174, 242, 148, 151, 50, 182, 42, 56, 170,
    221, 88,
];

const FALLBACK_USER_AGENT: &str = "com.xs.fm/632 (Linux; U; Android 15; zh_CN; 23049RAD8C; Build/AQ3A.250226.002; Cronet/TTNetVersion:fc4cebd3 2024-12-10 QuicVersion:d9628e3d 2024-10-11)";

const VIDEO_FETCH_BUDGET: Duration = Duration::from_secs(12);
const VIDEO_RESOLUTION_BUDGET: Duration = Duration::from_secs(14);
const VIDEO_RESOLUTION_RESERVE: Duration = Duration::from_secs(2);
const VIDEO_WORK_BUDGET: Duration = Duration::from_secs(18);
const VIDEO_VARIANT_BUDGET: Duration = Duration::from_secs(4);
const VIDEO_RESPONSE_RESERVE: Duration = Duration::from_secs(1);
static STREAM_TRACE_SEQUENCE: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

const V5_PLAYER_URL: &str =
    "https://api5-normal-sinfonlinea.fqnovel.com/novel/player/multi_video_model/player/v1";

const ANONYMOUS_PLAYER_URL: &str =
    "https://api5-normal-sinfonlinea.fqnovel.com/novel/player/multi_video_model/player/v1/";

const VIDEO_TAB_PLAYER_PATH: &str = "/reading/bookapi/video_tab/multi_video_model/v1/";

const VIDEO_MODEL_PLAYER_PATH: &str = "/novel/player/video_model/v1/";

/// Hard cap on playback-door attempts per request, re-probe and rotation round
/// included.
const MAX_PLAYBACK_ATTEMPTS: usize = 8;

/// A door that answers an empty body is probed once more after this pause: the
/// refusal is transient per request far more often than it is a verdict about
/// the identity, and the same door recovers by itself in a few hundred ms.
const SAME_DOOR_REPROBE_DELAY: Duration = Duration::from_millis(250);

/// The re-probe needs this much caller budget left: another round trip is not
/// worth starting when the caller is nearly out of time.
const REPROBE_MIN_BUDGET: Duration = Duration::from_millis(1_000);

const CODEC_RETRY_BUDGET: Duration = Duration::from_millis(2_500);

/// Request flag by which the caller declares it decodes `bytevc2` itself (it
/// ships a transcoder). Without it the codec gate stays as strict as
/// `CRIT-004` left it, so every existing caller keeps its current verdict.
const TRANSCODE_PARAM: &str = "transcode";

/// Codec name reported back for the one stream that only plays after the
/// caller's own transcode.
const BYTEVC2_CODEC: &str = "bytevc2";

/// A rotation needs this much caller budget left to be worth attempting: a
/// replacement registration is several round trips.
const ROTATION_MIN_BUDGET: Duration = Duration::from_millis(1_500);

// Note: 编码拒绝必须穿透回退链，见 .agents/notes/implemented/bug-fix/2026-09-25-video-codec-gates.md
#[derive(Debug, PartialEq, Eq)]
enum VideoSourceResolution {
    Found(String, Vec<u8>),
    CodecRejected,
    NotFound,
}

impl VideoSourceResolution {
    fn is_terminal(&self) -> bool {
        !matches!(self, Self::NotFound)
    }
}

struct ParsedVideoResponse {
    root: Value,
    models: Vec<Map<String, Value>>,
    requested_video_id: Option<String>,
}

impl ParsedVideoResponse {
    fn parse(raw: &[u8], requested_video_id: Option<&str>) -> ApiResult<Self> {
        let root: Value = serde_json::from_slice(raw)
            .map_err(|e| ApiError::Internal(format!("parse upstream json: {e}")))?;
        let models = root
            .get("data")
            .and_then(Value::as_object)
            .map(|data| video_models(data, requested_video_id))
            .unwrap_or_default();
        Ok(Self {
            root,
            models,
            requested_video_id: requested_video_id.map(str::to_string),
        })
    }
}

enum FallbackResolution {
    Found(String, Vec<u8>),
    CodecRejected,
    NotFound,
    Inconclusive,
}

/// How one entry of a model's own `video_list` scores against the codec gate.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum PrimaryVariantClass {
    /// No playable url in any of the url fields.
    None,
    /// Playable url and a decodable codec: the primary resolution can use it.
    Compatible,
    /// Playable url but the codec gate rejects it (bytevc2, H.266-class).
    UnsupportedCodec,
}

/// Request-local fallback bodies; failed or empty responses are never inserted.
type FallbackBodyCache = Arc<Mutex<HashMap<String, Arc<Map<String, Value>>>>>;

#[derive(Clone, Copy, PartialEq, Eq)]
enum FallbackFetchFailure {
    Retryable,
    Permanent,
}

fn new_fallback_body_cache() -> FallbackBodyCache {
    Arc::new(Mutex::new(HashMap::new()))
}

// ---------------------------------------------------------------------------
// video.go
// ---------------------------------------------------------------------------

fn handle_video<'a>(ctx: &'a Ctx, params: &'a Params) -> BoxFuture<'a, ApiResult<Value>> {
    Box::pin(async move {
        let video_id = default_val(&params.get_str("video_id"), &params.get_str("item_ids"));
        if video_id.is_empty() {
            return Err(ApiError::BadRequest("缺少video_id参数".to_string()));
        }

        let stream_mode = cfg!(target_os = "wasi") || params.get_str("mode") == "stream";
        // A client that transcodes `bytevc2` itself says so here; the strict
        // gate below is what every other caller keeps.
        let transcodes_bytevc2 = params.get_str(TRANSCODE_PARAM) == "1";
        let source_trace_id =
            STREAM_TRACE_SEQUENCE.fetch_add(1, std::sync::atomic::Ordering::Relaxed) + 1;
        let purpose =
            crate::upstream::playback_trace::purpose(&params.get_str("_playback_purpose"));
        let work_started = Instant::now();
        let work_budget = crate::upstream::budget::remaining()
            .map(|left| left.saturating_sub(VIDEO_RESPONSE_RESERVE))
            .unwrap_or(VIDEO_WORK_BUDGET)
            .min(VIDEO_WORK_BUDGET);
        let variant_budget = VIDEO_VARIANT_BUDGET.min(work_budget / 4);
        let resolution_reserve = VIDEO_RESOLUTION_RESERVE.min(work_budget / 8);
        let fetch_budget = VIDEO_FETCH_BUDGET
            .min(work_budget.saturating_sub(variant_budget.saturating_add(resolution_reserve)));
        let resolution_budget =
            VIDEO_RESOLUTION_BUDGET.min(work_budget.saturating_sub(variant_budget));
        let work_deadline = work_started + work_budget;
        let fetch_deadline = work_started + fetch_budget;
        let resolution_deadline = work_started + resolution_budget;
        let playback = crate::upstream::playback_trace::within(
            source_trace_id,
            purpose,
            fetch_resolved_playback_model(
                ctx,
                &video_id,
                fetch_deadline,
                resolution_deadline,
                work_deadline,
                purpose,
                transcodes_bytevc2,
            ),
        )
        .await?;
        let ResolvedPlaybackModel {
            parsed,
            model: answered,
            fallback_bodies,
            resolved,
            codec,
        } = playback;

        // 官方 `wp3/o1.java:301-347` 的 `isSupportShowLandIcon` 按服务端
        // `vertical` 决定竖屏剧集是否给「全屏观看」（竖屏不给）。该字段随
        // 每集的 `VideoInfo.vertical` 下发，合成的取流响应原先把它丢了；
        // 这里透传出去，缺字段时为 null（Dart 侧保持旧行为，见 player_page）。
        let vertical = episode_vertical_value(&parsed.root, Some(&video_id));

        if matches!(resolved, VideoSourceResolution::NotFound)
            && legacy_raw_response_has_playable_url(&parsed)
        {
            log::info!(
                "stream trace request={source_trace_id} purpose={purpose} event=final mode={} selected_source={} bodies=1 quality_count=0 result=legacy_raw",
                if stream_mode { "stream" } else { "single" },
                answered.route.tag(),
            );
            return Ok(parsed.root);
        }

        let (video_url, content_key) = match resolved {
            VideoSourceResolution::Found(url, key) => (url, key),
            VideoSourceResolution::CodecRejected => {
                log::warn!(
                    "stream trace request={source_trace_id} purpose={purpose} event=final result=codec_rejected"
                );
                return Err(ApiError::Internal("该视频暂不支持播放".to_string()));
            }
            VideoSourceResolution::NotFound => {
                log::warn!(
                    "stream trace request={source_trace_id} purpose={purpose} event=final result=not_found"
                );
                return Err(ApiError::Internal("视频取流失败，请稍后重试".to_string()));
            }
        };
        let variant_deadline = (Instant::now() + variant_budget).min(work_deadline);
        let (variants, variant_counts) = extract_stream_variants(
            ctx,
            &video_id,
            &parsed,
            &fallback_bodies,
            &video_url,
            (source_trace_id, answered.route.tag()),
            variant_deadline,
        )
        .await;
        debug_assert_eq!(
            variants.len(),
            variant_counts.kept,
            "kept must stay the same number the panel shows"
        );
        let primary_in_variants = variants
            .iter()
            .any(|variant| variant.get("url").and_then(Value::as_str) == Some(video_url.as_str()));
        let quality_trace = variants
            .iter()
            .filter_map(|variant| {
                Some(format!(
                    "{}:{}",
                    variant.get("name")?.as_str()?,
                    variant.get("quality_height")?.as_i64()?
                ))
            })
            .collect::<Vec<_>>()
            .join(",");
        log::info!(
            "stream trace request={source_trace_id} purpose={purpose} event=final mode={} selected_source={} bodies=1 fallback_bodies={} quality_count={} raw_entries={} kept={} dropped=[{}] qualities=[{quality_trace}] primary_in_variants={primary_in_variants} codec={codec}",
            if stream_mode { "stream" } else { "single" },
            answered.route.tag(),
            fallback_bodies
                .lock()
                .unwrap_or_else(|error| error.into_inner())
                .len(),
            variants.len(),
            variant_counts.raw_entries,
            variant_counts.kept,
            variant_counts.dropped.summary(),
        );

        let source = json!({
            "video_url": video_url,
            "key_hex": hex::encode(&content_key),
            "video_id": video_id,
            "source_trace_id": source_trace_id,
            "codec": codec,
            // 分集方向（官方 `VideoInfo.vertical`）：缺字段时 null，客户端
            // 据此保持旧行为（显示「全屏观看」）。
            "vertical": vertical,
            // 全量兼容档（高→低）。官方面板按该列表渲染清晰度行；空数组
            // 表示单流，客户端隐藏清晰度入口。
            "variants": variants,
        });
        #[cfg(target_os = "wasi")]
        return Ok(source);

        #[cfg(not(target_os = "wasi"))]
        if stream_mode {
            return Ok(source);
        }

        #[cfg(not(target_os = "wasi"))]
        match super::video::download_and_save(ctx, &video_id, &video_url, &content_key).await {
            Ok(local_path) => {
                let main_url = local_path.clone();
                Ok(json!({
                    "video_url": local_path,
                    "video_id": video_id,
                    "source_trace_id": source_trace_id,
                    "codec": codec,
                    "vertical": vertical,
                    "video_info": {
                        "data": {
                            "video_list": {
                                "video_1": { "main_url": main_url },
                            },
                        },
                    },
                }))
            }
            // Legacy clients recursively extract URLs from raw payloads;
            // only the already-selected variant may survive a download error.
            Err(_) => Ok(source),
        }
    })
}

fn v5_playback_body(video_id: &str) -> ApiResult<Vec<u8>> {
    let plain = serde_json::to_vec(&json!({
        "biz_param": {
            "detail_page_version": 0,
            "device_level": 1,
            "disable_digg_stat": false,
            "disable_video_relate_book": false,
            "need_all_video_definition": true,
            "need_mp4_align": false,
            "use_os_player": false,
            "use_server_dns": false,
            "video_platform": 1024,
        },
        "mixed_video_id_map": {
            "1004": [video_id],
        },
        "dr_scene": "player",
    }))
    .map_err(|e| ApiError::Internal(format!("marshal v5 playback body: {e}")))?;
    let mut encoder = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
    encoder
        .write_all(&plain)
        .map_err(|e| ApiError::Internal(format!("gzip v5 playback body: {e}")))?;
    encoder
        .finish()
        .map_err(|e| ApiError::Internal(format!("gzip v5 playback body: {e}")))
}

fn anonymous_playback_body(video_id: &str) -> ApiResult<Vec<u8>> {
    let plain = serde_json::to_vec(&json!({
        "biz_param": {
            "detail_page_version": 0,
            "device_level": 1,
            "disable_digg_stat": false,
            "disable_video_relate_book": false,
            "need_all_video_definition": true,
            "need_mp4_align": false,
            "use_os_player": false,
            "use_server_dns": false,
            "video_platform": 1024,
        },
        "dr_scene": "player",
        "mixed_video_id_map": {
            "1004": [video_id],
        },
        "video_id": video_id,
        "content_type": 1,
    }))
    .map_err(|error| ApiError::Internal(format!("marshal anonymous playback body: {error}")))?;
    let mut encoder = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
    encoder
        .write_all(&plain)
        .map_err(|error| ApiError::Internal(format!("gzip anonymous playback body: {error}")))?;
    encoder
        .finish()
        .map_err(|error| ApiError::Internal(format!("gzip anonymous playback body: {error}")))
}

fn video_model_body(video_id: &str) -> ApiResult<Vec<u8>> {
    let plain = serde_json::to_vec(&json!({
        "biz_param": {
            "detail_page_version": 0,
            "device_level": 3,
            "disable_digg_stat": false,
            "from_video_id": "",
            "need_all_video_definition": true,
            "need_mp4_align": false,
            "source": 9,
            "use_os_player": false,
            "use_server_dns": false,
            "video_platform": 3,
        },
        "content_type": 1004,
        "video_id": video_id,
    }))
    .map_err(|error| ApiError::Internal(format!("marshal video model body: {error}")))?;
    let mut encoder = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
    encoder
        .write_all(&plain)
        .map_err(|error| ApiError::Internal(format!("gzip video model body: {error}")))?;
    encoder
        .finish()
        .map_err(|error| ApiError::Internal(format!("gzip video model body: {error}")))
}

struct PlaybackBodies {
    anonymous: Vec<u8>,
    v5: Vec<u8>,
    model: Vec<u8>,
}

impl PlaybackBodies {
    fn build(video_id: &str) -> ApiResult<Self> {
        Ok(Self {
            anonymous: anonymous_playback_body(video_id)?,
            v5: v5_playback_body(video_id)?,
            model: video_model_body(video_id)?,
        })
    }
}

struct PlaybackModel {
    body: Vec<u8>,
    route: crate::upstream::playback_routes::Route,
    device_id: Option<String>,
}

struct ResolvedPlaybackModel {
    parsed: ParsedVideoResponse,
    model: PlaybackModel,
    fallback_bodies: FallbackBodyCache,
    resolved: VideoSourceResolution,
    /// `""` for a stream that plays as-is, [`BYTEVC2_CODEC`] for the last-resort
    /// rendition the caller has to transcode before it can decode it.
    codec: &'static str,
}

struct PlaybackRecovery {
    bodies: PlaybackBodies,
    pin: Option<String>,
    skip_routes: HashSet<crate::upstream::playback_routes::Route>,
    attempts: usize,
    reprobed: bool,
    rotated: bool,
    all_empty: bool,
}

impl PlaybackRecovery {
    fn build(video_id: &str) -> ApiResult<Self> {
        Ok(Self {
            bodies: PlaybackBodies::build(video_id)?,
            pin: None,
            skip_routes: HashSet::new(),
            attempts: 0,
            reprobed: false,
            rotated: false,
            all_empty: true,
        })
    }
}

/// What one playback-door attempt produced.
enum DoorOutcome {
    /// A non-empty 200 body.
    Body(Vec<u8>),
    /// `HTTP 200` with zero bytes: the door refused without saying why.
    Empty,
    /// Transport error, unusable status or a body without a usable model.
    Failed,
    /// The caller's deadline passed before the door answered.
    Deadline,
}

struct PlaybackAttempt {
    outcome: DoorOutcome,
    /// Identity that produced this outcome, when the transport revealed it.
    device_id: Option<String>,
    exchange: crate::upstream::playback_trace::PlaybackExchange,
}

/// The `video_tab` door's own query fields: the official app's snake_case
/// `GetVideoModelRequest` parameters.
fn video_tab_query(video_id: &str) -> Vec<(&str, &str)> {
    vec![
        ("video_id", video_id),
        ("video_id_type", "0"),
        ("device_level", "1"),
        ("need_all_video_definition", "1"),
        ("need_mp4_align", "0"),
        ("use_os_player", "0"),
        ("video_platform", "1024"),
        ("source", "0"),
        ("from_video_id", ""),
    ]
}

/// Hands a `video_tab` payload to the endpoint parser unchanged.
///
/// The parser already walks `data.video_model_data.<id>`, `data.<id>` and the
/// grouped shapes, so this only validates the envelope and re-wraps `data`.
/// A business code or a payload without `data` is a failed door, never an empty
/// one; the envelope line records keys, `data` type, code and message only, so a
/// shape drift stays diagnosable without logging a URL or a body.
fn video_tab_player_shape(raw: &[u8]) -> Option<Vec<u8>> {
    let root: Value = match serde_json::from_slice(raw) {
        Ok(root) => root,
        Err(_) => {
            log::warn!(
                "v5 trace event=tab result=failed reason=json body_len={}",
                raw.len()
            );
            return None;
        }
    };
    let code = root
        .get("code")
        .or_else(|| root.get("Code"))
        .and_then(Value::as_i64)
        .unwrap_or(0);
    if code != 0 {
        log::warn!("v5 trace event=tab result=failed reason=business code={code}");
        return None;
    }
    let Some(data) = root.get("data") else {
        log::warn!(
            "v5 trace event=tab result=failed reason=data envelope={}",
            body_envelope(&root)
        );
        return None;
    };
    match serde_json::to_vec(&json!({ "data": data })) {
        Ok(shaped) => Some(shaped),
        Err(_) => {
            log::warn!("v5 trace event=tab result=failed reason=remarshal");
            None
        }
    }
}

/// One `POST` on a door of the player family, reporting which identity answered.
async fn playback_post(
    ctx: &Ctx,
    base: &str,
    body: &[u8],
    pin: Option<&str>,
    deadline: Instant,
) -> PlaybackAttempt {
    match tokio::time::timeout_at(deadline, ctx.up.v5_playback_with_device(base, body, pin)).await {
        Err(_) => PlaybackAttempt {
            outcome: DoorOutcome::Deadline,
            device_id: None,
            exchange: Default::default(),
        },
        Ok(Ok((data, device))) => PlaybackAttempt {
            outcome: if data.is_empty() {
                DoorOutcome::Empty
            } else {
                DoorOutcome::Body(data)
            },
            device_id: Some(device.device_id),
            exchange: Default::default(),
        },
        Ok(Err(_)) => PlaybackAttempt {
            outcome: DoorOutcome::Failed,
            device_id: None,
            exchange: Default::default(),
        },
    }
}

async fn attempt_playback_route(
    ctx: &Ctx,
    video_id: &str,
    bodies: &PlaybackBodies,
    route: crate::upstream::playback_routes::Route,
    pin: Option<&str>,
    deadline: Instant,
) -> PlaybackAttempt {
    crate::upstream::playback_trace::with_route(route.tag(), async {
        let mut attempt =
            attempt_playback_route_inner(ctx, video_id, bodies, route, pin, deadline).await;
        if let Some(trace) = crate::upstream::playback_trace::current() {
            attempt.exchange = *trace
                .exchange
                .lock()
                .unwrap_or_else(|error| error.into_inner());
        }
        attempt
    })
    .await
}

async fn attempt_playback_route_inner(
    ctx: &Ctx,
    video_id: &str,
    bodies: &PlaybackBodies,
    route: crate::upstream::playback_routes::Route,
    pin: Option<&str>,
    deadline: Instant,
) -> PlaybackAttempt {
    use crate::upstream::playback_routes::Door;
    match route.door {
        Door::AnonymousV5 => {
            match tokio::time::timeout_at(
                deadline,
                ctx.up
                    .anonymous_playback(ANONYMOUS_PLAYER_URL, &bodies.anonymous),
            )
            .await
            {
                Err(_) => PlaybackAttempt {
                    outcome: DoorOutcome::Deadline,
                    device_id: None,
                    exchange: Default::default(),
                },
                Ok(Ok((data, _device_id))) => PlaybackAttempt {
                    outcome: if data.is_empty() {
                        DoorOutcome::Empty
                    } else {
                        DoorOutcome::Body(data)
                    },
                    // The anonymous identity must never become a pool pin.
                    device_id: None,
                    exchange: Default::default(),
                },
                Ok(Err(_)) => PlaybackAttempt {
                    outcome: DoorOutcome::Failed,
                    device_id: None,
                    exchange: Default::default(),
                },
            }
        }
        Door::V5Player => playback_post(ctx, V5_PLAYER_URL, &bodies.v5, pin, deadline).await,
        Door::VideoModel => {
            let base = format!("{}{}", route.host(), VIDEO_MODEL_PLAYER_PATH);
            playback_post(ctx, &base, &bodies.model, pin, deadline).await
        }
        Door::VideoTab => {
            let base = format!("{}{}", route.host(), VIDEO_TAB_PLAYER_PATH);
            let extra = video_tab_query(video_id);
            match tokio::time::timeout_at(deadline, ctx.up.v5_get_with_device(&base, &extra, pin))
                .await
            {
                Err(_) => PlaybackAttempt {
                    outcome: DoorOutcome::Deadline,
                    device_id: None,
                    exchange: Default::default(),
                },
                Ok(Ok((raw, device))) => {
                    let device_id = Some(device.device_id);
                    if raw.is_empty() {
                        return PlaybackAttempt {
                            outcome: DoorOutcome::Empty,
                            device_id,
                            exchange: Default::default(),
                        };
                    }
                    match video_tab_player_shape(&raw) {
                        Some(shaped) => PlaybackAttempt {
                            outcome: DoorOutcome::Body(shaped),
                            device_id,
                            exchange: Default::default(),
                        },
                        None => PlaybackAttempt {
                            outcome: DoorOutcome::Failed,
                            device_id,
                            exchange: Default::default(),
                        },
                    }
                }
                Ok(Err(_)) => PlaybackAttempt {
                    outcome: DoorOutcome::Failed,
                    device_id: None,
                    exchange: Default::default(),
                },
            }
        }
    }
}

/// One bounded, foreground-only identity rotation.
async fn rotate_playback_identity(
    ctx: &Ctx,
    deadline: Instant,
    failed: Option<&str>,
) -> Option<String> {
    let trace = crate::upstream::playback_trace::current();
    let (request_id, purpose) = trace
        .as_ref()
        .map_or((0, "other"), |trace| (trace.request_id, trace.purpose));
    match tokio::time::timeout_at(deadline, ctx.up.rotate_playback_identity(failed)).await {
        Ok(Ok(device)) => {
            log::info!("v5 trace request={request_id} purpose={purpose} event=rotate result=ok");
            Some(device.device_id)
        }
        Ok(Err(_)) => {
            log::warn!(
                "v5 trace request={request_id} purpose={purpose} event=rotate result=unavailable"
            );
            None
        }
        Err(_) => {
            log::warn!(
                "v5 trace request={request_id} purpose={purpose} event=rotate result=deadline"
            );
            None
        }
    }
}

async fn fetch_playback_model(
    ctx: &Ctx,
    video_id: &str,
    deadline: Instant,
    purpose: &'static str,
    recovery: &mut PlaybackRecovery,
) -> ApiResult<PlaybackModel> {
    use crate::upstream::playback_routes;

    let speculative = purpose == "prefetch";
    let request_id = crate::upstream::playback_trace::current().map_or(0, |trace| trace.request_id);
    let plan = if recovery.rotated && !speculative {
        playback_routes::routes()
    } else {
        playback_routes::with_state(|state| state.plan(playback_routes::now_ms(), speculative))
    };
    for route in plan {
        if recovery.skip_routes.contains(&route) {
            continue;
        }
        if recovery.attempts >= MAX_PLAYBACK_ATTEMPTS || Instant::now() >= deadline {
            break;
        }
        let route_parked =
            playback_routes::with_state(|state| state.parked(route, playback_routes::now_ms()));
        let mut reprobe = false;
        let attempt = loop {
            recovery.attempts += 1;
            let started = Instant::now();
            let attempt = crate::upstream::playback_trace::with_attempt(
                recovery.attempts,
                attempt_playback_route(
                    ctx,
                    video_id,
                    &recovery.bodies,
                    route,
                    recovery.pin.as_deref(),
                    deadline,
                ),
            )
            .await;
            let result = match &attempt.outcome {
                DoorOutcome::Body(_) => "ok",
                DoorOutcome::Empty => "empty",
                DoorOutcome::Failed => "failed",
                DoorOutcome::Deadline => "deadline",
            };
            let status = attempt
                .exchange
                .http_status
                .map_or_else(|| "-".to_string(), |status| status.to_string());
            let body_len = attempt
                .exchange
                .body_len
                .map_or_else(|| "-".to_string(), |length| length.to_string());
            log::info!(
                "v5 trace request={request_id} purpose={purpose} event=door route={} http_status={status} body_len={body_len} elapsed_ms={} result={result} envelope={} reprobe={reprobe}",
                route.tag(),
                started.elapsed().as_millis(),
                attempt.exchange.envelope,
            );
            if let Some(device_id) = attempt.device_id.as_ref() {
                recovery.pin = Some(device_id.clone());
            }
            recovery.all_empty &= matches!(attempt.outcome, DoorOutcome::Empty);
            let can_reprobe = matches!(attempt.outcome, DoorOutcome::Empty)
                && !recovery.reprobed
                && !route_parked
                && !speculative
                && recovery.attempts < MAX_PLAYBACK_ATTEMPTS
                && Instant::now() + REPROBE_MIN_BUDGET < deadline
                && crate::upstream::budget::remaining()
                    .is_none_or(|left| left > REPROBE_MIN_BUDGET);
            if can_reprobe && crate::upstream::budget::retry_pause(SAME_DOOR_REPROBE_DELAY).await {
                recovery.reprobed = true;
                reprobe = true;
                continue;
            }
            break attempt;
        };
        recovery.skip_routes.insert(route);
        let now = playback_routes::now_ms();
        // A speculative miss must not park the only anonymous door: it is
        // background work and the foreground click still needs that route.
        let skip_empty_cooldown = speculative && route.door == playback_routes::Door::AnonymousV5;
        match attempt.outcome {
            DoorOutcome::Body(raw) => {
                return Ok(PlaybackModel {
                    body: raw,
                    route,
                    device_id: attempt.device_id,
                });
            }
            DoorOutcome::Empty if skip_empty_cooldown => {}
            DoorOutcome::Empty => {
                playback_routes::with_state(|state| state.failed(route, now, true))
            }
            DoorOutcome::Failed => {
                playback_routes::with_state(|state| state.failed(route, now, false))
            }
            DoorOutcome::Deadline => {
                playback_routes::with_state(|state| state.failed(route, now, false));
                break;
            }
        }
    }
    Err(ApiError::Internal("视频取流失败,请稍后重试".to_string()))
}

async fn fetch_resolved_playback_model(
    ctx: &Ctx,
    video_id: &str,
    fetch_deadline: Instant,
    resolution_deadline: Instant,
    work_deadline: Instant,
    purpose: &'static str,
    transcodes_bytevc2: bool,
) -> ApiResult<ResolvedPlaybackModel> {
    use crate::upstream::playback_routes;

    let speculative = purpose == "prefetch";
    let mut recovery = PlaybackRecovery::build(video_id)?;
    let request_id = crate::upstream::playback_trace::current().map_or(0, |trace| trace.request_id);
    let mut retry_deadline = None;
    let mut rejected = None;
    let mut rejected_has_transcodable_source = false;
    let mut has_codec_rejection = false;
    loop {
        let deadline = retry_deadline.unwrap_or(fetch_deadline).min(work_deadline);
        if recovery.attempts >= MAX_PLAYBACK_ATTEMPTS || Instant::now() >= work_deadline {
            break;
        }
        let before = recovery.attempts;
        let fetched = if Instant::now() < deadline {
            fetch_parsed_playback_model(ctx, video_id, deadline, purpose, &mut recovery).await
        } else {
            None
        };
        if let Some((parsed, model)) = fetched {
            recovery.pin = model.device_id.clone();
            let fallback_bodies = new_fallback_body_cache();
            let resolved = resolve_video_source_until(
                ctx,
                video_id,
                model.route.tag(),
                &parsed,
                &fallback_bodies,
                retry_deadline
                    .unwrap_or(resolution_deadline)
                    .min(work_deadline),
                transcodes_bytevc2,
            )
            .await;
            let answer = ResolvedPlaybackModel {
                parsed,
                model,
                fallback_bodies,
                resolved,
                codec: "",
            };
            if matches!(answer.resolved, VideoSourceResolution::Found(_, _))
                || (retry_deadline.is_none()
                    && legacy_raw_response_has_playable_url(&answer.parsed))
            {
                playback_routes::with_state(|state| {
                    state.success(answer.model.route, playback_routes::now_ms());
                    state.note_round(false);
                });
                return Ok(answer);
            }
            // A failed fallback cannot erase a usable bytevc2-only primary.
            // Keep looking for native playback, then use that primary only for
            // callers that explicitly declared their own transcoder.
            let primary_transcodable = transcodes_bytevc2
                && answer.parsed.models.iter().any(|model| {
                    model_primary_rejected_only(model)
                        && matches!(
                            extract_transcodable_video_model_source(model),
                            VideoSourceResolution::Found(_, _)
                        )
                });
            let codec_rejected = matches!(answer.resolved, VideoSourceResolution::CodecRejected)
                || primary_transcodable;
            has_codec_rejection |= codec_rejected;
            let has_transcodable_source = transcodes_bytevc2
                && !rejected_has_transcodable_source
                && codec_rejected
                && matches!(
                    transcodable_source(&answer),
                    VideoSourceResolution::Found(_, _)
                );
            if rejected.is_none() || has_transcodable_source {
                rejected = Some(answer);
                rejected_has_transcodable_source = has_transcodable_source;
            }
            if speculative {
                break;
            }
            continue;
        }
        if recovery.attempts > before {
            if speculative {
                break;
            }
            continue;
        }
        if speculative || recovery.rotated {
            break;
        }
        let now = playback_routes::now_ms();
        let can_rotate = if rejected.is_some() {
            true
        } else {
            playback_routes::with_state(|state| {
                state.rotation_paced(now, false)
                    && (state.exhausted(now) || state.rotate_due(now, false))
            })
        };
        let next_deadline = if rejected.is_some() {
            (Instant::now() + CODEC_RETRY_BUDGET).min(work_deadline)
        } else {
            fetch_deadline
        };
        if !can_rotate
            || recovery.attempts >= MAX_PLAYBACK_ATTEMPTS
            || Instant::now() + ROTATION_MIN_BUDGET >= next_deadline
            || crate::upstream::budget::remaining().is_some_and(|left| left <= ROTATION_MIN_BUDGET)
        {
            break;
        }
        recovery.rotated = true;
        let rotation_deadline = if rejected.is_some() {
            next_deadline - REPROBE_MIN_BUDGET
        } else {
            next_deadline
        };
        let rotated =
            rotate_playback_identity(ctx, rotation_deadline, recovery.pin.as_deref()).await;
        playback_routes::with_state(|state| {
            state.note_rotate(playback_routes::now_ms(), rotated.is_some())
        });
        let Some(device_id) = rotated else {
            break;
        };
        recovery.pin = Some(device_id);
        recovery.skip_routes.clear();
        retry_deadline = Some(next_deadline);
    }

    playback_routes::with_state(|state| state.note_round(recovery.all_empty));
    if let Some(mut answer) = rejected {
        if has_codec_rejection {
            answer.resolved = VideoSourceResolution::CodecRejected;
            // 编码门到这一步已经拒绝了所有原生可解码档(主列表与 H.265 门都试过)。
            // 声明了自带转码器的客户端还能播 `bytevc2`,所以把地址还给
            // 它,而不是继续回拒绝;编码名一并透出,客户端据此起转码。
            if transcodes_bytevc2 {
                if let VideoSourceResolution::Found(url, key) = transcodable_source(&answer) {
                    answer.resolved = VideoSourceResolution::Found(url, key);
                    answer.codec = BYTEVC2_CODEC;
                }
            }
        }
        return Ok(answer);
    }
    let (empty_rounds, rotations) =
        playback_routes::with_state(|state| (state.empty_rounds(), state.rotations()));
    log::warn!(
        "v5 trace request={request_id} purpose={purpose} event=final result=empty attempts={} empty_rounds={empty_rounds} rotations={rotations}",
        recovery.attempts,
    );
    Err(ApiError::Internal("视频取流失败,请稍后重试".to_string()))
}

async fn fetch_parsed_playback_model(
    ctx: &Ctx,
    video_id: &str,
    deadline: Instant,
    purpose: &'static str,
    recovery: &mut PlaybackRecovery,
) -> Option<(ParsedVideoResponse, PlaybackModel)> {
    let trace = crate::upstream::playback_trace::current();
    let request_id = trace.as_ref().map_or(0, |trace| trace.request_id);
    let model = match tokio::time::timeout_at(
        deadline,
        fetch_playback_model(ctx, video_id, deadline, purpose, recovery),
    )
    .await
    {
        Ok(Ok(model)) => model,
        Ok(Err(_)) => {
            log::warn!(
                "v5 trace request={request_id} purpose={purpose} source=ladder event=fetch error=request"
            );
            return None;
        }
        Err(_) => {
            log::warn!(
                "v5 trace request={request_id} purpose={purpose} source=ladder event=fetch error=deadline"
            );
            return None;
        }
    };
    let source = model.route.tag();
    let raw = &model.body;
    if raw.is_empty() {
        log::warn!(
            "v5 trace request={request_id} purpose={purpose} source={source} event=fetch error=empty body_len=0"
        );
        return None;
    }
    let parsed = match ParsedVideoResponse::parse(raw, Some(video_id)) {
        Ok(parsed) => parsed,
        Err(_) => {
            crate::upstream::playback_routes::with_state(|state| {
                state.failed(
                    model.route,
                    crate::upstream::playback_routes::now_ms(),
                    false,
                )
            });
            log::warn!(
                "v5 trace request={request_id} purpose={purpose} source={source} event=fetch error=json body_len={}",
                raw.len(),
            );
            return None;
        }
    };
    if upstream_response_is_failure(&parsed.root) {
        crate::upstream::playback_routes::with_state(|state| {
            state.failed(
                model.route,
                crate::upstream::playback_routes::now_ms(),
                false,
            )
        });
        log::warn!(
            "v5 trace request={request_id} purpose={purpose} source={source} event=fetch error=business body_len={}",
            raw.len(),
        );
        return None;
    }
    if parsed.models.is_empty()
        && !parsed
            .root
            .get("data")
            .is_some_and(|data| has_compatible_playable_url(data, 0))
    {
        log::warn!(
            "v5 trace request={request_id} purpose={purpose} source={source} event=fetch error=no_model body_len={}",
            raw.len(),
        );
    }
    log::info!(
        "v5 trace request={request_id} purpose={purpose} source={source} event=fetch body_len={} model_count={}",
        raw.len(),
        parsed.models.len(),
    );
    Some((parsed, model))
}

fn upstream_response_is_failure(root: &Value) -> bool {
    if root.get("success").and_then(Value::as_bool) == Some(false)
        || ["code", "Code"]
            .iter()
            .any(|key| upstream_code_is_failure(root.get(*key)))
    {
        return true;
    }
    root.get("BaseResp")
        .and_then(Value::as_object)
        .is_some_and(|base| {
            ["code", "Code", "StatusCode"]
                .iter()
                .any(|key| upstream_code_is_failure(base.get(*key)))
        })
}

fn upstream_code_is_failure(value: Option<&Value>) -> bool {
    match value {
        Some(Value::Number(code)) => code
            .as_i64()
            .map(|code| code != 0 && code != 200)
            .unwrap_or(false),
        Some(Value::String(code)) => code
            .trim()
            .parse::<i64>()
            .map(|code| code != 0 && code != 200)
            .unwrap_or(false),
        _ => false,
    }
}

fn legacy_raw_response_has_playable_url(parsed: &ParsedVideoResponse) -> bool {
    if !parsed.models.is_empty()
        || upstream_response_is_failure(&parsed.root)
        || parsed.root.get("data").is_some_and(|data| {
            data.get("1004").is_some_and(Value::is_object) || contains_known_video_shape(data, 0)
        })
    {
        return false;
    }
    parsed
        .root
        .get("data")
        .and_then(Value::as_object)
        .is_some_and(|data| {
            !data.is_empty()
                && parsed
                    .root
                    .get("data")
                    .is_some_and(|data| has_compatible_playable_url(data, 0))
        })
}

fn contains_known_video_shape(value: &Value, depth: usize) -> bool {
    if depth > 8 {
        return false;
    }
    match value {
        Value::Object(map) => {
            map.keys().any(|key| {
                matches!(
                    key.as_str(),
                    "video_model" | "video_info_list_map" | "video_list" | "play_info_list"
                )
            }) || map
                .values()
                .any(|nested| contains_known_video_shape(nested, depth + 1))
        }
        Value::Array(list) => list
            .iter()
            .any(|nested| contains_known_video_shape(nested, depth + 1)),
        _ => false,
    }
}

fn has_compatible_playable_url(value: &Value, depth: usize) -> bool {
    if depth > 8 {
        return false;
    }
    match value {
        Value::Object(map) => {
            if video_quality_score(map).is_some()
                && [
                    "video_url",
                    "play_url",
                    "main_url",
                    "backup_url",
                    "backup_url_1",
                ]
                .iter()
                .filter_map(|key| map.get(*key).and_then(Value::as_str))
                .any(playable_url_text)
            {
                return true;
            }
            map.iter().any(|(key, nested)| {
                key != "fallback_api" && has_compatible_playable_url(nested, depth + 1)
            })
        }
        Value::Array(list) => list
            .iter()
            .any(|nested| has_compatible_playable_url(nested, depth + 1)),
        _ => false,
    }
}

fn playable_url_text(url: &str) -> bool {
    let url = url.trim();
    url.starts_with("http://") || url.starts_with("https://") || url.starts_with("/src/")
}

/// Parses the multi_video_model response and extracts the best quality MP4 URL.
#[cfg(test)]
fn extract_video_url(raw: &[u8]) -> VideoSourceResolution {
    let Ok(parsed) = ParsedVideoResponse::parse(raw, None) else {
        return VideoSourceResolution::NotFound;
    };
    extract_parsed_video_url(&parsed)
}

fn extract_parsed_video_url(parsed: &ParsedVideoResponse) -> VideoSourceResolution {
    let Some(data) = parsed.root.get("data").and_then(Value::as_object) else {
        return VideoSourceResolution::NotFound;
    };

    let direct = extract_video_info_list_map_url(data, parsed.requested_video_id.as_deref());
    if direct.is_terminal() {
        return direct;
    }

    for model in &parsed.models {
        let source = extract_video_model_url(model);
        if source.is_terminal() {
            return source;
        }
    }
    VideoSourceResolution::NotFound
}

fn extract_video_info_list_map_url(
    data: &Map<String, Value>,
    requested_video_id: Option<&str>,
) -> VideoSourceResolution {
    let Some(video_map) = data.get("video_info_list_map").and_then(|v| v.as_object()) else {
        return VideoSourceResolution::NotFound;
    };

    let video_list = match requested_video_id.filter(|id| !id.is_empty()) {
        Some(video_id) => video_map.get(video_id).and_then(Value::as_array),
        None => video_map
            .values()
            .find_map(|value| value.as_array().filter(|entries| !entries.is_empty())),
    };
    let Some(video_list) = video_list else {
        return VideoSourceResolution::NotFound;
    };
    if video_list.is_empty() {
        return VideoSourceResolution::NotFound;
    }
    let Some(video_info) = video_list[0].as_object() else {
        return VideoSourceResolution::NotFound;
    };
    let Some(play_info_list) = video_info.get("play_info_list").and_then(|v| v.as_array()) else {
        return VideoSourceResolution::NotFound;
    };
    extract_video_list_source(play_info_list)
}

/// The episode's `vertical` flag from a multi_video_model response.
///
/// Official models it as `com.bytedance.rpc.model.VideoInfo.vertical` (a
/// `short`) on each entry of `data.video_info_list_map`; the short-drama page
/// shows 「全屏观看」 only when `!saasVideoData.isVertical()`
/// (`wp3/o1.java:301-347`, data copied from `EpisodeInfo.vertical` in
/// `th3/e.java:95`). `None` means the response carried no field at all — the
/// caller then leaves the client's old behaviour alone.
fn episode_vertical_value(resp: &Value, requested_video_id: Option<&str>) -> Option<bool> {
    let data = resp.get("data")?.as_object()?;
    if let Some(video_id) = requested_video_id.filter(|id| !id.is_empty()) {
        if let Some(group) = data.get("1004").and_then(Value::as_object) {
            return group
                .get(video_id)
                .and_then(Value::as_object)
                .and_then(|entry| entry.get("vertical"))
                .and_then(vertical_flag);
        }
        if let Some(entry) = data.get(video_id).and_then(Value::as_object) {
            return entry.get("vertical").and_then(vertical_flag);
        }
        if let Some(entries) = data
            .get("video_info_list_map")
            .and_then(Value::as_object)
            .and_then(|map| map.get(video_id))
            .and_then(Value::as_array)
        {
            return entries
                .iter()
                .find_map(|entry| entry.get("vertical").and_then(vertical_flag));
        }
        return None;
    }
    if let Some(found) = data.get("vertical").and_then(vertical_flag) {
        return Some(found);
    }
    if let Some(video_map) = data.get("video_info_list_map").and_then(|v| v.as_object()) {
        for list in video_map.values() {
            let Some(arr) = list.as_array() else { continue };
            for entry in arr {
                if let Some(found) = entry.get("vertical").and_then(vertical_flag) {
                    return Some(found);
                }
            }
        }
    }
    // Shortplay shape: `data.<vid>` is the VideoInfo itself (beside its
    // `video_model` string), so the flag sits one level up from the quality
    // list rather than in `video_info_list_map`.
    for value in data.values() {
        if let Some(found) = value.get("vertical").and_then(vertical_flag) {
            return Some(found);
        }
    }
    None
}

#[cfg(test)]
fn episode_vertical(raw: &[u8]) -> Option<bool> {
    episode_vertical_value(&serde_json::from_slice::<Value>(raw).ok()?, None)
}

/// Lenient `vertical` decoding: upstream may send bool, 0/1, or "true"/"1".
fn vertical_flag(value: &Value) -> Option<bool> {
    match value {
        Value::Bool(flag) => Some(*flag),
        Value::Number(number) => number.as_i64().map(|v| v != 0),
        Value::String(text) => match text.trim().to_ascii_lowercase().as_str() {
            "true" | "1" => Some(true),
            "false" | "0" => Some(false),
            _ => None,
        },
        _ => None,
    }
}

fn resolve_video_source_direct(parsed: &ParsedVideoResponse) -> VideoSourceResolution {
    let mut codec_rejected = false;
    for model in &parsed.models {
        match extract_shortplay_video_model_source(model) {
            VideoSourceResolution::Found(url, key) => {
                return VideoSourceResolution::Found(url, key);
            }
            VideoSourceResolution::CodecRejected => codec_rejected = true,
            VideoSourceResolution::NotFound => {}
        }
    }
    // The legacy raw extractor must not run for a model whose own list cannot be
    // decoded locally (encrypted array without a usable seed) or is bytevc2-only
    // while a fallback door exists: it would hand back an undecodable `main_url`
    // and skip the fallback entirely (`fallback_rejection_requires_a_conclusive_codec_decision`).
    let defer = parsed.models.iter().any(|model| {
        model_needs_fallback(model)
            && (model_is_encrypted_without_seed(model) || model_primary_rejected_only(model))
    });
    if !defer {
        if let VideoSourceResolution::Found(url, key) = extract_parsed_video_url(parsed) {
            return VideoSourceResolution::Found(url, key);
        }
    }
    // Keep a shortplay codec rejection terminal when no fallback door exists.
    // When a door exists the caller's fallback resolution owns the verdict, and
    // a plain `CodecRejected` here would short-circuit it. A compatible primary
    // already returned `Found` above, so a rejection never hides a playable
    // model.
    if codec_rejected && !defer {
        VideoSourceResolution::CodecRejected
    } else {
        VideoSourceResolution::NotFound
    }
}

async fn resolve_video_source_fallback_status(
    ctx: &Ctx,
    video_id: &str,
    source: &str,
    parsed: &ParsedVideoResponse,
    fallback_bodies: Option<&FallbackBodyCache>,
    deadline: Instant,
    transcodes_bytevc2: bool,
) -> FallbackResolution {
    let mut codec_rejected = false;
    let mut conclusive = true;
    let mut attempted_fallback = false;
    for model in &parsed.models {
        let fallback_url = fallback_api_url(model);
        if fallback_url.is_empty() {
            continue;
        }
        attempted_fallback = true;
        match resolve_fallback_body(
            ctx,
            video_id,
            source,
            &fallback_url,
            fallback_bodies,
            deadline,
            transcodes_bytevc2,
        )
        .await
        {
            FallbackBody::Found(url, key) => return FallbackResolution::Found(url, key),
            FallbackBody::Rejected => codec_rejected = true,
            // A door that yielded nothing decodable while H.265 was never
            // ruled out keeps the request retryable; a later model may still
            // carry a playable source.
            FallbackBody::NoSource => conclusive = false,
        }
    }
    if !codec_rejected && !attempted_fallback {
        match extract_parsed_video_url(parsed) {
            VideoSourceResolution::Found(url, key) => {
                return FallbackResolution::Found(url, key);
            }
            VideoSourceResolution::CodecRejected => codec_rejected = true,
            VideoSourceResolution::NotFound => {}
        }
    }
    if !conclusive {
        FallbackResolution::Inconclusive
    } else if codec_rejected {
        FallbackResolution::CodecRejected
    } else {
        FallbackResolution::NotFound
    }
}

/// The verdict of one `fallback_api` door: a decodable source, a terminal
/// unsupported-codec rejection, or nothing conclusive.
enum FallbackBody {
    Found(String, Vec<u8>),
    Rejected,
    NoSource,
}

/// Turns one `fallback_api` door into a verdict for
/// `resolve_video_source_fallback_status`. A playable original body wins
/// immediately; only a rejected or empty original asks the same endpoint for its
/// H.265 variant. A transport/parse/deadline failure retrieving H.265 is not a
/// statement about the codec: it returns [`FallbackBody::NoSource`] so the
/// request stays retryable. Only inspected bodies can be
/// [`FallbackBody::Rejected`].
async fn resolve_fallback_body(
    ctx: &Ctx,
    video_id: &str,
    source: &str,
    fallback_url: &str,
    fallback_bodies: Option<&FallbackBodyCache>,
    deadline: Instant,
    transcodes_bytevc2: bool,
) -> FallbackBody {
    // Fetch (or reuse a cached) original door. A cached H.265 body is read
    // below, not here, so the original verdict is always the real one.
    let original_cache_key = fallback_url.to_string();
    let cached_original = fallback_bodies.and_then(|cache| {
        let cache = cache.lock().unwrap_or_else(|error| error.into_inner());
        cache.get(&original_cache_key).cloned()
    });
    let original = match cached_original {
        Some(data) => data,
        None if Instant::now() < deadline => {
            match fetch_fallback_video_info(ctx, video_id, source, &original_cache_key, deadline)
                .await
            {
                Ok(data) => Arc::new(data),
                // Transport/parse/deadline failure: retryable, not a verdict.
                Err(_) => return FallbackBody::NoSource,
            }
        }
        None => return FallbackBody::NoSource,
    };
    let primary_outcome = extract_fallback_video_source(original.as_ref());
    if let VideoSourceResolution::Found(url, key) = primary_outcome {
        cache_fallback_body(fallback_bodies, Some(fallback_url), Some(original));
        return FallbackBody::Found(url, key);
    }
    // 自带转码器的调用方需要这个刚被编码门拒掉的正文:留在它自己的键下,
    // 最后一次尝试就能直接从里面取档,不必二次请求。下面 H.265 门用的是
    // 另一个键,所以这份缓存遮不住它。
    if transcodes_bytevc2 {
        if let Some(cache) = fallback_bodies {
            let mut cache = cache.lock().unwrap_or_else(|error| error.into_inner());
            cache
                .entry(original_cache_key.clone())
                .or_insert_with(|| original.clone());
        }
    }
    let primary_rejected = matches!(primary_outcome, VideoSourceResolution::CodecRejected);
    let Some(alt) = h265_fallback_url(fallback_url) else {
        // No `codec_type` to rewrite: only the original body could decide.
        return if primary_rejected {
            FallbackBody::Rejected
        } else {
            FallbackBody::NoSource
        };
    };
    let fetched = {
        let cached = fallback_bodies.and_then(|cache| {
            let cache = cache.lock().unwrap_or_else(|error| error.into_inner());
            cache.get(&alt).cloned()
        });
        match cached {
            Some(data) => Some(data),
            None if Instant::now() < deadline => {
                match fetch_fallback_video_info(ctx, video_id, source, &alt, deadline).await {
                    Ok(data) => Some(Arc::new(data)),
                    // Transport/parse/deadline failure getting H.265: never a
                    // conclusion about the codec, even if the original rejected.
                    Err(_) => return FallbackBody::NoSource,
                }
            }
            None => return FallbackBody::NoSource,
        }
    };
    // Every failure branch above returned, so the fetch produced a body.
    let Some(fetched) = fetched else {
        return FallbackBody::NoSource;
    };
    let h265_outcome = extract_fallback_video_source(fetched.as_ref());
    match h265_outcome {
        VideoSourceResolution::Found(url, key) => {
            cache_fallback_body(fallback_bodies, Some(&alt), Some(fetched));
            FallbackBody::Found(url, key)
        }
        // Both doors were inspected and neither carries a decodable codec.
        VideoSourceResolution::CodecRejected => FallbackBody::Rejected,
        // A missing/undecodable H.265 body is not proof the codec is
        // unsupported: keep it retryable. Only an inspected body that the codec
        // gate itself rejects is terminal.
        VideoSourceResolution::NotFound => FallbackBody::NoSource,
    }
}

/// Stores one fetched `fallback_api` body under the endpoint URL it actually
/// answered, but only when it carries a decodable tier. A bytevc2-only body is
/// left uncached so the H.265 door of the same endpoint is still tried later in
/// the request instead of being shadowed by an unusable body.
fn cache_fallback_body(
    cache: Option<&FallbackBodyCache>,
    url: Option<&str>,
    data: Option<Arc<Map<String, Value>>>,
) {
    let (Some(cache), Some(url), Some(data)) = (cache, url, data) else {
        return;
    };
    if !fallback_body_is_cacheable(data.as_ref()) {
        return;
    }
    let mut cache = cache.lock().unwrap_or_else(|error| error.into_inner());
    cache.entry(url.to_string()).or_insert(data);
}

fn model_needs_fallback(model: &Map<String, Value>) -> bool {
    !fallback_api_url(model).is_empty()
}

/// True when the model's own `video_list` is the encrypted array shape and there
/// is no *usable* seed to decrypt it. A non-empty string that fails base64
/// decoding is no better than a missing seed: the shortplay extractor drops it
/// via `audio_b64_decode(..).ok()` too, so the two must agree.
fn model_is_encrypted_without_seed(model: &Map<String, Value>) -> bool {
    let usable_seed = model
        .get("key_seed")
        .and_then(Value::as_str)
        .filter(|seed| !seed.is_empty())
        .and_then(|seed| audio_b64_decode(seed).ok())
        .is_some();
    video_model_encrypted(model) && !usable_seed
}

fn primary_variant_class(info: &Map<String, Value>) -> PrimaryVariantClass {
    let playable_url = ["main_url", "backup_url", "backup_url_1", "play_url"]
        .iter()
        .filter_map(|key| info.get(*key).and_then(Value::as_str))
        .any(|url| !url.trim().is_empty());
    if !playable_url {
        PrimaryVariantClass::None
    } else if video_quality_score(info).is_some() {
        PrimaryVariantClass::Compatible
    } else {
        PrimaryVariantClass::UnsupportedCodec
    }
}

fn primary_variant_classes(model: &Map<String, Value>) -> Vec<PrimaryVariantClass> {
    let mut classes = Vec::new();
    let mut push = |item: &Value| {
        if let Some(info) = item.as_object() {
            classes.push(primary_variant_class(info));
        } else if let Some(entries) = item.as_array() {
            for entry in entries {
                if let Some(info) = entry.as_object() {
                    classes.push(primary_variant_class(info));
                }
            }
        }
    };
    match model.get("video_list") {
        Some(Value::Object(video_list)) => video_list.values().for_each(&mut push),
        Some(Value::Array(video_list)) => video_list.iter().for_each(&mut push),
        _ => {}
    }
    classes
}

/// True when the model's own `video_list` carries at least one variant and every
/// entry is codec-rejected. Works for both `video_list` shapes, unlike
/// [`video_model_encrypted`] which only reads the array form. The primary
/// resolution and the H.265 fallback both use it so a pure-VVC list is only a
/// terminal verdict after the fallback door has been tried.
fn model_primary_rejected_only(model: &Map<String, Value>) -> bool {
    let classes = primary_variant_classes(model);
    !classes.is_empty()
        && classes
            .iter()
            .all(|class| *class == PrimaryVariantClass::UnsupportedCodec)
}

async fn resolve_video_source_until(
    ctx: &Ctx,
    video_id: &str,
    source: &str,
    parsed: &ParsedVideoResponse,
    fallback_bodies: &FallbackBodyCache,
    deadline: Instant,
    transcodes_bytevc2: bool,
) -> VideoSourceResolution {
    let direct = resolve_video_source_direct(parsed);
    if matches!(direct, VideoSourceResolution::Found(_, _)) {
        return direct;
    }
    match resolve_video_source_fallback_status(
        ctx,
        video_id,
        source,
        parsed,
        Some(fallback_bodies),
        deadline,
        transcodes_bytevc2,
    )
    .await
    {
        FallbackResolution::Found(url, key) => VideoSourceResolution::Found(url, key),
        FallbackResolution::CodecRejected => VideoSourceResolution::CodecRejected,
        FallbackResolution::Inconclusive => VideoSourceResolution::NotFound,
        FallbackResolution::NotFound => {
            if matches!(direct, VideoSourceResolution::CodecRejected) {
                VideoSourceResolution::CodecRejected
            } else {
                VideoSourceResolution::NotFound
            }
        }
    }
}

fn extract_shortplay_video_model_source(model: &Map<String, Value>) -> VideoSourceResolution {
    let key_seed = model
        .get("key_seed")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .and_then(|s| audio_b64_decode(s).ok());
    let encrypted_without_seed = video_model_encrypted(model) && key_seed.is_none();
    let resolve = |info: &Map<String, Value>| {
        if encrypted_without_seed {
            None
        } else {
            decrypt_variant_entry(info, key_seed.as_deref())
        }
    };
    match model.get("video_list") {
        Some(Value::Object(video_list)) => select_video_source(video_list.values(), resolve),
        Some(Value::Array(video_list)) => select_video_source(video_list.iter(), resolve),
        _ => VideoSourceResolution::NotFound,
    }
}

/// Decrypts one `video_list` entry into a playable (url, content key) pair.
/// Shared by the best-stream selector and the multi-variant listing so both
/// apply the same URL decryption and per-variant spade key derivation.
/// `key_seed` is the model-level decoded seed bytes shared by every variant.
fn decrypt_variant_entry(
    info: &Map<String, Value>,
    key_seed: Option<&[u8]>,
) -> Option<(String, Vec<u8>)> {
    let mut unresolved = None;
    for field in ["main_url", "backup_url", "backup_url_1", "play_url"] {
        let Some(raw_url) = info.get(field).and_then(Value::as_str) else {
            continue;
        };
        let mut raw_url = raw_url.trim().to_string();
        // `main_url` 有两种形态，不能一律先解一层 base64：
        //   1) base64 包着的明文地址（解码后以 `http` 开头）；
        //   2) spade 密文（base64 解出来以 a8 00 01 00 开头），要用 key_seed 解。
        // 旧实现无条件先解一层，把第 2 种毁成了不可再解的字节串——实测
        // 2026-10-12：fallback 列表（含 1080p 那一档）全部解不出来，面板因此
        // 拿到一个不是 URL 的垃圾串。这里只认第 1 种，第 2 种把**原始 base64**
        // 交给 decrypt_spade_url 自己再解一层。
        if !raw_url.is_empty() && !playable_url_text(&raw_url) {
            if let Ok(dec) = audio_b64_decode(&raw_url) {
                if dec.starts_with(b"http") {
                    raw_url = String::from_utf8_lossy(&dec).into_owned();
                }
            }
        }
        let url = if playable_url_text(&raw_url) {
            raw_url
        } else if let Some(key_seed) = key_seed {
            decrypt_spade_url(&raw_url, key_seed)
        } else {
            continue;
        };
        if playable_url_text(&url) {
            return Some((url, derive_variant_content_key(info)));
        }
        if !url.is_empty() && unresolved.is_none() {
            unresolved = Some(url);
        }
    }
    unresolved.map(|url| (url, derive_variant_content_key(info)))
}

/// The CENC key fixture may sit at the entry root or inside `encrypt_info`
/// (the HAR batch response uses the latter).
fn derive_variant_content_key(info: &Map<String, Value>) -> Vec<u8> {
    let spade_a = info
        .get("spade_a")
        .and_then(Value::as_str)
        .or_else(|| {
            info.get("encrypt_info")
                .and_then(Value::as_object)
                .and_then(|encrypt| encrypt.get("spade_a"))
                .and_then(Value::as_str)
        })
        .unwrap_or("");
    derive_spade_content_key(spade_a)
}

/// Display name for a variant height, mirroring the official mapping
/// (`zj3/b.java:76-99`): 360P/480P/540P/720P/1080P. The official panel maps
/// TwoK/FourK to an empty label, but the engine enum carries them
/// (`ttvideoengine/Resolution.java`), so taller variants use 2K/4K instead of
/// rendering a blank row.
fn variant_display_name(height: i64) -> String {
    if height <= 0 {
        return String::new();
    }
    if height <= 360 {
        "360P".to_string()
    } else if height <= 480 {
        "480P".to_string()
    } else if height <= 540 {
        "540P".to_string()
    } else if height <= 720 {
        "720P".to_string()
    } else if height <= 1080 {
        "1080P".to_string()
    } else if height <= 1440 {
        "2K".to_string()
    } else {
        "4K".to_string()
    }
}

/// Every playable variant in the v5 model, best-quality first
/// (official panel lists resolutions high→low,
/// `ShortSeriesMorePanelDialogV2$d$C0025d.a()` with `CollectionsKt.reversed`).
/// The bytevc2 gate applies unchanged: rejected codecs never become variants.
///
/// The model's own `video_list` and `fallback_api` list are merged. Returns
/// `[]` when neither yields a playable variant; the client then hides the
/// quality row (official `oi3/k.P()` gate). The counters ride alongside so a
/// log line can say whether upstream sent one entry or sent five and our gates
/// kept one (`quality_count` alone has no denominator).
async fn extract_stream_variants(
    ctx: &Ctx,
    video_id: &str,
    parsed: &ParsedVideoResponse,
    fallback_bodies: &FallbackBodyCache,
    primary_url: &str,
    source_trace: (u64, &str),
    deadline: Instant,
) -> (Vec<Value>, VariantCounts) {
    let (source_trace_id, source) = source_trace;
    let trace_started = Instant::now();
    let mut scored = Vec::new();
    let mut batches: Vec<VariantCounts> = Vec::new();
    let mut fallback_requests = Vec::new();
    let mut seen_fallback_urls = HashSet::new();
    let mut local_tiers = 0;
    let mut fallback_models = 0;
    for (model_id, model) in parsed.models.iter().enumerate() {
        // NOTE: 不用 video_model_encrypted() 做前置——它只认数组形状的
        // video_list;实测漫剧(series 7686494169098898456)的 video_list 是
        // object 且未标 encrypt,但每档照常带 spade_a/kid,选流门照常适用。
        let batch = variant_rows_scored_any(
            model.get("video_list"),
            model
                .get("key_seed")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .and_then(|s| audio_b64_decode(s).ok()),
        );
        local_tiers += playable_variant_tier_count(&batch.rows);
        batches.push(batch.counts);
        scored.extend(batch.rows);
        let fallback_url = fallback_api_url(model);
        if !fallback_url.is_empty() && seen_fallback_urls.insert(fallback_url) {
            fallback_models += 1;
            let fallback_cache = fallback_bodies.clone();
            fallback_requests.push(Box::pin(async move {
                let (batch, from_cache) =
                    fallback_variant_rows(ctx, video_id, source, model, &fallback_cache, deadline)
                        .await;
                (model_id, from_cache, batch)
            }));
        }
    }
    log::info!(
        "stream trace request={source_trace_id} source={source} event=variants_body elapsed_ms={} playable_tiers={local_tiers} fallback_models={fallback_models}",
        trace_started.elapsed().as_millis(),
    );
    for (model_id, from_cache, batch) in futures::future::join_all(fallback_requests).await {
        log::info!(
            "stream trace request={source_trace_id} source={source} model={model_id} event=variants_fallback elapsed_ms={} from_cache={from_cache} playable_tiers={}",
            trace_started.elapsed().as_millis(),
            playable_variant_tier_count(&batch.rows),
        );
        batches.push(batch.counts);
        scored.extend(batch.rows);
    }
    prioritize_primary_variant(&mut scored, primary_url);
    tally_variants(scored, &batches)
}

/// The model's `fallback_api` list as scored rows; empty when the model has no
/// fallback URL or it cannot be fetched before the metadata deadline.
async fn fallback_variant_rows(
    ctx: &Ctx,
    video_id: &str,
    source: &str,
    model: &Map<String, Value>,
    cache: &FallbackBodyCache,
    deadline: Instant,
) -> (VariantBatch, bool) {
    let fallback_url = fallback_api_url(model);
    if fallback_url.is_empty() {
        // 多数模型本来就没有这一条,不是异常。
        return (VariantBatch::default(), false);
    }
    // The primary resolution stores the endpoint it actually read under its own
    // URL, which is the H.265 door when the original list was bytevc2-only.
    // Consult that key before the original so a successful fallback is reused
    // instead of re-fetching the original door (and vice versa).
    let h265_url = h265_fallback_url(&fallback_url);
    let cached = {
        let cache_guard = cache.lock().unwrap_or_else(|error| error.into_inner());
        h265_url
            .as_deref()
            .and_then(|alt| {
                cache_guard
                    .get(alt)
                    .cloned()
                    .map(|data| (alt.to_string(), data))
            })
            .or_else(|| {
                cache_guard
                    .get(&fallback_url)
                    .cloned()
                    .map(|data| (fallback_url.clone(), data))
            })
    };
    if let Some((_, cached_body)) = cached {
        let batch = fallback_rows_from_body(cached_body.as_ref());
        // Only a body that already carries a decodable tier is a usable cache
        // hit; a cached VVC-only body (kept for other reasons) must not hide the
        // H.265 door.
        if playable_variant_tier_count(&batch.rows) > 0 {
            return (batch, true);
        }
    }
    if Instant::now() >= deadline {
        return (VariantBatch::default(), false);
    }
    let original = match fetch_fallback_video_info(ctx, video_id, source, &fallback_url, deadline)
        .await
    {
        Ok(fallback_data) => Arc::new(fallback_data),
        Err(_) => {
            // 有地址却拉不到,是这一档列表整片消失的另一种静默路径。
            log::warn!("video {video_id}: {source} fallback_api fetch failed (quality tiers lost)");
            return (VariantBatch::default(), false);
        }
    };
    // The original body is the first source of tiers. Only when it yields
    // nothing decodable do we ask the same endpoint for its H.265 variant,
    // which is where a bytevc2-only episode keeps the real quality ladder.
    if fallback_body_is_cacheable(original.as_ref()) {
        let mut cache_guard = cache.lock().unwrap_or_else(|error| error.into_inner());
        cache_guard
            .entry(fallback_url)
            .or_insert_with(|| original.clone());
        return (fallback_rows_from_body(original.as_ref()), false);
    }
    if let Some(alt) = h265_url {
        if Instant::now() < deadline {
            if let Ok(h265_data) =
                fetch_fallback_video_info(ctx, video_id, source, &alt, deadline).await
            {
                let h265_data = Arc::new(h265_data);
                if fallback_body_is_cacheable(h265_data.as_ref()) {
                    let mut cache_guard = cache.lock().unwrap_or_else(|error| error.into_inner());
                    cache_guard.entry(alt).or_insert_with(|| h265_data.clone());
                    return (fallback_rows_from_body(h265_data.as_ref()), false);
                }
            }
        }
    }
    (fallback_rows_from_body(original.as_ref()), false)
}

fn fallback_rows_from_body(fallback_data: &Map<String, Value>) -> VariantBatch {
    let list = fallback_data
        .get("video_info")
        .and_then(|v| v.get("data"))
        .and_then(|v| v.as_object());
    let key_seed = list
        .and_then(|d| d.get("key_seed"))
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .and_then(|s| audio_b64_decode(s).ok());
    let list = list.and_then(|d| d.get("video_list"));
    variant_rows_scored_any(list, key_seed)
}

/// Whether a fallback body is worth caching under its endpoint URL: it must
/// yield at least one playable, codec-compatible tier. A bytevc2-only body is
/// deliberately left uncached so the H.265 door of the same endpoint is still
/// tried later in the request instead of being hidden by a poisoned cache
/// entry.
fn fallback_body_is_cacheable(fallback_data: &Map<String, Value>) -> bool {
    let batch = fallback_rows_from_body(fallback_data);
    playable_variant_tier_count(&batch.rows) > 0
        && batch.rows.iter().all(|(_, row)| {
            row.get("url")
                .and_then(Value::as_str)
                .is_some_and(|url| !url.is_empty())
        })
}

/// Why an entry in an upstream variant list never became a playable tier.
/// Counts only: this rides in a log line that gets pasted around, so it must
/// never carry a url, a body, a signature, a key or a device identifier.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
struct VariantDropCounts {
    /// `video_quality_score` returned `None`; bytevc2 is the only such codec
    /// (`CRIT-004`: no decoder on the playback path).
    bytevc2: usize,
    /// `decrypt_variant_entry` found no playable url in any url field.
    no_url: usize,
    /// No usable width/height pair, so no quality name exists to show.
    no_meta: usize,
    /// Folded away by the merge: the resolution name or the url was already
    /// claimed by an earlier row.
    duplicate: usize,
}

impl VariantDropCounts {
    fn total(&self) -> usize {
        self.bytevc2 + self.no_url + self.no_meta + self.duplicate
    }

    /// Compact `bytevc2:3,no_url:0,no_meta:0,dup:1` for the trace line.
    fn summary(&self) -> String {
        format!(
            "bytevc2:{},no_url:{},no_meta:{},dup:{}",
            self.bytevc2, self.no_url, self.no_meta, self.duplicate
        )
    }
}

/// What the variant extraction did with a request's entries. `kept + dropped`
/// must equal `raw_entries`, which is the denominator `quality_count` lacked:
/// without it a log cannot tell "upstream sent one entry" from "upstream sent
/// five and our codec/metadata gates kept one".
///
/// For a single list batch `kept` is pre-merge; `tally_variants` recomputes it
/// for the whole request, so a batch's `kept` is informational only.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
struct VariantCounts {
    raw_entries: usize,
    kept: usize,
    dropped: VariantDropCounts,
}

/// One upstream `video_list` / `fallback_api` list: the rows it yielded plus
/// the counters that explain every entry it was handed.
#[derive(Debug, Default)]
struct VariantBatch {
    rows: Vec<(i64, Value)>,
    counts: VariantCounts,
}

/// Folds the per-list counters into one request-level tally and returns the
/// final rows. Pure: no network, no `Ctx`, so the async path only reports what
/// this returns and a test can drive the same code with fixtures.
fn tally_variants(
    scored: Vec<(i64, Value)>,
    batches: &[VariantCounts],
) -> (Vec<Value>, VariantCounts) {
    let mut counts = VariantCounts::default();
    for batch in batches {
        counts.raw_entries += batch.raw_entries;
        counts.dropped.bytevc2 += batch.dropped.bytevc2;
        counts.dropped.no_url += batch.dropped.no_url;
        counts.dropped.no_meta += batch.dropped.no_meta;
    }
    let (rows, duplicates) = merge_variant_rows_counted(scored);
    counts.dropped.duplicate = duplicates;
    counts.kept = rows.len();
    debug_assert_eq!(
        counts.kept + counts.dropped.total(),
        counts.raw_entries,
        "every upstream variant entry must be kept or explained: {counts:?}"
    );
    (rows, counts)
}

fn playable_variant_tier_count(rows: &[(i64, Value)]) -> usize {
    rows.iter()
        .filter(|(_, row)| {
            row.get("name")
                .and_then(Value::as_str)
                .is_some_and(|name| !name.is_empty())
        })
        .count()
}

fn prioritize_primary_variant(scored: &mut Vec<(i64, Value)>, primary_url: &str) {
    let Some(index) = scored
        .iter()
        .position(|(_, row)| row.get("url").and_then(Value::as_str) == Some(primary_url))
    else {
        return;
    };
    let primary = scored.remove(index);
    scored.insert(0, primary);
}

/// Ranks rows best-first and keeps one row per resolution and URL. A row that
/// passes both checks claims both keys; rejected aliases must not consume a key
/// needed by a later real stream. The panel matches the current tier by URL, so
/// duplicate URLs would highlight multiple rows.
/// Test-facing face of the counted merge. The production path needs the
/// duplicate count, so only the tests keep the bare-row form.
#[cfg(test)]
fn merge_variant_rows(scored: Vec<(i64, Value)>) -> Vec<Value> {
    merge_variant_rows_counted(scored).0
}

/// Ranks rows best-first and keeps one row per resolution and URL. A row that
/// passes both checks claims both keys; rejected aliases must not consume a key
/// needed by a later real stream. The panel matches the current tier by URL, so
/// duplicate URLs would highlight multiple rows.
///
/// Also reports how many rows it folded away so the trace can account for every
/// entry. Every fold-away is counted as a duplicate, which keeps
/// `kept + dropped == raw_entries` exact: `variant_rows_from_entries` already
/// drops nameless and url-less entries, so a row that cannot claim both keys can
/// only be a repeat of an earlier one.
fn merge_variant_rows_counted(scored: Vec<(i64, Value)>) -> (Vec<Value>, usize) {
    let mut seen_names: HashSet<String> = HashSet::new();
    let mut seen_urls: HashSet<String> = HashSet::new();
    let mut out: Vec<(i64, Value)> = Vec::with_capacity(scored.len());
    let mut duplicates = 0;
    for (score, row) in scored {
        let Some(name) = row
            .get("name")
            .and_then(Value::as_str)
            .filter(|name| !name.is_empty())
        else {
            duplicates += 1;
            continue;
        };
        let Some(url) = row
            .get("url")
            .and_then(Value::as_str)
            .filter(|url| !url.is_empty())
        else {
            duplicates += 1;
            continue;
        };
        let name = name.to_string();
        let url = url.to_string();
        if seen_names.contains(&name) || seen_urls.contains(&url) {
            duplicates += 1;
            continue;
        }
        seen_names.insert(name);
        seen_urls.insert(url);
        out.push((score, row));
    }
    out.sort_by_key(|(score, _)| std::cmp::Reverse(*score));
    (out.into_iter().map(|(_, row)| row).collect(), duplicates)
}

/// 把一份响应的**外壳**压成一行：顶层键名、`data` 的类型、`code`/`Code`、
/// `message`/`Message` 与 `BaseResp`。
///
/// 只记键名、类型、状态码与上游消息（截断），**不记 `data` 里的值**：值里可能是带签名的
/// URL 与令牌，而这份日志会被导出给人看。上游拒绝时只给 `110001` 这类通用码，把外壳与
/// 它给的原话留在日志里，是下一次"某一档无声消失"唯一能查的线索。
fn body_envelope(resp: &Value) -> String {
    let keys = resp
        .as_object()
        .map(|map| map.keys().cloned().collect::<Vec<_>>())
        .unwrap_or_default();
    let mut line = format!(
        "keys={keys:?} data={} code={} message={}",
        json_type_of(resp.get("data")),
        envelope_scalar(resp, &["code", "Code"]),
        envelope_scalar(resp, &["message", "Message"]),
    );
    if let Some(base) = resp.get("BaseResp") {
        line.push_str(&format!(" BaseResp={}", truncated(base, 240)));
    }
    line
}

/// 按候选键名取一个标量并渲染成短字符串，都取不到给 `-`。
fn envelope_scalar(resp: &Value, names: &[&str]) -> String {
    for name in names {
        match resp.get(*name) {
            Some(Value::String(text)) => return text.chars().take(120).collect(),
            Some(Value::Null) | None => continue,
            Some(other) => return other.to_string(),
        }
    }
    "-".to_string()
}

/// 把一段 JSON 压成一行并截断，避免错误包里的长文案把日志撑爆。
fn truncated(value: &Value, limit: usize) -> String {
    let text = value.to_string();
    if text.chars().count() <= limit {
        text
    } else {
        format!("{}…", text.chars().take(limit).collect::<String>())
    }
}

/// JSON 值的类型标签，`absent` 表示键根本不在。
fn json_type_of(value: Option<&Value>) -> &'static str {
    match value {
        None => "absent",
        Some(Value::Null) => "null",
        Some(Value::Bool(_)) => "bool",
        Some(Value::Number(_)) => "number",
        Some(Value::String(_)) => "string",
        Some(Value::Array(_)) => "array",
        Some(Value::Object(_)) => "object",
    }
}

/// Builds the variant rows from one `video_list` object, keeping the quality
/// score so callers can merge several upstream lists before ranking them.
#[cfg(test)]
fn variant_rows_scored(
    video_list: Option<&Map<String, Value>>,
    key_seed: Option<Vec<u8>>,
) -> Vec<(i64, Value)> {
    variant_rows_scored_with_counts(video_list, key_seed).rows
}

/// Counting face of [`variant_rows_scored`]: same rows, plus the counters that
/// explain every entry the list handed us.
#[cfg(test)]
fn variant_rows_scored_with_counts(
    video_list: Option<&Map<String, Value>>,
    key_seed: Option<Vec<u8>>,
) -> VariantBatch {
    let entries: Vec<(String, &Map<String, Value>)> = video_list
        .into_iter()
        .flat_map(|list| {
            list.iter()
                .filter_map(|(slot, value)| value.as_object().map(|info| (slot.clone(), info)))
        })
        .collect();
    variant_rows_from_entries(entries, key_seed)
}

fn variant_rows_scored_any(video_list: Option<&Value>, key_seed: Option<Vec<u8>>) -> VariantBatch {
    let entries: Vec<(String, &Map<String, Value>)> = match video_list {
        Some(Value::Object(list)) => list
            .iter()
            .filter_map(|(slot, value)| value.as_object().map(|info| (slot.clone(), info)))
            .collect(),
        Some(Value::Array(list)) => list
            .iter()
            .enumerate()
            .filter_map(|(index, value)| value.as_object().map(|info| (index.to_string(), info)))
            .collect(),
        _ => return VariantBatch::default(),
    };
    variant_rows_from_entries(entries, key_seed)
}

fn variant_rows_from_entries(
    entries: Vec<(String, &Map<String, Value>)>,
    key_seed: Option<Vec<u8>>,
) -> VariantBatch {
    let mut counts = VariantCounts {
        raw_entries: entries.len(),
        ..Default::default()
    };
    let mut rows: Vec<(i64, Value)> = Vec::with_capacity(entries.len());
    for (slot, info) in entries {
        let w = video_quality_metric(info, &["vwidth"]);
        let h = video_quality_metric(info, &["vheight"]);
        // 档位语义按**短边**:竖屏剧 1280×720 是 720P 而非 2K
        // (官方 Resolution 枚举同样以短边为准)。缺任一边时不能宣称画质。
        let short_edge = if w > 0 && h > 0 { w.min(h) } else { 0 };
        let name = variant_display_name(short_edge);
        // 编码门丢 bytevc2 是**预期行为**(`CRIT-004`:该编码没有解码器),不打点。
        let Some(score) = video_quality_score(info) else {
            counts.dropped.bytevc2 += 1;
            continue;
        };
        let Some((url, key)) = decrypt_variant_entry(info, key_seed.as_deref()) else {
            // 地址解不出来是静默丢**整档**的一类——`4e85437` 修过同款缺陷,且
            // 实测夹具的 `main_url` 形态一向比线上少,缺陷容易被盖住,所以留告警。
            log::warn!("variant {slot} dropped, url undecodable ({w}x{h} {name})");
            counts.dropped.no_url += 1;
            continue;
        };
        if short_edge == 0 {
            // 缺任一边就拼不出画质名,`merge_variant_rows` 只会把它当无名行丢掉。
            // 在入口就归类,`kept + dropped == raw_entries` 才对得上。
            counts.dropped.no_meta += 1;
            continue;
        }
        rows.push((
            score,
            json!({
                "name": name,
                "width": w,
                "height": h,
                "quality_height": short_edge,
                "url": url,
                "key_hex": hex::encode(&key),
            }),
        ));
    }
    rows.sort_by_key(|(score, _)| std::cmp::Reverse(*score));
    counts.kept = rows.len();
    VariantBatch { rows, counts }
}

fn model_from_video_entry(entry: &Map<String, Value>) -> Option<Map<String, Value>> {
    entry
        .get("video_model")
        .and_then(decode_video_model)
        .or_else(|| entry.contains_key("video_list").then(|| entry.clone()))
}

/// Resolves the requested episode first, then falls back to the legacy
/// response shapes used by audio and older video endpoints.
fn video_models(
    data: &Map<String, Value>,
    requested_video_id: Option<&str>,
) -> Vec<Map<String, Value>> {
    if let Some(video_id) = requested_video_id.filter(|id| !id.is_empty()) {
        if let Some(group) = data.get("1004").and_then(Value::as_object) {
            return group
                .get(video_id)
                .and_then(Value::as_object)
                .and_then(model_from_video_entry)
                .into_iter()
                .collect();
        }
        if let Some(model) = data
            .get(video_id)
            .and_then(Value::as_object)
            .and_then(model_from_video_entry)
        {
            return vec![model];
        }
        for group in data.values().filter_map(Value::as_object) {
            if let Some(model) = group
                .get(video_id)
                .and_then(Value::as_object)
                .and_then(model_from_video_entry)
            {
                return vec![model];
            }
        }
        return data
            .get("video_model")
            .and_then(decode_video_model)
            .into_iter()
            .collect();
    }

    data.get("video_model")
        .and_then(decode_video_model)
        .into_iter()
        .chain(
            data.values()
                .filter_map(Value::as_object)
                .filter_map(model_from_video_entry),
        )
        .collect()
}

fn decode_video_model(v: &Value) -> Option<Map<String, Value>> {
    match v {
        Value::Object(m) => Some(m.clone()),
        Value::String(s) => decode_video_model_str(s),
        _ => None,
    }
}

fn extract_video_model_url(model: &Map<String, Value>) -> VideoSourceResolution {
    let Some(video_list) = model.get("video_list").and_then(|v| v.as_array()) else {
        return VideoSourceResolution::NotFound;
    };
    let has_quality_metadata = video_list.iter().any(|item| {
        item.as_object().is_some_and(|info| {
            ["vwidth", "vheight", "bitrate", "real_bitrate", "video_meta"]
                .iter()
                .any(|key| info.contains_key(*key))
        })
    });
    if has_quality_metadata {
        select_video_source(video_list.iter(), |info| decrypt_variant_entry(info, None))
    } else {
        // Legacy arrays without ranking metadata used their last entry.
        select_video_source(video_list.iter().rev(), |info| {
            decrypt_variant_entry(info, None)
        })
    }
}

fn extract_video_list_source(video_list: &[Value]) -> VideoSourceResolution {
    // Preserve the legacy last-entry preference when quality metadata is absent.
    select_video_source(video_list.iter().rev(), |info| {
        ["play_url", "main_url", "backup_url", "backup_url_1"]
            .iter()
            .filter_map(|key| info.get(*key).and_then(|v| v.as_str()))
            .find(|url| !url.is_empty())
            .map(|url| (url.to_string(), Vec::new()))
    })
}

fn video_model_encrypted(model: &Map<String, Value>) -> bool {
    let Some(video_list) = model.get("video_list").and_then(|v| v.as_array()) else {
        return false;
    };
    for item in video_list {
        let Some(info) = item.as_object() else {
            continue;
        };
        let Some(encrypt_info) = info.get("encrypt_info").and_then(|v| v.as_object()) else {
            continue;
        };
        if encrypt_info
            .get("encrypt")
            .and_then(|b| b.as_bool())
            .unwrap_or(false)
        {
            return true;
        }
    }
    false
}

fn fallback_api_url(model: &Map<String, Value>) -> String {
    let mut u = String::new();
    match model.get("fallback_api") {
        Some(Value::Object(f)) => {
            u = f
                .get("fallback_api")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
        }
        Some(Value::String(f)) => {
            if let Ok(Value::Object(m)) = serde_json::from_str::<Value>(f) {
                u = m
                    .get("fallback_api")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string();
            }
            if u.is_empty() {
                u = f.clone();
            }
        }
        _ => {}
    }
    u = u.replace("&stream_type=audio_encrypt", "");
    u = u.replace("?stream_type=audio_encrypt&", "?");
    u
}

/// The same `fallback_api` endpoint re-served as H.265.
///
/// Some 漫剧 episodes only carry `bytevc2` (ByteDance VVC) tiers, and
/// `codec_type=4` in the fallback URL asks for exactly those. No mpv build can
/// decode VVC, but the same endpoint returns `h265_hvc1` tiers when asked for
/// `codec_type=1`. Rewriting that one query parameter is enough to get a
/// playable stream, so parse the parameter instead of matching the raw string.
fn h265_fallback_url(url: &str) -> Option<String> {
    let mut parsed = url::Url::parse(url).ok()?;
    let codec = parsed
        .query_pairs()
        .find_map(|(key, value)| (key == "codec_type").then_some(value.into_owned()));
    match codec.as_deref() {
        None | Some("1") => None,
        Some(_) => {
            let fragment = parsed.fragment().map(str::to_string);
            let pairs: Vec<(String, String)> = parsed
                .query_pairs()
                .map(|(key, value)| (key.into_owned(), value.into_owned()))
                .collect();
            let mut encoded = url::form_urlencoded::Serializer::new(String::new());
            for (key, value) in pairs {
                if key == "codec_type" {
                    encoded.append_pair(&key, "1");
                } else {
                    encoded.append_pair(&key, &value);
                }
            }
            parsed.set_query(Some(&encoded.finish()));
            if let Some(fragment) = fragment {
                parsed.set_fragment(Some(&fragment));
            }
            Some(parsed.into())
        }
    }
}

async fn fetch_fallback_video_info(
    ctx: &Ctx,
    video_id: &str,
    source: &str,
    u: &str,
    deadline: Instant,
) -> Result<Map<String, Value>, FallbackFetchFailure> {
    // JSON response: same 64 MiB cap as every other API call.
    let raw = match tokio::time::timeout_at(
        deadline,
        unsigned_get(
            ctx,
            u,
            FALLBACK_USER_AGENT,
            crate::upstream::http::API_BODY_LIMIT_BYTES,
        ),
    )
    .await
    {
        Ok(Some(raw)) => raw,
        Ok(None) => {
            log::warn!("video {video_id}: {source} fallback_api request failed");
            return Err(FallbackFetchFailure::Retryable);
        }
        Err(_) => {
            log::warn!("video {video_id}: {source} fallback_api request deadline exceeded");
            return Err(FallbackFetchFailure::Retryable);
        }
    };
    if raw.is_empty() {
        log::warn!("video {video_id}: {source} fallback_api empty response body; body_len=0");
        return Err(FallbackFetchFailure::Retryable);
    }
    let root = match serde_json::from_slice::<Value>(&raw) {
        Ok(root) => root,
        Err(error) => {
            log::warn!(
                "video {video_id}: {source} fallback_api response unusable: {error}; body_len={}",
                raw.len()
            );
            return Err(FallbackFetchFailure::Retryable);
        }
    };
    if upstream_response_is_failure(&root) {
        log::warn!(
            "video {video_id}: {source} fallback_api business rejection: {}",
            body_envelope(&root)
        );
        return Err(FallbackFetchFailure::Permanent);
    }
    root.as_object()
        .cloned()
        .ok_or(FallbackFetchFailure::Retryable)
}

fn extract_fallback_video_source(root: &Map<String, Value>) -> VideoSourceResolution {
    let Some(video_info) = root.get("video_info").and_then(|v| v.as_object()) else {
        return VideoSourceResolution::NotFound;
    };
    let Some(data_root) = video_info.get("data").and_then(|v| v.as_object()) else {
        return VideoSourceResolution::NotFound;
    };
    let key_seed = data_root
        .get("key_seed")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .and_then(|s| audio_b64_decode(s).ok());
    // The fallback body may carry the same object or array `video_list` shapes
    // the primary door does; route both through the shared selector so the codec
    // gate applies identically. That selector is what returns `CodecRejected`
    // for a bytevc2-only body, the terminal verdict the H.265 fallback relies on.
    let resolve = |info: &Map<String, Value>| decrypt_variant_entry(info, key_seed.as_deref());
    match data_root.get("video_list") {
        Some(Value::Object(video_list)) => select_video_source(video_list.values(), resolve),
        Some(Value::Array(video_list)) => select_video_source(video_list.iter(), resolve),
        _ => VideoSourceResolution::NotFound,
    }
}

fn select_video_source<'a>(
    variants: impl Iterator<Item = &'a Value>,
    mut resolve: impl FnMut(&Map<String, Value>) -> Option<(String, Vec<u8>)>,
) -> VideoSourceResolution {
    let mut unresolved = VideoSourceResolution::NotFound;
    let entries: Vec<_> = variants.filter_map(Value::as_object).collect();
    let has_quality_metadata = entries.iter().any(|info| {
        ["vwidth", "vheight", "bitrate", "real_bitrate", "video_meta"]
            .iter()
            .any(|field| info.contains_key(*field))
    });
    let mut infos: Vec<_> = entries
        .into_iter()
        .filter_map(|info| match video_quality_score(info) {
            Some(_)
                if has_quality_metadata
                    && (video_quality_metric(info, &["vwidth"]) <= 0
                        || video_quality_metric(info, &["vheight"]) <= 0) =>
            {
                None
            }
            Some(score) => Some((score, info)),
            None => {
                unresolved = VideoSourceResolution::CodecRejected;
                None
            }
        })
        .collect();
    infos.sort_by_key(|(score, _)| std::cmp::Reverse(*score));
    for (_, info) in infos {
        if let Some((url, key)) = resolve(info) {
            if playable_url_text(&url) {
                return VideoSourceResolution::Found(url, key);
            }
        }
    }
    unresolved
}

/// Last resort for a caller that transcodes `bytevc2` itself.
///
/// Only reached once the strict selector has refused every tier of every body
/// this request already holds, so it can only turn a refusal into a stream that
/// was rejected for its codec alone, never in place of one that plays as-is. No
/// extra request: it reads the bodies the request already fetched.
fn transcodable_source(answer: &ResolvedPlaybackModel) -> VideoSourceResolution {
    for model in &answer.parsed.models {
        if let VideoSourceResolution::Found(url, key) =
            extract_transcodable_video_model_source(model)
        {
            return VideoSourceResolution::Found(url, key);
        }
    }
    let bodies: Vec<Arc<Map<String, Value>>> = answer
        .fallback_bodies
        .lock()
        .unwrap_or_else(|error| error.into_inner())
        .values()
        .cloned()
        .collect();
    for body in bodies {
        if let VideoSourceResolution::Found(url, key) =
            extract_transcodable_fallback_source(body.as_ref())
        {
            return VideoSourceResolution::Found(url, key);
        }
    }
    VideoSourceResolution::NotFound
}

/// The model's own list read with the codec gate relaxed to `bytevc2`.
/// URL decryption and content-key derivation use the shared entry extractor.
fn extract_transcodable_video_model_source(model: &Map<String, Value>) -> VideoSourceResolution {
    let key_seed = model
        .get("key_seed")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .and_then(|s| audio_b64_decode(s).ok());
    // CENC encrypts the media, not necessarily its URL. Plain URLs need only
    // the entry's spade content key; encrypted URLs still require key_seed.
    let resolve = |info: &Map<String, Value>| decrypt_variant_entry(info, key_seed.as_deref());
    transcodable_list_source(model.get("video_list"), resolve)
}

/// A `fallback_api` body read with the codec gate relaxed to `bytevc2`.
fn extract_transcodable_fallback_source(root: &Map<String, Value>) -> VideoSourceResolution {
    let Some(data_root) = root
        .get("video_info")
        .and_then(|v| v.get("data"))
        .and_then(|v| v.as_object())
    else {
        return VideoSourceResolution::NotFound;
    };
    let key_seed = data_root
        .get("key_seed")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .and_then(|s| audio_b64_decode(s).ok());
    let resolve = |info: &Map<String, Value>| decrypt_variant_entry(info, key_seed.as_deref());
    transcodable_list_source(data_root.get("video_list"), resolve)
}

/// Picks the best `bytevc2` tier out of either `video_list` shape.
///
/// Ranking is [`video_quality_rank`], and only `bytevc2` entries are kept: a
/// natively decodable tier never reaches here, because the strict pass would
/// have returned it.
fn transcodable_list_source(
    video_list: Option<&Value>,
    mut resolve: impl FnMut(&Map<String, Value>) -> Option<(String, Vec<u8>)>,
) -> VideoSourceResolution {
    let entries: Vec<&Map<String, Value>> = match video_list {
        Some(Value::Object(list)) => list.values().filter_map(Value::as_object).collect(),
        Some(Value::Array(list)) => list.iter().filter_map(Value::as_object).collect(),
        _ => return VideoSourceResolution::NotFound,
    };
    let mut infos: Vec<(i64, &Map<String, Value>)> = entries
        .into_iter()
        .filter(|info| is_bytevc2(info))
        .map(|info| (video_quality_rank(info), info))
        .collect();
    infos.sort_by_key(|(score, _)| std::cmp::Reverse(*score));
    for (_, info) in infos {
        if let Some((url, key)) = resolve(info) {
            if playable_url_text(&url) {
                return VideoSourceResolution::Found(url, key);
            }
        }
    }
    VideoSourceResolution::NotFound
}

/// Newer models keep quality under `video_meta`; older models put it on the entry.
fn video_quality_metric(info: &Map<String, Value>, names: &[&str]) -> i64 {
    let meta = info.get("video_meta").and_then(Value::as_object);
    for source in [meta, Some(info)].into_iter().flatten() {
        for name in names {
            let value = source.get(*name).map(int64_from_any).unwrap_or(0);
            if value > 0 {
                return value;
            }
        }
    }
    0
}

fn video_quality_score(info: &Map<String, Value>) -> Option<i64> {
    // Codec gates mirror the reference short-drama client: bytevc2
    // (H.266-class) has no decoder on the playback path, so a variant that
    // carries it must never win the quality race even as a last resort;
    // H.264 decodes everywhere, so it wins ties at equal quality.
    if is_bytevc2(info) {
        return None;
    }
    Some(video_quality_rank(info))
}

/// Every codec label an upstream entry carries, lowercased into one string:
/// `codec_type` at the entry root and inside `video_meta`, plus `gear_des_key`
/// (which spells the codec in the tier name, `bytevc2_1080p`).
fn video_codec_text(info: &Map<String, Value>) -> String {
    let mut value = String::new();
    if let Some(v) = info.get("codec_type").and_then(|v| v.as_str()) {
        value.push_str(&v.to_lowercase());
    }
    if let Some(meta) = info.get("video_meta").and_then(|v| v.as_object()) {
        if let Some(v) = meta.get("codec_type").and_then(|v| v.as_str()) {
            value.push(' ');
            value.push_str(&v.to_lowercase());
        }
    }
    if let Some(v) = info.get("gear_des_key").and_then(|v| v.as_str()) {
        value.push(' ');
        value.push_str(&v.to_lowercase());
    }
    value
}

/// The ByteDance VVC tier: no playback path decodes it without a client-side
/// transcode, so the strict gate refuses it (`CRIT-004`).
fn is_bytevc2(info: &Map<String, Value>) -> bool {
    video_codec_text(info).contains(BYTEVC2_CODEC)
}

/// Quality rank without the codec gate. H.264 wins ties at equal quality
/// because it decodes everywhere; `bytevc2` loses them, because playing it
/// costs a transcode on top of the bytes it already needs.
fn video_quality_rank(info: &Map<String, Value>) -> i64 {
    let w = video_quality_metric(info, &["vwidth"]);
    let h = video_quality_metric(info, &["vheight"]);
    let b = video_quality_metric(info, &["bitrate", "real_bitrate"]);
    let codec = video_codec_text(info);
    let bonus = if codec.contains("h264") || codec.contains("avc1") {
        1
    } else if codec.contains(BYTEVC2_CODEC) {
        -1
    } else {
        0
    };
    w * 1_000_000_000 + h * 1_000_000 + b + bonus
}

fn int64_from_any(v: &Value) -> i64 {
    match v {
        Value::Number(n) => {
            if let Some(i) = n.as_i64() {
                i
            } else if let Some(u) = n.as_u64() {
                u as i64
            } else {
                n.as_f64().unwrap_or(0.0) as i64
            }
        }
        Value::String(s) => scan_i64(s),
        _ => 0,
    }
}

fn scan_i64(s: &str) -> i64 {
    let t = s.trim();
    let mut chars = t.chars().peekable();
    let mut sign = 1i64;
    match chars.peek() {
        Some('-') => {
            sign = -1;
            chars.next();
        }
        Some('+') => {
            chars.next();
        }
        _ => {}
    }
    let mut digits = String::new();
    while let Some(&c) = chars.peek() {
        if c.is_ascii_digit() {
            digits.push(c);
            chars.next();
        } else {
            break;
        }
    }
    if digits.is_empty() {
        0
    } else {
        digits.parse::<i64>().unwrap_or(0) * sign
    }
}

fn decrypt_spade_url(value: &str, key_seed: &[u8]) -> String {
    if value.is_empty() {
        return String::new();
    }
    let Ok(raw) = audio_b64_decode(value) else {
        return value.to_string();
    };
    if raw.len() < 5 || raw[0] != 168 || raw[2] != 1 || raw[3] != 0 {
        return value.to_string();
    }
    let mut cipher_data = &raw[4..];
    let cipher_len = cipher_data.len() / 16 * 16;
    cipher_data = &cipher_data[..cipher_len];
    if cipher_data.is_empty() {
        return value.to_string();
    }

    let mut h1 = Sha512::new();
    h1.update(key_seed);
    let h1 = h1.finalize();
    let mut seed = Vec::with_capacity(64 + SPADE_CONSTANTS.len());
    seed.extend_from_slice(&h1);
    seed.extend_from_slice(&SPADE_CONSTANTS);
    let mut h2 = Sha512::new();
    h2.update(&seed);
    let h2 = h2.finalize();

    let out = crate::crypto::aes_cbc_decrypt(cipher_data, &h2[..16], &h2[16..32]);
    let out = crate::crypto::pkcs7_unpad(&out, 16);
    String::from_utf8_lossy(out)
        .trim_end_matches('\0')
        .to_string()
}

/// Plain, unsigned GET with an explicit User-Agent. The body is rejected once
/// it exceeds `max_bytes`; callers pass the shared API cap for JSON responses
/// and the per-file video cap for whole-body download fallbacks.
pub(super) async fn unsigned_get(
    ctx: &Ctx,
    url: &str,
    user_agent: &str,
    max_bytes: usize,
) -> Option<Vec<u8>> {
    let req = UpstreamRequest {
        method: Some("GET".to_string()),
        url: url.to_string(),
        body: None,
        headers: vec![("User-Agent".to_string(), user_agent.to_string())],
        no_sign: true,
        pin: None,
    };
    match ctx.up.do_request_capped(&req, max_bytes).await {
        Ok((body, _)) => Some(body),
        Err(_) => None,
    }
}

pub fn register(s: &mut Server) {
    s.add_route("video", handle_video);
}

#[cfg(test)]
#[path = "video/spade_vectors.rs"]
mod spade_vectors;
#[cfg(test)]
#[path = "video/variant_url_shapes.rs"]
mod variant_url_shapes;
#[cfg(test)]
#[path = "video/cenc_sample_fixture/variants.rs"]
mod variants;
