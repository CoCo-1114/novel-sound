use std::{
    cell::RefCell,
    collections::{BTreeMap, HashSet, VecDeque},
    rc::Rc,
};

use base64::{engine::general_purpose::STANDARD, Engine as _};
use md5::{Digest, Md5};
use serde_json::{json, Value};

use crate::{chapter, https_request, SourceResult};

const BOOK_API: &str = "https://api-bc.wtzw.com";
const CHAPTER_API: &str = "https://api-ks.wtzw.com";
const COMMENT_API: &str = "https://api-cmnt.wtzw.com";
const REQUEST_KEY: &str = "d3dGiJc651gSQ8w1";
const UPSTREAM_ALPHABET: &[u8; 64] =
    b"5NhEilDnz01JC67qSmT89-FkGKor4stuHvBwxOILcdMeAfgPQRbyU2p3VjWX_YZa";
const BASE64_ALPHABET: &[u8; 64] =
    b"+/0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
const BAD_RESPONSE: (u16, &str) = (502, "七猫接口返回了无效数据");

thread_local! {
    static LAST_READER_TYPE: RefCell<Option<(String, bool)>> = const { RefCell::new(None) };
    static COMMENT_CHAPTERS: RefCell<VecDeque<(String, String, Rc<CommentChapter>)>> =
        const { RefCell::new(VecDeque::new()) };
}

fn sign(fields: &BTreeMap<&str, &str>) -> String {
    let mut digest = Md5::new();
    for (key, value) in fields {
        digest.update(key);
        digest.update("=");
        digest.update(value);
    }
    digest.update(REQUEST_KEY);
    format!("{:x}", digest.finalize())
}

fn get(host: &str, path: &str, params: &[(&str, &str)], timeout: u32) -> SourceResult<Value> {
    signed_request(host, path, params, false, timeout)
}

fn signed_request(
    host: &str,
    path: &str,
    params: &[(&str, &str)],
    post: bool,
    timeout: u32,
) -> SourceResult<Value> {
    let mut params: BTreeMap<_, _> = params.iter().copied().collect();
    let signature = sign(&params);
    params.insert("sign", &signature);
    let query = form_urlencoded::Serializer::new(String::new())
        .extend_pairs(params)
        .finish();

    let mut headers = BTreeMap::from([
        ("app-version", "80400"),
        ("platform", "android"),
        ("reg", "0"),
        ("AUTHORIZATION", ""),
        ("application-id", "com.kmxs.reader"),
        ("net-env", "1"),
        ("channel", "unknown"),
        ("qm-params", ""),
    ]);
    let signature = sign(&headers);
    headers.insert("sign", &signature);
    if post {
        headers.insert("content-type", "application/x-www-form-urlencoded");
    }
    let headers: Vec<_> = headers.into_iter().collect();
    let body = if post {
        https_request(&format!("{host}{path}"), &headers, Some(&query), timeout)?
    } else {
        https_request(&format!("{host}{path}?{query}"), &headers, None, timeout)?
    };
    parse_response(&body)
}

pub(crate) fn comment_request(
    path: &str,
    params: &[(&str, &str)],
    post: bool,
    timeout: u32,
) -> SourceResult<Value> {
    let mut response = signed_request(COMMENT_API, path, params, post, timeout)?;
    check_response(&response)?;
    if !response["data"].is_object() {
        return Err(BAD_RESPONSE);
    }
    Ok(response["data"].take())
}

fn parse_response(body: &[u8]) -> SourceResult<Value> {
    let body = body.strip_prefix(b"\xef\xbb\xbf").unwrap_or(body);
    let value: Value = serde_json::from_slice(body).map_err(|_| BAD_RESPONSE)?;
    let Some(encoded) = value["v"].as_str().filter(|s| !s.is_empty()) else {
        return Ok(value);
    };
    let mut decode_map = [0u8; 256];
    for (from, to) in UPSTREAM_ALPHABET.iter().zip(BASE64_ALPHABET) {
        decode_map[*from as usize] = *to;
    }
    decode_map[b'=' as usize] = b'=';
    let mut mapped: Vec<_> = encoded
        .bytes()
        .map(|byte| decode_map[byte as usize])
        .collect();
    mapped.resize(mapped.len().next_multiple_of(4), b'=');
    let body = STANDARD.decode(mapped).map_err(|_| BAD_RESPONSE)?;
    serde_json::from_slice(&body).map_err(|_| BAD_RESPONSE)
}

pub(crate) fn upstream_error(status: u16) -> (u16, &'static str) {
    match status {
        401 | 403 => (status, "七猫访问受限"),
        404 => (404, "七猫资源不存在"),
        429 => (429, "七猫请求过于频繁"),
        _ => (502, "七猫服务暂时不可用"),
    }
}

fn check_response(value: &Value) -> SourceResult<()> {
    if !value.is_object() {
        return Err(BAD_RESPONSE);
    }
    let code = number(&value["code"]);
    if value["errors"].is_null() && (value["code"].is_null() || matches!(code, Some(0 | 200))) {
        return Ok(());
    }
    let status = number(&value["errors"]["code"])
        .or(code)
        .and_then(|code| u16::try_from(code).ok());
    Err(status.map(upstream_error).unwrap_or(BAD_RESPONSE))
}

pub(crate) fn number(value: &Value) -> Option<u64> {
    value.as_u64().or_else(|| value.as_str()?.parse().ok())
}

fn valid_id(value: &str) -> bool {
    (1..=128).contains(&value.len()) && value.bytes().all(|byte| byte.is_ascii_digit())
}

pub(crate) fn require_id(value: &str) -> SourceResult<()> {
    valid_id(value)
        .then_some(())
        .ok_or((400, "七猫资源标识无效"))
}

fn id(value: &Value) -> Option<String> {
    if let Some(value) = value.as_str().filter(|value| valid_id(value)) {
        return Some(value.into());
    }
    Some(value.as_u64()?.to_string())
}

pub(crate) fn text(value: &Value) -> &str {
    value.as_str().unwrap_or_default().trim()
}

fn first_text<'a>(row: &'a Value, keys: &[&str]) -> &'a str {
    keys.iter()
        .map(|key| text(&row[key]))
        .find(|value| !value.is_empty())
        .unwrap_or_default()
}

pub(crate) fn https_url(value: &str) -> Option<String> {
    let value = value.trim();
    let (absolute, rest) = if let Some(rest) = value.strip_prefix("//") {
        (format!("https:{value}"), rest)
    } else {
        (value.to_owned(), value.strip_prefix("https://")?)
    };
    let authority = rest.split(['/', '?', '#']).next()?;
    if authority.is_empty()
        || authority.contains('@')
        || value.contains(['\\', '<', '>', '"', '\''])
        || value.chars().any(char::is_whitespace)
    {
        return None;
    }
    Some(absolute)
}

pub(crate) fn book_item(row: &Value, detail: bool) -> Option<Value> {
    let id = id(&row["id"])?;
    let title = chapter::plain_text(first_text(row, &["original_title", "title"]));
    if title.is_empty() {
        return None;
    }
    let author = chapter::plain_text(first_text(row, &["original_author", "author"]));
    let mut tags: Vec<_> = row["book_tag_list"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|tag| text(&tag["title"]))
        .filter(|tag| !tag.is_empty())
        .map(str::to_owned)
        .collect();
    let creation_status = match number(&row["is_over"]) {
        Some(0) => 1,
        Some(1) => 2,
        _ => -1,
    };
    let mut intro = chapter::plain_text(text(&row["intro"]));
    let score = [&row["score"], &row["attribute"]["score"]]
        .into_iter()
        .filter_map(|value| value.as_f64().or_else(|| value.as_str()?.parse().ok()))
        .find(|score| *score > 0.0 && *score <= 10.0);
    if detail {
        if let Some(score) = score {
            tags.insert(0, format!("评分 {score}"));
        }
        let statement = chapter::plain_text(text(&row["statement"]));
        if !statement.is_empty() {
            if !intro.is_empty() {
                intro.push_str("\n\n");
            }
            intro.push_str(&statement);
        }
    }
    Some(json!({
        "bookId": id, "title": title, "author": author, "intro": intro,
        "coverUrl": https_url(text(&row["image_link"])), "tags": tags, "score": score,
        "creationStatus": creation_status, "wordNumber": number(&row["words_num"]).unwrap_or(0),
    }))
}

pub(crate) fn search(query: &str) -> SourceResult<Value> {
    let mut keyword = None;
    let mut cursor = None;
    for (name, value) in form_urlencoded::parse(query.as_bytes()) {
        match name.as_ref() {
            "q" => keyword = Some(value),
            "cursor" => cursor = Some(value),
            _ => {}
        }
    }
    let keyword = keyword.as_deref().unwrap_or_default().trim();
    if keyword.is_empty() {
        return Ok(json!({"items": [], "nextCursor": null}));
    }
    let page: u32 = cursor
        .as_deref()
        .unwrap_or("1")
        .parse()
        .ok()
        .filter(|page| *page > 0)
        .ok_or((400, "七猫搜索游标无效"))?;
    let response = get(
        BOOK_API,
        "/search/v1/words",
        &[
            ("gender", "3"),
            ("imei_ip", "2937357107"),
            ("page", &page.to_string()),
            ("wd", keyword),
        ],
        12_000,
    )?;
    check_response(&response)?;
    let data = &response["data"];
    let books = data["books"].as_array().ok_or(BAD_RESPONSE)?;
    let mut seen = HashSet::new();
    let items: Vec<_> = books
        .iter()
        .filter_map(|book| {
            let item = book_item(book, false)?;
            seen.insert(item["bookId"].as_str()?.to_owned())
                .then_some(item)
        })
        .collect();
    let next = number(&data["meta"]["next_page"])
        .filter(|next| !books.is_empty() && *next > u64::from(page) && u32::try_from(*next).is_ok())
        .map(|next| next.to_string());
    Ok(json!({"items": items, "nextCursor": next}))
}

pub(crate) fn leader_board(tab: &str, board: &str) -> SourceResult<Vec<Value>> {
    let mut response = get(
        BOOK_API,
        "/api/v1/leader-board",
        &[
            ("rank_type", board),
            ("category_id", "0"),
            ("category_type", "0"),
            ("tab_type", tab),
            ("imei_ip", "2937357107"),
            ("book_privacy", "1"),
            ("read_preference", "0"),
            ("page_no", "1"),
        ],
        10_000,
    )?;
    check_response(&response)?;
    if response["data"]["rank_type"] != board {
        return Err(BAD_RESPONSE);
    }
    match response["data"]["books"].take() {
        Value::Array(books) => Ok(books),
        _ => Err(BAD_RESPONSE),
    }
}

pub(crate) fn book(book_id: &str) -> SourceResult<Value> {
    require_id(book_id)?;
    let response = get(
        BOOK_API,
        "/api/v4/book/detail",
        &[
            ("id", book_id),
            ("imei_ip", "2937357107"),
            ("teeny_mode", "0"),
        ],
        12_000,
    )?;
    check_response(&response)?;
    let data = &response["data"];
    let item = std::iter::once(&data["book"])
        .chain([data, &response].into_iter().filter(|row| {
            ["author", "words_num", "image_link"]
                .iter()
                .any(|key| row.get(key).is_some())
        }))
        .filter_map(|row| book_item(row, true))
        .find(|item| item["bookId"] == book_id);
    item.ok_or(BAD_RESPONSE)
}

pub(crate) fn directory(book_id: &str) -> SourceResult<Value> {
    require_id(book_id)?;
    let response = get(
        CHAPTER_API,
        "/api/v1/chapter/chapter-list",
        &[("id", book_id)],
        12_000,
    )?;
    check_response(&response)?;
    let data = &response["data"];
    let rows = data["chapter_lists"].as_array().ok_or(BAD_RESPONSE)?;
    let mut items = Vec::with_capacity(rows.len());
    for row in rows {
        let chapter_id = id(&row["id"]).ok_or(BAD_RESPONSE)?;
        let title = text(&row["title"]);
        if title.is_empty() {
            return Err(BAD_RESPONSE);
        }
        let volume = first_text(row, &["volume_name", "volume_title"]);
        items.push(json!({"chapterId": chapter_id, "title": title, "volumeName": volume}));
    }
    let alternate = number(&data["reader_type"]) == Some(4);
    LAST_READER_TYPE.with(|last| *last.borrow_mut() = Some((book_id.to_owned(), alternate)));
    Ok(json!({"items": items, "nextCursor": null}))
}

pub(crate) fn chapter(book_id: &str, chapter_id: &str) -> SourceResult<Value> {
    load_chapter(book_id, chapter_id).map(|(response, _)| response)
}

pub(crate) struct CommentChapter {
    pub md5: String,
    pub paragraph_ids: Vec<(u32, u32)>,
}

pub(crate) fn comment_chapter(book_id: &str, chapter_id: &str) -> SourceResult<Rc<CommentChapter>> {
    let cached = COMMENT_CHAPTERS.with(|chapters| {
        chapters.borrow().iter().find_map(|(book, chapter, entry)| {
            (book == book_id && chapter == chapter_id).then(|| Rc::clone(entry))
        })
    });
    if let Some(entry) = cached {
        return Ok(entry);
    }
    load_chapter(book_id, chapter_id).map(|(_, entry)| entry)
}

fn load_chapter(book_id: &str, chapter_id: &str) -> SourceResult<(Value, Rc<CommentChapter>)> {
    require_id(book_id)?;
    require_id(chapter_id)?;
    let params = [
        ("id", book_id),
        ("chapterId", chapter_id),
        ("reader_agent", "1"),
    ];
    let path = "/api/v1/chapter/content";
    let alternate = LAST_READER_TYPE.with(|last| {
        last.borrow()
            .as_ref()
            .is_some_and(|(book, alternate)| book == book_id && *alternate)
    });
    let request = |alternate| {
        get(
            CHAPTER_API,
            path,
            &params[..if alternate { 3 } else { 2 }],
            8_000,
        )
    };
    let response = match request(alternate) {
        // Try the other reader format only when the first route reports the chapter missing.
        Ok(response) if missing_chapter(&response) => request(!alternate)?,
        result => result?,
    };
    check_response(&response)?;
    let data = &response["data"];
    if id(&data["id"]).is_some_and(|id| id != chapter_id) {
        return Err(BAD_RESPONSE);
    }
    let content = data["content"].as_str().ok_or(BAD_RESPONSE)?;
    let decoded = chapter::decode(content)?;
    let md5 = text(&data["content_md5"]);
    let entry = Rc::new(CommentChapter {
        md5: md5.to_owned(),
        paragraph_ids: decoded.paragraph_ids,
    });
    COMMENT_CHAPTERS.with(|chapters| {
        let mut chapters = chapters.borrow_mut();
        chapters.retain(|(book, chapter, _)| book != book_id || chapter != chapter_id);
        chapters.push_back((book_id.to_owned(), chapter_id.to_owned(), Rc::clone(&entry)));
        if chapters.len() > 8 {
            chapters.pop_front();
        }
    });
    Ok((decoded.response, entry))
}

fn missing_chapter(response: &Value) -> bool {
    let details = first_text(&response["errors"], &["details", "message"]);
    let details = if details.is_empty() {
        first_text(response, &["message", "msg"])
    } else {
        details
    };
    let details = details.to_ascii_lowercase();
    if [
        "登录",
        "权限",
        "禁止",
        "付费",
        "购买",
        "订阅",
        "会员",
        "验证码",
        "unauthorized",
        "forbidden",
        "paywall",
        "payment",
        "token",
    ]
    .iter()
    .any(|term| details.contains(term))
        || matches!(number(&response["code"]), Some(401 | 403 | 429))
        || matches!(number(&response["errors"]["code"]), Some(401 | 403 | 429))
    {
        return false;
    }
    [
        "章节不存在",
        "章节未找到",
        "未找到章节",
        "chapter not found",
        "chapter does not exist",
    ]
    .iter()
    .any(|term| details.contains(term))
}
