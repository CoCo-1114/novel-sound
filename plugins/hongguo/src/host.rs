use std::collections::BTreeMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::{SystemTime, UNIX_EPOCH};

use base64::engine::general_purpose::STANDARD;
use base64::Engine;
use serde_json::json;

pub const DEFAULT_TIMEOUT_MS: u32 = 12_000;
pub const MAX_BODY_LIMIT: usize = 4 * 1024 * 1024;
const MAX_REDIRECTS: usize = 4;

#[cfg(target_arch = "wasm32")]
#[link(wasm_import_module = "fq_novel_v1")]
extern "C" {
    fn invoke(operation: i32, pointer: *const u8, length: usize) -> i32;
    fn receive(pointer: *mut u8, length: usize) -> i32;
}

#[derive(Debug, Clone)]
pub struct HttpResponse {
    pub status: u16,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

static COOKIE_JAR: OnceLock<Mutex<BTreeMap<String, BTreeMap<String, String>>>> = OnceLock::new();
static PRNG_STATE: AtomicU64 = AtomicU64::new(0);

fn cookie_jar() -> &'static Mutex<BTreeMap<String, BTreeMap<String, String>>> {
    COOKIE_JAR.get_or_init(|| Mutex::new(BTreeMap::new()))
}

pub fn now_ms() -> u64 {
    #[cfg(not(target_arch = "wasm32"))]
    if let Some(fixed) = test_clock_override() {
        return fixed;
    }
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(1_760_000_000_000)
}

fn next_rand_u64() -> u64 {
    let mut expected = PRNG_STATE.load(Ordering::Relaxed);
    loop {
        let mut x = if expected == 0 {
            let stack_addr = (&expected as *const u64) as u64;
            let seeded = now_ms()
                .wrapping_mul(0x9E37_79B9_7F4A_7C15)
                ^ stack_addr.rotate_left(17)
                ^ 0xA076_1D64_78BD_642F;
            if seeded == 0 {
                0x517C_C1B7_2722_0A95
            } else {
                seeded
            }
        } else {
            expected
        };
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        let next = x.wrapping_mul(0x2545_F491_4F6C_DD1D).max(1);
        match PRNG_STATE.compare_exchange_weak(expected, next, Ordering::Relaxed, Ordering::Relaxed)
        {
            Ok(_) => return next,
            Err(obs) => expected = obs,
        }
    }
}

pub fn random_bytes(out: &mut [u8]) {
    let mut i = 0;
    while i < out.len() {
        let r = next_rand_u64().to_le_bytes();
        let take = (out.len() - i).min(8);
        out[i..i + take].copy_from_slice(&r[..take]);
        i += take;
    }
}

pub fn random_u32() -> u32 {
    (next_rand_u64() >> 16) as u32
}

pub fn random_f64() -> f64 {
    ((next_rand_u64() >> 11) as f64) / ((1u64 << 53) as f64)
}

pub fn random_uuid() -> String {
    let mut bytes = [0u8; 16];
    random_bytes(&mut bytes);
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    format!(
        "{:02x}{:02x}{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
        bytes[0], bytes[1], bytes[2], bytes[3],
        bytes[4], bytes[5],
        bytes[6], bytes[7],
        bytes[8], bytes[9],
        bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
    )
}

#[cfg(target_arch = "wasm32")]
fn raw_invoke(operation: i32, payload: &[u8]) -> Result<Vec<u8>, String> {
    let len = unsafe { invoke(operation, payload.as_ptr(), payload.len()) };
    if len == -2 {
        return Err("upstream response exceeds size limit".to_string());
    }
    if len < 0 {
        return Err(format!("host operation {operation} failed ({len})"));
    }
    let len = len as usize;
    let mut buf = vec![0u8; len];
    if len > 0 {
        let copied = unsafe { receive(buf.as_mut_ptr(), len) };
        if copied < 0 || copied as usize != len {
            return Err("host receive buffer mismatch".to_string());
        }
    }
    Ok(buf)
}

#[cfg(not(target_arch = "wasm32"))]
fn raw_invoke(operation: i32, payload: &[u8]) -> Result<Vec<u8>, String> {
    test_raw_invoke(operation, payload)
}

pub fn storage_get(key: &str) -> Option<String> {
    if key.is_empty() || key.len() > 48 {
        return None;
    }
    raw_invoke(1, key.as_bytes())
        .ok()
        .and_then(|bytes| String::from_utf8(bytes).ok())
}

pub fn storage_put(key: &str, value: &str) -> bool {
    if key.is_empty() || key.len() > 48 {
        return false;
    }
    let mut payload = Vec::with_capacity(key.len() + 1 + value.len());
    payload.extend_from_slice(key.as_bytes());
    payload.push(0);
    payload.extend_from_slice(value.as_bytes());
    raw_invoke(2, &payload).is_ok()
}

#[allow(dead_code)]
pub fn storage_del(key: &str) -> bool {
    if key.is_empty() || key.len() > 48 {
        return false;
    }
    raw_invoke(3, key.as_bytes()).is_ok()
}

fn cookie_bucket_for_host(host: &str) -> &'static str {
    let lower = host.to_ascii_lowercase();
    if lower == "hongguoduanju.com" || lower.ends_with(".hongguoduanju.com") {
        "hongguoduanju.com"
    } else if lower == "fqnovel.com" || lower.ends_with(".fqnovel.com") {
        "fqnovel.com"
    } else if lower == "snssdk.com" || lower.ends_with(".snssdk.com") {
        "snssdk.com"
    } else {
        ""
    }
}

fn host_from_url(url: &str) -> &str {
    let rest = url.strip_prefix("https://").unwrap_or("");
    let auth = rest.split(['/', '?', '#']).next().unwrap_or("");
    auth.split(':').next().unwrap_or("")
}

fn store_set_cookies(host: &str, headers: &[(String, String)]) {
    let bucket = cookie_bucket_for_host(host);
    if bucket.is_empty() {
        return;
    }
    let Ok(mut jar) = cookie_jar().lock() else {
        return;
    };
    let map = jar.entry(bucket.to_string()).or_default();
    for (k, v) in headers {
        if k.eq_ignore_ascii_case("set-cookie") {
            if let Some(first) = v.split(';').next() {
                if let Some((name, val)) = first.split_once('=') {
                    let n = name.trim();
                    let val = val.trim();
                    if !n.is_empty() && !val.is_empty() {
                        map.insert(n.to_string(), val.to_string());
                    }
                }
            }
        }
    }
}

fn jar_cookie_header(host: &str) -> Option<String> {
    let bucket = cookie_bucket_for_host(host);
    if bucket.is_empty() {
        return None;
    }
    let Ok(jar) = cookie_jar().lock() else {
        return None;
    };
    let map = jar.get(bucket)?;
    if map.is_empty() {
        return None;
    }
    let joined = map
        .iter()
        .map(|(k, v)| format!("{k}={v}"))
        .collect::<Vec<_>>()
        .join("; ");
    Some(joined)
}

fn resolve_redirect(current_url: &str, location: &str) -> Option<String> {
    let loc = location.trim();
    if loc.starts_with("https://") {
        return Some(loc.to_string());
    }
    if loc.starts_with("//") {
        return Some(format!("https:{loc}"));
    }
    if loc.starts_with('/') {
        let host = host_from_url(current_url);
        if host.is_empty() {
            return None;
        }
        return Some(format!("https://{host}{loc}"));
    }
    None
}

pub fn https_request_once(
    method: &str,
    url: &str,
    headers: &[(String, String)],
    body: Option<&[u8]>,
    timeout_ms: u32,
    limit: usize,
) -> Result<HttpResponse, String> {
    if !url.starts_with("https://") {
        return Err("only https URLs are permitted".to_string());
    }
    let host = host_from_url(url);
    let mut final_headers: Vec<(String, String)> = headers.to_vec();
    let has_cookie = final_headers
        .iter()
        .any(|(k, _)| k.eq_ignore_ascii_case("cookie"));
    if !has_cookie {
        if let Some(cookie) = jar_cookie_header(host) {
            final_headers.push(("Cookie".to_string(), cookie));
        }
    }
    let mut payload = json!({
        "method": method,
        "url": url,
        "headers": final_headers,
        "timeoutMs": timeout_ms,
        "limit": limit,
    });
    if let Some(b) = body {
        payload["body"] = json!(STANDARD.encode(b));
    }
    let raw = serde_json::to_vec(&payload).map_err(|e| e.to_string())?;
    let reply = raw_invoke(0, &raw)?;
    let parsed: serde_json::Value = serde_json::from_slice(&reply)
        .map_err(|e| format!("invalid host http response json: {e}"))?;
    let status = parsed.get("status").and_then(|v| v.as_u64()).unwrap_or(0) as u16;
    let resp_headers = parsed
        .get("headers")
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|pair| {
                    let p = pair.as_array()?;
                    Some((p.first()?.as_str()?.to_string(), p.get(1)?.as_str()?.to_string()))
                })
                .collect::<Vec<_>>()
        })
        .unwrap_or_default();
    let body_b64 = parsed.get("body").and_then(|v| v.as_str()).unwrap_or("");
    let decoded = STANDARD
        .decode(body_b64.as_bytes())
        .map_err(|e| format!("invalid base64 response body: {e}"))?;
    store_set_cookies(host, &resp_headers);
    Ok(HttpResponse {
        status,
        headers: resp_headers,
        body: decoded,
    })
}

pub fn https_request(
    method: &str,
    url: &str,
    headers: &[(String, String)],
    body: Option<&[u8]>,
) -> Result<HttpResponse, String> {
    https_request_with_timeout(method, url, headers, body, DEFAULT_TIMEOUT_MS)
}

pub fn https_request_with_timeout(
    method: &str,
    url: &str,
    headers: &[(String, String)],
    body: Option<&[u8]>,
    timeout_ms: u32,
) -> Result<HttpResponse, String> {
    let mut cur_method = method.to_string();
    let mut cur_url = url.to_string();
    let mut cur_body = body.map(|b| b.to_vec());
    for _ in 0..=MAX_REDIRECTS {
        let resp = https_request_once(
            &cur_method,
            &cur_url,
            headers,
            cur_body.as_deref(),
            timeout_ms,
            MAX_BODY_LIMIT,
        )?;
        if matches!(resp.status, 301 | 302 | 303 | 307 | 308) {
            if let Some(loc) = resp
                .headers
                .iter()
                .find(|(k, _)| k.eq_ignore_ascii_case("location"))
                .map(|(_, v)| v.as_str())
            {
                if let Some(next_url) = resolve_redirect(&cur_url, loc) {
                    if resp.status == 303 || ((resp.status == 301 || resp.status == 302) && cur_method == "POST") {
                        cur_method = "GET".to_string();
                        cur_body = None;
                    }
                    cur_url = next_url;
                    continue;
                }
            }
        }
        return Ok(resp);
    }
    Err("too many redirects".to_string())
}

pub fn https_get_text(url: &str, extra_headers: &[(String, String)]) -> Result<String, String> {
    let mut headers = vec![
        (
            "User-Agent".to_string(),
            "Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 Chrome/131.0.0.0 Mobile Safari/537.36"
                .to_string(),
        ),
        (
            "Accept".to_string(),
            "text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.8".to_string(),
        ),
        ("Accept-Language".to_string(), "zh-CN,zh;q=0.9".to_string()),
    ];
    for (k, v) in extra_headers {
        headers.retain(|(ek, _)| !ek.eq_ignore_ascii_case(k));
        headers.push((k.clone(), v.clone()));
    }
    let resp = https_request("GET", url, &headers, None)?;
    if !(200..300).contains(&resp.status) {
        return Err(format!("upstream HTTP {} for {url}", resp.status));
    }
    Ok(String::from_utf8_lossy(&resp.body).into_owned())
}

#[cfg(not(target_arch = "wasm32"))]
mod host_test_support {
    use std::cell::RefCell;
    use std::collections::BTreeMap;

    thread_local! {
        static TEST_CLOCK: RefCell<Option<u64>> = const { RefCell::new(None) };
        static TEST_STORAGE: RefCell<BTreeMap<String, String>> = const { RefCell::new(BTreeMap::new()) };
        static TEST_HTTP_MOCK: RefCell<Option<Box<dyn FnMut(&str, &str) -> Result<(u16, Vec<(String, String)>, Vec<u8>), String>>>> = const { RefCell::new(None) };
    }

    pub fn test_clock_override() -> Option<u64> {
        TEST_CLOCK.with(|c| *c.borrow())
    }

    #[allow(dead_code)]
    pub fn set_test_clock(ms: Option<u64>) {
        TEST_CLOCK.with(|c| *c.borrow_mut() = ms);
    }

    pub fn set_test_http<F>(f: F)
    where
        F: FnMut(&str, &str) -> Result<(u16, Vec<(String, String)>, Vec<u8>), String> + 'static,
    {
        TEST_HTTP_MOCK.with(|m| *m.borrow_mut() = Some(Box::new(f)));
    }

    pub fn clear_test_mocks() {
        TEST_CLOCK.with(|c| *c.borrow_mut() = None);
        TEST_STORAGE.with(|s| s.borrow_mut().clear());
        TEST_HTTP_MOCK.with(|m| *m.borrow_mut() = None);
    }

    pub fn test_raw_invoke(operation: i32, payload: &[u8]) -> Result<Vec<u8>, String> {
        match operation {
            0 => {
                let req: serde_json::Value =
                    serde_json::from_slice(payload).map_err(|e| e.to_string())?;
                let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("GET");
                let url = req.get("url").and_then(|v| v.as_str()).unwrap_or("");
                let result = TEST_HTTP_MOCK.with(|m| {
                    let mut borrow = m.borrow_mut();
                    if let Some(f) = borrow.as_mut() {
                        f(method, url)
                    } else {
                        Err("no test HTTP mock configured".to_string())
                    }
                })?;
                let resp = serde_json::json!({
                    "status": result.0,
                    "headers": result.1,
                    "body": base64::Engine::encode(&base64::engine::general_purpose::STANDARD, &result.2),
                });
                Ok(serde_json::to_vec(&resp).unwrap())
            }
            1 => {
                let key = std::str::from_utf8(payload).map_err(|e| e.to_string())?;
                TEST_STORAGE.with(|s| {
                    s.borrow()
                        .get(key)
                        .map(|v| v.as_bytes().to_vec())
                        .ok_or_else(|| "missing".to_string())
                })
            }
            2 => {
                if let Some(pos) = payload.iter().position(|&b| b == 0) {
                    let key = std::str::from_utf8(&payload[..pos]).map_err(|e| e.to_string())?;
                    let val = std::str::from_utf8(&payload[pos + 1..]).map_err(|e| e.to_string())?;
                    TEST_STORAGE.with(|s| {
                        s.borrow_mut().insert(key.to_string(), val.to_string());
                    });
                    Ok(Vec::new())
                } else {
                    Err("bad storage put".to_string())
                }
            }
            3 => {
                let key = std::str::from_utf8(payload).map_err(|e| e.to_string())?;
                TEST_STORAGE.with(|s| {
                    s.borrow_mut().remove(key);
                });
                Ok(Vec::new())
            }
            _ => Err("unsupported op".to_string()),
        }
    }
}

#[cfg(not(target_arch = "wasm32"))]
pub use host_test_support::*;
