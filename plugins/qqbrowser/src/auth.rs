use std::{
    collections::{hash_map::RandomState, HashMap, HashSet},
    hash::{BuildHasher, Hasher},
    time::{SystemTime, UNIX_EPOCH},
};

use serde_json::{json, Value};

use crate::{
    https_raw,
    protocol::{
        normalize_cover, number, rpc, signed_number, text, AUTH_UA, QUA, SVC_ACCOUNT, SVC_SHELF,
    },
    storage_del, storage_get, storage_put, SourceResult,
};

const APPID: &str = "100446242";
const SESSION_KEY: &str = "qq_session";
const GUID_KEY: &str = "qq_guid";
const AUTHORIZE_URL: &str = "https://openmobile.qq.com/oauth2.0/m_authorize?client_id=100446242&scope=all&display=mobile&response_type=token&redirect_uri=auth%3A%2F%2Ftauth.qq.com%2F&cancel_display=1&switch=1&compat_v=1&style=qr&state=qqbrowser";
const XLOGIN_ENTRY_URL: &str = "https://xui.ptlogin2.qq.com/cgi-bin/xlogin?appid=716027609&pt_3rd_aid=100446242&daid=381&pt_skey_valid=0&style=35&s_url=https%3A%2F%2Fopenmobile.qq.com%2Foauth2.0%2Fm_authorize%3Fclient_id%3D100446242%26scope%3Dall%26display%3Dmobile%26response_type%3Dtoken%26redirect_uri%3Dauth%253A%252F%252Ftauth.qq.com%252F%26cancel_display%3D1%26switch%3D1%26compat_v%3D1%26style%3Dqr%26state%3Dqqbrowser";

#[derive(Clone)]
struct Session {
    guid: String,
    qbid: String,
    account_id: String,
    token: String,
    nickname: String,
    expires_at_ms: u64,
}

impl Session {
    fn to_json_bytes(&self) -> SourceResult<Vec<u8>> {
        serde_json::to_vec(&json!({
            "guid": self.guid,
            "qbid": self.qbid,
            "account_id": self.account_id,
            "token": self.token,
            "nickname": self.nickname,
            "expires_at_ms": self.expires_at_ms,
        }))
        .map_err(|_| (500, "序列化 QQ 会话失败"))
    }

    fn from_json_bytes(bytes: &[u8]) -> Option<Self> {
        let value: Value = serde_json::from_slice(bytes).ok()?;
        let session = Self {
            guid: value["guid"].as_str()?.to_owned(),
            qbid: value["qbid"].as_str()?.to_owned(),
            account_id: value["account_id"].as_str()?.to_owned(),
            token: value["token"].as_str()?.to_owned(),
            nickname: value["nickname"].as_str().unwrap_or_default().to_owned(),
            expires_at_ms: value["expires_at_ms"].as_u64().unwrap_or(0),
        };
        if session.qbid.is_empty() || session.account_id.is_empty() || session.token.is_empty() {
            return None;
        }
        Some(session)
    }
}

pub(crate) fn login_spec() -> Value {
    json!({
        "entryUrl": XLOGIN_ENTRY_URL,
        "cookieUrl": "https://openmobile.qq.com/",
        "navigationHosts": [
            "*.ptlogin2.qq.com",
            "openmobile.qq.com",
            "connect.qq.com",
            "graph.qq.com"
        ],
        "sessionCookies": ["p_skey", "skey", "pt4_token"]
    })
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_millis() as u64)
        .unwrap_or(0)
}

fn load_or_create_guid() -> String {
    if let Some(bytes) = storage_get(GUID_KEY) {
        if let Ok(s) = std::str::from_utf8(&bytes) {
            if s.len() == 32 && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')) {
                return s.to_owned();
            }
        }
    }
    let a = RandomState::new().build_hasher().finish();
    let b = RandomState::new().build_hasher().finish();
    let guid = format!("{a:016x}{b:016x}");
    let _ = storage_put(GUID_KEY, guid.as_bytes());
    guid
}

fn load_session() -> Option<Session> {
    let bytes = storage_get(SESSION_KEY)?;
    let session = Session::from_json_bytes(&bytes)?;
    if session.expires_at_ms > 0 && now_ms() >= session.expires_at_ms {
        storage_del(SESSION_KEY);
        return None;
    }
    Some(session)
}

fn parse_cookies(raw: &str) -> HashMap<String, String> {
    let mut map = HashMap::new();
    for part in raw.split(';') {
        let part = part.trim();
        if let Some((k, v)) = part.split_once('=') {
            let name = k.trim();
            let val = v.trim();
            if !name.is_empty() && !val.is_empty() {
                map.insert(name.to_owned(), val.to_owned());
            }
        }
    }
    map
}

fn format_cookies(map: &HashMap<String, String>) -> String {
    map.iter()
        .map(|(k, v)| format!("{k}={v}"))
        .collect::<Vec<_>>()
        .join("; ")
}

fn merge_set_cookies(map: &mut HashMap<String, String>, headers: &[(String, String)]) {
    for (name, value) in headers {
        if name.eq_ignore_ascii_case("set-cookie") {
            if let Some(pair) = value.split(';').next() {
                if let Some((k, v)) = pair.split_once('=') {
                    let k = k.trim();
                    let v = v.trim();
                    if !k.is_empty() && !v.is_empty() {
                        map.insert(k.to_owned(), v.to_owned());
                    }
                }
            }
        }
    }
}

fn is_trusted_oauth_url(url: &str) -> bool {
    let Some(rest) = url.strip_prefix("https://") else {
        return false;
    };
    let host = rest.split(['/', '?', '#']).next().unwrap_or_default();
    matches!(
        host.to_ascii_lowercase().as_str(),
        "openmobile.qq.com" | "ssl.ptlogin2.qq.com" | "ptlogin2.qq.com" | "connect.qq.com"
    )
}

fn extract_auth_callback(text: &str) -> Option<(String, String, u64)> {
    let start = text.find("auth://tauth.qq.com/")?;
    let slice = &text[start..];
    let end = slice
        .find(|c: char| c.is_whitespace() || matches!(c, '"' | '\'' | '<' | '>'))
        .unwrap_or(slice.len());
    let callback = &slice[..end];
    let query_part = callback.split_once('#').or_else(|| callback.split_once('?'))?.1;
    let normalized = query_part.replace('#', "&");
    let mut access_token = String::new();
    let mut openid = String::new();
    let mut expires_in = 86_400u64;
    for (k, v) in form_urlencoded::parse(normalized.as_bytes()) {
        match k.as_ref() {
            "access_token" => access_token = v.into_owned(),
            "openid" => openid = v.into_owned(),
            "expires_in" => {
                if let Ok(sec) = v.parse::<u64>() {
                    if sec > 0 && sec <= 31_536_000 {
                        expires_in = sec;
                    }
                }
            }
            _ => {}
        }
    }
    let token_ok = (16..=256).contains(&access_token.len())
        && access_token
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'));
    let openid_ok = openid.len() == 32 && openid.bytes().all(|b| b.is_ascii_hexdigit());
    (token_ok && openid_ok).then_some((access_token, openid, expires_in))
}

fn exchange_oauth_token(initial_cookie: &str) -> SourceResult<(String, String, u64)> {
    let mut jar = parse_cookies(initial_cookie);
    if !jar.contains_key("skey") && !jar.contains_key("p_skey") && !jar.contains_key("pt4_token") {
        return Err((401, "未获取到有效的 QQ 登录凭证"));
    }
    let mut current_url = AUTHORIZE_URL.to_owned();
    for _ in 0..6 {
        let cookie_header = format_cookies(&jar);
        let headers = [
            ("User-Agent", AUTH_UA),
            ("Referer", "https://openmobile.qq.com/"),
            ("Cookie", cookie_header.as_str()),
        ];
        let reply = https_raw("GET", &current_url, &headers, None, 10_000)?;
        merge_set_cookies(&mut jar, &reply.headers);
        if (300..400).contains(&reply.status) {
            let location = reply
                .headers
                .iter()
                .find(|(k, _)| k.eq_ignore_ascii_case("location"))
                .map(|(_, v)| v.as_str())
                .unwrap_or_default();
            if let Some(parsed) = extract_auth_callback(location) {
                return Ok(parsed);
            }
            if is_trusted_oauth_url(location) {
                current_url = location.to_owned();
                continue;
            }
            return Err((401, "QQ 授权未完成，请重新登录"));
        }
        if let Ok(body_text) = std::str::from_utf8(&reply.body) {
            if let Some(parsed) = extract_auth_callback(body_text) {
                return Ok(parsed);
            }
        }
        return Err((401, "请在登录窗口完成 QQ 授权后再点击完成登录"));
    }
    Err((401, "QQ 授权跳转异常，请重试"))
}

pub(crate) fn complete(body: &Value) -> SourceResult<Value> {
    let cookie = body["cookie"]
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty() && s.len() <= 12 * 1024)
        .ok_or((400, "缺少 QQ 登录凭证"))?;
    let (access_token, openid, expires_in) = exchange_oauth_token(cookie)?;
    let guid = load_or_create_guid();

    let qbid_res = rpc(
        SVC_ACCOUNT,
        "GetQbid",
        &json!({
            "user_base": {"guid": guid, "qua2": QUA},
            "auth_call": {"call_from": "QB"},
            "account": {"account_type": 4, "account_id": openid, "appid": APPID},
            "token": {"token_type": 7, "token": access_token},
        }),
        &[],
        12_000,
    )?;
    if number(&qbid_res["header"]["ret"]) != Some(200) {
        return Err((401, "QQ 账号验证失败"));
    }
    let qbid = text(&qbid_res["user_qbid"]["qbid"]).to_owned();
    if qbid.is_empty() {
        return Err((401, "QQ 账号验证失败"));
    }
    let nickname = text(&qbid_res["user_info"]["nick_name"])
        .chars()
        .take(64)
        .collect::<String>();

    let session = Session {
        guid,
        qbid,
        account_id: openid,
        token: access_token,
        nickname,
        expires_at_ms: now_ms().saturating_add(expires_in * 1000),
    };
    let verify = call_shelf(
        "GetShelf",
        json!({
            "snapshot_timestamp": 0,
            "offset": 0,
            "count": 20,
            "need_detail": true,
            "filter_type": 0,
        }),
        &session,
    )?;
    if !verify["shelf_module_list"].is_array() {
        return Err((502, "QQ 云书架验证响应异常"));
    }
    let encoded = session.to_json_bytes()?;
    storage_put(SESSION_KEY, &encoded)?;
    Ok(json!({
        "ok": true,
        "nickname": session.nickname,
        "total": number(&verify["total_book_num"]).unwrap_or(0),
    }))
}

pub(crate) fn clear() -> SourceResult<Value> {
    storage_del(SESSION_KEY);
    Ok(json!({"ok": true}))
}

fn call_shelf(method: &str, mut params: Value, session: &Session) -> SourceResult<Value> {
    let context = json!({
        "guid": session.guid,
        "qua2": QUA,
        "qbid": session.qbid,
        "id_type": 4,
        "account_id": session.account_id,
        "token": session.token,
        "appid": APPID,
    });
    params["qb_ctx"] = context.clone();
    let ctx_str = context.to_string();
    let result = rpc(
        SVC_SHELF,
        method,
        &params,
        &[("qb_context", ctx_str.as_str()), ("unifyAuth", "1")],
        12_000,
    )?;
    if let Some(code) = signed_number(&result["code"]) {
        if code != 0 {
            return Err((401, "QQ 云书架读取失败，请重新登录"));
        }
    }
    Ok(result)
}

pub(crate) fn records(body: &Value) -> SourceResult<Value> {
    let session = load_session().ok_or((401, "未登录，请先授权 QQ"))?;
    let collection = body["collection"].as_str().unwrap_or_default();
    match collection {
        "history" => Ok(json!({"items": [], "nextCursor": null})),
        "shelf" => shelf_records(&session, body["cursor"].as_str()),
        _ => Err((400, "不支持的账号记录类型")),
    }
}

fn shelf_records(session: &Session, cursor: Option<&str>) -> SourceResult<Value> {
    let group_res = call_shelf("GetUserGroup", json!({}), session)?;
    let mut streams = vec![String::new()];
    let mut seen_groups = HashSet::new();
    for group in group_res["group"]["groups"]
        .as_array()
        .into_iter()
        .flatten()
    {
        let id = text(&group["id"]);
        if !id.is_empty() && seen_groups.insert(id.to_owned()) {
            streams.push(id.to_owned());
        }
    }

    let (mut stream_idx, mut offset) = match cursor {
        None | Some("") => (0usize, 0u64),
        Some(raw) => {
            let (s, o) = raw.split_once(':').ok_or((400, "云书架分页游标无效"))?;
            let s = s.parse::<usize>().map_err(|_| (400, "云书架分页游标无效"))?;
            let o = o.parse::<u64>().map_err(|_| (400, "云书架分页游标无效"))?;
            (s, o)
        }
    };
    if stream_idx >= streams.len() {
        return Ok(json!({"items": [], "nextCursor": null}));
    }

    let mut items = Vec::new();
    let mut seen_books = HashSet::new();
    let mut requests = 0usize;
    while stream_idx < streams.len() && items.is_empty() && requests < 4 {
        requests += 1;
        let group = &streams[stream_idx];
        let mut params = json!({
            "snapshot_timestamp": 0,
            "offset": offset,
            "count": 20,
            "need_detail": true,
            "filter_type": 0,
        });
        if !group.is_empty() {
            params["group_id"] = json!(group);
        }
        let result = call_shelf("GetShelf", params, session)?;
        let modules = result["shelf_module_list"]
            .as_array()
            .ok_or((502, "QQ 云书架列表格式异常"))?;
        let mut module_rows = 0usize;
        for module in modules {
            for row in module["module_info_list"].as_array().into_iter().flatten() {
                module_rows += 1;
                let info_type = number(&row["shelf_info_type"]).unwrap_or(0);
                let allowed = info_type == 1 || (!group.is_empty() && matches!(info_type, 2 | 5));
                if !allowed {
                    continue;
                }
                for book in row["book_module_list"].as_array().into_iter().flatten() {
                    let book_id = text(&book["book_id"]);
                    if !crate::protocol::valid_id(book_id) || !seen_books.insert(book_id.to_owned()) {
                        continue;
                    }
                    let info = &book["info"];
                    let title = text(&info["name"]);
                    if title.is_empty() {
                        continue;
                    }
                    let cover = normalize_cover(
                        text(&info["original_pic_url"]),
                        text(&info["cover_url"]),
                    );
                    let time_ms = number(&info["last_read_time"])
                        .or_else(|| number(&info["update_time"]))
                        .map(|t| if t > 0 && t < 100_000_000_000 { t * 1000 } else { t })
                        .unwrap_or(0);
                    items.push(json!({
                        "bookId": book_id,
                        "title": title,
                        "author": text(&info["author_name"]),
                        "coverUrl": cover,
                        "time": time_ms,
                    }));
                }
            }
        }
        let is_end = result["is_end"] == true || number(&result["is_end"]) == Some(1) || module_rows == 0;
        if is_end || offset >= 10_000 {
            stream_idx += 1;
            offset = 0;
        } else {
            offset += 20;
        }
    }

    let next_cursor = (stream_idx < streams.len()).then(|| format!("{stream_idx}:{offset}"));
    Ok(json!({
        "items": items,
        "nextCursor": next_cursor,
    }))
}
