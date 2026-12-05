use std::collections::{BTreeMap, HashSet};

use serde_json::{json, Value};

use crate::qimao::{comment_chapter, comment_request, https_url, number, require_id, text};
use crate::SourceResult;

// Reserve a distinct index for chapter-wide comments, outside body text.
const CHAPTER_END: u64 = u32::MAX as u64 + 1;
const BAD_RESPONSE: (u16, &str) = (502, "七猫评论接口返回了无效数据");

pub(crate) fn index(book: &str, chapter: &str) -> SourceResult<Value> {
    require_id(book)?;
    require_id(chapter)?;
    let metadata = comment_chapter(book, chapter);
    let chapter_count = chapter_count(book, chapter);
    let bubbles = match &metadata {
        Ok(metadata)
            if !metadata.paragraph_ids.is_empty()
                && metadata.md5.len() == 32
                && metadata.md5.bytes().all(|byte| byte.is_ascii_hexdigit()) =>
        {
            let chapters = json!([{"chapter_id": chapter, "chapter_md5": metadata.md5}]);
            comment_request(
                "/api/v1/paragraph/bubbles",
                &[("book_id", book), ("chapters", &chapters.to_string())],
                true,
                4_000,
            )
            .and_then(|data| {
                let rows = data["chapters"].as_array().ok_or(BAD_RESPONSE)?;
                let mut counts = BTreeMap::new();
                if let Some(row) = rows
                    .iter()
                    .find(|row| matches_id(&row["chapter_id"], chapter))
                {
                    for bubble in list(&row["bubbles"])? {
                        let hash = text(&bubble["p"]);
                        let parsed = u32::from_str_radix(hash, 16);
                        if let (8, Ok(index), Some(count)) =
                            (hash.len(), parsed, number(&bubble["c"]))
                        {
                            if count > 0 {
                                counts.insert(index, count);
                            }
                        }
                    }
                }
                Ok(metadata
                    .paragraph_ids
                    .iter()
                    .filter_map(|(index, hash)| counts.get(hash).map(|count| (*index, *count)))
                    .collect())
            })
        }
        Ok(_) => Ok(BTreeMap::new()),
        Err(error) => Err(*error),
    };
    if let (Err(error), Err(_)) = (&bubbles, &chapter_count) {
        return Err(*error);
    }
    let mut items: Vec<_> = bubbles
        .unwrap_or_default()
        .into_iter()
        .map(|(index, count)| json!({"index": index, "count": count}))
        .collect();
    if let Ok(count) = chapter_count {
        if count > 0 {
            items.push(json!({"index": CHAPTER_END, "count": count}));
        }
    }
    Ok(json!({
        "version": metadata.as_ref().map(|chapter| chapter.md5.as_str()).unwrap_or_default(),
        "chapterEndIndex": CHAPTER_END, "items": items,
    }))
}

fn chapter_count(book: &str, chapter: &str) -> SourceResult<u64> {
    let data = comment_request(
        "/api/v1/comment/chapter-end-comment",
        &[("book_id", book), ("chapter_ids", chapter)],
        false,
        4_000,
    )?;
    let rows = data["comments"].as_array().ok_or(BAD_RESPONSE)?;
    for row in rows {
        if matches_id(&row["id"], chapter) || matches_id(&row["chapter_id"], chapter) {
            return number(&row["count"]).ok_or(BAD_RESPONSE);
        }
    }
    Ok(0)
}

pub(crate) fn page(book: &str, chapter: &str, index: &str, query: &str) -> SourceResult<Value> {
    require_id(book)?;
    require_id(chapter)?;
    let index = index
        .parse::<u64>()
        .ok()
        .filter(|index| *index <= CHAPTER_END)
        .ok_or((400, "七猫段评标识无效"))?;
    let cursor = query_cursor(query)?;
    let at_end = index == CHAPTER_END;
    let paragraph;
    let scope = if at_end {
        "chapter-comment"
    } else {
        "paragraph"
    };
    let mut params = vec![("book_id", book), ("chapter_id", chapter), ("hot", "1")];
    if !at_end {
        let metadata = comment_chapter(book, chapter)?;
        let (_, hash) = metadata
            .paragraph_ids
            .iter()
            .find(|(id, _)| u64::from(*id) == index)
            .ok_or((404, "未找到该段的七猫评论"))?;
        paragraph = format!("{hash:08x}");
        params.extend([("paragraph_id", paragraph.as_str()), ("check_cmt_id", "")]);
    }
    let first = cursor.is_empty();
    let page = if first {
        params.extend([("exposed_ids", ""), ("need_common", "1")]);
        if at_end {
            params.push(("extra", ""));
        }
        "first"
    } else {
        params.push(("next_id", &cursor));
        "more"
    };
    let data = comment_request(&format!("/api/v2/{scope}/{page}"), &params, first, 8_000)?;
    let (time, hot) = if first {
        if !data["time_zone"].is_object() && !data["hot_zone"].is_object() {
            return Err(BAD_RESPONSE);
        }
        (&data["time_zone"], &data["hot_zone"])
    } else {
        (&data, &Value::Null)
    };
    let recent = list(&time["comment_list"])?;
    let popular = list(&hot["comment_list"])?;
    let prefix = if at_end { "c" } else { "p" };
    let items = reviews(popular.iter().chain(recent), prefix);
    let next = next_cursor(time, &cursor, !recent.is_empty());
    let total = number(&time["comment_count"])
        .or_else(|| number(&hot["comment_count"]))
        .unwrap_or(0);
    Ok(json!({"items": items, "totalCount": total, "nextCursor": next}))
}

pub(crate) fn replies(
    book: &str,
    chapter: &str,
    comment: &str,
    query: &str,
) -> SourceResult<Value> {
    require_id(book)?;
    require_id(chapter)?;
    let (prefix, id) = comment.split_once('_').ok_or((400, "七猫评论标识无效"))?;
    require_id(id)?;
    let cursor = query_cursor(query)?;
    let mut params = vec![
        ("book_id", book),
        ("comment_id", id),
        ("from", ""),
        ("next_id", &cursor),
        ("size", "10"),
    ];
    let (path, post) = match prefix {
        "p" => ("/api/v1/paragraph/detail", true),
        "c" => {
            params.extend([("chapter_id", chapter), ("exclude_reply_ids", "")]);
            ("/api/v1/comment/detail", false)
        }
        _ => return Err((400, "七猫评论标识无效")),
    };
    let data = comment_request(path, &params, post, 8_000)?;
    let detail = &data["comment_detail"];
    if [&detail["book_id"], &detail["chapter_id"]]
        .into_iter()
        .zip([book, chapter])
        .any(|(value, id)| !value.is_null() && !matches_id(value, id))
    {
        return Err((404, "未找到该章节的七猫评论"));
    }
    let rows = list(data.get("reply_list").unwrap_or(&data["comment_list"]))?;
    let items = reviews(rows.iter(), prefix);
    let next = next_cursor(&data, &cursor, !rows.is_empty());
    let total = number(&detail["reply_count"]).unwrap_or(items.len() as u64);
    Ok(json!({"items": items, "totalCount": total, "nextCursor": next}))
}

fn matches_id(value: &Value, id: &str) -> bool {
    text(value) == id
        || value
            .as_u64()
            .is_some_and(|number| number.to_string() == id)
}

fn list(value: &Value) -> SourceResult<&[Value]> {
    match value {
        Value::Array(items) => Ok(items),
        Value::Null => Ok(&[]),
        _ => Err(BAD_RESPONSE),
    }
}

fn query_cursor(query: &str) -> SourceResult<String> {
    let cursor = form_urlencoded::parse(query.as_bytes())
        .find(|(key, _)| key == "cursor")
        .map(|(_, value)| value.into_owned())
        .unwrap_or_default();
    if cursor.is_empty() || valid_cursor(&cursor) {
        Ok(cursor)
    } else {
        Err((400, "七猫评论游标无效"))
    }
}

fn valid_cursor(cursor: &str) -> bool {
    (1..=512).contains(&cursor.len()) && cursor.bytes().all(|byte| byte.is_ascii_graphic())
}

fn next_cursor<'a>(data: &'a Value, previous: &str, has_rows: bool) -> Option<&'a str> {
    let next = text(&data["next_id"]);
    (has_rows && next != previous && valid_cursor(next)).then_some(next)
}

fn first_text<'a>(value: &'a Value, keys: &[&str]) -> &'a str {
    keys.iter()
        .map(|key| text(&value[key]))
        .find(|s| !s.is_empty())
        .unwrap_or_default()
}

fn reviews<'a>(rows: impl Iterator<Item = &'a Value>, prefix: &str) -> Vec<Value> {
    let mut seen = HashSet::new();
    rows.filter_map(|row| {
        let id = row.get("comment_id").or_else(|| row.get("id"))?;
        let id = id.as_str().map(str::to_owned).or_else(|| id.as_u64().map(|id| id.to_string()))?;
        if id.len() > 126 || require_id(&id).is_err() || !seen.insert(id.clone()) {
            return None;
        }
        let user = row.get("user_info").unwrap_or(&row["user"]);
        let body = first_text(row, &["content", "comment_content"]);
        let mut images = Vec::new();
        let mut add_image = |image: &Value| {
            let url = image.as_str().unwrap_or_else(|| {
                first_text(image, &["url_orig", "url_s", "url", "image_link"])
            });
            if let Some(url) = https_url(url) {
                if !images.contains(&url) && images.len() < 9 {
                    images.push(url);
                }
            }
        };
        add_image(&row["pic_info"]);
        for key in ["image_list", "pic_list", "comment_pic"] {
            if let Some(items) = row[key].as_array() {
                items.iter().for_each(&mut add_image);
            } else {
                add_image(&row[key]);
            }
        }
        if body.is_empty() && images.is_empty() {
            return None;
        }
        Some(json!({
            "id": format!("{prefix}_{id}"), "text": body, "imageUrls": images,
            "userName": first_text(user, &["nickname", "user_name"]),
            "userAvatar": https_url(first_text(user, &["avatar", "head_image"])),
            "replyToUserName": text(&row["reference"]["nickname"]),
            // Qimao appends the IP region after the formatted date.
            "timeLabel": text(&row["comment_time"]).split_whitespace().next().unwrap_or_default(),
            "diggCount": number(&row["like_count"]).unwrap_or(0),
            "replyCount": number(&row["reply_count"]).or_else(|| number(&row["sub_comment_count"])).unwrap_or(0),
            "isAuthor": row["is_author"] == true || number(&row["is_author"]) == Some(1),
        }))
    }).collect()
}
