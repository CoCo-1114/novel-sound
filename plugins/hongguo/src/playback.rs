use serde_json::{json, Value};

use crate::crypto::{
    default_device_params, derive_key, decrypt_spade_url, gzip_compress, identity_map, lenient_b64,
    obtain_device, rotate_device, DeviceIdentity, Signer, PLAYER_UA, VIDEO_TAB_UA,
};
use crate::host;

#[derive(Debug, Clone)]
pub struct ResolvedVariant {
    pub name: String,
    pub url: String,
    pub key_hex: String,
    pub height: i64,
    pub quality_height: i64,
    pub width: i64,
    pub is_bvc2: bool,
    pub score: i64,
}

#[derive(Debug, Clone)]
pub struct PlaybackPayload {
    pub video_url: String,
    pub main_url: String,
    pub key_hex: String,
    pub vertical: bool,
    pub codec: String,
    pub variants: Vec<ResolvedVariant>,
}

impl PlaybackPayload {
    pub fn to_json(&self) -> Value {
        let variants: Vec<Value> = self
            .variants
            .iter()
            .map(|v| {
                json!({
                    "name": v.name,
                    "url": v.url,
                    "key_hex": v.key_hex,
                    "height": v.height,
                    "quality_height": v.quality_height,
                })
            })
            .collect();
        json!({
            "video_url": self.video_url,
            "main_url": self.main_url,
            "key_hex": self.key_hex,
            "vertical": self.vertical,
            "codec": self.codec,
            "variants": variants,
        })
    }
}

pub fn resolve_video(video_id: &str) -> Result<Value, String> {
    if video_id.is_empty() || !video_id.bytes().all(|b| b.is_ascii_digit()) {
        return Err("invalid video_id".to_string());
    }
    let started = host::now_ms();
    let mut device = obtain_device()?;
    let mut last_err = String::from("no playable video model");

    // 1. Primary flat video_model endpoint (reading.snssdk.com)
    match fetch_post_video_model("reading.snssdk.com", video_id, &device) {
        Ok(model) => {
            if let Ok(resolved) = negotiate_and_build(&model) {
                return Ok(json!({ "code": 0, "data": resolved.to_json() }));
            }
        }
        Err(e) => {
            last_err = e;
            // Rotate once if rejected/empty and budget remains
            if host::now_ms().saturating_sub(started) < 6_500 {
                if let Ok(fresh) = rotate_device() {
                    device = fresh;
                    if let Ok(model) = fetch_post_video_model("reading.snssdk.com", video_id, &device) {
                        if let Ok(resolved) = negotiate_and_build(&model) {
                            return Ok(json!({ "code": 0, "data": resolved.to_json() }));
                        }
                    }
                }
            }
        }
    }

    // 2. Fallback video_tab GET endpoints (sinfonlineb / hl)
    for host_name in [
        "api5-normal-sinfonlineb.fqnovel.com",
        "api5-normal-hl.fqnovel.com",
    ] {
        if host::now_ms().saturating_sub(started) > 12_500 {
            break;
        }
        match fetch_video_tab(host_name, video_id, &device) {
            Ok(model) => {
                if let Ok(resolved) = negotiate_and_build(&model) {
                    return Ok(json!({ "code": 0, "data": resolved.to_json() }));
                }
            }
            Err(e) => last_err = e,
        }
    }

    // 3. Fallback POST host (api5-normal-lf.fqnovel.com)
    if host::now_ms().saturating_sub(started) <= 12_500 {
        match fetch_post_video_model("api5-normal-lf.fqnovel.com", video_id, &device) {
            Ok(model) => {
                if let Ok(resolved) = negotiate_and_build(&model) {
                    return Ok(json!({ "code": 0, "data": resolved.to_json() }));
                }
            }
            Err(e) => last_err = e,
        }
    }

    Err(last_err)
}

fn fetch_post_video_model(
    api_host: &str,
    video_id: &str,
    device: &DeviceIdentity,
) -> Result<Value, String> {
    let payload = json!({
        "video_id": video_id,
        "video_id_type": 0,
        "device_level": 4,
        "need_all_video_definition": true,
        "need_mp4_align": false,
        "use_os_player": false,
        "video_platform": 1024,
        "source": 4,
        "from_video_id": "",
    });
    let gz = gzip_compress(payload.to_string().as_bytes())?;
    let base = format!("https://{api_host}/novel/player/video_model/v1/");
    let raw_params = default_device_params(device);
    let params_ref: Vec<(&str, &str)> = raw_params.iter().map(|(k, v)| (*k, v.as_str())).collect();
    let id_map = identity_map(device, "7.4.7.32");
    let signer = Signer::new(true);
    let (url, mut headers) = signer.sign_v5(&base, &params_ref, Some(&gz), &id_map, false)?;
    headers.push(("User-Agent".to_string(), "okhttp/4.12.0".to_string()));
    headers.push(("Accept".to_string(), "application/json".to_string()));
    headers.push(("Content-Encoding".to_string(), "gzip".to_string()));
    let cookie = device.cookie_header();
    if !cookie.is_empty() {
        headers.push(("Cookie".to_string(), cookie));
    }

    let resp = host::https_request_with_timeout("POST", &url, &headers, Some(&gz), 5_500)?;
    if !(200..300).contains(&resp.status) {
        return Err(format!("video_model HTTP {}", resp.status));
    }
    if resp.body.is_empty() {
        return Err("video_model empty response".to_string());
    }
    let root: Value = serde_json::from_slice(&resp.body)
        .map_err(|e| format!("video_model invalid JSON: {e}"))?;
    extract_model_from_response(&root, video_id)
}

fn fetch_video_tab(
    api_host: &str,
    video_id: &str,
    device: &DeviceIdentity,
) -> Result<Value, String> {
    let mut raw_params = default_device_params(device);
    raw_params.extend([
        ("video_id", video_id.to_string()),
        ("video_id_type", "0".to_string()),
        ("device_level", "1".to_string()),
        ("need_all_video_definition", "1".to_string()),
        ("need_mp4_align", "0".to_string()),
        ("use_os_player", "0".to_string()),
        ("video_platform", "1024".to_string()),
        ("source", "0".to_string()),
        ("from_video_id", String::new()),
    ]);
    let params_ref: Vec<(&str, &str)> = raw_params.iter().map(|(k, v)| (*k, v.as_str())).collect();
    let base = format!("https://{api_host}/reading/bookapi/video_tab/multi_video_model/v1/");
    let id_map = identity_map(device, "7.4.7.32");
    let signer = Signer::new(true);
    // video_tab GET uses MD5(empty) as digest input for v5, but does NOT send Content-Type or x-ss-stub.
    let (url, mut headers) = signer.sign_v5(&base, &params_ref, Some(b""), &id_map, false)?;
    headers.retain(|(k, _)| {
        !k.eq_ignore_ascii_case("x-ss-stub")
            && !k.eq_ignore_ascii_case("content-type")
            && !k.eq_ignore_ascii_case("content-encoding")
    });
    headers.push(("User-Agent".to_string(), VIDEO_TAB_UA.to_string()));
    headers.push(("Accept".to_string(), "application/json; charset=utf-8".to_string()));
    headers.push(("Accept-Language".to_string(), "zh-CN,zh;q=0.9".to_string()));
    let cookie = device.cookie_header();
    if !cookie.is_empty() {
        headers.push(("Cookie".to_string(), cookie));
    }

    let resp = host::https_request_with_timeout("GET", &url, &headers, None, 5_000)?;
    if !(200..300).contains(&resp.status) {
        return Err(format!("video_tab HTTP {}", resp.status));
    }
    if resp.body.is_empty() {
        return Err("video_tab empty response".to_string());
    }
    let root: Value =
        serde_json::from_slice(&resp.body).map_err(|e| format!("video_tab invalid JSON: {e}"))?;
    extract_model_from_response(&root, video_id)
}

fn decode_json_obj(val: Option<&Value>) -> Option<Value> {
    match val? {
        Value::Object(_) => val.cloned(),
        Value::String(s) => serde_json::from_str::<Value>(s).ok().filter(|v| v.is_object()),
        _ => None,
    }
}

pub fn extract_model_from_response(root: &Value, video_id: &str) -> Result<Value, String> {
    let code = root
        .get("Code")
        .or_else(|| root.get("code"))
        .and_then(|v| v.as_i64())
        .unwrap_or(0);
    if code != 0 {
        return Err(format!("upstream video_model rejected with code {code}"));
    }
    let data = root
        .get("data")
        .and_then(|v| v.as_object())
        .ok_or_else(|| "missing data object in video_model".to_string())?;
    if let Some(m) = decode_json_obj(data.get("video_model")) {
        return Ok(m);
    }
    if let Some(m) = data
        .get(video_id)
        .and_then(|v| v.as_object())
        .and_then(|obj| decode_json_obj(obj.get("video_model")))
    {
        return Ok(m);
    }
    if let Some(m) = data
        .get("1004")
        .and_then(|v| v.as_object())
        .and_then(|m| m.get(video_id))
        .and_then(|v| v.as_object())
        .and_then(|obj| decode_json_obj(obj.get("video_model")))
    {
        return Ok(m);
    }
    Err("missing playable video_model entry".to_string())
}

fn fallback_api_url(model: &Value) -> Option<String> {
    let raw = model.get("fallback_api")?;
    let candidate = if let Some(s) = raw.as_str() {
        serde_json::from_str::<Value>(s)
            .ok()
            .and_then(|v| v.get("fallback_api").and_then(|f| f.as_str()).map(str::to_string))
            .unwrap_or_else(|| s.to_string())
    } else if let Some(obj) = raw.as_object() {
        obj.get("fallback_api")
            .and_then(|f| f.as_str())
            .unwrap_or("")
            .to_string()
    } else if let Some(arr) = raw.as_array() {
        arr.first()
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string()
    } else {
        String::new()
    };
    let cleaned = candidate
        .trim()
        .replace("&stream_type=audio_encrypt", "")
        .replace("?stream_type=audio_encrypt&", "?");
    if cleaned.starts_with("https://") {
        Some(cleaned)
    } else {
        None
    }
}

fn replace_query_param(url: &str, key: &str, value: &str) -> String {
    let Some((base, query)) = url.split_once('?') else {
        return format!("{url}?{key}={value}");
    };
    let mut kept: Vec<String> = query
        .split('&')
        .filter(|pair| !pair.is_empty() && !pair.starts_with(&format!("{key}=")))
        .map(str::to_string)
        .collect();
    kept.push(format!("{key}={value}"));
    format!("{base}?{}", kept.join("&"))
}

fn fetch_fallback_codec_variants(endpoint: &str, codec_type: &str) -> Vec<ResolvedVariant> {
    let url = replace_query_param(endpoint, "codec_type", codec_type);
    let headers = vec![
        ("User-Agent".to_string(), PLAYER_UA.to_string()),
        ("Accept".to_string(), "application/json".to_string()),
    ];
    let Ok(resp) = host::https_request_with_timeout("GET", &url, &headers, None, 4_500) else {
        return Vec::new();
    };
    if !(200..300).contains(&resp.status) {
        return Vec::new();
    }
    let Ok(root) = serde_json::from_slice::<Value>(&resp.body) else {
        return Vec::new();
    };
    if let Some(data) = root
        .get("video_info")
        .and_then(|v| v.get("data"))
        .or_else(|| root.get("data"))
    {
        return parse_model_variants(data);
    }
    Vec::new()
}

pub fn negotiate_and_build(model: &Value) -> Result<PlaybackPayload, String> {
    let mut all = parse_model_variants(model);
    let has_standard = all.iter().any(|v| !v.is_bvc2);

    if !has_standard {
        if let Some(endpoint) = fallback_api_url(model) {
            for codec_type in ["1", "3"] {
                let extra = fetch_fallback_codec_variants(&endpoint, codec_type);
                for v in extra {
                    if !all.iter().any(|existing| existing.url == v.url) {
                        all.push(v);
                    }
                }
                if all.iter().any(|v| !v.is_bvc2) {
                    break;
                }
            }
        }
    }

    if all.is_empty() {
        return Err("no playable streams found in video_model".to_string());
    }

    let standard: Vec<ResolvedVariant> = all.iter().filter(|v| !v.is_bvc2).cloned().collect();
    let (mut chosen_list, codec) = if !standard.is_empty() {
        (standard, String::new())
    } else {
        (all, "bytevc2".to_string())
    };

    chosen_list.sort_by(|a, b| b.score.cmp(&a.score));
    // Deduplicate identical quality labels keeping highest bitrate
    let mut deduped: Vec<ResolvedVariant> = Vec::with_capacity(chosen_list.len());
    for item in chosen_list {
        if !deduped.iter().any(|d| d.url == item.url) {
            deduped.push(item);
        }
    }

    let best = deduped
        .first()
        .ok_or_else(|| "no valid stream after filtering".to_string())?;
    let vertical = if best.width > 0 && best.height > 0 {
        best.height >= best.width
    } else {
        true
    };

    Ok(PlaybackPayload {
        video_url: best.url.clone(),
        main_url: best.url.clone(),
        key_hex: best.key_hex.clone(),
        vertical,
        codec,
        variants: deduped,
    })
}

pub fn parse_model_variants(model: &Value) -> Vec<ResolvedVariant> {
    let seed = model
        .get("key_seed")
        .and_then(|v| v.as_str())
        .and_then(lenient_b64);

    let list_val = model.get("video_list");
    let mut raw_entries: Vec<(String, &Value)> = Vec::new();
    match list_val {
        Some(Value::Object(map)) => {
            for (k, v) in map {
                if v.is_object() {
                    raw_entries.push((k.clone(), v));
                }
            }
        }
        Some(Value::Array(arr)) => {
            for v in arr {
                if v.is_object() {
                    raw_entries.push((String::new(), v));
                }
            }
        }
        _ => return Vec::new(),
    }

    let mut out = Vec::new();
    for (name, entry) in raw_entries {
        if let Some(v) = parse_single_variant(&name, entry, seed.as_deref()) {
            out.push(v);
        }
    }
    out
}

fn str_field<'a>(obj: &'a Value, key: &str) -> &'a str {
    obj.get(key).and_then(|v| v.as_str()).unwrap_or("")
}

fn int_field(obj: &Value, key: &str) -> i64 {
    match obj.get(key) {
        Some(Value::Number(n)) => n.as_i64().unwrap_or(0),
        Some(Value::String(s)) => s.trim().parse::<i64>().unwrap_or(0),
        _ => 0,
    }
}

fn decode_url_field(raw: &str, seed: Option<&[u8]>) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    if trimmed.starts_with("https://") || trimmed.starts_with("http://") {
        return Some(trimmed.to_string());
    }
    if let Some(s) = seed {
        if let Ok(decrypted) = decrypt_spade_url(trimmed, s) {
            if decrypted.starts_with("https://") || decrypted.starts_with("http://") {
                return Some(decrypted);
            }
        }
    }
    if let Some(bytes) = lenient_b64(trimmed) {
        if let Ok(text) = String::from_utf8(bytes) {
            if text.starts_with("https://") || text.starts_with("http://") {
                return Some(text);
            }
        }
    }
    None
}

fn quality_number(raw: &str) -> i64 {
    for candidate in [2160, 1440, 1080, 720, 576, 540, 480, 360] {
        if raw.contains(&candidate.to_string()) {
            return candidate;
        }
    }
    match raw.trim() {
        "1920" => 1080,
        "1280" => 720,
        "1024" => 576,
        "854" => 480,
        "640" => 360,
        other => other.parse::<i64>().unwrap_or(0),
    }
}

fn parse_single_variant(name: &str, entry: &Value, seed: Option<&[u8]>) -> Option<ResolvedVariant> {
    let meta = entry.get("video_meta");
    let codec_joined = format!(
        "{} {} {}",
        str_field(entry, "codec_type").to_ascii_lowercase(),
        meta.map(|m| str_field(m, "codec_type"))
            .unwrap_or("")
            .to_ascii_lowercase(),
        str_field(entry, "gear_des_key").to_ascii_lowercase()
    );
    let is_bvc2 = codec_joined.contains("bytevc2")
        || codec_joined
            .split(|c: char| !c.is_ascii_alphanumeric())
            .any(|tok| tok == "bvc2");

    let encrypt_info = entry.get("encrypt_info");
    let spade_a = encrypt_info
        .map(|e| str_field(e, "spade_a"))
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| str_field(entry, "spade_a"));

    let key_hex = if !spade_a.is_empty() {
        let key_bytes = derive_key(spade_a).ok()?;
        hex::encode(key_bytes)
    } else {
        if let Some(enc) = encrypt_info.and_then(|e| e.get("encrypt")) {
            let encrypted_flag = match enc {
                Value::Bool(b) => *b,
                Value::Number(n) => n.as_i64().unwrap_or(0) != 0,
                Value::String(s) => s != "0" && !s.eq_ignore_ascii_case("false"),
                _ => false,
            };
            if encrypted_flag {
                return None;
            }
        }
        String::new()
    };

    let url = decode_url_field(str_field(entry, "main_url"), seed)
        .or_else(|| decode_url_field(str_field(entry, "play_url"), seed))
        .or_else(|| decode_url_field(str_field(entry, "backup_url_1"), seed))?;

    let width = {
        let w = int_field(entry, "vwidth");
        if w > 0 {
            w
        } else {
            meta.map(|m| int_field(m, "vwidth")).unwrap_or(0)
        }
    };
    let height = {
        let h = int_field(entry, "vheight");
        if h > 0 {
            h
        } else {
            meta.map(|m| int_field(m, "vheight")).unwrap_or(0)
        }
    };
    let short_edge = if width > 0 && height > 0 {
        width.min(height)
    } else {
        width.max(height)
    };
    let quality_src = [
        str_field(entry, "quality_desc"),
        meta.map(|m| str_field(m, "definition")).unwrap_or(""),
        if short_edge > 0 { "" } else { str_field(entry, "height") },
        str_field(entry, "vheight"),
        str_field(entry, "quality"),
        name,
    ]
    .into_iter()
    .find(|s| !s.is_empty());

    let quality_height = if short_edge > 0 {
        quality_number(&short_edge.to_string())
    } else {
        quality_src.map(quality_number).unwrap_or(720)
    };
    let label = if quality_height > 0 {
        format!("{quality_height}P")
    } else {
        "自动".to_string()
    };

    let mut bitrate = int_field(entry, "bitrate");
    if bitrate == 0 {
        bitrate = int_field(entry, "real_bitrate");
    }
    let codec_bonus = if codec_joined.contains("h264") || codec_joined.contains("avc1") {
        1
    } else {
        0
    };
    let score = width
        .saturating_mul(1_000_000_000)
        .saturating_add(height.saturating_mul(1_000_000))
        .saturating_add(bitrate)
        .saturating_add(codec_bonus);

    Some(ResolvedVariant {
        name: label,
        url,
        key_hex,
        height: if height > 0 { height } else { quality_height },
        quality_height,
        width,
        is_bvc2,
        score,
    })
}
