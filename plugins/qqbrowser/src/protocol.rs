use std::collections::BTreeMap;

use serde_json::{json, Value};

use crate::{https_request, SourceResult};

pub(crate) const NOVEL_HOST: &str = "https://novel.html5.qq.com";
pub(crate) const TRPC_HOST: &str = "https://trpcpb.imtt.qq.com";
pub(crate) const SEARCH_HOST: &str = "https://so.html5.qq.com";
pub(crate) const GUID: &str = "0123456789abcdef0123456789abcdef";
pub(crate) const QUA: &str = "QV=3&PL=ADR&PR=QB&PP=com.tencent.mtt&PPVN=20.6.2.2049&TBSVC=046223&CO=BK&COVC=046223&PB=GE&VE=GA&DE=PHONE&CHID=10001&LCID=9422&MO=V2183A&RL=1080*2400&OS=13&API=33";
pub(crate) const Q_UA: &str = "QB20.6.2.2049_GA/206022049&ADR&9422&V2183A&13";
pub(crate) const UA: &str = "Mozilla/5.0 (Linux; U; Android 13; zh-cn; V2183A Build/TP1A.220624.014) AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 Chrome/89.0.4389.72 MQQBrowser/20.6.2 Mobile Safari/537.36 COVC/046223";
pub(crate) const AUTH_UA: &str = "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 Chrome/110.0.0.0 Mobile Safari/537.36";

pub(crate) const SVC_PROFILE: &str = "trpc.pcg_novel.book_profile.ProfilePageWupJSON";
pub(crate) const SVC_CATEGORY: &str = "trpc.pcg_novel.category_read.CategoryRead";
pub(crate) const SVC_INTERACTIVE: &str = "trpc.pcg_novel.reader_backend.share";
pub(crate) const SVC_CONTENT: &str = "trpc.pcgnovel.novelcontentserver.ProviderJson";
pub(crate) const SVC_COMMENTS: &str =
    "trpc.tkd.comment_list_read_platform.comment_list_read_platform_new";
pub(crate) const SVC_SHELF: &str = "trpc.pcg_novel.trpc_novel_bookshelf_proxy.BookshelfProxyWup";
pub(crate) const SVC_ACCOUNT: &str = "trpc.mtt.idcenter.idcenter";

const BAD_RESPONSE: (u16, &str) = (502, "QQ浏览器接口返回了无效数据");
const ALLOWED_MEDIA_HOSTS: &[&str] = &[
    "qbnovel.qq.com",
    "ccstatic-1252317822.file.myqcloud.com",
    "qb-head.image.myqcloud.com",
    "vfiles.gtimg.cn",
    "q4.qlogo.cn",
    "thirdqq.qlogo.cn",
];

fn encode_varint(mut value: usize, out: &mut Vec<u8>) {
    while value > 127 {
        out.push(((value & 127) | 128) as u8);
        value >>= 7;
    }
    out.push(value as u8);
}

fn push_pb_varint(tag: usize, value: usize, out: &mut Vec<u8>) {
    encode_varint(tag * 8, out);
    encode_varint(value, out);
}

fn push_pb_bytes(tag: usize, bytes: &[u8], out: &mut Vec<u8>) {
    encode_varint(tag * 8 + 2, out);
    encode_varint(bytes.len(), out);
    out.extend_from_slice(bytes);
}

fn build_trpc_packet(service: &str, method: &str, params: &Value, ctx: &[(&str, &str)]) -> Vec<u8> {
    let full_method = if method.starts_with('/') {
        method.to_owned()
    } else {
        format!("/{service}/{method}")
    };
    let mut payload = Vec::with_capacity(256);
    push_pb_varint(1, 1, &mut payload);
    push_pb_bytes(2, service.as_bytes(), &mut payload);
    push_pb_bytes(3, full_method.as_bytes(), &mut payload);
    push_pb_bytes(4, params.to_string().as_bytes(), &mut payload);

    let mut has_encode_type = false;
    for &(key, value) in ctx {
        if key == "service_encode_type" {
            has_encode_type = true;
        }
        let mut entry = Vec::with_capacity(key.len() + value.len() + 4);
        push_pb_bytes(1, key.as_bytes(), &mut entry);
        push_pb_bytes(2, value.as_bytes(), &mut entry);
        push_pb_bytes(5, &entry, &mut payload);
    }
    if !has_encode_type {
        let mut entry = Vec::with_capacity(28);
        push_pb_bytes(1, b"service_encode_type", &mut entry);
        push_pb_bytes(2, b"json", &mut entry);
        push_pb_bytes(5, &entry, &mut payload);
    }

    let total_len = (payload.len() + 4) as u32;
    let mut frame = Vec::with_capacity(total_len as usize);
    frame.extend_from_slice(&total_len.to_be_bytes());
    frame.extend_from_slice(&payload);
    frame
}

fn read_pb_varint(bytes: &[u8], cursor: &mut usize) -> SourceResult<u64> {
    let mut value = 0u64;
    let mut shift = 0u32;
    loop {
        if *cursor >= bytes.len() || shift >= 63 {
            return Err(BAD_RESPONSE);
        }
        let byte = bytes[*cursor];
        *cursor += 1;
        value |= u64::from(byte & 127) << shift;
        if byte & 128 == 0 {
            return Ok(value);
        }
        shift += 7;
    }
}

fn decode_trpc_packet(bytes: &[u8]) -> SourceResult<Value> {
    if bytes.len() < 4 {
        return Err(BAD_RESPONSE);
    }
    let declared = u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]) as usize;
    if declared != bytes.len() {
        return Err(BAD_RESPONSE);
    }
    let mut cursor = 4;
    let mut fields: BTreeMap<u64, &[u8]> = BTreeMap::new();
    let mut rpc_error = 0u64;
    while cursor < bytes.len() {
        let key = read_pb_varint(bytes, &mut cursor)?;
        let wire = key & 7;
        let tag = key >> 3;
        if tag == 0 {
            return Err(BAD_RESPONSE);
        }
        match wire {
            0 => {
                let value = read_pb_varint(bytes, &mut cursor)?;
                if tag == 7 {
                    rpc_error = value;
                }
            }
            1 => {
                cursor = cursor.checked_add(8).filter(|&end| end <= bytes.len()).ok_or(BAD_RESPONSE)?;
            }
            2 => {
                let length = usize::try_from(read_pb_varint(bytes, &mut cursor)?)
                    .map_err(|_| BAD_RESPONSE)?;
                let end = cursor.checked_add(length).filter(|&end| end <= bytes.len()).ok_or(BAD_RESPONSE)?;
                fields.insert(tag, &bytes[cursor..end]);
                cursor = end;
            }
            5 => {
                cursor = cursor.checked_add(4).filter(|&end| end <= bytes.len()).ok_or(BAD_RESPONSE)?;
            }
            _ => return Err(BAD_RESPONSE),
        }
    }
    if rpc_error != 0 {
        return Err(BAD_RESPONSE);
    }
    let body = fields.get(&4).ok_or(BAD_RESPONSE)?;
    let value: Value = serde_json::from_slice(body).map_err(|_| BAD_RESPONSE)?;
    check_ret(&value)?;
    Ok(value)
}

pub(crate) fn rpc(
    service: &str,
    method: &str,
    params: &Value,
    ctx: &[(&str, &str)],
    timeout_ms: u32,
) -> SourceResult<Value> {
    let packet = build_trpc_packet(service, method, params, ctx);
    let headers = [
        ("User-Agent", UA),
        ("Referer", "from_browser_qbrn"),
        ("Q-UA2", QUA),
        ("Q-UA", Q_UA),
        ("Q-GUID", GUID),
        ("x-qbrn-cookie", "Q-H5-USERTYPE=0"),
        ("from_browser_qbrn", "1"),
        ("Content-Type", "application/octet-stream"),
        ("PB", "1"),
    ];
    let raw = https_request(TRPC_HOST, &headers, Some(&packet), timeout_ms)?;
    decode_trpc_packet(&raw)
}

pub(crate) fn novel_http_json(
    path: &str,
    body: Option<&Value>,
    extra_headers: &[(&str, &str)],
    timeout_ms: u32,
) -> SourceResult<Value> {
    let url = format!("{NOVEL_HOST}{path}");
    let mut headers = vec![
        ("User-Agent", UA),
        ("Referer", "from_browser_qbrn"),
        ("Q-UA2", QUA),
        ("Q-UA", Q_UA),
        ("Q-GUID", GUID),
        ("x-qbrn-cookie", "Q-H5-USERTYPE=0"),
        ("from_browser_qbrn", "1"),
        ("Content-Type", "application/json"),
        ("reader-version", "0"),
    ];
    headers.extend_from_slice(extra_headers);
    let payload = body.map(|value| value.to_string().into_bytes());
    let raw = https_request(&url, &headers, payload.as_deref(), timeout_ms)?;
    let value: Value = serde_json::from_slice(&raw).map_err(|_| BAD_RESPONSE)?;
    check_ret(&value)?;
    Ok(value)
}

pub(crate) fn check_ret(value: &Value) -> SourceResult<()> {
    if !value.is_object() {
        return Err(BAD_RESPONSE);
    }
    let ret_code = value
        .get("ret_info")
        .and_then(|v| v.get("code"))
        .or_else(|| value.get("ret").and_then(|v| v.get("code").or(Some(v))))
        .or_else(|| value.get("retcode"))
        .or_else(|| value.get("ret_code"))
        .or_else(|| value.get("retCode"));
    if let Some(code) = ret_code.and_then(signed_number) {
        if code != 0 {
            return Err(match code {
                401 | 403 => (code as u16, "QQ浏览器访问受限"),
                404 | -304 => (404, "QQ浏览器资源不存在"),
                429 => (429, "QQ浏览器请求过于频繁"),
                _ => (502, "QQ浏览器服务返回异常状态"),
            });
        }
    }
    Ok(())
}

pub(crate) fn upstream_error(status: u16) -> (u16, &'static str) {
    match status {
        401 | 403 => (status, "QQ浏览器访问受限"),
        404 => (404, "QQ浏览器资源不存在"),
        429 => (429, "QQ浏览器请求过于频繁"),
        _ => (502, "QQ浏览器服务暂时不可用"),
    }
}

pub(crate) fn text(value: &Value) -> &str {
    value.as_str().unwrap_or_default().trim()
}

pub(crate) fn number(value: &Value) -> Option<u64> {
    value
        .as_u64()
        .or_else(|| value.as_str()?.trim().parse().ok())
}

pub(crate) fn signed_number(value: &Value) -> Option<i64> {
    value
        .as_i64()
        .or_else(|| value.as_str()?.trim().parse().ok())
}

pub(crate) fn score_value(value: &Value) -> Option<f64> {
    let score = value
        .as_f64()
        .or_else(|| value.as_str()?.trim().parse().ok())?;
    (score.is_finite() && score > 0.0 && score <= 10.0).then_some(score)
}

pub(crate) fn valid_id(value: &str) -> bool {
    (1..=128).contains(&value.len())
        && value
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'-'))
}

pub(crate) fn require_digits(value: &str) -> SourceResult<()> {
    let ok = (1..=64).contains(&value.len()) && value.bytes().all(|byte| byte.is_ascii_digit());
    ok.then_some(()).ok_or((400, "QQ浏览器资源标识无效"))
}

pub(crate) fn require_id(value: &str) -> SourceResult<()> {
    valid_id(value)
        .then_some(())
        .ok_or((400, "QQ浏览器资源标识无效"))
}

pub(crate) fn id_string(value: &Value) -> Option<String> {
    if let Some(s) = value.as_str().map(str::trim).filter(|s| valid_id(s)) {
        return Some(s.to_owned());
    }
    Some(value.as_u64()?.to_string())
}

pub(crate) fn normalize_cover(primary: &str, fallback: &str) -> Option<String> {
    https_url(primary).or_else(|| https_url(fallback))
}

pub(crate) fn https_url(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let normalized = if let Some(rest) = trimmed.strip_prefix('~') {
        format!("https://ccstatic-1252317822.file.myqcloud.com/bookcoverimg/{rest}")
    } else if trimmed.starts_with("//") {
        format!("https:{trimmed}")
    } else if let Some(rest) = trimmed.strip_prefix("http://") {
        format!("https://{rest}")
    } else {
        trimmed.to_owned()
    };
    let rest = normalized.strip_prefix("https://")?;
    let authority = rest.split(['/', '?', '#']).next()?;
    if authority.is_empty()
        || authority.contains('@')
        || authority.contains(':')
        || normalized.contains(['\\', '<', '>', '"', '\''])
        || normalized.chars().any(char::is_whitespace)
    {
        return None;
    }
    let host = authority.to_ascii_lowercase();
    ALLOWED_MEDIA_HOSTS
        .contains(&host.as_str())
        .then_some(normalized)
}

pub(crate) fn creation_status_from_bool(value: &Value) -> i64 {
    if value == &Value::Bool(true) || number(value) == Some(1) {
        0
    } else if value == &Value::Bool(false) || number(value) == Some(0) {
        1
    } else {
        -1
    }
}

pub(crate) fn creation_status_from_label(label: &str) -> i64 {
    if label.contains("完结") {
        0
    } else if label.contains("连载") {
        1
    } else {
        -1
    }
}

pub(crate) fn book_json(
    book_id: String,
    title: String,
    author: String,
    intro: String,
    cover_url: Option<String>,
    tags: Vec<String>,
    score: Option<f64>,
    creation_status: i64,
    word_number: u64,
    read_count: Option<String>,
    badge: Option<String>,
) -> Value {
    let mut obj = json!({
        "bookId": book_id,
        "title": title,
        "author": author,
        "intro": intro,
        "coverUrl": cover_url,
        "tags": tags,
        "score": score,
        "creationStatus": creation_status,
        "wordNumber": word_number,
    });
    if let Some(rc) = read_count.filter(|s| !s.is_empty()) {
        obj["readCount"] = json!(rc);
    }
    if let Some(b) = badge.filter(|s| !s.is_empty()) {
        obj["badge"] = json!(b);
    }
    obj
}
