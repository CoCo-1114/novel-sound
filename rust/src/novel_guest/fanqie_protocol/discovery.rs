use serde_json::{json, Value};

use super::{
    book, collect_books, fetch, integer, payload, rows, text, Params, Server, SourceResult,
};

pub(super) async fn cue(server: &Server) -> SourceResult {
    let response = fetch(server, "/api/v1/search/cue", &[]).await?;
    let data = response
        .get("data_v1")
        .unwrap_or(&payload(&response)["data_v1"]);
    let mut words = Vec::new();
    for row in rows(data).iter().take(50) {
        let word = text(row, &["display_text", "display_text_v2", "text"]);
        if !word.is_empty() && !words.contains(&word) {
            words.push(word);
        }
    }
    Ok(json!({"words": words}))
}

pub(super) async fn hot(server: &Server) -> SourceResult {
    let response = fetch(server, "/api/v1/search/hot", &[]).await?;
    let mut seen = std::collections::HashSet::new();
    let items: Vec<_> = rows(&response["data"])
        .iter()
        .flat_map(|cell| rows(&cell["search_tag_data"]))
        .filter_map(|tag| {
            let title = text(tag, &["tag_title"]);
            if title.is_empty() || !seen.insert(title.clone()) {
                return None;
            }
            let attached = text(tag, &["tag_attached"]);
            let badge = rows(&tag["display_tag"])
                .iter()
                .map(|entry| text(entry, &["text"]))
                .find(|label| !label.is_empty());
            Some(json!({
                "title": title,
                "hotValue": attached.strip_suffix("热搜值").unwrap_or_default().trim(),
                "badge": badge.unwrap_or_default(),
            }))
        })
        .take(60)
        .collect();
    Ok(json!({"items":items}))
}

pub(super) async fn categories(server: &Server, params: &Params) -> SourceResult {
    let tab = bounded_number(params, "tab", 1, 6)?;
    if tab == 0 {
        return Err(super::super::failure(400, "无效的分类频道"));
    }
    let response = fetch(
        server,
        "/api/v1/category",
        &[("category_tab", &tab.to_string())],
    )
    .await?;
    let data = payload(&response);
    let mut tabs = choices(&data["rule"]["tab"]);
    tabs.sort_by_key(|tab| integer(&tab["value"]).unwrap_or(u64::MAX));
    let tiles: Vec<_> = rows(&data["down_category"])
        .iter()
        .filter_map(|row| {
            let name = text(row, &["name"]);
            if name.is_empty() {
                return None;
            }
            Some(json!({
                "name": name,
                "id": text(row, &["id"]),
                "dim": text(row, &["dim"]),
                "hot": integer(&row["tag"]) == Some(1),
            }))
        })
        .take(500)
        .collect();
    Ok(json!({
        "tabs": tabs,
        "dims": choices(&data["rule"]["dim"]),
        "tiles": tiles,
    }))
}

fn choices(data: &Value) -> Vec<Value> {
    rows(data)
        .iter()
        .filter_map(|row| {
            let name = text(row, &["name"]);
            let value = text(row, &["value"]);
            (!name.is_empty() && !value.is_empty()).then(|| json!({"name":name,"value":value}))
        })
        .take(30)
        .collect()
}

pub(super) async fn rank_catalog(server: &Server) -> SourceResult {
    let response = fetch(server, "/api/v1/recommend/homepage", &[("tab_type", "2")]).await?;
    let Some(card) = find_rank_card(&response, 12) else {
        return Ok(json!({"tabs":[],"categories":[]}));
    };
    let rank_id = text(card, &["cell_id_str", "cell_id"]);
    if !super::book_id(&rank_id) {
        return Err(super::super::failure(502, "书源未返回有效的榜单标识"));
    }
    let data = &card["rank_with_category_data"];
    let tabs: Vec<_> = rows(&data["rank_algo_list"])
        .iter()
        .filter_map(|row| {
            let name = text(row, &["rank_name"]);
            // JSON-v1 ranking entries are shown in the novel details flow.
            if name.is_empty() || name.contains("短剧") || name.contains("漫剧") {
                return None;
            }
            Some(json!({"name":name,"algo":integer(&row["rank_algo"])?}))
        })
        .take(32)
        .collect();
    let categories: Vec<_> = rows(&data["sub_info_list"])
        .iter()
        .filter_map(|row| {
            let name = text(row, &["info_name"]);
            (!name.is_empty())
                .then(|| json!({"name":name,"id":integer(&row["info_id"]).unwrap_or(0)}))
        })
        .take(80)
        .collect();
    Ok(json!({"rankId":rank_id,"tabs":tabs,"categories":categories}))
}

fn find_rank_card(value: &Value, depth: usize) -> Option<&Value> {
    if value["rank_with_category_data"].is_object() {
        return Some(value);
    }
    if depth == 0 {
        return None;
    }
    match value {
        Value::Object(fields) => fields.values().find_map(|v| find_rank_card(v, depth - 1)),
        Value::Array(items) => items.iter().find_map(|v| find_rank_card(v, depth - 1)),
        _ => None,
    }
}

pub(super) async fn rank_page(server: &Server, id: &str, params: &Params) -> SourceResult {
    let algo = bounded_number(params, "algo", 0, 1_000_000)?;
    let category = bounded_number(params, "categoryId", 0, u64::MAX)?;
    let offset = bounded_number(params, "offset", 0, super::MAX_OFFSET)?;
    let response = fetch(
        server,
        &format!("/api/v1/rank/{id}"),
        &[
            ("algo_type", &algo.to_string()),
            ("rank_sub_info_id", &category.to_string()),
            ("offset", &offset.to_string()),
        ],
    )
    .await?;
    let data = payload(&response);
    let entries: Vec<_> = collect_books(&data["cell_view"]["cell_data"], 8)
        .into_iter()
        .enumerate()
        .map(|(index, item)| {
            json!({
                "position": offset + index as u64 + 1,
                "id": item["bookId"],
                "title": item["title"],
                "cover": item["coverUrl"],
                "author": item["author"],
                "abstract": item["intro"],
                "category": rows(&item["tags"]).first(),
                "creationStatus": item["creationStatus"],
                "wordNumber": item["wordNumber"],
                "readCount": item["readCount"],
                "kind": "book",
            })
        })
        .collect();
    Ok(json!({"hasMore":!entries.is_empty() && data["has_more"] == true,"entries":entries}))
}

pub(super) async fn author(server: &Server, id: &str) -> SourceResult {
    let response = fetch(server, &format!("/api/v1/authors/{id}"), &[]).await?;
    let data = payload(&response);
    let name = text(data, &["user_name"]);
    if name.is_empty() {
        return Err(super::super::failure(404, "书源未返回作者信息"));
    }
    let works: Vec<_> = rows(&data["author_book_info"])
        .iter()
        .filter_map(book)
        .take(120)
        .collect();
    Ok(json!({
        "name": name,
        "avatarUrl": super::cover_url(&text(data, &["user_avatar"])),
        "description": text(data, &["description", "author_desc"]),
        "level": rows(&data["user_title_infos"])
            .iter().map(|row| text(row, &["title_text"])).find(|value| !value.is_empty()),
        "followerCount": integer(&data["fans_num"]).unwrap_or(0),
        "workCount": integer(&data["author_book_num"]).unwrap_or(works.len() as u64),
        "works": works,
    }))
}

pub(super) async fn related(server: &Server, id: &str) -> SourceResult {
    let response = fetch(server, &format!("/api/v1/books/{id}/related"), &[]).await?;
    let items: Vec<_> = collect_books(payload(&response), 8)
        .into_iter()
        .filter(|item| item["bookId"] != id)
        .map(|item| {
            json!({
                "kind":"book",
                "id":item["bookId"],
                "title":item["title"],
                "coverUrl":item["coverUrl"],
            })
        })
        .collect();
    Ok(json!({"items":items}))
}

pub(super) fn bounded_number(
    params: &Params,
    name: &str,
    default: u64,
    maximum: u64,
) -> Result<u64, (u16, Value)> {
    match params.get(name) {
        None => Ok(default),
        Some(raw) => raw
            .parse::<u64>()
            .ok()
            .filter(|&value| value <= maximum)
            .ok_or_else(|| super::super::failure(400, "书源请求参数无效")),
    }
}
