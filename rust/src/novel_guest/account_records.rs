use serde_json::{json, Value};

use crate::endpoints::{self, Ctx};

pub(super) async fn read(ctx: &Ctx, input: &Value) -> (u16, Value) {
    let cookie = input["cookie"].as_str().unwrap_or_default();
    if cookie.is_empty() {
        return super::failure(401, "请先登录此书源");
    }
    match input["collection"].as_str() {
        Some("shelf") if input["cursor"].is_null() => {
            let body = json!({"cookie":cookie,"resource":"shelf_list"});
            let response = endpoints::account_library::run(ctx, body.to_string().as_bytes()).await;
            if response.status != 200 || !successful(&response.value["payload"]) {
                return super::failure(502, "无法读取账号书架");
            }
            let mut records = std::collections::BTreeMap::new();
            shelf_rows(&response.value["payload"]["data"], &mut records, 0);
            (
                200,
                json!({"items": records.into_values().collect::<Vec<_>>()}),
            )
        }
        Some("history") => {
            let cursor: Value = input["cursor"]
                .as_str()
                .and_then(|value| serde_json::from_str(value).ok())
                .unwrap_or(Value::Null);
            let offset = cursor["offset"].as_u64().unwrap_or_default();
            let body = json!({
                "cookie":cookie,
                "device_id":cursor["device"],
                "offset":offset,
                "last_min_read_timestamp_ms":0,
                "is_first_load":true
            });
            let response = endpoints::account_history::run(ctx, body.to_string().as_bytes()).await;
            let data = &response.value["data"];
            let (Some(rows), Some(more)) =
                (data["data_list"].as_array(), data["has_more"].as_bool())
            else {
                return super::failure(502, "无法读取账号历史");
            };
            if response.status != 200 || !successful(&response.value) || rows.len() > 10_000 {
                return super::failure(502, "无法读取账号历史");
            }
            let next = as_number(&data["next_offset"]).unwrap_or_default();
            let device = response.value["_fqapp_device_id"]
                .as_str()
                .unwrap_or_default();
            if more && (next <= offset || device.is_empty() || rows.is_empty()) {
                return super::failure(502, "账号历史分页无效");
            }
            let cursor = more.then(|| json!({"offset":next,"device":device}).to_string());
            let items: Vec<_> = rows.iter().filter_map(record).collect();
            (200, json!({"items":items,"nextCursor":cursor}))
        }
        _ => super::failure(400, "不支持此账号数据请求"),
    }
}

fn successful(value: &Value) -> bool {
    as_number(&value["code"]) == Some(0)
}

fn as_number(value: &Value) -> Option<u64> {
    value.as_u64().or_else(|| value.as_str()?.parse().ok())
}

fn record(value: &Value) -> Option<Value> {
    if as_number(&value["book_type"]) != Some(0)
        || value["is_delete"] == true
        || as_number(&value["is_delete"]) == Some(1)
    {
        return None;
    }
    let id = value["book_id_str"]
        .as_str()
        .filter(|id| !id.is_empty())
        .map(str::to_owned)
        .or_else(|| as_number(&value["book_id"]).map(|id| id.to_string()))?;
    if id.len() > 24 || !id.bytes().all(|byte| byte.is_ascii_digit()) {
        return None;
    }
    let text = |key| {
        value[key]
            .as_str()
            .filter(|s| s.len() <= 8192)
            .unwrap_or_default()
    };
    Some(json!({
        "bookId":id, "title":text("book_name"), "coverUrl":text("thumb_url"),
        "author":text("author"), "time":as_number(&value["read_timestamp_ms"]).unwrap_or_default()
    }))
}

fn shelf_rows(value: &Value, output: &mut std::collections::BTreeMap<String, Value>, depth: usize) {
    if depth > 15 || output.len() >= 10_000 {
        return;
    }
    if let Some(rows) = value.as_array() {
        for row in rows {
            shelf_rows(row, output, depth + 1);
        }
    } else if let Some(fields) = value.as_object() {
        if fields.contains_key("book_type") && !fields["book_type"].is_null() {
            if let Some(book) = record(value) {
                let id = book["bookId"].as_str().unwrap_or_default().to_owned();
                output.entry(id).or_insert(book);
            }
            return;
        }
        for (key, child) in fields {
            if !key.contains("recommend") && !key.contains("delete") {
                shelf_rows(child, output, depth + 1);
            }
        }
    }
}
