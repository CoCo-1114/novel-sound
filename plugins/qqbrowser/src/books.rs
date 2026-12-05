use std::{
    cell::RefCell,
    collections::{HashSet, VecDeque},
    rc::Rc,
};

use serde_json::{json, Value};

use crate::{
    https_request,
    protocol::{
        book_json, creation_status_from_bool, https_url, id_string, normalize_cover,
        novel_http_json, number, require_digits, require_id, rpc, score_value, text, SEARCH_HOST,
        SVC_CONTENT, SVC_PROFILE, UA,
    },
    SourceResult,
};

const BAD_RESPONSE: (u16, &str) = (502, "QQ浏览器接口返回了无效数据");

pub(crate) struct ChapterMeta {
    pub uid: String,
    pub paragraphs: Vec<String>,
}

thread_local! {
    static CHAPTER_CACHE: RefCell<VecDeque<(String, String, Rc<ChapterMeta>)>> =
        const { RefCell::new(VecDeque::new()) };
    static RELATED_CACHE: RefCell<VecDeque<(String, Vec<Value>)>> =
        const { RefCell::new(VecDeque::new()) };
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
    if keyword.is_empty() || cursor.as_deref().is_some_and(|c| !c.is_empty()) {
        return Ok(json!({"items": [], "nextCursor": null}));
    }
    let encoded_q: String = form_urlencoded::Serializer::new(String::new())
        .append_pair("tabId", "360")
        .append_pair("q", keyword)
        .finish();
    let url = format!("{SEARCH_HOST}/ajax/real/search_result?{encoded_q}");
    let referer = format!("{SEARCH_HOST}/page/real/search_result?{encoded_q}");
    let headers = [("User-Agent", UA), ("Referer", referer.as_str())];
    let raw = https_request(&url, &headers, None, 12_000)?;
    let payload: Value = serde_json::from_slice(&raw).map_err(|_| BAD_RESPONSE)?;
    let states = payload["data"]["state"].as_array().ok_or(BAD_RESPONSE)?;

    let mut seen = HashSet::new();
    let mut items = Vec::new();
    for state in states {
        if state["dataName"].as_str() != Some("novel_search_list") {
            continue;
        }
        let Some(rows) = state["items"].as_array() else {
            continue;
        };
        for row in rows {
            let Some(book_id) = extract_search_book_id(row) else {
                continue;
            };
            if !seen.insert(book_id.clone()) {
                continue;
            }
            let title = text(&row["title"]).to_owned();
            if title.is_empty() {
                continue;
            }
            let author = text(&row["author"])
                .split('|')
                .next()
                .map(str::trim)
                .unwrap_or_default()
                .to_owned();
            let intro = text(&row["abstract"]).to_owned();
            let cover = https_url(text(&row["cover_url"]));
            let tags: Vec<String> = text(&row["tag_views"])
                .split_whitespace()
                .filter(|tag| !tag.is_empty())
                .map(str::to_owned)
                .collect();
            let status = match number(&row["is_finished"]) {
                Some(1) => 0,
                Some(0) => 1,
                _ => -1,
            };
            let badge = text(&row["label_text"]);
            items.push(book_json(
                book_id,
                title,
                author,
                intro,
                cover,
                tags,
                None,
                status,
                0,
                None,
                (!badge.is_empty()).then(|| badge.to_owned()),
            ));
        }
    }
    Ok(json!({"items": items, "nextCursor": null}))
}

fn extract_search_book_id(row: &Value) -> Option<String> {
    let jump = text(&row["jump_url"]);
    if let Some(pos) = jump.find("bookId=") {
        let digits: String = jump[pos + 7..]
            .bytes()
            .take_while(|byte| byte.is_ascii_digit())
            .map(char::from)
            .collect();
        if !digits.is_empty() && require_digits(&digits).is_ok() {
            return Some(digits);
        }
    }
    let doc_id = text(&row["docId"]);
    if let Some((_, suffix)) = doc_id.split_once('_') {
        if require_digits(suffix).is_ok() {
            return Some(suffix.to_owned());
        }
    }
    None
}

fn fetch_profile(book_id: &str) -> SourceResult<Value> {
    require_digits(book_id)?;
    let response = rpc(
        SVC_PROFILE,
        "GetBookProfileInfo",
        &json!({"book_id": book_id, "qb_ctx": {}}),
        &[("qb_context", "{}")],
        12_000,
    )?;
    let related = response["recommend_books"]
        .as_array()
        .cloned()
        .unwrap_or_default();
    RELATED_CACHE.with(|cache| {
        let mut cache = cache.borrow_mut();
        cache.retain(|(id, _)| id != book_id);
        cache.push_back((book_id.to_owned(), related));
        if cache.len() > 16 {
            cache.pop_front();
        }
    });
    Ok(response)
}

pub(crate) fn book(book_id: &str) -> SourceResult<Value> {
    let response = fetch_profile(book_id)?;
    let profile = &response["book_profile"];
    let title = text(&profile["book_name"]).to_owned();
    if title.is_empty() {
        return Err((404, "QQ浏览器书籍不存在或已下架"));
    }
    let author = text(&profile["author_name"]).to_owned();
    let intro = text(&profile["summary"]).to_owned();
    let cover = normalize_cover(
        text(&profile["original_pic_url"]),
        text(&profile["book_pic_url"]),
    );
    let mut tags = Vec::new();
    let mut seen = HashSet::new();
    if let Some(raw_tags) = profile["tags"].as_array() {
        for tag in raw_tags {
            let desc = text(&tag["desc"]);
            if !desc.is_empty() && seen.insert(desc.to_owned()) {
                tags.push(desc.to_owned());
            }
        }
    }
    let category = text(&profile["category"]);
    if tags.is_empty() && !category.is_empty() {
        tags.push(category.to_owned());
    }
    let status = creation_status_from_bool(&profile["is_finish"]);
    let score = score_value(&profile["score"]);
    let word_number = number(&profile["content_size"]).unwrap_or(0);
    let read_count = number(&profile["user_read_number"])
        .filter(|&count| count > 0)
        .map(|count| count.to_string());
    Ok(book_json(
        book_id.to_owned(),
        title,
        author,
        intro,
        cover,
        tags,
        score,
        status,
        word_number,
        read_count,
        None,
    ))
}

pub(crate) fn related(book_id: &str) -> SourceResult<Value> {
    require_digits(book_id)?;
    let cached = RELATED_CACHE.with(|cache| {
        cache
            .borrow()
            .iter()
            .find(|(id, _)| id == book_id)
            .map(|(_, rows)| rows.clone())
    });
    let rows = match cached {
        Some(rows) => rows,
        None => fetch_profile(book_id)?["recommend_books"]
            .as_array()
            .cloned()
            .unwrap_or_default(),
    };
    let mut seen = HashSet::new();
    let items: Vec<Value> = rows
        .iter()
        .filter_map(|row| {
            let id = id_string(&row["book_id"])?;
            if id == book_id || !seen.insert(id.clone()) {
                return None;
            }
            let title = text(&row["book_name"]);
            if title.is_empty() {
                return None;
            }
            let cover = normalize_cover(text(&row["original_pic_url"]), text(&row["book_pic_url"]));
            let label = {
                let author = text(&row["author_name"]);
                if !author.is_empty() {
                    author
                } else {
                    text(&row["category"])
                }
            };
            Some(json!({
                "kind": "book",
                "id": id,
                "title": title,
                "coverUrl": cover,
                "label": label,
            }))
        })
        .collect();
    Ok(json!({"items": items}))
}

pub(crate) fn directory(book_id: &str) -> SourceResult<Value> {
    require_digits(book_id)?;
    let response = novel_http_json(
        &format!("/cgi-bin/novel_reader/catalog?book_id={book_id}"),
        None,
        &[],
        12_000,
    )?;
    let rows = response["catalog"].as_array().ok_or(BAD_RESPONSE)?;
    if rows.is_empty() {
        return Err((404, "QQ浏览器目录为空"));
    }
    let mut items = Vec::with_capacity(rows.len());
    let mut seen = HashSet::new();
    for row in rows {
        let Some(seq) = number(&row["serial_id"]).filter(|&value| value > 0) else {
            continue;
        };
        let uid = id_string(&row["chapter_id"]).unwrap_or_default();
        let chapter_id = if !uid.is_empty() && uid.len() <= 80 {
            format!("{seq}_{uid}")
        } else {
            seq.to_string()
        };
        if !seen.insert(chapter_id.clone()) {
            continue;
        }
        let raw_title = text(&row["serial_name"]);
        let title = if raw_title.is_empty() {
            format!("第{seq}章")
        } else {
            raw_title.to_owned()
        };
        items.push(json!({
            "chapterId": chapter_id,
            "title": title,
            "volumeName": "",
        }));
    }
    Ok(json!({"items": items, "nextCursor": null}))
}

pub(crate) fn parse_chapter_id(chapter_id: &str) -> SourceResult<(u64, &str)> {
    require_id(chapter_id)?;
    let (seq_str, uid) = chapter_id.split_once('_').unwrap_or((chapter_id, ""));
    let seq = seq_str
        .parse::<u64>()
        .ok()
        .filter(|&value| value > 0)
        .ok_or((400, "QQ浏览器章节标识无效"))?;
    Ok((seq, uid))
}

pub(crate) fn chapter(book_id: &str, chapter_id: &str) -> SourceResult<Value> {
    load_chapter(book_id, chapter_id).map(|(response, _)| response)
}

pub(crate) fn chapter_meta(book_id: &str, chapter_id: &str) -> SourceResult<Rc<ChapterMeta>> {
    if let Some(entry) = CHAPTER_CACHE.with(|cache| {
        cache
            .borrow()
            .iter()
            .find(|(b, c, _)| b == book_id && c == chapter_id)
            .map(|(_, _, entry)| Rc::clone(entry))
    }) {
        return Ok(entry);
    }
    let (_, uid) = parse_chapter_id(chapter_id)?;
    if !uid.is_empty() {
        return Ok(Rc::new(ChapterMeta {
            uid: uid.to_owned(),
            paragraphs: Vec::new(),
        }));
    }
    load_chapter(book_id, chapter_id).map(|(_, meta)| meta)
}

fn load_chapter(book_id: &str, chapter_id: &str) -> SourceResult<(Value, Rc<ChapterMeta>)> {
    require_digits(book_id)?;
    let (seq, catalog_uid) = parse_chapter_id(chapter_id)?;
    let params = json!({
        "ContentAnchorBatch": [{"BookID": book_id, "ChapterSeqNo": [seq]}],
        "Scene": "chapter",
        "User": {
            "GUID": crate::protocol::GUID,
            "QBID": "",
            "AppType": 1,
            "UID": "",
            "UIDToken": "",
            "QUA": crate::protocol::QUA,
            "AppID": "",
        },
        "ReaderVersion": 1,
        "IsAutoPay": false,
    });
    let response = rpc(SVC_CONTENT, "doADRead", &params, &[("unifyAuth", "1")], 12_000)?;
    let content_list = response["Content"]
        .as_array()
        .filter(|list| !list.is_empty())
        .ok_or((403, "未返回正文或章节访问受限"))?;

    let mut raw_chunks = Vec::new();
    let mut real_uid = catalog_uid.to_owned();
    for entry in content_list {
        if let Some(code) = crate::protocol::signed_number(&entry["Code"]) {
            if code != 0 {
                let msg = text(&entry["ErrMsg"]);
                if ["付费", "购买", "订阅", "会员", "登录", "权限"]
                    .iter()
                    .any(|term| msg.contains(term))
                {
                    return Err((403, "章节需要付费或会员权限"));
                }
                return Err((502, "QQ浏览器章节暂无法读取"));
            }
        }
        let cid = text(&entry["ChapterInfo"]["ChapterID"]);
        if !cid.is_empty() {
            real_uid = cid.to_owned();
        }
        if let Some(lines) = entry["Content"].as_array() {
            for line in lines {
                if let Some(s) = line.as_str() {
                    raw_chunks.push(s);
                }
            }
        }
    }
    if raw_chunks.is_empty() {
        return Err((502, "QQ浏览器未返回可读正文"));
    }

    let joined = normalize_line_breaks(&raw_chunks.join("\n"));
    let mut blocks = Vec::new();
    let mut paragraphs = Vec::new();
    for line in joined.split('\n') {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let para_index = paragraphs.len() as u32 + 1;
        paragraphs.push(trimmed.to_owned());
        blocks.push(json!({
            "type": "paragraph",
            "text": trimmed,
            "paraIndex": para_index,
        }));
    }
    if blocks.is_empty() {
        return Err((502, "QQ浏览器未返回可阅读的章节正文"));
    }

    let meta = Rc::new(ChapterMeta {
        uid: real_uid,
        paragraphs,
    });
    CHAPTER_CACHE.with(|cache| {
        let mut cache = cache.borrow_mut();
        cache.retain(|(b, c, _)| b != book_id || c != chapter_id);
        cache.push_back((book_id.to_owned(), chapter_id.to_owned(), Rc::clone(&meta)));
        if cache.len() > 8 {
            cache.pop_front();
        }
    });
    Ok((
        json!({"blocks": blocks, "illustrationsChecked": true}),
        meta,
    ))
}

fn normalize_line_breaks(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let bytes = raw.as_bytes();
    let mut index = 0;
    while index < bytes.len() {
        if bytes[index] == b'\r' {
            out.push('\n');
            if bytes.get(index + 1) == Some(&b'\n') {
                index += 2;
            } else {
                index += 1;
            }
            continue;
        }
        if bytes[index] == b'<' {
            let rest = &raw[index..];
            if let Some(end) = rest.find('>') {
                if end <= 16 {
                    let tag = rest[1..end].trim();
                    if tag.eq_ignore_ascii_case("br") || tag.eq_ignore_ascii_case("br/") {
                        out.push('\n');
                        index += end + 1;
                        continue;
                    }
                }
            }
        }
        let ch = raw[index..].chars().next().unwrap();
        out.push(ch);
        index += ch.len_utf8();
    }
    out
}
