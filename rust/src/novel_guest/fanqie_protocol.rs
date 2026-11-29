//! Adapt the provider's novel responses to the app's published JSON v1 protocol.

use std::collections::HashSet;

use once_cell::sync::Lazy;
use regex::Regex;
use serde::Deserialize;
use serde_json::{json, Value};

use crate::endpoints::{content_util::process_full_content, Params, Server};
use crate::novel_profile::NovelPluginProfile;

mod discovery;
mod reviews;

const MAX_OFFSET: u64 = 1_000_000;
const DIRECTORY_PAGE: usize = 300;

pub(super) fn meta(mut base: Value) -> Value {
    base["bookstoreFeed"] = json!(false);
    for capability in [
        "searchCue",
        "hotSearch",
        "categories",
        "rankings",
        "author",
        "relatedWorks",
        "bookReviews",
        "commentReplies",
        "chapterReviews",
    ] {
        base["capabilities"][capability] = json!(1);
    }
    if let Some(id) = option_env!("FQ_FANQIE_JSON_SOURCE_ID") {
        base["sourceId"] = json!(id);
    }
    base["channels"] = json!([
        {"id": "recommended", "title": "推荐"},
        {"id": "novels", "title": "小说"},
    ]);
    base
}

pub(super) async fn request(server: &Server, path: &str, query: &str) -> (u16, Value) {
    let Some(rest) = path.strip_prefix("/v1/") else {
        return super::failure(404, "书源接口不存在");
    };
    let path: Vec<_> = rest.split('/').collect();
    let params = Params::parse(query);
    if let ["home", channel @ ("recommended" | "novels")] = path.as_slice() {
        return match home(server, channel, &params).await {
            Ok(body) => (200, body),
            Err(response) => response,
        };
    }
    let result = match path.as_slice() {
        ["search"] => match offset(&params) {
            Some(offset) => search(server, &params, offset).await,
            None => Err(super::failure(400, "无效的分页游标")),
        },
        ["search", "cue"] => discovery::cue(server).await,
        ["search", "hot"] => discovery::hot(server).await,
        ["categories"] => discovery::categories(server, &params).await,
        ["rankings"] => discovery::rank_catalog(server).await,
        ["rankings", id] if book_id(id) => discovery::rank_page(server, id, &params).await,
        ["authors", id] if crate::novel_profile::valid_novel_id(id) => {
            discovery::author(server, id).await
        }
        ["books", id, "related"] if book_id(id) => discovery::related(server, id).await,
        ["books", id, "reviews"] if book_id(id) => reviews::book(server, id, &params).await,
        ["books", id, "reviews", comment, "replies"] if book_id(id) && book_id(comment) => {
            reviews::replies(server, id, id, comment, false).await
        }
        ["books", id, "chapters", chapter, "reviews"] if book_id(id) && book_id(chapter) => {
            reviews::ideas(server, chapter).await
        }
        ["books", id, "chapters", chapter, "paragraphs", index, "reviews"]
            if book_id(id) && book_id(chapter) =>
        {
            reviews::paragraph(server, id, chapter, index, &params).await
        }
        ["books", id, "chapters", chapter, "reviews", comment, "replies"]
            if book_id(id) && book_id(chapter) && book_id(comment) =>
        {
            reviews::replies(server, id, chapter, comment, true).await
        }
        ["books", id] if book_id(id) => detail(server, id).await,
        ["books", id, "chapters"] if book_id(id) => match offset(&params) {
            Some(offset) => directory(server, id, offset as usize).await,
            None => Err(super::failure(400, "无效的分页游标")),
        },
        ["books", book, "chapters", chapter] if book_id(book) && book_id(chapter) => {
            chapter_content(server, book, chapter).await
        }
        _ => return super::failure(404, "书源接口不存在"),
    };
    match result {
        Ok(body) => (200, body),
        Err(response) => response,
    }
}

type SourceResult = Result<Value, (u16, Value)>;

async fn fetch(server: &Server, path: &str, params: &[(&str, &str)]) -> SourceResult {
    let query = url::form_urlencoded::Serializer::new(String::new())
        .extend_pairs(params)
        .finish();
    let (status, response) =
        super::native_request(server, NovelPluginProfile::Fanqie, path, &query).await;
    if status != 200 {
        return Err((status, response));
    }
    if integer(&response["code"]).is_some_and(|code| code != 0 && code != 200) {
        return Err(super::failure(502, "书源返回了错误"));
    }
    Ok(response)
}

async fn search(server: &Server, params: &Params, offset: u64) -> SourceResult {
    let query = params.get_str("q");
    let query = query.trim();
    if query.is_empty() || query.len() > 768 {
        return Err(super::failure(400, "请输入书名或作者"));
    }
    let response = fetch(
        server,
        "/api/v1/search",
        &[("query", query), ("offset", &offset.to_string())],
    )
    .await?;
    let body = payload(&response);
    let tab = rows(&body["search_tabs"])
        .iter()
        .find(|tab| integer(&tab["tab_type"]) == Some(3));
    let items = tab
        .map(|tab| collect_books(&tab["data"], 4))
        .unwrap_or_default();
    let next = tab
        .and_then(|tab| next_offset(tab, offset))
        .map(|next| next.to_string());
    Ok(json!({"items": items, "nextCursor": next}))
}

async fn detail(server: &Server, id: &str) -> SourceResult {
    let response = fetch(server, &format!("/api/v1/books/{id}/detail"), &[]).await?;
    let data = payload(&response);
    book(data)
        .filter(|value| value["bookId"] == id)
        .ok_or_else(|| super::failure(404, "未找到该书籍"))
}

async fn directory(server: &Server, id: &str, offset: usize) -> SourceResult {
    let response = fetch(server, &format!("/api/v1/books/{id}/directory"), &[]).await?;
    let data = payload(&response);
    let chapters = directory_items(data).ok_or_else(|| super::failure(502, "书源未返回目录"))?;
    let mut items = Vec::new();
    for (position, entry) in chapters
        .iter()
        .enumerate()
        .skip(offset)
        .take(DIRECTORY_PAGE)
    {
        let chapter_id = text(entry, &["item_id", "itemId", "chapter_id"]);
        if !book_id(&chapter_id) {
            continue;
        }
        let mut title = text(entry, &["title", "item_name", "chapter_name"]);
        if title.trim().is_empty() {
            title = format!("第 {} 章", position + 1);
        }
        items.push(json!({
            "chapterId": chapter_id,
            "title":title,
            "volumeName":text(entry, &["volume_name", "volumeName"]),
            "version":text(entry, &["version", "item_version", "itemVersion"]),
        }));
    }
    let next = offset + DIRECTORY_PAGE;
    Ok(json!({
        "items":items,
        "nextCursor": (next < chapters.len()).then(|| next.to_string()),
    }))
}

fn directory_items(data: &Value) -> Option<&[Value]> {
    data.get("item_data_list")
        .or_else(|| data["data"].get("item_data_list"))
        .and_then(Value::as_array)
        .map(Vec::as_slice)
}

async fn chapter_content(server: &Server, book: &str, id: &str) -> SourceResult {
    let response = fetch(server, &format!("/api/v1/chapters/{id}"), &[]).await?;
    let data = payload(&response);
    let returned_book = text(&data["novel_data"], &["book_id", "bookId"]);
    if !returned_book.is_empty() && returned_book != book {
        return Err(super::failure(404, "书源返回了其他书籍的章节"));
    }
    let blocks = chapter_blocks(data["content"].as_str().unwrap_or_default());
    if blocks.is_empty() {
        return Err(super::failure(404, "书源未返回正文"));
    }
    Ok(json!({"blocks": blocks, "illustrationsChecked": true}))
}

#[derive(Default, Deserialize)]
struct HomeCursor {
    offset: u64,
    #[serde(default)]
    session: String,
}

async fn home(server: &Server, channel: &str, params: &Params) -> SourceResult {
    let cursor = match params.get("cursor") {
        None => HomeCursor::default(),
        Some(raw) => serde_json::from_str::<HomeCursor>(raw)
            .ok()
            .filter(|cursor| cursor.offset <= MAX_OFFSET && cursor.session.len() <= 256)
            .ok_or_else(|| super::failure(400, "无效的首页游标"))?,
    };
    let tab = if channel == "novels" { 25 } else { 2 };
    let response = fetch(
        server,
        "/api/v1/recommend/homepage",
        &[
            ("tab_type", &tab.to_string()),
            ("offset", &cursor.offset.to_string()),
            ("session_id", &cursor.session),
        ],
    )
    .await?;
    let data = payload(&response);
    let section = match data["tab_item"].as_array() {
        Some(tabs) => tabs
            .iter()
            .find(|item| integer(&item["tab_type"]) == Some(tab))
            .ok_or_else(|| super::failure(502, "书源未返回所选栏目"))?,
        None => data,
    };
    let items = collect_books(section, 12);
    let next = next_offset(section, cursor.offset).map(|offset| {
        json!({
            "offset": offset,
            "session": section["session_id"].as_str().unwrap_or(&cursor.session),
        })
        .to_string()
    });
    Ok(json!({"items": items, "nextCursor": next}))
}

fn payload(response: &Value) -> &Value {
    response
        .get("data")
        .filter(|data| data.is_object())
        .unwrap_or(response)
}

fn offset(params: &Params) -> Option<u64> {
    match params.get("cursor") {
        None => Some(0),
        Some(value) => value
            .parse::<u64>()
            .ok()
            .filter(|value| *value <= MAX_OFFSET),
    }
}

fn next_offset(row: &Value, offset: u64) -> Option<u64> {
    if row["has_more"] == false {
        return None;
    }
    integer(&row["next_offset"])
        .or_else(|| integer(&row["nextOffset"]))
        .filter(|value| *value > offset && *value <= MAX_OFFSET)
}

fn rows(data: &Value) -> &[Value] {
    data.as_array().map_or(&[], Vec::as_slice)
}

fn book_id(value: &str) -> bool {
    (1..=20).contains(&value.len())
        && value.bytes().all(|byte| byte.is_ascii_digit())
        && value.bytes().any(|byte| byte != b'0')
}

fn integer(value: &Value) -> Option<u64> {
    value.as_u64().or_else(|| value.as_str()?.parse().ok())
}

fn text(data: &Value, keys: &[&str]) -> String {
    keys.iter()
        .filter_map(|key| {
            let value = data.get(key)?;
            value
                .as_str()
                .map(|value| value.trim().to_string())
                .or_else(|| value.as_u64().map(|value| value.to_string()))
        })
        .find(|value| !value.is_empty())
        .unwrap_or_default()
}

fn cover_url(value: &str) -> Option<String> {
    let url = url::Url::parse(value).ok()?;
    (url.scheme() == "https"
        && url.domain().is_some()
        && url.username().is_empty()
        && url.password().is_none())
    .then(|| url.into())
}

fn book(data: &Value) -> Option<Value> {
    let id = text(data, &["book_id_str", "book_id", "bookId"]);
    let title = text(data, &["book_name", "raw_book_name", "title"]);
    if !book_id(&id) || title.is_empty() {
        return None;
    }
    let cover = cover_url(&text(
        data,
        &["detail_page_thumb_url", "thumb_url", "cover_url", "cover"],
    ));
    let tags: Vec<_> = rows(&data["category_tags"])
        .iter()
        .map(|tag| text(tag, &["category_name", "name"]))
        .filter(|tag| !tag.is_empty())
        .collect();
    let score = text(data, &["score", "book_score"])
        .parse::<f64>()
        .ok()
        .filter(|score| *score > 0.0 && *score <= 10.0);
    Some(json!({
        "bookId": id,
        "title": title,
        "author": text(data, &["author", "author_name"]),
        "authorId": text(data, &["author_id"]),
        "intro": text(data, &["abstract","intro","book_abstract_v2"]),
        "coverUrl": cover,
        "tags":tags,
        "score":score,
        "creationStatus":integer(&data["creation_status"]),
        "wordNumber":integer(&data["word_number"]),
        "readCount":text(data, &["read_count", "read_count_text"]),
    }))
}

fn collect_books(value: &Value, depth: usize) -> Vec<Value> {
    fn visit(value: &Value, depth: usize, seen: &mut HashSet<String>, output: &mut Vec<Value>) {
        if output.len() >= 120 {
            return;
        }
        if let Some(item) = book(value) {
            let id = item["bookId"].as_str().unwrap_or_default();
            if seen.insert(id.to_string()) {
                output.push(item);
            }
        }
        if depth == 0 {
            return;
        }
        if let Some(items) = value.as_array() {
            for item in items {
                visit(item, depth - 1, seen, output);
            }
        } else if let Some(fields) = value.as_object() {
            for (key, value) in fields {
                if matches!(
                    key.as_str(),
                    "book_data"
                        | "book_info"
                        | "data"
                        | "items"
                        | "books"
                        | "cells"
                        | "cell_list"
                        | "book_list"
                        | "bookshelf"
                        | "cell_data"
                        | "cell_view"
                        | "book"
                        | "content"
                ) {
                    visit(value, depth - 1, seen, output);
                }
            }
        }
    }

    let mut output = Vec::new();
    visit(value, depth, &mut HashSet::new(), &mut output);
    output
}

static NON_CONTENT: Lazy<Regex> = Lazy::new(|| {
    Regex::new(r"(?is)<(?:head|header|footer|script|style)\b[^>]*>.*?</(?:head|header|footer|script|style)\s*>").unwrap()
});
static IMAGES: Lazy<Regex> = Lazy::new(|| Regex::new(r"(?is)<img\b[^>]*>").unwrap());
static IMAGE_ATTR: Lazy<Regex> = Lazy::new(|| {
    Regex::new(r#"(?i)(?:\s|^)(src|data-src|alt)\s*=\s*(?:"([^"]*)"|'([^']*)')"#).unwrap()
});
static ENTITY: Lazy<Regex> = Lazy::new(|| {
    Regex::new(r"&(?:amp|lt|gt|quot|apos|nbsp|#(?:x[0-9A-Fa-f]{1,6}|[0-9]{1,7}));").unwrap()
});

fn entities(raw: &str) -> String {
    ENTITY
        .replace_all(raw, |matched: &regex::Captures<'_>| {
            let raw = &matched[0];
            let decoded = match raw {
                "&amp;" => Some('&'),
                "&lt;" => Some('<'),
                "&gt;" => Some('>'),
                "&quot;" => Some('"'),
                "&apos;" => Some('\''),
                "&nbsp;" => Some(' '),
                _ => {
                    let value = &raw[2..raw.len() - 1];
                    value
                        .strip_prefix('x')
                        .map_or_else(
                            || value.parse::<u32>().ok(),
                            |hex| u32::from_str_radix(hex, 16).ok(),
                        )
                        .and_then(char::from_u32)
                }
            };
            decoded.map_or_else(|| raw.to_owned(), |ch| ch.to_string())
        })
        .into_owned()
}

fn chapter_blocks(raw: &str) -> Vec<Value> {
    fn paragraphs(text: &str, blocks: &mut Vec<Value>, index: &mut usize) {
        let text = process_full_content(text);
        for paragraph in text.lines() {
            let value = entities(paragraph).trim().to_owned();
            if !value.is_empty() {
                blocks.push(json!({"type":"paragraph","text":value,"paraIndex":*index}));
                *index += 1;
            }
        }
    }
    let content = NON_CONTENT.replace_all(raw, "");
    let mut blocks = Vec::new();
    let mut start = 0;
    let mut index = 0;
    for image in IMAGES.find_iter(&content) {
        paragraphs(&content[start..image.start()], &mut blocks, &mut index);
        let mut image_url = None;
        let mut alt = String::new();
        for capture in IMAGE_ATTR.captures_iter(image.as_str()) {
            let value = capture
                .get(2)
                .or_else(|| capture.get(3))
                .map_or("", |entry| entry.as_str());
            if capture[1].eq_ignore_ascii_case("alt") {
                alt = entities(value);
            } else if image_url.is_none() {
                image_url = cover_url(&entities(value));
            }
        }
        if let Some(url) = image_url {
            blocks.push(json!({"type":"image","url":url,"alt":alt}));
        }
        start = image.end();
    }
    paragraphs(&content[start..], &mut blocks, &mut index);
    blocks
}
