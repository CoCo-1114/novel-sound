use std::cell::RefCell;
use std::collections::{BTreeMap, HashSet};

use serde_json::{json, Value};

use crate::crypto::{
    default_device_params, encode_component, identity_map, obtain_device, rotate_device, Signer,
    APP_UA,
};
use crate::host;

const SITE: &str = "https://hongguoduanju.com";
const SEARCH_CURSOR_STORAGE_KEY: &str = "hg_search_cur";

thread_local! {
    static RANK_SESSIONS: RefCell<BTreeMap<(i64, i64), String>> = const { RefCell::new(BTreeMap::new()) };
}

fn is_numeric_id(s: &str) -> bool {
    !s.is_empty() && s.len() <= 30 && s.bytes().all(|b| b.is_ascii_digit())
}

fn is_valid_slug(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 80
        && s.bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
        && !s.starts_with('-')
        && !s.ends_with('-')
        && !s.contains("--")
}

fn str_v<'a>(v: &'a Value, k: &str) -> &'a str {
    v.get(k).and_then(|x| x.as_str()).unwrap_or("")
}

fn clean_cover(url: &str) -> String {
    let trimmed = url.trim();
    if let Some(rest) = trimmed.strip_prefix("http://") {
        format!("https://{rest}")
    } else {
        trimmed.to_string()
    }
}

fn int_v(v: &Value, k: &str) -> i64 {
    match v.get(k) {
        Some(Value::Number(n)) => n.as_i64().unwrap_or(0),
        Some(Value::String(s)) => s.trim().parse::<i64>().unwrap_or(0),
        _ => 0,
    }
}

fn html_unescape(raw: &str) -> String {
    raw.replace("&quot;", "\"")
        .replace("&#34;", "\"")
        .replace("&apos;", "'")
        .replace("&#39;", "'")
        .replace("&#x27;", "'")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&#x2F;", "/")
        .replace("&amp;", "&")
}

pub fn extract_router_data(html: &str) -> Result<Value, String> {
    let marker = html
        .find("_ROUTER_DATA")
        .ok_or_else(|| "missing _ROUTER_DATA in HTML".to_string())?;
    let rel_start = html[marker..]
        .find('{')
        .ok_or_else(|| "missing JSON brace after _ROUTER_DATA".to_string())?;
    let start = marker + rel_start;
    let bytes = html.as_bytes();
    let mut depth = 0i32;
    let mut quoted = false;
    let mut escaped = false;
    for (idx, &b) in bytes[start..].iter().enumerate() {
        if quoted {
            if escaped {
                escaped = false;
            } else if b == b'\\' {
                escaped = true;
            } else if b == b'"' {
                quoted = false;
            }
            continue;
        }
        match b {
            b'"' => quoted = true,
            b'{' | b'[' => depth += 1,
            b'}' | b']' => {
                depth -= 1;
                if depth == 0 {
                    let slice = &html[start..=start + idx];
                    return serde_json::from_str::<Value>(slice)
                        .map_err(|e| format!("_ROUTER_DATA JSON parse error: {e}"));
                }
            }
            _ => {}
        }
    }
    Err("incomplete _ROUTER_DATA JSON".to_string())
}

fn extract_attr(tag: &str, name: &str) -> Option<String> {
    let double_pat = format!("{name}=\"");
    if let Some(pos) = tag.find(&double_pat) {
        let rest = &tag[pos + double_pat.len()..];
        if let Some(end) = rest.find('"') {
            return Some(html_unescape(&rest[..end]));
        }
    }
    let single_pat = format!("{name}='");
    if let Some(pos) = tag.find(&single_pat) {
        let rest = &tag[pos + single_pat.len()..];
        if let Some(end) = rest.find('\'') {
            return Some(html_unescape(&rest[..end]));
        }
    }
    None
}

pub fn extract_script_rank_content(html: &str, loader_key: &str) -> Option<Value> {
    let mut search_from = 0usize;
    while let Some(rel) = html[search_from..].find("<script") {
        let start = search_from + rel;
        let Some(gt_rel) = html[start..].find('>') else {
            break;
        };
        let tag = &html[start..start + gt_rel + 1];
        search_from = start + gt_rel + 1;

        let Some(fn_name) = extract_attr(tag, "data-fn-name") else {
            continue;
        };
        if fn_name != "r" && fn_name != "mergeLoaderData" {
            continue;
        }
        let Some(args_str) = extract_attr(tag, "data-fn-args") else {
            continue;
        };
        let Ok(args) = serde_json::from_str::<Value>(&args_str) else {
            continue;
        };
        let Some(arr) = args.as_array() else {
            continue;
        };
        if arr.first().and_then(|v| v.as_str()) != Some(loader_key) {
            continue;
        }
        let candidate = if fn_name == "r" && arr.get(1).and_then(|v| v.as_str()) == Some("content") {
            arr.get(2)
        } else if fn_name == "mergeLoaderData" {
            arr.get(1).and_then(|v| v.as_array()).and_then(|entries| {
                entries.iter().find_map(|item| {
                    if str_v(item, "key") == "content"
                        && str_v(item, "routerDataFnName") == "p"
                    {
                        item.get("routerDataFnArgs")
                            .and_then(|a| a.as_array())
                            .and_then(|a| a.first())
                    } else {
                        None
                    }
                })
            })
        } else {
            None
        };
        match candidate {
            Some(Value::Object(_)) => return candidate.cloned(),
            Some(Value::String(s)) => {
                if let Ok(parsed) = serde_json::from_str::<Value>(s) {
                    if parsed.is_object() {
                        return Some(parsed);
                    }
                }
            }
            _ => {}
        }
    }
    None
}

fn signed_app_request(
    method: &str,
    hosts: &[&str],
    path: &str,
    extra_params: &[(&str, String)],
    body: Option<&[u8]>,
    version_code: &str,
    version_name: &str,
) -> Result<Value, String> {
    let started = host::now_ms();
    let mut device = obtain_device()?;
    let mut last_err = String::from("signed app request failed");
    let mut saw_empty = false;

    for attempt in 0..=1 {
        if attempt == 1 {
            if !saw_empty || host::now_ms().saturating_sub(started) > 7_500 {
                break;
            }
            device = rotate_device()?;
        }
        for &h in hosts {
            if host::now_ms().saturating_sub(started) > 12_500 {
                return Err(format!("request budget nearly exhausted ({last_err})"));
            }
            let mut params = default_device_params(&device);
            for (k, v) in &mut params {
                if matches!(
                    *k,
                    "version_code" | "manifest_version_code" | "update_version_code" | "pv_player"
                ) {
                    *v = version_code.to_string();
                } else if *k == "version_name" {
                    *v = version_name.to_string();
                }
            }
            for (k, v) in extra_params {
                if let Some(existing) = params.iter_mut().find(|(ek, _)| *ek == *k) {
                    existing.1 = v.clone();
                } else {
                    params.push((k, v.clone()));
                }
            }
            let base = format!("https://{h}{path}");
            let params_ref: Vec<(&str, &str)> =
                params.iter().map(|(k, v)| (*k, v.as_str())).collect();
            let id_map = identity_map(&device, version_name);
            let signer = Signer::new(true);
            let Ok((url, mut headers)) = signer.sign_v5(&base, &params_ref, body, &id_map, true)
            else {
                continue;
            };
            headers.push(("User-Agent".to_string(), APP_UA.to_string()));
            let cookie = device.cookie_header();
            if !cookie.is_empty() {
                headers.push(("Cookie".to_string(), cookie));
            }
            match host::https_request_with_timeout(method, &url, &headers, body, 5_500) {
                Ok(resp) if (200..300).contains(&resp.status) => {
                    if resp.body.is_empty() {
                        saw_empty = true;
                        last_err = format!("empty response from {h}{path}");
                        continue;
                    }
                    if let Ok(json_val) = serde_json::from_slice::<Value>(&resp.body) {
                        return Ok(json_val);
                    }
                    last_err = format!("invalid JSON from {h}{path}");
                }
                Ok(resp) => {
                    last_err = format!("HTTP {} from {h}{path}", resp.status);
                }
                Err(e) => {
                    last_err = e;
                }
            }
        }
    }
    Err(last_err)
}

fn parse_filters_map(filters_raw: &str) -> BTreeMap<String, String> {
    let trimmed = filters_raw.trim();
    if trimmed.is_empty() {
        return BTreeMap::new();
    }
    if trimmed.starts_with('{') {
        if let Ok(Value::Object(obj)) = serde_json::from_str::<Value>(trimmed) {
            return obj
                .into_iter()
                .filter_map(|(k, v)| match v {
                    Value::String(s) if !s.is_empty() => Some((k, s)),
                    Value::Number(n) => Some((k, n.to_string())),
                    _ => None,
                })
                .collect();
        }
    }
    let mut map = BTreeMap::new();
    for pair in trimmed.split('&') {
        if let Some((k, v)) = pair.split_once('=') {
            if !k.is_empty() && !v.is_empty() {
                map.insert(k.to_string(), v.to_string());
            }
        }
    }
    map
}

fn extract_card_tags(obj: &Value) -> Vec<String> {
    let mut out = Vec::new();
    if let Some(schema) = obj.get("category_schema") {
        let parsed_arr = match schema {
            Value::String(s) => serde_json::from_str::<Value>(s).ok(),
            Value::Array(_) => Some(schema.clone()),
            _ => None,
        };
        if let Some(Value::Array(arr)) = parsed_arr {
            for item in arr {
                let name = str_v(&item, "name").trim();
                if !name.is_empty() && !out.iter().any(|x| x == name) {
                    out.push(name.to_string());
                }
            }
        }
    }
    for key in ["tags", "category_list"] {
        if let Some(Value::Array(arr)) = obj.get(key) {
            for item in arr {
                let name = match item {
                    Value::String(s) => s.trim(),
                    Value::Object(_) => str_v(item, "name").trim(),
                    _ => "",
                };
                if !name.is_empty() && !out.iter().any(|x| x == name) {
                    out.push(name.to_string());
                }
            }
        }
    }
    out.truncate(5);
    out
}

fn unwrap_video_card(item: &Value) -> &Value {
    item.get("video_data")
        .filter(|v| v.is_object())
        .or_else(|| {
            item.get("video_data")
                .and_then(|v| v.as_array())
                .and_then(|a| a.first())
        })
        .unwrap_or(item)
}

fn extract_heat_text(o: &Value) -> String {
    let rec = str_v(o, "rec_text").trim();
    if !rec.is_empty() {
        return rec.to_string();
    }
    if let Some(subs) = o.get("sub_title_list").and_then(|v| v.as_array()) {
        for sub in subs {
            if int_v(sub, "data_type") == 27 {
                let t = str_v(sub, "text").trim();
                if !t.is_empty() {
                    return t.to_string();
                }
            }
        }
    }
    str_v(o, "heatText").trim().to_string()
}

fn card_to_media_item(item: &Value, default_kind: &str) -> Option<Value> {
    let o = unwrap_video_card(item);
    let id = [
        str_v(o, "series_id"),
        str_v(o, "series_id_str"),
        str_v(item, "series_id"),
        str_v(item, "book_id"),
    ]
    .into_iter()
    .find(|s| is_numeric_id(s))?
    .to_string();

    let title = [
        str_v(o, "series_name"),
        str_v(o, "series_title"),
        str_v(o, "title"),
        str_v(item, "title"),
        str_v(item, "name"),
    ]
    .into_iter()
    .map(str::trim)
    .find(|s| !s.is_empty())?
    .to_string();

    let cover = [
        str_v(o, "series_cover"),
        str_v(o, "cover"),
        str_v(o, "cover_url"),
        str_v(item, "cover"),
    ]
    .into_iter()
    .find(|s| !s.is_empty())
    .map(clean_cover)
    .unwrap_or_default();

    let intro = [
        str_v(o, "series_intro"),
        str_v(o, "video_desc"),
        str_v(o, "description"),
        str_v(o, "abstract"),
    ]
    .into_iter()
    .map(str::trim)
    .find(|s| !s.is_empty())
    .unwrap_or("")
    .to_string();

    let ep_cnt = [
        int_v(o, "episode_cnt"),
        int_v(o, "episodeCount"),
        int_v(o, "series_episode_cnt"),
        o.get("episodeVids")
            .and_then(|v| v.as_array())
            .map(|a| a.len() as i64)
            .unwrap_or(0),
    ]
    .into_iter()
    .max()
    .unwrap_or(0);

    let badge = {
        let right = str_v(o, "episode_right_text").trim();
        if !right.is_empty() {
            right.to_string()
        } else if ep_cnt > 0 {
            format!("全 {ep_cnt} 集")
        } else {
            str_v(o, "heatText").trim().to_string()
        }
    };

    let tags = extract_card_tags(o);
    let genre = int_v(o, "genre");
    let kind = if genre == 205 || tags.iter().any(|t| t == "漫剧") {
        "manju"
    } else {
        default_kind
    };

    let mut card = json!({
        "id": id,
        "seriesId": id,
        "title": title,
        "coverUrl": cover,
        "author": str_v(o, "author").trim(),
        "badge": badge,
        "tags": tags,
        "kind": kind,
        "intro": intro,
    });
    if ep_cnt > 0 {
        card["episodes"] = json!(ep_cnt);
    }
    let score_num = o
        .get("score")
        .and_then(|s| s.as_f64().or_else(|| s.as_str()?.trim().parse::<f64>().ok()));
    if let Some(sc) = score_num {
        if sc > 0.0 && sc <= 10.0 {
            card["score"] = json!(sc);
        }
    }
    Some(card)
}

pub fn meta() -> Value {
    json!({
        "sourceId": "hongguo",
        "apiVersion": 1,
        "capabilities": {
            "home": 1,
            "categories": 1,
            "rankings": 1,
            "searchSuggestions": 1,
            "hotSearch": 1,
            "searchCue": 1,
            "mediaCatalog": 1,
        },
        "channels": [
            { "id": "short", "title": "全部", "kind": "video" },
        ],
        "searchFilters": [
            {
                "id": "content_type",
                "title": "类型",
                "categories": ["video", "manju"],
                "options": [
                    { "id": "all", "title": "全部" },
                    { "id": "short", "title": "短剧" },
                    { "id": "manju", "title": "漫剧" },
                ],
            }
        ],
    })
}

const LANDPAGE_LABELS: [(&str, &str); 8] = [
    ("genre", "体裁"),
    ("category_dim_theme", "主题"),
    ("category_dim_role", "设定"),
    ("category_dim_epoch", "背景"),
    ("sort", "推荐"),
    ("creation_status", "状态"),
    ("gender", "受众"),
    ("online_time", "时间"),
];

fn fetch_landpage_raw(
    selection: &BTreeMap<String, String>,
    cursor: &str,
    need_selector_panel: bool,
) -> Result<(Value, String, i64, &'static str), String> {
    let (offset, session_id): (i64, String) = if cursor.is_empty() {
        (0, String::new())
    } else if let Some((off_s, sess)) = cursor.split_once(':') {
        (off_s.parse::<i64>().unwrap_or(0), sess.to_string())
    } else {
        (0, String::new())
    };

    let mut selected = serde_json::Map::new();
    for (k, _) in &LANDPAGE_LABELS {
        if let Some(val) = selection
            .get(*k)
            .map(String::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty() && *s != "all")
        {
            selected.insert((*k).to_string(), json!([val]));
        } else {
            selected.insert((*k).to_string(), json!([]));
        }
    }
    let req_scene = match selection.get("genre").map(|s| s.trim()) {
        Some("comic_series") => "comic_series",
        Some("ai_series") => "ai_series",
        _ => "default",
    };

    let body = json!({
        "offset": offset,
        "limit": 24,
        "need_selector_panel": need_selector_panel,
        "select_items": Value::Object(selected),
        "session_id": session_id,
        "req_type": if offset == 0 && session_id.is_empty() { "default" } else { "only_content" },
        "client_req_type": 3,
        "filter_ids": "",
        "req_scene": req_scene,
    });
    let body_bytes = body.to_string().into_bytes();
    let root = signed_app_request(
        "POST",
        &[
            "api5-normal-sinfonlineb.fqnovel.com",
            "api5-normal-sinfonlinea.fqnovel.com",
        ],
        "/reading/distribution/category/landpage/v/",
        &[],
        Some(&body_bytes),
        "74732",
        "7.4.7.32",
    )?;
    if root.get("code").and_then(|v| v.as_i64()).unwrap_or(-1) != 0 {
        return Err("landpage returned error code".to_string());
    }
    let data = root
        .get("data")
        .cloned()
        .ok_or_else(|| "missing landpage data".to_string())?;
    let default_kind = if req_scene == "comic_series" {
        "manju"
    } else {
        "video"
    };
    Ok((data, session_id, offset, default_kind))
}

fn fetch_landpage(
    selection: &BTreeMap<String, String>,
    cursor: &str,
) -> Result<(Vec<Value>, Option<String>, Vec<Value>), String> {
    let (data, session_id, offset, default_kind) =
        fetch_landpage_raw(selection, cursor, cursor.is_empty())?;

    let mut seen = HashSet::new();
    let mut items = Vec::new();
    if let Some(arr) = data.get("video_data").and_then(|v| v.as_array()) {
        for row in arr {
            if let Some(card) = card_to_media_item(row, default_kind) {
                let id = str_v(&card, "id").to_string();
                if seen.insert(id) {
                    items.push(card);
                }
            }
        }
    }

    let mut row_map: BTreeMap<&'static str, Vec<Value>> = BTreeMap::new();
    if let Some(rows) = data.get("selector_rows").and_then(|v| v.as_array()) {
        for row in rows {
            let rtype = str_v(row, "type");
            let Some((key, _)) = LANDPAGE_LABELS.iter().find(|(k, _)| *k == rtype) else {
                continue;
            };
            let all_title = if *key == "genre" { "全部体裁" } else { "全部" };
            let mut opts = vec![json!({ "id": "all", "title": all_title })];
            let mut opt_seen = HashSet::new();
            opt_seen.insert("all".to_string());
            if let Some(row_items) = row.get("items").and_then(|v| v.as_array()) {
                for opt in row_items {
                    if opts.len() >= 256 {
                        break;
                    }
                    let id = str_v(opt, "selector_item_id").trim();
                    let name = str_v(opt, "show_name").trim();
                    if !id.is_empty() && !name.is_empty() && opt_seen.insert(id.to_string()) {
                        opts.push(json!({ "id": id, "title": name }));
                    }
                }
            }
            if opts.len() > 1 {
                row_map.insert(*key, opts);
            }
        }
    }
    if !row_map.is_empty() && !row_map.contains_key("creation_status") {
        row_map.insert(
            "creation_status",
            vec![
                json!({ "id": "all", "title": "全部" }),
                json!({ "id": "creation_status_0", "title": "已完结" }),
                json!({ "id": "creation_status_1", "title": "连载中" }),
            ],
        );
    }
    let mut filters = Vec::new();
    for (key, label) in LANDPAGE_LABELS {
        if let Some(opts) = row_map.remove(key) {
            filters.push(json!({
                "id": key,
                "title": label,
                "options": opts,
            }));
        }
    }
    filters.truncate(8);

    let has_more = data
        .get("has_more")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    let next_offset = data
        .get("next_offset")
        .and_then(|v| v.as_i64())
        .unwrap_or(0);
    let next_sess = str_v(&data, "session_id");
    let final_sess = if next_sess.is_empty() {
        session_id.as_str()
    } else {
        next_sess
    };
    let next_cursor = if has_more && next_offset > offset && !final_sess.is_empty() {
        Some(format!("{next_offset}:{final_sess}"))
    } else {
        None
    };

    Ok((items, next_cursor, filters))
}

fn fetch_web_category(
    route: &str,
    topic: &str,
    page: i64,
    default_kind: &str,
) -> Result<(Vec<Value>, Option<String>, Vec<Value>, Vec<Value>), String> {
    let safe_topic = if is_valid_slug(topic) { topic } else { "" };
    let path = if safe_topic.is_empty() {
        format!("{SITE}/category/{route}?page={page}")
    } else {
        format!("{SITE}/category/{route}/{safe_topic}?page={page}")
    };
    let html = host::https_get_text(&path, &[])?;
    let router = extract_router_data(&html)?;
    let loaders = router
        .get("loaderData")
        .and_then(|v| v.as_object())
        .ok_or_else(|| "missing loaderData on category page".to_string())?;
    let section = loaders
        .get("category_$")
        .or_else(|| loaders.get("category_page"))
        .ok_or_else(|| "missing category section in router".to_string())?;

    let rows = section
        .get("recommendList")
        .or_else(|| {
            section
                .get("categoryData")
                .and_then(|c| c.get("recommendList"))
        })
        .and_then(|v| v.as_array())
        .ok_or_else(|| "missing recommendList".to_string())?;

    let mut seen = HashSet::new();
    let mut items = Vec::new();
    for row in rows {
        if let Some(card) = card_to_media_item(row, default_kind) {
            let id = str_v(&card, "id").to_string();
            if seen.insert(id) {
                items.push(card);
            }
        }
    }

    let total_pages = section
        .get("pagination")
        .and_then(|p| p.get("totalPages"))
        .and_then(|v| v.as_i64())
        .unwrap_or(1)
        .min(100);
    let next_cursor = if !items.is_empty() && page < total_pages {
        Some((page + 1).to_string())
    } else {
        None
    };

    let mut all_topics = Vec::new();
    let mut topic_opts = vec![json!({ "id": "", "title": "全部" })];
    if let Some(selectors) = section.get("selectorList").and_then(|v| v.as_array()) {
        for sel in selectors {
            if let Some(sitems) = sel.get("items").and_then(|v| v.as_array()) {
                for it in sitems {
                    let id = str_v(it, "selector_item_id").trim();
                    let label = str_v(it, "show_name").trim();
                    if is_valid_slug(id) && !label.is_empty() {
                        all_topics.push(json!({ "id": id, "title": label }));
                        if topic_opts.len() < 24 {
                            topic_opts.push(json!({ "id": id, "title": label }));
                        }
                    }
                }
            }
        }
    }
    let filters = if topic_opts.len() > 1 {
        vec![json!({
            "id": "topic",
            "title": "题材",
            "options": topic_opts,
        })]
    } else {
        Vec::new()
    };

    Ok((items, next_cursor, filters, all_topics))
}

pub fn home(channel: &str, cursor: &str, filters_raw: &str) -> Result<Value, String> {
    let started = host::now_ms();
    let filter_map = parse_filters_map(filters_raw);
    match channel {
        "short" => {
            if let Ok((items, next_cursor, filters)) = fetch_landpage(&filter_map, cursor) {
                let mut res = json!({
                    "items": items,
                    "nextCursor": next_cursor,
                    "filters": filters,
                });
                if cursor.is_empty() && host::now_ms().saturating_sub(started) < 8_500 {
                    if let Ok(preview) = rankings_board("hongguo", 1, 0, 0) {
                        let entries = preview
                            .get("entries")
                            .and_then(|v| v.as_array())
                            .map(|a| a.iter().take(10).cloned().collect::<Vec<_>>())
                            .unwrap_or_default();
                        if !entries.is_empty() {
                            res["rankPreview"] = json!({
                                "rankId": "hongguo",
                                "tabs": ranking_tabs(),
                                "algo": 1,
                                "categoryId": 0,
                                "entries": entries,
                            });
                        }
                    }
                }
                return Ok(res);
            }
            let page = cursor.parse::<i64>().unwrap_or(1).clamp(1, 100);
            let (items, next_cursor, filters, _) =
                fetch_web_category("real-drama", "", page, "video")?;
            Ok(json!({
                "items": items,
                "nextCursor": next_cursor,
                "filters": filters,
            }))
        }
        "real" | "manju" | "ai" => {
            let (route, default_kind) = match channel {
                "manju" => ("comic-drama", "manju"),
                "ai" => ("ai-drama", "video"),
                _ => ("real-drama", "video"),
            };
            let topic = filter_map.get("topic").map(|s| s.as_str()).unwrap_or("");
            let page = cursor.parse::<i64>().unwrap_or(1).clamp(1, 100);
            let (items, next_cursor, filters, _) =
                fetch_web_category(route, topic, page, default_kind)?;
            Ok(json!({
                "items": items,
                "nextCursor": next_cursor,
                "filters": filters,
            }))
        }
        _ => Err(format!("unknown channel: {channel}")),
    }
}

const REAL_THEME_TILES: [(&str, &str, &str); 27] = [
    ("悬疑", "category_dim_theme", "cate_5004"),
    ("脑洞", "category_dim_theme", "cate_262"),
    ("青春", "category_dim_theme", "cate_5023"),
    ("动作", "category_dim_theme", "cate_9165"),
    ("喜剧", "category_dim_theme", "cate_5024"),
    ("古言", "category_dim_theme", "cate_5051"),
    ("抗战", "category_dim_theme", "cate_5088"),
    ("仙侠", "category_dim_theme", "cate_5072"),
    ("玄幻", "category_dim_theme", "cate_5008"),
    ("奇幻", "category_dim_theme", "cate_5009"),
    ("现言", "category_dim_theme", "cate_5061"),
    ("年代爱情", "category_dim_theme", "cate_5131"),
    ("民国爱情", "category_dim_theme", "cate_5063"),
    ("志怪", "category_dim_theme", "cate_5006"),
    ("常胜", "category_dim_role", "cate_5201"),
    ("谋略", "category_dim_theme", "cate_5152"),
    ("女性成长", "category_dim_theme", "cate_5045"),
    ("科幻", "category_dim_theme", "cate_5025"),
    ("法制", "category_dim_theme", "cate_5060"),
    ("刑侦", "category_dim_theme", "cate_5372"),
    ("求生", "category_dim_theme", "cate_5086"),
    ("武侠", "category_dim_theme", "cate_5138"),
    ("种田", "category_dim_theme", "cate_5364"),
    ("恐怖", "category_dim_theme", "cate_5133"),
    ("商战", "category_dim_theme", "cate_5075"),
    ("家国", "category_dim_theme", "cate_5387"),
    ("民国传奇", "category_dim_theme", "cate_5044"),
];

const REAL_ROLE_TILES: [(&str, &str, &str); 31] = [
    ("系统", "category_dim_role", "cate_5130"),
    ("医术", "category_dim_role", "cate_5347"),
    ("星光", "category_dim_epoch", "cate_5320"),
    ("甜蜜", "category_dim_role", "cate_5113"),
    ("先婚后爱", "category_dim_role", "cate_5095"),
    ("马甲", "category_dim_role", "cate_5163"),
    ("特种兵", "category_dim_role", "cate_5228"),
    ("青梅竹马", "category_dim_role", "cate_5104"),
    ("萌宠", "category_dim_role", "cate_5323"),
    ("破镜重圆", "category_dim_role", "cate_475"),
    ("一见钟情", "category_dim_role", "cate_5181"),
    ("医生", "category_dim_role", "cate_5208"),
    ("异能", "category_dim_role", "cate_5196"),
    ("白月光", "category_dim_role", "cate_5279"),
    ("大女主", "category_dim_role", "cate_5260"),
    ("江湖", "category_dim_epoch", "cate_5305"),
    ("身份互换", "category_dim_role", "cate_5164"),
    ("家长里短", "category_dim_role", "cate_5366"),
    ("玄学", "category_dim_role", "cate_5135"),
    ("传承觉醒", "category_dim_role", "cate_5195"),
    ("催泪", "category_dim_role", "cate_5114"),
    ("小人物", "category_dim_role", "cate_5244"),
    ("反套路主角", "category_dim_role", "cate_5245"),
    ("强强联合", "category_dim_role", "cate_5332"),
    ("致富", "category_dim_role", "cate_5363"),
    ("双向救赎", "category_dim_role", "cate_5106"),
    ("大男主", "category_dim_role", "cate_5224"),
    ("方言", "category_dim_epoch", "cate_5331"),
    ("另辟蹊径", "category_dim_role", "cate_5349"),
    ("福宝", "category_dim_role", "cate_1291"),
    ("业界精英", "category_dim_role", "cate_5207"),
];

const REAL_EPOCH_TILES: [(&str, &str, &str); 11] = [
    ("都市", "category_dim_theme", "cate_5022"),
    ("校园", "category_dim_epoch", "cate_5315"),
    ("乡村", "category_dim_epoch", "cate_5314"),
    ("年代", "category_dim_theme", "cate_5021"),
    ("职场", "category_dim_epoch", "cate_5301"),
    ("民国", "category_dim_epoch", "cate_5340"),
    ("架空", "category_dim_epoch", "cate_5312"),
    ("现代", "category_dim_epoch", "cate_5338"),
    ("古代", "category_dim_epoch", "cate_5339"),
    ("宫廷", "category_dim_epoch", "cate_5136"),
    ("荒岛", "category_dim_epoch", "cate_5309"),
];

const MANJU_THEME_TILES: [(&str, &str, &str); 7] = [
    ("剧情", "category_dim_theme", "cate_6019"),
    ("末世", "category_dim_theme", "cate_5999"),
    ("科幻", "category_dim_theme", "cate_5994"),
    ("奇幻", "category_dim_theme", "cate_5975"),
    ("冒险", "category_dim_theme", "cate_6003"),
    ("玄幻", "category_dim_theme", "cate_5967"),
    ("脑洞", "category_dim_theme", "cate_5976"),
];

const MANJU_ROLE_TILES: [(&str, &str, &str); 3] = [
    ("反转", "category_dim_role", "cate_6078"),
    ("系统", "category_dim_role", "cate_6099"),
    ("异能", "category_dim_role", "cate_6104"),
];

const MANJU_EPOCH_TILES: [(&str, &str, &str); 9] = [
    ("乡村", "category_dim_epoch", "cate_6282"),
    ("年代", "category_dim_theme", "cate_5891"),
    ("校园", "category_dim_epoch", "cate_6283"),
    ("民国", "category_dim_epoch", "cate_6276"),
    ("都市", "category_dim_theme", "cate_5981"),
    ("职场", "category_dim_epoch", "cate_6290"),
    ("架空", "category_dim_epoch", "cate_6279"),
    ("异界", "category_dim_epoch", "cate_6299"),
    ("古代", "category_dim_epoch", "cate_6275"),
];

fn build_preset_categories(
    tabs: Value,
    prefix: &str,
    sections: &[(&str, &str, &[(&str, &str, &str)])],
) -> Value {
    let mut dims = Vec::new();
    let mut groups = Vec::new();
    let mut all_tiles = Vec::new();
    for (group_name, dim_key, entries) in sections {
        let mut g_tiles = Vec::with_capacity(entries.len());
        for (idx, (name, dim, cid)) in entries.iter().enumerate() {
            let tile = json!({
                "name": name,
                "dim": dim,
                "id": cid,
                "hot": idx < 3,
                "selection": format!("{prefix}:{dim}:{cid}"),
            });
            g_tiles.push(tile.clone());
            all_tiles.push(tile);
        }
        dims.push(json!({ "name": group_name, "value": dim_key }));
        groups.push(json!({ "name": group_name, "tiles": g_tiles }));
    }
    json!({
        "tabs": tabs,
        "dims": dims,
        "tiles": all_tiles,
        "groups": groups,
    })
}

pub fn categories(tab: &str) -> Result<Value, String> {
    let tabs = json!([
        { "name": "真人剧", "value": 1 },
        { "name": "漫剧", "value": 2 },
    ]);

    match tab.trim() {
        "2" | "manju" | "3" => Ok(build_preset_categories(
            tabs,
            "app_manju",
            &[
                ("全部主题", "theme", &MANJU_THEME_TILES),
                ("全部设定", "role", &MANJU_ROLE_TILES),
                ("全部背景", "epoch", &MANJU_EPOCH_TILES),
            ],
        )),
        _ => Ok(build_preset_categories(
            tabs,
            "app_real",
            &[
                ("全部主题", "theme", &REAL_THEME_TILES),
                ("全部设定", "role", &REAL_ROLE_TILES),
                ("全部背景", "epoch", &REAL_EPOCH_TILES),
            ],
        )),
    }
}

pub fn category_results(selection: &str, cursor: &str, filters_raw: &str) -> Result<Value, String> {
    let mut filter_map = parse_filters_map(filters_raw);
    if let Some(rest) = selection.strip_prefix("web:") {
        let mut parts = rest.splitn(2, ':');
        let route = parts.next().unwrap_or("real-drama");
        let topic = parts.next().unwrap_or("");
        let kind = if route == "comic-drama" {
            "manju"
        } else {
            "video"
        };
        let page = cursor.parse::<i64>().unwrap_or(1).clamp(1, 100);
        let (items, next_cursor, filters, _) = fetch_web_category(route, topic, page, kind)?;
        return Ok(json!({
            "items": items,
            "nextCursor": next_cursor,
            "filters": filters,
        }));
    }
    if let Some((rest, default_genre)) = selection
        .strip_prefix("app_real:")
        .map(|r| (r, Some("short_play")))
        .or_else(|| selection.strip_prefix("app_manju:").map(|r| (r, Some("comic_series"))))
        .or_else(|| selection.strip_prefix("app:").map(|r| (r, None)))
    {
        if let Some(genre) = default_genre {
            filter_map
                .entry("genre".to_string())
                .or_insert_with(|| genre.to_string());
        }
        if let Some((dim, val)) = rest.split_once(':') {
            if !dim.is_empty() && !val.is_empty() {
                filter_map
                    .entry(dim.to_string())
                    .or_insert_with(|| val.to_string());
            }
        }
    }
    let (items, next_cursor, _) = fetch_landpage(&filter_map, cursor)?;
    Ok(json!({
        "items": items,
        "nextCursor": next_cursor,
        "filters": [],
    }))
}

fn ranking_tabs() -> Value {
    json!([
        { "name": "总榜", "algo": 1, "subs": [] },
        { "name": "女频", "algo": 2, "subs": [] },
        { "name": "男频", "algo": 3, "subs": [] },
    ])
}

pub fn rankings() -> Value {
    json!({
        "rankId": "hongguo",
        "tabs": ranking_tabs(),
        "categories": [
            { "id": 0, "name": "全部" },
            { "id": 1, "name": "真人剧" },
            { "id": 2, "name": "漫剧" },
            { "id": 3, "name": "AI剧" },
        ],
    })
}

pub fn rankings_board(
    _rank_id: &str,
    algo: i64,
    category_id: i64,
    offset: i64,
) -> Result<Value, String> {
    if let Ok(board) = rankings_board_landpage(algo, category_id, offset) {
        return Ok(board);
    }
    rankings_board_web(category_id, offset)
}

fn rankings_board_landpage(algo: i64, category_id: i64, offset: i64) -> Result<Value, String> {
    let mut selection = BTreeMap::new();
    selection.insert("sort".to_string(), "hot_score".to_string());
    match algo {
        2 => {
            selection.insert("gender".to_string(), "0".to_string());
        }
        3 => {
            selection.insert("gender".to_string(), "1".to_string());
        }
        _ => {}
    }
    match category_id {
        1 => {
            selection.insert("genre".to_string(), "short_play".to_string());
        }
        2 => {
            selection.insert("genre".to_string(), "comic_series".to_string());
        }
        3 => {
            selection.insert("genre".to_string(), "ai_series".to_string());
        }
        _ => {}
    }

    let safe_offset = offset.max(0);
    let cursor = if safe_offset == 0 {
        String::new()
    } else {
        let sess = RANK_SESSIONS
            .with(|cache| cache.borrow().get(&(algo, category_id)).cloned())
            .unwrap_or_default();
        format!("{safe_offset}:{sess}")
    };

    let (data, session_id, actual_offset, default_kind) =
        fetch_landpage_raw(&selection, &cursor, false)?;
    let next_sess = str_v(&data, "session_id");
    let final_sess = if !next_sess.is_empty() {
        next_sess.to_string()
    } else {
        session_id
    };
    if !final_sess.is_empty() {
        RANK_SESSIONS.with(|cache| {
            cache.borrow_mut().insert((algo, category_id), final_sess);
        });
    }

    let mut entries = Vec::new();
    let mut seen = HashSet::new();
    if let Some(arr) = data.get("video_data").and_then(|v| v.as_array()) {
        for row in arr {
            let o = unwrap_video_card(row);
            let Some(card) = card_to_media_item(row, default_kind) else {
                continue;
            };
            let id = str_v(&card, "id").to_string();
            if id.is_empty() || !seen.insert(id.clone()) {
                continue;
            }
            let position = actual_offset + (entries.len() as i64) + 1;
            let ep_cnt = card.get("episodes").and_then(|v| v.as_i64()).unwrap_or(0);
            let tags = card.get("tags").cloned().unwrap_or_else(|| json!([]));
            let category = if ep_cnt > 0 {
                format!("全 {ep_cnt} 集")
            } else {
                let badge = str_v(&card, "badge");
                if !badge.is_empty() {
                    badge.to_string()
                } else {
                    tags.as_array()
                        .and_then(|a| a.first())
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string()
                }
            };
            entries.push(json!({
                "position": position,
                "id": id,
                "seriesId": id,
                "title": str_v(&card, "title"),
                "cover": str_v(&card, "coverUrl"),
                "author": str_v(&card, "author"),
                "abstract": str_v(&card, "intro"),
                "category": category,
                "creationStatus": int_v(o, "creation_status"),
                "readCount": extract_heat_text(o),
                "kind": str_v(&card, "kind"),
                "tags": tags,
            }));
        }
    }

    let has_more = data
        .get("has_more")
        .and_then(|v| v.as_bool())
        .unwrap_or(false)
        && !entries.is_empty();
    Ok(json!({
        "hasMore": has_more,
        "entries": entries,
    }))
}

fn rankings_board_web(category_id: i64, offset: i64) -> Result<Value, String> {
    let (route, kind) = match category_id {
        1 => ("hot-real-drama", "video"),
        2 => ("hot-comic-drama", "manju"),
        3 => ("hot-ai-drama", "video"),
        _ => ("hot-drama", "video"),
    };
    let page = (offset.max(0) / 20) + 1;
    let url = format!("{SITE}/rank/{route}?page={page}");
    let html = host::https_get_text(&url, &[])?;
    let loader_key = format!("rank_{route}/page");

    let content = extract_router_data(&html)
        .ok()
        .and_then(|r| {
            r.get("loaderData")
                .and_then(|l| l.get(&loader_key))
                .and_then(|node| node.get("content"))
                .cloned()
        })
        .or_else(|| extract_script_rank_content(&html, &loader_key))
        .ok_or_else(|| "missing ranking content payload".to_string())?;

    let rows = content
        .get("rankList")
        .and_then(|v| v.as_array())
        .ok_or_else(|| "missing rankList array".to_string())?;
    let total_pages = content
        .get("pagination")
        .and_then(|p| p.get("totalPages"))
        .and_then(|v| v.as_i64())
        .unwrap_or(1)
        .min(100);

    let mut entries = Vec::new();
    let mut seen = HashSet::new();
    for (idx, row) in rows.iter().enumerate() {
        let id = [str_v(row, "seriesId"), str_v(row, "id")]
            .into_iter()
            .find(|s| is_numeric_id(s))
            .unwrap_or("");
        let title = str_v(row, "title").trim();
        if id.is_empty() || title.is_empty() || !seen.insert(id.to_string()) {
            continue;
        }
        let pos = int_v(row, "rank");
        let position = if pos > 0 {
            pos
        } else {
            offset.max(0) + (idx as i64) + 1
        };
        let ep_cnt = {
            let ec = int_v(row, "episodeCount");
            if ec > 0 {
                ec
            } else {
                row.get("episodeVids")
                    .and_then(|v| v.as_array())
                    .map(|a| a.len() as i64)
                    .unwrap_or(0)
            }
        };
        let tags: Vec<String> = row
            .get("tags")
            .and_then(|v| v.as_array())
            .map(|a| {
                a.iter()
                    .filter_map(|x| x.as_str().map(str::trim))
                    .filter(|s| !s.is_empty())
                    .take(5)
                    .map(str::to_string)
                    .collect()
            })
            .unwrap_or_default();
        let heat = str_v(row, "heatText").trim();
        let category = if ep_cnt > 0 {
            format!("全 {ep_cnt} 集")
        } else {
            tags.first().cloned().unwrap_or_default()
        };
        entries.push(json!({
            "position": position,
            "id": id,
            "seriesId": id,
            "title": title,
            "cover": clean_cover(str_v(row, "cover")),
            "author": "",
            "abstract": str_v(row, "description").trim(),
            "category": category,
            "creationStatus": 0,
            "readCount": heat,
            "kind": kind,
            "tags": tags,
        }));
    }

    Ok(json!({
        "hasMore": !entries.is_empty() && page < total_pages,
        "entries": entries,
    }))
}

pub fn search_cue() -> Value {
    if let Ok(board) = rankings_board("hongguo", 1, 0, 0) {
        if let Some(arr) = board.get("entries").and_then(|v| v.as_array()) {
            let words: Vec<String> = arr
                .iter()
                .take(8)
                .filter_map(|e| {
                    let t = str_v(e, "title").trim();
                    if t.is_empty() {
                        None
                    } else {
                        Some(t.to_string())
                    }
                })
                .collect();
            if !words.is_empty() {
                return json!({ "words": words });
            }
        }
    }
    json!({ "words": ["短剧", "漫剧", "古装", "战神"] })
}

pub fn search_hot() -> Result<Value, String> {
    let board = rankings_board("hongguo", 1, 0, 0)?;
    let arr = board
        .get("entries")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();
    let items: Vec<Value> = arr
        .into_iter()
        .take(20)
        .enumerate()
        .map(|(i, entry)| {
            let title = str_v(&entry, "title");
            let hot_value = str_v(&entry, "readCount");
            let badge = if i < 3 { "热" } else { "" };
            json!({
                "title": title,
                "hotValue": hot_value,
                "badge": badge,
            })
        })
        .collect();
    Ok(json!({ "items": items }))
}

pub fn search_suggestions(q: &str) -> Result<Value, String> {
    let clean = q.trim();
    if clean.is_empty() {
        return Ok(json!({ "items": [] }));
    }
    let web_id = host::random_uuid();
    let url = format!(
        "{SITE}/incent_resource/suggestion?app_id=8662&web_id={web_id}&query={}&count=8",
        encode_component(clean)
    );
    let raw = host::https_get_text(&url, &[])?;
    let parsed: Value =
        serde_json::from_str(&raw).map_err(|_| "invalid suggestion response".to_string())?;
    let rows = parsed
        .get("suggest_list")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();
    let mut seen = HashSet::new();
    let mut items = Vec::new();
    for row in rows {
        let name = str_v(&row, "name").trim();
        let text = if !name.is_empty() {
            name.to_string()
        } else {
            row.get("display_words")
                .and_then(|a| a.as_array())
                .and_then(|a| a.first())
                .and_then(|v| v.as_str())
                .map(str::trim)
                .unwrap_or("")
                .to_string()
        };
        if !text.is_empty() && seen.insert(text.clone()) {
            items.push(json!({ "text": text }));
            if items.len() >= 8 {
                break;
            }
        }
    }
    Ok(json!({ "items": items }))
}

fn load_search_cursor(key: &str) -> Option<(String, String)> {
    let raw = host::storage_get(SEARCH_CURSOR_STORAGE_KEY)?;
    let map: BTreeMap<String, (String, String)> = serde_json::from_str(&raw).ok()?;
    map.get(key).cloned()
}

fn save_search_cursor(key: String, search_id: String, passback: String) {
    if search_id.is_empty() && passback.is_empty() {
        return;
    }
    let mut map: BTreeMap<String, (String, String)> = host::storage_get(SEARCH_CURSOR_STORAGE_KEY)
        .and_then(|raw| serde_json::from_str(&raw).ok())
        .unwrap_or_default();
    while map.len() >= 6 {
        if let Some(first_key) = map.keys().next().cloned() {
            map.remove(&first_key);
        } else {
            break;
        }
    }
    map.insert(key, (search_id, passback));
    if let Ok(encoded) = serde_json::to_string(&map) {
        let _ = host::storage_put(SEARCH_CURSOR_STORAGE_KEY, &encoded);
    }
}

fn fetch_app_search_tab(
    query: &str,
    tab_type: i64,
    offset: i64,
    hosts: &[&str],
    allow_rotate: bool,
) -> Result<(Vec<Value>, bool, i64), String> {
    let cursor_key = format!("{tab_type}:{query}:{offset}");
    let mut extra = vec![
        ("query", query.to_string()),
        ("count", "20".to_string()),
        ("offset", offset.max(0).to_string()),
        ("tab_type", tab_type.to_string()),
        ("bookshelf_search_plan", "4".to_string()),
        ("use_correct", "true".to_string()),
        ("user_is_login", "0".to_string()),
    ];
    if offset > 0 {
        if let Some((sid, pb)) = load_search_cursor(&cursor_key) {
            if !sid.is_empty() {
                extra.push(("search_id", sid));
            }
            if !pb.is_empty() {
                extra.push(("passback", pb));
            }
        }
    }
    let root = if allow_rotate {
        signed_app_request(
            "GET",
            hosts,
            "/reading/bookapi/search/tab/v",
            &extra,
            None,
            "72232",
            "7.2.2.32",
        )?
    } else {
        let device = obtain_device()?;
        let mut params = default_device_params(&device);
        for (k, v) in &mut params {
            if matches!(
                *k,
                "version_code" | "manifest_version_code" | "update_version_code" | "pv_player"
            ) {
                *v = "72232".to_string();
            } else if *k == "version_name" {
                *v = "7.2.2.32".to_string();
            }
        }
        for (k, v) in &extra {
            if let Some(existing) = params.iter_mut().find(|(ek, _)| *ek == *k) {
                existing.1 = v.clone();
            } else {
                params.push((k, v.clone()));
            }
        }
        let h = hosts.first().copied().unwrap_or("api5-normal-sinfonlinea.fqnovel.com");
        let base = format!("https://{h}/reading/bookapi/search/tab/v");
        let params_ref: Vec<(&str, &str)> =
            params.iter().map(|(k, v)| (*k, v.as_str())).collect();
        let id_map = identity_map(&device, "7.2.2.32");
        let (url, mut headers) = Signer::new(true).sign_v5(&base, &params_ref, None, &id_map, true)?;
        headers.push(("User-Agent".to_string(), APP_UA.to_string()));
        let cookie = device.cookie_header();
        if !cookie.is_empty() {
            headers.push(("Cookie".to_string(), cookie));
        }
        let resp = host::https_request_with_timeout("GET", &url, &headers, None, 4_000)?;
        if !(200..300).contains(&resp.status) || resp.body.is_empty() {
            return Err("secondary search tab unavailable".to_string());
        }
        serde_json::from_slice::<Value>(&resp.body)
            .map_err(|e| format!("invalid search tab JSON: {e}"))?
    };
    if root.get("code").and_then(|v| v.as_i64()).unwrap_or(-1) != 0 {
        return Err("app search returned non-zero code".to_string());
    }
    let tabs = root
        .get("search_tabs")
        .or_else(|| root.get("data").and_then(|d| d.get("search_tabs")))
        .and_then(|v| v.as_array())
        .ok_or_else(|| "missing search_tabs".to_string())?;
    let tab = tabs
        .iter()
        .find(|t| int_v(t, "tab_type") == tab_type)
        .ok_or_else(|| format!("missing search tab {tab_type}"))?;

    let is_manju_tab = tab_type == 19;
    let mut out = Vec::new();
    let mut seen = HashSet::new();
    if let Some(cells) = tab.get("data").and_then(|v| v.as_array()) {
        for cell in cells {
            let mut rows_to_scan = vec![cell.clone()];
            if let Some(lynx_raw) = cell.get("lynx_data").and_then(|v| v.as_str()) {
                if let Ok(lynx_obj) = serde_json::from_str::<Value>(lynx_raw) {
                    if let Some(arr) = lynx_obj.get("cell_data").and_then(|v| v.as_array()) {
                        rows_to_scan.extend(arr.iter().cloned());
                    }
                }
            }
            for row in rows_to_scan {
                let Some(video) = row
                    .get("video_data")
                    .and_then(|v| v.as_array())
                    .and_then(|a| a.first())
                else {
                    continue;
                };
                let id = [
                    str_v(video, "series_id"),
                    str_v(&row, "book_id"),
                    str_v(&row, "search_result_id"),
                ]
                .into_iter()
                .find(|s| is_numeric_id(s))
                .unwrap_or("");
                if id.is_empty() || !seen.insert(id.to_string()) {
                    continue;
                }
                let title = row
                    .get("search_high_light")
                    .and_then(|h| h.get("title"))
                    .and_then(|t| t.get("text"))
                    .and_then(|s| s.as_str())
                    .filter(|s| !s.trim().is_empty())
                    .unwrap_or_else(|| {
                        let vt = str_v(video, "title");
                        if !vt.is_empty() {
                            vt
                        } else {
                            str_v(&row, "cell_name")
                        }
                    })
                    .trim();
                if title.is_empty() {
                    continue;
                }
                let cover = clean_cover(
                    [str_v(video, "cover"), str_v(video, "cover_url")]
                        .into_iter()
                        .find(|s| !s.is_empty())
                        .unwrap_or(""),
                );
                let ep_cnt = int_v(video, "episode_cnt");
                let tags = extract_card_tags(video);
                let genre = if is_manju_tab || int_v(video, "genre") == 205 {
                    205
                } else {
                    203
                };
                let kind = if genre == 205 { "manju" } else { "video" };
                let mut item = json!({
                    "series_id_str": id,
                    "series_id": id,
                    "book_id": id,
                    "title": title,
                    "series_cover": cover,
                    "cover": cover,
                    "kind": kind,
                    "genre": genre,
                    "episode_cnt": ep_cnt,
                    "video_desc": str_v(video, "video_desc").trim(),
                    "category_schema": tags.iter().map(|t| json!({"name": t})).collect::<Vec<_>>(),
                    "tags": tags,
                });
                let sub = str_v(video, "sub_title").trim();
                if !sub.is_empty() {
                    item["author"] = json!(sub);
                }
                out.push(item);
            }
        }
    }

    let has_more = tab.get("has_more").and_then(|v| v.as_bool()).unwrap_or(false);
    let next_offset = int_v(tab, "next_offset").max(offset + (out.len() as i64));
    if has_more {
        let next_key = format!("{tab_type}:{query}:{next_offset}");
        save_search_cursor(
            next_key,
            str_v(tab, "search_id").to_string(),
            str_v(tab, "passback").to_string(),
        );
    }
    Ok((out, has_more, next_offset))
}

fn fetch_web_search(query: &str, page: i64, type_filter: &str) -> Result<(Vec<Value>, bool, i64), String> {
    let url = format!("{SITE}/api/search/result?query={}&page={page}", encode_component(query));
    let raw = host::https_get_text(&url, &[])?;
    let parsed: Value =
        serde_json::from_str(&raw).map_err(|_| "invalid website search response".to_string())?;
    let rows = parsed
        .get("searchList")
        .and_then(|v| v.as_array())
        .ok_or_else(|| "missing searchList".to_string())?;

    let mut out = Vec::new();
    let mut seen = HashSet::new();
    for row in rows {
        let genre = row
            .get("video_data")
            .and_then(|v| v.get("genre"))
            .and_then(|g| g.as_i64().or_else(|| g.as_str()?.parse::<i64>().ok()))
            .unwrap_or(203);
        let is_manju = genre == 205;
        if (type_filter == "manju" && !is_manju) || (type_filter == "short" && is_manju) {
            continue;
        }
        let default_kind = if is_manju { "manju" } else { "video" };
        if let Some(card) = card_to_media_item(row, default_kind) {
            let id = str_v(&card, "id").to_string();
            if seen.insert(id) {
                out.push(json!({
                    "series_id_str": str_v(&card, "id"),
                    "series_id": str_v(&card, "id"),
                    "book_id": str_v(&card, "id"),
                    "title": str_v(&card, "title"),
                    "series_cover": str_v(&card, "coverUrl"),
                    "cover": str_v(&card, "coverUrl"),
                    "kind": str_v(&card, "kind"),
                    "genre": if str_v(&card, "kind") == "manju" { 205 } else { 203 },
                    "episode_cnt": int_v(&card, "episodes"),
                    "video_desc": str_v(&card, "intro"),
                    "category_schema": card["tags"].as_array().unwrap_or(&vec![]).iter().map(|t| json!({"name": t})).collect::<Vec<_>>(),
                }));
            }
        }
    }
    let total_pages = parsed
        .get("pagination")
        .and_then(|p| p.get("totalPages"))
        .and_then(|v| v.as_i64())
        .unwrap_or(1);
    let has_more = !rows.is_empty() && page < total_pages.min(100);
    Ok((out, has_more, page * 20))
}

pub fn search_media(
    query: &str,
    _tab_type: i64,
    offset: i64,
    filters_raw: &str,
) -> Result<Value, String> {
    let started = host::now_ms();
    let q = query.trim();
    if q.is_empty() {
        return Ok(json!({
            "code": 0,
            "data": { "search_tabs": [{ "tab_type": 11, "title": "短剧", "has_more": false, "next_offset": 0, "data": [] }] }
        }));
    }
    let filters = parse_filters_map(filters_raw);
    let type_filter = filters
        .get("content_type")
        .map(|s| s.as_str())
        .unwrap_or("all");

    let primary_tab = if type_filter == "manju" { 19 } else { 11 };
    if let Ok((mut items, has_more, next_offset)) = fetch_app_search_tab(
        q,
        primary_tab,
        offset,
        &["api5-normal-sinfonlinea.fqnovel.com", "api5-normal-sinfonlineb.fqnovel.com"],
        true,
    ) {
        if offset == 0
            && type_filter == "all"
            && host::now_ms().saturating_sub(started) < 6_500
        {
            if let Ok((manju_items, _, _)) = fetch_app_search_tab(
                q,
                19,
                0,
                &["api5-normal-sinfonlinea.fqnovel.com"],
                false,
            ) {
                let mut seen: HashSet<String> = items
                    .iter()
                    .filter_map(|x| x.get("series_id_str").and_then(|s| s.as_str()).map(str::to_string))
                    .collect();
                for m in manju_items {
                    let id = str_v(&m, "series_id_str").to_string();
                    if seen.insert(id) {
                        items.push(m);
                    }
                }
            }
        }
        return Ok(json!({
            "code": 0,
            "data": {
                "search_tabs": [
                    {
                        "tab_type": 11,
                        "title": "短剧",
                        "has_more": has_more,
                        "next_offset": next_offset,
                        "data": items,
                    }
                ]
            }
        }));
    }

    if host::now_ms().saturating_sub(started) > 13_000 {
        return Err("search request timed out upstream".to_string());
    }
    let page = (offset.max(0) / 20) + 1;
    let (items, has_more, next_offset) = fetch_web_search(q, page, type_filter)?;
    Ok(json!({
        "code": 0,
        "data": {
            "search_tabs": [
                {
                    "tab_type": 11,
                    "title": "短剧",
                    "has_more": has_more,
                    "next_offset": next_offset,
                    "data": items,
                }
            ]
        }
    }))
}

pub fn fetch_web_detail_object(series_id: &str) -> Result<Value, String> {
    if !is_numeric_id(series_id) {
        return Err("invalid series_id".to_string());
    }
    let html = host::https_get_text(&format!("{SITE}/detail?series_id={series_id}"), &[])?;
    let router = extract_router_data(&html)?;
    router
        .get("loaderData")
        .and_then(|l| l.get("detail_page"))
        .and_then(|d| d.get("seriesDetail"))
        .cloned()
        .ok_or_else(|| "missing detail_page.seriesDetail".to_string())
}

pub fn fetch_directory_ids(series_id: &str, detail_obj: Option<&Value>) -> Result<Vec<(String, String, i64)>, String> {
    if !is_numeric_id(series_id) {
        return Err("invalid series_id".to_string());
    }
    let expected_cnt = detail_obj
        .map(|d| {
            int_v(d, "episode_cnt").max(
                d.get("series_episode_info")
                    .map(|s| int_v(s, "episode_cnt"))
                    .unwrap_or(0),
            )
        })
        .unwrap_or(0);

    // Check if web vid_list already contains full clean numeric IDs
    if let Some(d) = detail_obj {
        if let Some(arr) = d.get("vid_list").and_then(|v| v.as_array()) {
            let web_ids: Vec<String> = arr
                .iter()
                .filter_map(|v| v.as_str().map(str::trim).map(str::to_string))
                .collect();
            if !web_ids.is_empty()
                && (web_ids.len() as i64) >= expected_cnt
                && web_ids.iter().all(|id| is_numeric_id(id))
            {
                return Ok(web_ids
                    .into_iter()
                    .enumerate()
                    .map(|(i, vid)| (vid, format!("第 {} 集", i + 1), 0))
                    .collect());
            }
        }
    }

    let root = signed_app_request(
        "GET",
        &[
            "api5-normal-sinfonlinea.fqnovel.com",
            "api5-normal-sinfonlineb.fqnovel.com",
        ],
        "/reading/bookapi/directory/all_items/v/",
        &[
            ("book_id", series_id.to_string()),
            ("need_version", "true".to_string()),
        ],
        None,
        "74732",
        "7.4.7.32",
    )?;
    let ok = root
        .get("code")
        .or_else(|| root.get("Code"))
        .and_then(|v| v.as_i64())
        .map(|c| c == 0)
        .unwrap_or_else(|| str_v(&root, "message").eq_ignore_ascii_case("SUCCESS"));
    if !ok {
        return Err("directory/all_items returned non-zero status".to_string());
    }
    let rows = root
        .get("data")
        .and_then(|d| d.get("item_data_list"))
        .and_then(|v| v.as_array())
        .ok_or_else(|| "missing item_data_list in directory".to_string())?;
    let mut episodes = Vec::with_capacity(rows.len());
    let mut seen = HashSet::new();
    for (i, row) in rows.iter().enumerate() {
        let vid = str_v(row, "item_id").trim();
        if !is_numeric_id(vid) || !seen.insert(vid.to_string()) {
            continue;
        }
        let raw_title = str_v(row, "title").trim();
        let title = if raw_title.is_empty() {
            format!("第 {} 集", i + 1)
        } else {
            raw_title.to_string()
        };
        let dur = int_v(row, "duration");
        episodes.push((vid.to_string(), title, dur));
    }
    if episodes.is_empty() {
        return Err("empty directory item_data_list".to_string());
    }
    Ok(episodes)
}

pub fn api_book_detail(id: &str) -> Result<Value, String> {
    let o = fetch_web_detail_object(id)?;
    let title = [str_v(&o, "series_name"), str_v(&o, "series_title")]
        .into_iter()
        .find(|s| !s.is_empty())
        .unwrap_or("");
    let cover = clean_cover(str_v(&o, "series_cover"));
    let intro = str_v(&o, "series_intro").trim();
    let tags = extract_card_tags(&o);
    let category = tags.first().cloned().unwrap_or_else(|| "短剧".to_string());
    let ep_cnt = int_v(&o, "episode_cnt");
    let finished = str_v(&o, "episode_right_text").contains('全') || int_v(&o, "series_status") == 1;
    let creation_status = if finished { 0 } else { 1 };
    let mut detail = json!({
        "book_id": id,
        "book_name": title,
        "author": str_v(&o, "author").trim(),
        "abstract": intro,
        "thumb_url": cover,
        "detail_page_thumb_url": cover,
        "category": category,
        "tags": tags.join(","),
        "creation_status": creation_status,
        "serial_count": ep_cnt,
        "read_count": str_v(&o, "episode_right_text"),
    });
    if let Some(sc) = o
        .get("score")
        .and_then(|s| s.as_f64().or_else(|| s.as_str()?.trim().parse::<f64>().ok()))
    {
        if sc > 0.0 && sc <= 10.0 {
            detail["score"] = json!(format!("{sc:.1}"));
        }
    }
    Ok(json!({ "code": 0, "data": { "data": detail } }))
}

pub fn api_book_directory(id: &str) -> Result<Value, String> {
    let detail_obj = fetch_web_detail_object(id).ok();
    let eps = fetch_directory_ids(id, detail_obj.as_ref())?;
    let list: Vec<Value> = eps
        .into_iter()
        .enumerate()
        .map(|(i, (vid, title, dur))| {
            json!({
                "item_id": vid,
                "title": title,
                "index": i + 1,
                "duration": dur,
                "disable_play": false,
            })
        })
        .collect();
    Ok(json!({ "code": 0, "data": { "episodes": list } }))
}

pub fn api_series_detail(id: &str) -> Result<Value, String> {
    let o = fetch_web_detail_object(id)?;
    let title = [str_v(&o, "series_name"), str_v(&o, "series_title")]
        .into_iter()
        .find(|s| !s.is_empty())
        .unwrap_or("");
    let cover = clean_cover(str_v(&o, "series_cover"));
    let intro = str_v(&o, "series_intro").trim();
    let ep_cnt = int_v(&o, "episode_cnt");
    let right_text = {
        let r = str_v(&o, "episode_right_text").trim();
        if !r.is_empty() {
            r.to_string()
        } else if ep_cnt > 0 {
            format!("全{ep_cnt}集")
        } else {
            String::new()
        }
    };
    let tags = extract_card_tags(&o);
    let schema: Vec<Value> = tags.iter().map(|t| json!({ "name": t })).collect();
    let celebrities = o
        .get("celebrities")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();

    Ok(json!({
        "code": 0,
        "data": {
            "video_data": {
                "series_id_str": id,
                "series_title": title,
                "series_intro": intro,
                "series_cover": cover,
                "episode_cnt": ep_cnt,
                "episode_right_text": right_text,
                "series_play_cnt": int_v(&o, "series_play_cnt"),
                "followed_cnt": int_v(&o, "followed_cnt"),
                "comment_cnt": int_v(&o, "comment_cnt"),
                "series_status": int_v(&o, "series_status"),
                "series_color_hex": str_v(&o, "series_color_hex"),
                "related_album_id": str_v(&o, "related_album_id"),
                "celebrities": celebrities,
                "category_schema": schema,
            }
        }
    }))
}

pub fn api_series_related(id: &str) -> Result<Value, String> {
    if !is_numeric_id(id) {
        return Err("invalid series_id".to_string());
    }
    let extra = vec![
        ("scene", "10".to_string()),
        ("from", "detail_page_more_related".to_string()),
        ("book_id", id.to_string()),
        ("new_search_middle_page", "false".to_string()),
        ("bookstore_tab_type", "0".to_string()),
        ("query_history_removed", "false".to_string()),
        ("user_is_login", "0".to_string()),
        ("bookstore_tab", "0".to_string()),
        ("search_middle_page_version", "0".to_string()),
        ("pad_column_detail", "0".to_string()),
        ("hot_word_exchange", "false".to_string()),
        ("device_level", "3".to_string()),
        ("limit", "0".to_string()),
        ("offset", "0".to_string()),
        ("is_horizontal_screen", "false".to_string()),
        ("reader_single_col_from_ip_strategy", "false".to_string()),
    ];
    let Ok(root) = signed_app_request(
        "GET",
        &[
            "api5-normal-sinfonlinec.fqnovel.com",
            "api5-normal-hl.fqnovel.com",
        ],
        "/reading/bookapi/plan/v:version/",
        &extra,
        None,
        "72232",
        "7.2.2.32",
    ) else {
        return Ok(json!({ "code": 0, "data": [] }));
    };
    if root.get("code").and_then(|v| v.as_i64()).unwrap_or(-1) != 0 {
        return Ok(json!({ "code": 0, "data": [] }));
    }
    let cells = root
        .get("data")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();

    let mut videos = Vec::new();
    let mut seen = HashSet::new();
    for cell in cells {
        let is_related = int_v(&cell, "show_type") == 547 || str_v(&cell, "cell_name") == "相关作品";
        if !is_related {
            continue;
        }
        if let Some(arr) = cell.get("video_data").and_then(|v| v.as_array()) {
            for row in arr {
                let sid = str_v(row, "series_id").trim();
                let title = str_v(row, "title").trim();
                let ctype = int_v(row, "content_type");
                if sid == id
                    || !is_numeric_id(sid)
                    || title.is_empty()
                    || !matches!(ctype, 1004 | 1007 | 1)
                    || !seen.insert(sid.to_string())
                {
                    continue;
                }
                videos.push(json!({
                    "series_id_str": sid,
                    "series_id": sid,
                    "title": title,
                    "cover": clean_cover(str_v(row, "cover")),
                    "episode_cnt": int_v(row, "episode_cnt"),
                    "content_type": ctype,
                    "disable_play": row.get("disable_play").and_then(|v| v.as_bool()).unwrap_or(false),
                    "tag_info": row.get("tag_info").cloned().unwrap_or(Value::Null),
                    "season_index": int_v(row, "season_index"),
                }));
            }
        }
    }
    Ok(json!({
        "code": 0,
        "data": [{ "video_data": videos }],
    }))
}

pub fn api_series_share(id: &str) -> Result<Value, String> {
    if !is_numeric_id(id) {
        return Err("invalid series_id".to_string());
    }
    let url = format!("{SITE}/detail?series_id={id}");
    Ok(json!({
        "code": 0,
        "data": {
            "share_url": url,
            "copy_text": url,
        }
    }))
}

pub fn json_v1_book(id: &str) -> Result<Value, String> {
    let detail = api_book_detail(id)?;
    let d = &detail["data"]["data"];
    Ok(json!({
        "id": id,
        "title": str_v(d, "book_name"),
        "author": str_v(d, "author"),
        "coverUrl": str_v(d, "thumb_url"),
        "intro": str_v(d, "abstract"),
        "category": str_v(d, "category"),
        "status": if int_v(d, "creation_status") == 0 { "completed" } else { "ongoing" },
        "chapterCount": int_v(d, "serial_count"),
        "tags": str_v(d, "tags").split(',').filter(|s| !s.is_empty()).collect::<Vec<_>>(),
    }))
}

pub fn json_v1_chapters(id: &str) -> Result<Value, String> {
    let dir = api_book_directory(id)?;
    let eps = dir["data"]["episodes"]
        .as_array()
        .cloned()
        .unwrap_or_default();
    let chapters: Vec<Value> = eps
        .into_iter()
        .map(|ep| {
            json!({
                "id": str_v(&ep, "item_id"),
                "title": str_v(&ep, "title"),
                "index": int_v(&ep, "index"),
            })
        })
        .collect();
    Ok(json!({ "chapters": chapters }))
}
