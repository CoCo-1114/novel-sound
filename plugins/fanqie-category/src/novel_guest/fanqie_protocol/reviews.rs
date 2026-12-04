use serde_json::{json, Value};

use super::{
    book_id, cover_url, discovery::bounded_number, fetch, integer, payload, rows, text, Params,
    Server, SourceResult,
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
    Ok(json!({
        "items": items,
        "totalCount": integer(&data["comment_cnt"]).unwrap_or(0),
        "nextOffset": next_offset,
    }))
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
    let directory = fetch(server, &format!("/api/v1/books/{book}/directory"), &[]).await?;
    let version = super::directory_items(payload(&directory))
        .into_iter()
        .flatten()
        .find(|row| text(row, &["item_id", "itemId", "chapter_id"]) == chapter)
        .map(|row| text(row, &["version", "item_version", "itemVersion"]))
        .filter(|version| !version.is_empty() && version.len() <= 128)
        .ok_or_else(|| super::super::failure(404, "书源未返回此章节的版本信息"))?;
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
    Ok(json!({
        "items":items,
        "totalCount":integer(&list_info["total"]).unwrap_or(0),
        "nextCursor":next_cursor(list_info, cursor),
    }))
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
    let items: Vec<_> = rows(&data["reply_list"])
        .iter()
        .filter_map(|row| nested_review(row, "reply_id", &Value::Null))
        .take(50)
        .collect();
    let info = data
        .get("common_list_info")
        .filter(|info| info.is_object())
        .unwrap_or(&data["comment_list_info"]);
    Ok(json!({
        "items": items,
        "totalCount": integer(&info["total"]).unwrap_or(0),
        "nextCursor": next_cursor(info, cursor),
    }))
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
        "userAvatar":cover_url(&text(user,&["user_avatar"])),
        "score":integer(&raw["score"]).unwrap_or(0).min(10),
        "diggCount":integer(&raw["digg_count"]).unwrap_or(0),
        "replyCount":integer(&raw["reply_count"]).unwrap_or(0),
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
    Some(json!({
        "id":id, "text":body, "imageUrls":images, "userName":text(base,&["user_name"]),
        "userAvatar":cover_url(&text(base,&["user_avatar"])),
        "diggCount":integer(&stat["digg_count"]).unwrap_or(0),
        "replyCount":integer(&stat["reply_count"]).unwrap_or(0),
        "isAuthor":user["user_tag"]["is_author"] == true,
    }))
}
