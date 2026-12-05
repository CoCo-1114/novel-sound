use std::{
    cell::Cell,
    time::{SystemTime, UNIX_EPOCH},
};

use aes::{
    cipher::{generic_array::GenericArray, BlockDecrypt, KeyInit},
    Aes256,
};
use base64::{engine::general_purpose::STANDARD, Engine as _};
use md5::{Digest, Md5};
use serde_json::{json, Value};

use crate::{host, SourceResult};

pub(crate) const API_HOSTS: &[&str] = &[
    "www.cdnhjk.net",
    "www.cdngwc.cc",
    "www.cdngwc.net",
    "www.cdngwc.club",
];
pub(crate) const IMAGE_HOSTS: &[&str] = &[
    "cdn-msp.jmapiproxy1.cc",
    "cdn-msp.jmapiproxy3.cc",
    "cdn-msp.jmapinodeudzn.net",
    "cdn-msp.jmdanjonproxy.xyz",
    "cdn-msp2.jmapiproxy1.cc",
    "cdn-msp2.jmapiproxy3.cc",
    "cdn-msp2.jmapinodeudzn.net",
    "cdn-msp3.jmapinodeudzn.net",
    "cdn-msp3.jmapiproxy1.cc",
    "cdn-msp3.jmapiproxy3.cc",
    "tencent.jmdanjonproxy.xyz",
];
const DEFAULT_VERSION: &str = "2.1.14";
const DATA_SALT: &str = "185Hcomic3PAPP7R";
const TEMPLATE_SALT: &str = "18comicAPPContent";
pub(crate) const REFERER: &str = "https://www.cdnhjk.net/";
pub(crate) const UA: &str = "Mozilla/5.0 (Linux; Android 9; V1938CT Build/PQ3A.190705.11211812; wv) AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 Chrome/91.0.4472.114 Safari/537.36";
pub(crate) const REQUESTED_WITH: &str = "com.JMComic3.app";
const MAX_API: usize = 2 * 1024 * 1024;
pub(crate) const MAX_IMAGE: usize = 8 * 1024 * 1024;
const MALFORMED: (u16, &str) = (502, "上游接口响应格式无效");

thread_local! {
    static API_LINE: Cell<usize> = const { Cell::new(0) };
}

pub(crate) fn timestamp() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

pub(crate) fn md5_hex(input: &str) -> String {
    format!("{:x}", Md5::digest(input.as_bytes()))
}

pub(crate) fn uint(value: &Value) -> Option<u64> {
    value
        .as_u64()
        .or_else(|| value.as_str()?.trim().parse().ok())
}

pub(crate) fn text(value: &Value) -> &str {
    value.as_str().unwrap_or_default().trim()
}

pub(crate) fn valid_id(value: &str) -> bool {
    (1..=20).contains(&value.len())
        && value.bytes().all(|byte| byte.is_ascii_digit())
        && value.parse::<u64>().is_ok_and(|number| number != 0)
}

pub(crate) fn encode(parameters: &[(&str, &str)]) -> String {
    form_urlencoded::Serializer::new(String::new())
        .extend_pairs(parameters.iter().copied())
        .finish()
}

fn http(
    url: &str,
    headers: &[(&str, &str)],
    limit: usize,
    timeout_ms: u32,
) -> SourceResult<Vec<u8>> {
    let request = json!({
        "method": "GET", "url": url, "headers": headers,
        "timeoutMs": timeout_ms, "limit": limit
    })
    .to_string();
    let reply = host(0, request.as_bytes(), limit * 4 / 3 + 64 * 1024)?;
    let response: Value = serde_json::from_slice(&reply).map_err(|_| MALFORMED)?;
    let status = uint(&response["status"]).ok_or(MALFORMED)?;
    if status != 200 {
        return Err(upstream_error(status, ""));
    }
    STANDARD
        .decode(text(&response["body"]))
        .map_err(|_| MALFORMED)
}

fn upstream_error(code: u64, message: &str) -> (u16, &'static str) {
    let lower = message.to_ascii_lowercase();
    if code == 401
        || message.contains("登錄")
        || message.contains("登入")
        || message.contains("登录")
        || lower.contains("login")
    {
        return (401, "该内容需要上游账号登录");
    }
    match code {
        403 | 451 => (403, "上游限制访问此内容"),
        404 => (404, "上游找不到此内容"),
        429 => (429, "上游请求过于频繁，请稍后重试"),
        _ if message.contains("不存在") => (404, "上游找不到此内容"),
        _ => (502, "上游暂时无法提供内容"),
    }
}

fn decode_data(body: &[u8], ts: &str) -> SourceResult<Value> {
    let mut envelope: Value = serde_json::from_slice(body).map_err(|_| MALFORMED)?;
    let code = uint(&envelope["code"]).ok_or(MALFORMED)?;
    if code != 200 {
        let detail = ["errorMsg", "message", "error"]
            .iter()
            .map(|&key| text(&envelope[key]))
            .find(|s| !s.is_empty())
            .unwrap_or_default();
        return Err(upstream_error(code, detail));
    }
    let mut data = std::mem::take(&mut envelope["data"]);
    if let Some(ciphertext) = data.as_str() {
        let mut decoded = STANDARD.decode(ciphertext).map_err(|_| MALFORMED)?;
        if decoded.is_empty() || decoded.len() % 16 != 0 {
            return Err(MALFORMED);
        }
        let key = md5_hex(&format!("{ts}{DATA_SALT}"));
        let cipher = Aes256::new(GenericArray::from_slice(key.as_bytes()));
        for block in decoded.as_chunks_mut::<16>().0 {
            cipher.decrypt_block(GenericArray::from_mut_slice(block));
        }
        let pad = usize::from(*decoded.last().ok_or(MALFORMED)?);
        if !(1..=16).contains(&pad)
            || !decoded[decoded.len() - pad..]
                .iter()
                .all(|&b| usize::from(b) == pad)
        {
            return Err(MALFORMED);
        }
        data = serde_json::from_slice(&decoded[..decoded.len() - pad]).map_err(|_| MALFORMED)?;
    }
    let error = ["error", "errorMsg"]
        .iter()
        .map(|&key| text(&data[key]))
        .find(|s| !s.is_empty());
    if let Some(error) = error {
        return Err(upstream_error(0, error));
    }
    if !data.is_array() && !data.is_object() {
        return Err(MALFORMED);
    }
    Ok(data)
}

fn request<T>(
    path: &str,
    parameters: &[(&str, &str)],
    template: bool,
    parse: impl Fn(&[u8], &str) -> SourceResult<T>,
) -> SourceResult<T> {
    let now = timestamp();
    let query = encode(parameters);
    let separator = if query.is_empty() { "" } else { "&" };
    let salt = if template { TEMPLATE_SALT } else { DATA_SALT };
    let accept = if template {
        "text/html,*/*;q=0.8"
    } else {
        "application/json"
    };
    let mut last = (502, "书源接口暂时无法访问");
    let preferred = API_LINE.get();
    for attempt in 0..API_HOSTS.len() {
        let index = (preferred + attempt) % API_HOSTS.len();
        let domain = API_HOSTS[index];
        let ts = timestamp().to_string();
        let token = md5_hex(&format!("{ts}{salt}"));
        let token_param = format!("{ts},{DEFAULT_VERSION}");
        let headers = [
            ("User-Agent", UA),
            ("Accept", accept),
            ("tokenparam", &token_param),
            ("token", &token),
            ("version", DEFAULT_VERSION),
        ];
        let url = format!("https://{domain}{path}?{query}{separator}_ts={ts}");
        let timeout = if attempt == 0 { 4500 } else { 2500 };
        match http(&url, &headers, MAX_API, timeout).and_then(|body| parse(&body, &ts)) {
            Err(error) if error.0 == 502 => last = error,
            Ok(value) => {
                API_LINE.set(index);
                return Ok(value);
            }
            result => return result,
        }
        if timestamp().saturating_sub(now) >= 10 {
            break;
        }
    }
    Err(last)
}

pub(crate) fn json_get(path: &str, parameters: &[(&str, &str)]) -> SourceResult<Value> {
    request(path, parameters, false, decode_data)
}

fn scramble_from_html(body: &[u8], _: &str) -> SourceResult<u64> {
    let html = std::str::from_utf8(body).map_err(|_| MALFORMED)?;
    html.match_indices("scramble_id")
        .find_map(|(position, field)| {
            let tail = html[position + field.len()..]
                .trim_start()
                .strip_prefix('=')?;
            let tail = tail.trim_start().trim_start_matches(['\'', '"']);
            let end = tail
                .find(|c: char| !c.is_ascii_digit())
                .unwrap_or(tail.len());
            tail[..end].parse().ok()
        })
        .ok_or((502, "上游图片模板缺少还原参数"))
}

pub(crate) fn scramble_id(chapter: &str) -> SourceResult<u64> {
    request(
        "/chapter_view_template",
        &[
            ("id", chapter),
            ("mode", "vertical"),
            ("page", "0"),
            ("app_img_shunt", "1"),
            ("express", "off"),
            ("v", &timestamp().to_string()),
        ],
        true,
        scramble_from_html,
    )
}

pub(crate) fn download_image(url: &str, timeout_ms: u32) -> SourceResult<Vec<u8>> {
    http(
        url,
        &[
            ("User-Agent", UA),
            ("Referer", REFERER),
            ("X-Requested-With", REQUESTED_WITH),
        ],
        MAX_IMAGE,
        timeout_ms,
    )
}

pub(crate) fn cover_url(raw: &Value, id: &str) -> String {
    let fallback = || format!("https://{}/media/albums/{id}_3x4.jpg", IMAGE_HOSTS[0]);
    for field in [
        "cover_url",
        "coverUrl",
        "detail_cover_url",
        "detailCoverUrl",
        "image_url",
        "imageUrl",
        "image",
        "thumbnail_url",
        "thumbnailUrl",
        "thumbnail",
    ] {
        let value = text(&raw[field]);
        let value = value.split_once(",{").map_or(value, |(url, _)| url);
        let Some(value) = value
            .strip_prefix("https://")
            .or_else(|| value.strip_prefix("http://"))
            .or_else(|| value.strip_prefix("//"))
        else {
            continue;
        };
        let Some((domain, path)) = value.split_once('/') else {
            continue;
        };
        if path.starts_with("media/albums/")
            && (API_HOSTS.contains(&domain) || IMAGE_HOSTS.contains(&domain))
            && !path.chars().any(char::is_control)
        {
            return format!("https://{}/{path}", IMAGE_HOSTS[0]);
        }
        if IMAGE_HOSTS.contains(&domain) && !path.chars().any(char::is_control) {
            return format!("https://{value}");
        }
    }
    fallback()
}
