use std::collections::HashMap;

use serde_json::{json, Value};

use super::{
    book_id, cover_url, directory, discovery::bounded_number, fetch, integer, payload, rows, text,
    Params, Server, SourceResult,
};

pub(super) async fn book(server: &Server, id: &str, params: &Params) -> SourceResult {
    let offset = bounded_number(params, "offset", 0, super::MAX_OFFSET)?;
    let response = fetch(
        server,
        &format!("/api/v1/books/{id}/comments"),
        &[("offset", &offset.to_string()), ("count", "20")],
    )
    .await?;
    let outer = payload(&response);
    let data = outer
        .get("data")
        .filter(|value| value.is_object())
        .unwrap_or(outer);
    let items: Vec<_> = rows(&data["comment"])
        .iter()
        .filter_map(legacy_review)
        .take(50)
        .collect();
    let next_offset = integer(&data["next_offset"])
        .filter(|&next| data["has_more"] == true && next > offset && next <= super::MAX_OFFSET);
    Ok(with_emoji_images(json!({
        "items": items,
        "totalCount": integer(&data["comment_cnt"]).unwrap_or(0),
        "nextOffset": next_offset,
    })))
}

pub(super) async fn ideas(server: &Server, chapter: &str) -> SourceResult {
    let response = match fetch(server, &format!("/api/v1/chapters/{chapter}/reviews"), &[]).await {
        Ok(response) => response,
        Err((502, _)) => return Ok(json!({"items":[]})),
        Err(error) => return Err(error),
    };
    let data = payload(&response);
    let mut items = Vec::new();
    if let Some(buckets) = data["data"].as_object() {
        for (key, row) in buckets {
            let Ok(index) = key.parse::<u32>() else {
                continue;
            };
            let count = integer(&row["count"]).unwrap_or(0);
            if count == 0 {
                continue;
            }
            let ids: Vec<_> = rows(&row["infos"])
                .iter()
                .map(|info| text(info, &["comment_id"]))
                .filter(|id| book_id(id))
                .take(80)
                .collect();
            items.push((
                index,
                json!({
                    "index": index,
                    "count": count,
                    "userCount": integer(&row["user_count"]).unwrap_or(0),
                    "isAuthor": row["is_author_comment"] == true,
                    "commentIds":ids,
                }),
            ));
        }
    }
    items.sort_by_key(|(index, _)| *index);
    let items: Vec<_> = items.into_iter().map(|(_, item)| item).take(4000).collect();
    Ok(json!({"version":text(data, &["item_version"]),"items":items}))
}

pub(super) async fn paragraph(
    server: &Server,
    book: &str,
    chapter: &str,
    index: &str,
    params: &Params,
) -> SourceResult {
    if !index.parse::<u32>().is_ok_and(|index| index <= 100_000) {
        return Err(super::super::failure(400, "无效的段落编号"));
    }
    let cursor = params.get("cursor").unwrap_or_default();
    if cursor.len() > 512 {
        return Err(super::super::failure(400, "无效的分页游标"));
    }
    let version = directory::chapter_version(server, book, chapter).await?;
    let mut query = vec![
        ("group_id", chapter),
        ("group_type", "15"),
        ("comment_source", "2"),
        ("comment_type", "1"),
        ("server_channel", "38"),
        ("para_index", index),
        ("item_version", version.as_str()),
        ("count", "20"),
    ];
    if !cursor.is_empty() {
        query.push(("cursor", cursor));
    }
    let response = fetch(server, &format!("/api/v1/books/{book}/reviews"), &query).await?;
    let data = payload(&response);
    let list_info = &data["common_list_info"];
    let items: Vec<_> = rows(&data["data_list"])
        .iter()
        .filter_map(|row| nested_review(&row["comment"], "comment_id", &row["stat"]))
        .take(50)
        .collect();
    Ok(with_emoji_images(json!({
        "items":items,
        "totalCount":integer(&list_info["total"]).unwrap_or(0),
        "nextCursor":next_cursor(list_info, cursor),
    })))
}

pub(super) async fn replies(
    server: &Server,
    book: &str,
    chapter: Option<&str>,
    comment: &str,
    params: &Params,
) -> SourceResult {
    let cursor = params.get("cursor").unwrap_or_default();
    if cursor.len() > 512 {
        return Err(super::super::failure(400, "无效的分页游标"));
    }
    let mut query = vec![
        ("book_id", book),
        ("group_id", chapter.unwrap_or(book)),
        ("count", "50"),
    ];
    if chapter.is_some() {
        query.extend([
            ("comment_source", "503"),
            ("comment_type", "1"),
            ("server_channel", "38"),
        ]);
    } else {
        query.push(("comment_source", "501"));
    }
    if !cursor.is_empty() {
        query.push(("cursor", cursor));
    }
    let response = fetch(server, &format!("/api/v1/comments/{comment}/replies"), &query).await?;
    let data = payload(&response);
    let items = normalize_replies(rows(&data["reply_list"]));
    let info = data
        .get("common_list_info")
        .filter(|info| info.is_object())
        .unwrap_or(&data["comment_list_info"]);
    Ok(with_emoji_images(json!({
        "items": items,
        "totalCount": integer(&info["total"]).unwrap_or(0),
        "nextCursor": next_cursor(info, cursor),
    })))
}

fn with_emoji_images(mut page: Value) -> Value {
    let images = super::comment_emoji::images(rows(&page["items"]));
    if !images.is_empty() {
        page["emojiImages"] = Value::Object(images);
    }
    page
}

fn normalize_replies(rows: &[Value]) -> Vec<Value> {
    let mut replies = HashMap::new();
    let mut users = HashMap::new();
    for row in rows {
        let base = &row.get("Common").unwrap_or(&row["common"])["user_info"]["base_info"];
        let name = text(base, &["user_name"]);
        if name.is_empty() {
            continue;
        }
        let reply_id = text(row, &["reply_id"]);
        if book_id(&reply_id) {
            replies.insert(reply_id, name.clone());
        }
        let user_id = text(base, &["user_id"]);
        if book_id(&user_id) {
            users.insert(user_id, name);
        }
    }
    rows.iter()
        .filter_map(|row| {
            let mut item = nested_review(row, "reply_id", &Value::Null)?;
            if item["replyToUserName"].is_null() {
                let reply_id = text(row, &["reply_to_reply_id"]);
                let user_id = text(&row["reply_to_user_info"], &["user_id"]);
                if let Some(name) = replies.get(&reply_id).or_else(|| users.get(&user_id)) {
                    item["replyToUserName"] = json!(name);
                }
            }
            Some(item)
        })
        .take(50)
        .collect()
}

fn avatar_url(value: &str) -> Option<String> {
    let mut url = url::Url::parse(value).ok()?;
    if url.scheme() == "http"
        && url.port().is_none()
        && matches!(url.host_str(), Some("p3-reading-sign.fqnovelpic.com" | "p9-reading-sign.fqnovelpic.com"))
    {
        url.set_scheme("https").ok()?;
    }
    cover_url(url.as_str())
}

fn next_cursor(info: &Value, current_cursor: &str) -> Option<String> {
    let cursor = text(info, &["cursor"]);
    (!cursor.is_empty()
        && cursor != current_cursor
        && cursor.len() <= 512
        && info["has_more"] == true)
        .then_some(cursor)
}

fn image_urls(value: &Value) -> Vec<String> {
    rows(value)
        .iter()
        .filter_map(|item| item.as_str().or_else(|| item["web_url"].as_str()))
        .filter_map(cover_url)
        .take(12)
        .collect()
}

fn legacy_review(raw: &Value) -> Option<Value> {
    let id = text(raw, &["comment_id"]);
    let body = text(raw, &["text"]);
    let images = image_urls(&raw["image_url"]);
    if !book_id(&id) || (body.is_empty() && images.is_empty()) {
        return None;
    }
    let user = &raw["user_info"];
    Some(json!({
        "id":id, "text":body, "imageUrls":images, "userName":text(user,&["user_name"]),
        "userAvatar":avatar_url(&text(user,&["user_avatar"])),
        "emojiText":raw.get("emoji_source_text"),
        "score":integer(&raw["score"]).unwrap_or(0).min(10),
        "diggCount":integer(&raw["digg_count"]).unwrap_or(0),
        "replyCount":integer(&raw["reply_count"]).unwrap_or(0),
        "createdAt":integer(&raw["create_timestamp"]),
        "isAuthor":user["is_author"] == true,
    }))
}

fn nested_review(raw: &Value, id_field: &str, sibling_stat: &Value) -> Option<Value> {
    let id = text(raw, &[id_field]);
    let common = raw.get("common").unwrap_or(&raw["Common"]);
    let body = text(&common["content"], &["text"]);
    let images = image_urls(&common["content"]["image_data_list"]["image_data"]);
    if !book_id(&id) || (body.is_empty() && images.is_empty()) {
        return None;
    }
    let user = &common["user_info"];
    let base = &user["base_info"];
    let stat = raw.get("stat").unwrap_or(sibling_stat);
    let reply_to = [raw, common]
        .into_iter()
        .map(|row| text(row, &["reply_to_reply_username"]))
        .find(|name| !name.is_empty())
        .or_else(|| {
            ["reply_to_reply_user_info", "reply_to_user_info"]
                .into_iter()
                .flat_map(|key| [&raw[key], &common[key]])
                .map(|user| text(user.get("base_info").unwrap_or(user), &["user_name"]))
                .find(|name| !name.is_empty())
        });
    Some(json!({
        "id":id, "text":body, "imageUrls":images, "userName":text(base,&["user_name"]),
        "userAvatar":avatar_url(&text(base,&["user_avatar"])),
        "emojiText":common["content"].get("emoji_source_text"),
        "replyToUserName":reply_to,
        "createdAt":integer(&common["create_timestamp"]),
        "diggCount":integer(&stat["digg_count"]).unwrap_or(0),
        "replyCount":integer(&stat["reply_count"]).unwrap_or(0),
        "isAuthor":user["user_tag"]["is_author"] == true,
    }))
}
