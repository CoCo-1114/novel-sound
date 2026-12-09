use serde_json::{json, Value};
use url::{form_urlencoded, Url};

use crate::endpoints::base::{
    dragon_read_headers, Upstream, UpstreamMode, UpstreamRequestSpec, HOST_FQNOVEL,
};
use crate::upstream::budget::{within, CATEGORY_REQUEST_TIMEOUT};

use super::{
    book, collect_books, fetch, integer, payload, rows, text, Params, Server, SourceResult,
};

const MAX_CATEGORY_TAB: u64 = u8::MAX as u64;
const MAX_CATEGORY_TILES: usize = 500;
const MAX_LANDING_FILTERS: usize = 8;
const MAX_LANDING_OPTIONS: usize = 24;
const ATTRIBUTE_FILTER_CELLS: [&str; 5] = ["口碑", "口味", "状态", "篇幅", "时间"];
const NOVEL_CATEGORY_TYPES: [&str; 4] = ["7", "8", "2", "3"];
const CATEGORY_SELECTION_FIELDS: [(&str, &str); 6] = [
    ("categoryId", "category_id"),
    ("category_type", "category_type"),
    ("genreType", "genre_type"),
    ("gender", "query_gender"),
    ("selected_items", "selected_items"),
    (
        "selected_item_from_front_page",
        "selected_item_from_front_page",
    ),
];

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
    let tab = bounded_number(params, "tab", 1, MAX_CATEGORY_TAB)?;
    let response = fetch(
        server,
        "/api/v1/category",
        &[("category_tab", &tab.to_string())],
    )
    .await?;
    Ok(category_front(payload(&response), tab))
}

fn category_front(data: &Value, tab: u64) -> Value {
    category_front_v2(data, tab).unwrap_or_else(|| category_front_legacy(data))
}

fn category_front_v2(data: &Value, tab: u64) -> Option<Value> {
    let channels = data["category_tab_config"]["tab_list"].as_array()?;
    let listed_channel = channels.iter().find(|row| {
        integer(&row["category_tab"]) == Some(tab) && !text(row, &["tab_name"]).is_empty()
    })?;
    let current = &data["category_tab_data"];
    let cells = if integer(&current["category_tab"]) == Some(tab) {
        current["cell_data"].as_array()
    } else {
        None
    }
    .or_else(|| listed_channel["cell_data"].as_array())?;
    if !cells.is_empty() && !cells.iter().any(|cell| cell["atom_data"].is_array()) {
        return None;
    }

    let tabs: Vec<_> = channels
        .iter()
        .filter_map(|row| {
            let id = integer(&row["category_tab"])?;
            let name = text(row, &["tab_name"]);
            (id <= MAX_CATEGORY_TAB && !name.is_empty())
                .then(|| json!({"name":name,"value":id.to_string()}))
        })
        .take(30)
        .collect();
    let mut dims = Vec::new();
    let mut groups = Vec::new();
    let mut tiles = Vec::new();
    for (index, cell) in cells.iter().enumerate() {
        let name = text(cell, &["cell_name", "title", "name"]);
        if ATTRIBUTE_FILTER_CELLS.contains(&name.as_str()) {
            continue;
        }
        let dim = if name.is_empty() {
            String::new()
        } else {
            (index + 1).to_string()
        };
        let previous_len = tiles.len();
        tiles.extend(
            rows(&cell["atom_data"])
                .iter()
                .filter_map(|atom| {
                    let category = &atom["category_data"];
                    let name = text(category, &["name"]);
                    (!name.is_empty()).then(|| {
                        let mut tile = json!({
                            "name": name,
                            "id": text(category, &["category_id"]),
                            "dim": dim,
                            "hot": integer(&category["tag"]) == Some(1),
                        });
                        if let Some(selection) = category_selection(category) {
                            tile["selection"] = json!(selection);
                        }
                        tile
                    })
                })
                .take(MAX_CATEGORY_TILES - previous_len),
        );
        if tiles.len() > previous_len && !dim.is_empty() {
            dims.push(json!({"name":name,"value":dim}));
            groups.push(json!({"name":name,"tiles":&tiles[previous_len..]}));
        }
        if tiles.len() == MAX_CATEGORY_TILES {
            break;
        }
    }
    let mut front = json!({"tabs":tabs,"dims":dims,"tiles":tiles});
    if tiles.iter().all(|tile| tile["dim"] != "") {
        front["groups"] = json!(groups);
    }
    Some(front)
}

fn category_selection(category: &Value) -> Option<String> {
    let url = Url::parse(category["category_landpage_url"].as_str()?).ok()?;
    if url.scheme() != "dragon1967" || !url.host_str()?.eq_ignore_ascii_case("categorySearch") {
        return None;
    }
    let mut encoded = form_urlencoded::Serializer::new(String::new());
    let mut has_selection = false;
    let mut is_novel_category = false;
    for (key, value) in url.query_pairs() {
        if let Some((_, target)) = CATEGORY_SELECTION_FIELDS
            .iter()
            .find(|(source, _)| *source == key)
        {
            has_selection |= *target == "selected_items" && !value.is_empty();
            is_novel_category |=
                *target == "category_type" && NOVEL_CATEGORY_TYPES.contains(&value.as_ref());
            encoded.append_pair(target, &value);
        }
    }
    (has_selection && is_novel_category)
        .then(|| encoded.finish())
        .filter(|value| value.len() <= 1024)
}

pub(super) async fn category_results(server: &Server, params: &Params) -> SourceResult {
    let invalid = || super::super::failure(400, "无效的分类筛选条件");
    let selection = params.get_str("selection");
    if selection.len() > 1024 {
        return Err(invalid());
    }
    let selection = Params::parse(&selection);
    let selected = selection.get_str("selected_items");
    if selected.is_empty()
        || selected.len() > 256
        || !NOVEL_CATEGORY_TYPES.contains(&selection.get_str("category_type").as_str())
    {
        return Err(invalid());
    }
    let filters = parse_category_filters(params.get("filters")).map_err(|()| invalid())?;
    let offset = bounded_number(params, "cursor", 0, super::MAX_OFFSET)?;
    let mut query = crate::endpoints::home::reading724_params();
    for (_, key) in CATEGORY_SELECTION_FIELDS {
        if let Some(value) = selection.get(key).filter(|value| !value.is_empty()) {
            if key == "category_id" && value == "0" {
                continue;
            }
            query.set(key, value);
        }
    }
    if let Some(order) = filters.order {
        query.set("selected_order", order);
    }
    if !filters.items.is_empty() {
        let mut combined: Vec<String> = selected
            .split(',')
            .map(str::trim)
            .filter(|part| !part.is_empty())
            .map(str::to_owned)
            .collect();
        for item in filters.items {
            if !combined.contains(&item) {
                combined.push(item);
            }
        }
        query.set("selected_items", combined.join(","));
    }
    query.set("offset", offset.to_string());
    query.set("limit", "20");
    query.set("source", "front_category");
    query.set("category_new_page_715", "1");
    query.set("is_merged_landing_page", "true");
    let spec = UpstreamRequestSpec {
        mode: UpstreamMode::DeviceSigned,
        host: HOST_FQNOVEL.to_owned(),
        path: "/reading/bookapi/new_category/landing/v/".to_owned(),
        params: query.to_pairs(),
        headers: dragon_read_headers(),
        ..Default::default()
    };
    let failed = || super::super::failure(502, "书源未返回分类结果");
    let upstream = Upstream::new(server.ctx.up.clone());
    let response = within(CATEGORY_REQUEST_TIMEOUT, upstream.json(&spec))
        .await
        .map_err(|()| super::super::failure(504, "书源请求超时"))?
        .map_err(|_| failed())?;
    if integer(&response["code"]).is_some_and(|code| code != 0) {
        return Err(failed());
    }
    let data = payload(&response);
    let results = data["book_info"].as_array().ok_or_else(failed)?;
    let items = results.iter().filter_map(book).collect::<Vec<_>>();
    let next = integer(&data["offset"])
        .filter(|next| data["has_more"] == true && *next > offset && *next <= super::MAX_OFFSET)
        .map(|next| next.to_string());
    let category_type = selection.get_str("category_type");
    let landing_filters = landing_filters(data, matches!(category_type.as_str(), "7" | "8"));
    let mut body = json!({"items":items,"nextCursor":next});
    if !landing_filters.is_empty() {
        body["filters"] = json!(landing_filters);
    }
    Ok(body)
}

#[derive(Default)]
struct ParsedCategoryFilters {
    order: Option<String>,
    items: Vec<String>,
}

fn parse_category_filters(raw: Option<&str>) -> Result<ParsedCategoryFilters, ()> {
    let Some(raw) = raw else {
        return Ok(ParsedCategoryFilters::default());
    };
    if raw.len() > 2048 {
        return Err(());
    }
    let Value::Object(map) = serde_json::from_str::<Value>(raw).map_err(|_| ())? else {
        return Err(());
    };
    let mut parsed = ParsedCategoryFilters::default();
    for (key, value) in map.into_iter().take(MAX_LANDING_FILTERS) {
        let Some(option_id) = value.as_str() else {
            return Err(());
        };
        if key == "order" {
            let decoded = decode_filter_token("o", option_id).ok_or(())?;
            parsed.order = Some(decoded);
        } else {
            let decoded = decode_filter_token("i", option_id).ok_or(())?;
            if !parsed.items.contains(&decoded) {
                parsed.items.push(decoded);
            }
        }
    }
    Ok(parsed)
}

#[derive(Default, Clone)]
pub(super) struct ParsedHomeFilters {
    pub(super) selected_items: Vec<String>,
    pub(super) sub_selected_items: Vec<String>,
    pub(super) panel_selected_items: Vec<String>,
    pub(super) background_selected_items: Vec<String>,
}

impl ParsedHomeFilters {
    pub(super) fn is_empty(&self) -> bool {
        self.selected_items.is_empty()
            && self.sub_selected_items.is_empty()
            && self.panel_selected_items.is_empty()
            && self.background_selected_items.is_empty()
    }
}

pub(super) fn parse_home_filters(raw: Option<&str>) -> Result<ParsedHomeFilters, ()> {
    let Some(raw) = raw else {
        return Ok(ParsedHomeFilters::default());
    };
    if raw.len() > 2048 {
        return Err(());
    }
    let Value::Object(map) = serde_json::from_str::<Value>(raw).map_err(|_| ())? else {
        return Err(());
    };
    let mut parsed = ParsedHomeFilters::default();
    let push_unique = |list: &mut Vec<String>, val: String| {
        if !list.contains(&val) {
            list.push(val);
        }
    };
    for (_, value) in map.into_iter().take(MAX_LANDING_FILTERS) {
        let Some(option_id) = value.as_str() else {
            return Err(());
        };
        if let Some(tok) = decode_filter_token("s", option_id) {
            push_unique(&mut parsed.selected_items, tok);
        } else if let Some(tok) = decode_filter_token("u", option_id) {
            push_unique(&mut parsed.sub_selected_items, tok);
        } else if let Some(tok) = decode_filter_token("p", option_id) {
            push_unique(&mut parsed.panel_selected_items, tok);
        } else if let Some(tok) = decode_filter_token("b", option_id) {
            push_unique(&mut parsed.background_selected_items, tok);
        } else {
            return Err(());
        }
    }
    Ok(parsed)
}

pub(super) fn novel_home_filters(root: &Value) -> Vec<Value> {
    fn find_selectors<'a>(
        node: &'a Value,
        depth: usize,
        keys: &[&str],
        out: &mut Vec<&'a Value>,
    ) {
        if depth == 0 {
            return;
        }
        if let Some(arr) = node.as_array() {
            for entry in arr {
                find_selectors(entry, depth - 1, keys, out);
            }
            return;
        }
        let Some(obj) = node.as_object() else {
            return;
        };
        for key in keys {
            if let Some(sel) = obj.get(*key).filter(|v| v.is_object()) {
                out.push(sel);
            }
        }
        for key in ["cell_data", "cell_view", "data"] {
            if let Some(child) = obj.get(key) {
                find_selectors(child, depth - 1, keys, out);
            }
        }
    }

    fn collect_selector(
        sel: &Value,
        default_prefix: &str,
        fallback_title: &str,
        out: &mut Vec<Value>,
        seen_titles: &mut std::collections::HashSet<String>,
        depth: usize,
    ) {
        if depth == 0 || out.len() >= MAX_LANDING_FILTERS {
            return;
        }
        let mut push_row = |row: &Value, prefix: &str, title_hint: &str| {
            if out.len() >= MAX_LANDING_FILTERS || !row.is_object() {
                return;
            }
            let raw_name = text(row, &["row_name"]);
            let title = if raw_name.is_empty() {
                title_hint
            } else {
                &raw_name
            };
            if let Some(filter) =
                selector_row_to_filter(&format!("h_{}", out.len()), title, prefix, row)
            {
                let key = filter["title"].as_str().unwrap_or_default().to_owned();
                if seen_titles.insert(key) {
                    out.push(filter);
                }
            }
            for item in rows(&row["items"]) {
                let item_hint = text(item, &["outer_text", "show_name"]);
                let nested_title = if !item_hint.is_empty() {
                    item_hint.as_str()
                } else {
                    title
                };
                if item["panel_selector"].is_object() {
                    collect_selector(
                        &item["panel_selector"],
                        "p",
                        nested_title,
                        out,
                        seen_titles,
                        depth - 1,
                    );
                }
                if item["sub_cell_selector"].is_object() {
                    collect_selector(
                        &item["sub_cell_selector"],
                        "u",
                        nested_title,
                        out,
                        seen_titles,
                        depth - 1,
                    );
                }
                if item["background_selector"].is_object() {
                    collect_selector(
                        &item["background_selector"],
                        "b",
                        nested_title,
                        out,
                        seen_titles,
                        depth - 1,
                    );
                }
            }
        };

        for key in ["outer_row", "outer_drop_down_option"] {
            if sel[key].is_object() {
                push_row(&sel[key], default_prefix, fallback_title);
            }
        }
        for row in rows(&sel["inner_rows"]) {
            push_row(row, default_prefix, fallback_title);
        }
    }

    let mut selectors = Vec::new();
    find_selectors(root, 6, &["selector_v2"], &mut selectors);
    for selector in selectors.drain(..) {
        let filters = novel_home_v2_filters(selector);
        if !filters.is_empty() {
            return filters;
        }
    }
    find_selectors(root, 6, &["cell_selector", "cell_selector_v2"], &mut selectors);
    let mut out = Vec::new();
    let mut seen_titles = std::collections::HashSet::new();
    for sel in selectors {
        collect_selector(sel, "s", "筛选", &mut out, &mut seen_titles, 4);
        if out.len() >= MAX_LANDING_FILTERS {
            break;
        }
    }
    out
}

fn novel_home_v2_filters(selector: &Value) -> Vec<Value> {
    let mut filters = Vec::new();
    let mut groups = std::collections::HashSet::new();
    let mut included_options = std::collections::HashSet::new();
    let outer = rows(&selector["outter_info"]["dimensions"])
        .iter()
        .map(|dimension| ("v2_outer", dimension));
    let inner = rows(&selector["inner_info_list"])
        .iter()
        .flat_map(|info| rows(&info["dimensions"]))
        .map(|dimension| ("v2", dimension));
    for (prefix, dimension) in inner.chain(outer) {
        let title = text(dimension, &["show_name"]);
        if title.is_empty() {
            continue;
        }
        let dimension_type = text(dimension, &["type"]);
        let id = encode_filter_token(prefix, &dimension_type)
            .filter(|id| id.len() <= 32)
            .unwrap_or_else(|| format!("{prefix}_{}", filters.len()));
        // The cell-change endpoint accepts these item IDs in selected_items.
        let Some(mut filter) = selector_row_to_filter(&id, &title, "s", dimension) else {
            continue;
        };
        if groups.contains(&id) {
            continue;
        }
        let Some(options) = filter["options"].as_array_mut() else {
            continue;
        };
        // The shortcuts repeat options from the named dimensions.
        options.retain(|option| {
            option["id"]
                .as_str()
                .is_some_and(|id| included_options.insert(id.to_owned()))
        });
        if !options.is_empty() {
            groups.insert(id);
            filters.push(filter);
        }
        if filters.len() >= MAX_LANDING_FILTERS {
            break;
        }
    }
    filters
}

fn landing_filters(data: &Value, gender_novel_only: bool) -> Vec<Value> {
    if gender_novel_only {
        return gender_landing_filters(data);
    }
    landing_filters_generic(data)
}

fn gender_landing_filters(data: &Value) -> Vec<Value> {
    const WORD_OPTIONS: [(&str, &str); 4] = [
        ("word_num_under50", "50万字以下"),
        ("word_num_50_100", "50-100万字"),
        ("word_num_gte100", "100万字以上"),
        ("word_num_gte300", "300万字以上"),
    ];
    const STATUS_OPTIONS: [(&str, &str); 3] = [
        ("creation_status_end", "完结"),
        ("creation_status_loading", "连载中"),
        ("creation_status_3day_update", "3日内更新"),
    ];
    const ORDER_OPTIONS: [(&str, &[&str], &str); 3] = [
        ("new_sort_hot", &["最热", "综合"], "综合"),
        ("new_sort_newest", &["最新", "新书"], "新书"),
        ("new_sort_score", &["评分", "高分"], "高分"),
    ];

    let selector_rows = rows(&data["selector"]["rows"]);
    let find_mapped = |row_name: &str, specs: &[(&str, &str)]| -> Vec<Value> {
        let mut by_slot: Vec<Option<String>> = vec![None; specs.len()];
        for row in selector_rows {
            if text(row, &["row_name"]) != row_name {
                continue;
            }
            for item in rows(&row["items"]) {
                let label = text(item, &["show_name"]);
                let token = text(item, &["selector_item_id", "value"]);
                if token.is_empty() {
                    continue;
                }
                if let Some((slot, _)) = specs
                    .iter()
                    .enumerate()
                    .find(|(_, (id, name))| token == *id || label == *name)
                {
                    if by_slot[slot].is_none() {
                        by_slot[slot] = encode_filter_token("i", &token);
                    }
                }
            }
        }
        specs
            .iter()
            .zip(by_slot)
            .filter_map(|((_, display), option_id)| {
                option_id.map(|id| json!({"id": id, "title": display}))
            })
            .collect()
    };

    let mut out = Vec::new();
    let word_options = find_mapped("篇幅", &WORD_OPTIONS);
    if !word_options.is_empty() {
        out.push(json!({"id": "words", "title": "字数不限", "options": word_options}));
    }
    let status_options = find_mapped("状态", &STATUS_OPTIONS);
    if !status_options.is_empty() {
        out.push(json!({"id": "status", "title": "状态不限", "options": status_options}));
    }
    if let Some(order_row) = rows(&data["order"]["rows"]).first() {
        let mut order_slots: Vec<Option<String>> = vec![None; ORDER_OPTIONS.len()];
        for item in rows(&order_row["items"]) {
            let label = text(item, &["show_name"]);
            let token = text(item, &["selector_item_id", "value"]);
            if token.is_empty() {
                continue;
            }
            if let Some((slot, _)) = ORDER_OPTIONS.iter().enumerate().find(|(_, (id, names, _))| {
                token == *id || names.contains(&label.as_str())
            }) {
                if order_slots[slot].is_none() {
                    order_slots[slot] = encode_filter_token("o", &token);
                }
            }
        }
        let mapped_orders: Vec<Value> = ORDER_OPTIONS
            .iter()
            .zip(order_slots)
            .filter_map(|((_, _, display), option_id)| {
                option_id.map(|id| json!({"id": id, "title": display}))
            })
            .collect();
        if !mapped_orders.is_empty() {
            out.push(json!({"id": "order", "title": "排序", "options": mapped_orders}));
        } else if let Some(filter) = selector_row_to_filter("order", "排序", "o", order_row) {
            out.push(filter);
        }
    }
    if out.is_empty() {
        return landing_filters_generic(data);
    }
    out
}

fn landing_filters_generic(data: &Value) -> Vec<Value> {
    let mut out = Vec::new();
    if let Some(order_row) = rows(&data["order"]["rows"]).first() {
        if let Some(filter) = selector_row_to_filter("order", "排序", "o", order_row) {
            out.push(filter);
        }
    }
    for (idx, row) in rows(&data["selector"]["rows"]).iter().enumerate() {
        if out.len() >= MAX_LANDING_FILTERS {
            break;
        }
        let row_type = text(row, &["type"]);
        if matches!(
            row_type.as_str(),
            "dialog_match_condition" | "top_category"
        ) {
            continue;
        }
        if let Some(filter) = selector_row_to_filter(&format!("s_{idx}"), "筛选", "i", row) {
            out.push(filter);
        }
    }
    out
}

fn selector_row_to_filter(
    id: &str,
    default_title: &str,
    prefix: &str,
    row: &Value,
) -> Option<Value> {
    let raw_title = text(row, &["row_name"]);
    let title = truncate_chars(
        if raw_title.is_empty() {
            default_title
        } else {
            &raw_title
        },
        32,
    );
    let mut options = Vec::new();
    let mut seen_ids = std::collections::HashSet::new();
    for item in rows(&row["items"]) {
        if options.len() >= MAX_LANDING_OPTIONS {
            break;
        }
        let label = text(item, &["show_name"]);
        if label.is_empty() {
            continue;
        }
        let token = text(item, &["selector_item_id", "value"]);
        if token.is_empty() {
            continue;
        }
        if (label == "全部" || label == "不限") && item["is_default_selected"] == true {
            continue;
        }
        let Some(option_id) = encode_filter_token(prefix, &token) else {
            continue;
        };
        if !seen_ids.insert(option_id.clone()) {
            continue;
        }
        options.push(json!({
            "id": option_id,
            "title": truncate_chars(&label, 32),
        }));
    }
    if options.is_empty() {
        return None;
    }
    Some(json!({
        "id": id,
        "title": title,
        "options": options,
    }))
}

fn encode_filter_token(prefix: &str, token: &str) -> Option<String> {
    if token.is_empty() {
        return None;
    }
    if token.len() <= 30
        && token
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        return Some(format!("{prefix}_{token}"));
    }
    if token.len() <= 14 {
        let mut encoded = format!("{prefix}h_");
        for byte in token.as_bytes() {
            use std::fmt::Write as _;
            let _ = write!(&mut encoded, "{byte:02x}");
        }
        return Some(encoded);
    }
    None
}

fn decode_filter_token(prefix: &str, encoded: &str) -> Option<String> {
    if let Some(raw) = encoded.strip_prefix(&format!("{prefix}_")) {
        if !raw.is_empty()
            && raw.len() <= 30
            && raw
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
        {
            return Some(raw.to_owned());
        }
        return None;
    }
    let hex_part = encoded.strip_prefix(&format!("{prefix}h_"))?;
    if hex_part.is_empty() || hex_part.len() % 2 != 0 || hex_part.len() > 28 {
        return None;
    }
    let mut bytes = Vec::with_capacity(hex_part.len() / 2);
    for chunk in hex_part.as_bytes().chunks_exact(2) {
        let s = std::str::from_utf8(chunk).ok()?;
        let byte = u8::from_str_radix(s, 16).ok()?;
        bytes.push(byte);
    }
    String::from_utf8(bytes).ok()
}

fn truncate_chars(text: &str, max_chars: usize) -> String {
    text.chars().take(max_chars).collect()
}

fn category_front_legacy(data: &Value) -> Value {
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
        .take(MAX_CATEGORY_TILES)
        .collect();
    json!({
        "tabs": tabs,
        "dims": choices(&data["rule"]["dim"]),
        "tiles": tiles,
    })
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
    rank_catalog_from_card(card)
}

fn rank_catalog_from_card(card: &Value) -> SourceResult {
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

pub(super) fn home_rank_preview(section: &Value) -> Option<(&Value, Value)> {
    use crate::endpoints::home::{HOMEPAGE_RANK_ALGO, HOMEPAGE_RANK_CATEGORY_ID};

    let card = find_rank_card(section, 12)?;
    let mut preview = rank_catalog_from_card(card).ok()?;
    if !rows(&preview["tabs"])
        .iter()
        .any(|tab| integer(&tab["algo"]) == Some(HOMEPAGE_RANK_ALGO))
    {
        return None;
    }
    let entries = rank_entries(collect_books(card, 12), 0);
    if entries.is_empty() {
        return None;
    }
    preview["algo"] = json!(HOMEPAGE_RANK_ALGO);
    preview["categoryId"] = json!(HOMEPAGE_RANK_CATEGORY_ID);
    preview["entries"] = json!(entries);
    Some((card, preview))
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
    let entries = rank_entries(collect_books(&data["cell_view"]["cell_data"], 8), offset);
    Ok(json!({"hasMore":!entries.is_empty() && data["has_more"] == true,"entries":entries}))
}

fn rank_entries(books: Vec<Value>, offset: u64) -> Vec<Value> {
    books.into_iter()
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
        .collect()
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn category_front_v2_strips_attribute_filter_cells() {
        let data = json!({
            "category_tab_config": {
                "tab_list": [{"category_tab": 1, "tab_name": "男生"}]
            },
            "category_tab_data": {
                "category_tab": 1,
                "cell_data": [
                    {
                        "cell_name": "主题",
                        "atom_data": [{
                            "category_data": {
                                "name": "玄幻",
                                "category_id": "1",
                                "category_landpage_url": "dragon1967://categorySearch?categoryId=1&category_type=7&selected_items=101"
                            }
                        }]
                    },
                    {
                        "cell_name": "口碑",
                        "atom_data": [{"category_data": {"name": "9分以上", "category_id": "2"}}]
                    },
                    {
                        "cell_name": "口味",
                        "atom_data": [{"category_data": {"name": "爽文", "category_id": "3"}}]
                    },
                    {
                        "cell_name": "状态",
                        "atom_data": [{"category_data": {"name": "已完结", "category_id": "4"}}]
                    },
                    {
                        "cell_name": "篇幅",
                        "atom_data": [{"category_data": {"name": "长篇", "category_id": "5"}}]
                    },
                    {
                        "cell_name": "时间",
                        "atom_data": [{"category_data": {"name": "三个月内", "category_id": "6"}}]
                    }
                ]
            }
        });

        let front = category_front_v2(&data, 1).expect("v2 front");
        let groups = front["groups"].as_array().expect("groups");
        assert_eq!(groups.len(), 1);
        assert_eq!(groups[0]["name"], "主题");
        assert_eq!(front["tiles"].as_array().unwrap().len(), 1);
    }

    #[test]
    fn landing_filters_extracts_order_and_selector_and_roundtrips_tokens() {
        let data = json!({
            "order": {
                "rows": [{
                    "row_name": "排序",
                    "items": [
                        {"show_name": "最热", "selector_item_id": "hot_1"},
                        {"show_name": "高分", "value": "score_2"}
                    ]
                }]
            },
            "selector": {
                "rows": [
                    {
                        "type": "dialog_match_condition",
                        "row_name": "匹配",
                        "items": [{"show_name": "全部", "selector_item_id": "x"}]
                    },
                    {
                        "type": "status",
                        "row_name": "状态",
                        "items": [
                            {"show_name": "全部", "selector_item_id": "0", "is_default_selected": true},
                            {"show_name": "已完结", "selector_item_id": "202"}
                        ]
                    },
                    {
                        "type": "score",
                        "row_name": "口碑",
                        "items": [{"show_name": "9分以上", "selector_item_id": "303"}]
                    }
                ]
            }
        });

        let filters = landing_filters(&data, false);
        assert_eq!(filters.len(), 3);
        assert_eq!(filters[0]["id"], "order");
        assert_eq!(filters[0]["options"][0]["id"], "o_hot_1");
        assert_eq!(filters[0]["options"][1]["id"], "o_score_2");
        assert_eq!(filters[1]["title"], "状态");
        assert_eq!(filters[1]["options"].as_array().unwrap().len(), 1);
        assert_eq!(filters[1]["options"][0]["id"], "i_202");
        assert_eq!(filters[2]["title"], "口碑");
        assert_eq!(filters[2]["options"][0]["id"], "i_303");

        let parsed = parse_category_filters(Some(
            r#"{"order":"o_hot_1","s_1":"i_202","s_2":"i_303"}"#,
        ))
        .expect("valid filters");
        assert_eq!(parsed.order.as_deref(), Some("hot_1"));
        assert_eq!(parsed.items, vec!["202".to_owned(), "303".to_owned()]);
    }

    #[test]
    fn gender_landing_filters_keeps_only_words_status_and_mapped_order() {
        let data = json!({
            "order": {
                "rows": [{
                    "row_name": "排序方式",
                    "items": [
                        {"show_name": "最热", "selector_item_id": "new_sort_hot", "is_default_selected": true},
                        {"show_name": "最新", "selector_item_id": "new_sort_newest"},
                        {"show_name": "评分", "selector_item_id": "new_sort_score"}
                    ]
                }]
            },
            "selector": {
                "rows": [
                    {
                        "row_name": "热门",
                        "type": "mock",
                        "items": [{"show_name": "穿越", "selector_item_id": "326956014"}]
                    },
                    {
                        "row_name": "状态",
                        "type": "mock",
                        "items": [
                            {"show_name": "完结", "selector_item_id": "creation_status_end"},
                            {"show_name": "连载中", "selector_item_id": "creation_status_loading"},
                            {"show_name": "3日内更新", "selector_item_id": "creation_status_3day_update"}
                        ]
                    },
                    {
                        "row_name": "篇幅",
                        "type": "mock",
                        "items": [
                            {"show_name": "100万字以上", "selector_item_id": "word_num_gte100"},
                            {"show_name": "50-100万字", "selector_item_id": "word_num_50_100"},
                            {"show_name": "50万字以下", "selector_item_id": "word_num_under50"}
                        ]
                    },
                    {
                        "row_name": "篇幅",
                        "type": "dialog_top",
                        "items": [
                            {"show_name": "300万字以上", "selector_item_id": "word_num_gte300"},
                            {"show_name": "20万字以下", "selector_item_id": "word_num_lte20"}
                        ]
                    },
                    {
                        "row_name": "口碑",
                        "type": "dialog_bottom",
                        "items": [{"show_name": "巅峰榜", "selector_item_id": "439179010"}]
                    }
                ]
            }
        });

        let filters = landing_filters(&data, true);
        assert_eq!(filters.len(), 3);
        assert_eq!(filters[0]["title"], "字数不限");
        let words: Vec<_> = filters[0]["options"]
            .as_array()
            .unwrap()
            .iter()
            .map(|o| o["title"].as_str().unwrap())
            .collect();
        assert_eq!(words, vec!["50万字以下", "50-100万字", "100万字以上", "300万字以上"]);

        assert_eq!(filters[1]["title"], "状态不限");
        let statuses: Vec<_> = filters[1]["options"]
            .as_array()
            .unwrap()
            .iter()
            .map(|o| o["title"].as_str().unwrap())
            .collect();
        assert_eq!(statuses, vec!["完结", "连载中", "3日内更新"]);

        assert_eq!(filters[2]["title"], "排序");
        let orders: Vec<_> = filters[2]["options"]
            .as_array()
            .unwrap()
            .iter()
            .map(|o| (o["id"].as_str().unwrap(), o["title"].as_str().unwrap()))
            .collect();
        assert_eq!(
            orders,
            vec![
                ("o_new_sort_hot", "综合"),
                ("o_new_sort_newest", "新书"),
                ("o_new_sort_score", "高分"),
            ]
        );
    }

    #[test]
    fn novel_home_filters_extracts_cell_selector_and_roundtrips() {
        let section = json!({
            "cell_data": [{
                "show_type": 385,
                "cell_id_str": "123456",
                "cell_selector": {
                    "outer_row": {
                        "row_name": "性别偏好",
                        "items": [
                            {"show_name": "男生", "selector_item_id": "g_male"},
                            {"show_name": "女生", "selector_item_id": "g_female"}
                        ]
                    },
                    "inner_rows": [
                        {
                            "row_name": "更新状态",
                            "items": [
                                {"show_name": "完结", "selector_item_id": "st_end"},
                                {"show_name": "连载中", "selector_item_id": "st_ser"}
                            ]
                        },
                        {
                            "row_name": "综合",
                            "items": [{
                                "show_name": "编辑推荐",
                                "selector_item_id": "ed_1",
                                "panel_selector": {
                                    "inner_rows": [{
                                        "row_name": "口碑精选",
                                        "items": [{"show_name": "细糠", "selector_item_id": "xk_2"}]
                                    }]
                                }
                            }]
                        }
                    ]
                }
            }]
        });

        let filters = novel_home_filters(&section);
        assert_eq!(filters.len(), 4);
        assert_eq!(filters[0]["title"], "性别偏好");
        assert_eq!(filters[0]["options"][0]["id"], "s_g_male");
        assert_eq!(filters[3]["title"], "口碑精选");
        assert_eq!(filters[3]["options"][0]["id"], "p_xk_2");

        let parsed = parse_home_filters(Some(r#"{"h_0":"s_g_male","h_3":"p_xk_2"}"#))
            .expect("valid home filters");
        assert_eq!(parsed.selected_items, vec!["g_male".to_owned()]);
        assert_eq!(parsed.panel_selected_items, vec!["xk_2".to_owned()]);
    }

    #[test]
    fn novel_home_v2_filters_use_named_dimensions_and_keep_unique_shortcuts() {
        let finished = json!({"show_name": "完结", "selector_item_id": "finished"});
        let section = json!({
            "cell_data": [{
                "cell_data": [{
                    "selector_v2": {
                        "outter_info": {"dimensions": [{
                            "type": "Category",
                            "show_name": "外露选项",
                            "items": [finished, {
                                "show_name": "一年内上架",
                                "selector_item_id": "online_in_past_one_year",
                            }],
                        }]},
                        "inner_info_list": [{"dimensions": [{
                            "type": "GengXinZhuangTai",
                            "show_name": "更新状态",
                            "items": [finished, {
                                "show_name": "连载中",
                                "selector_item_id": "updating",
                            }],
                        }]}],
                    }
                }]
            }]
        });

        let filters = novel_home_filters(&section);
        assert_eq!(filters.len(), 2);
        assert_eq!(filters[0]["title"], "更新状态");
        assert_eq!(filters[0]["id"], "v2_GengXinZhuangTai");
        assert_eq!(filters[0]["options"][0]["id"], "s_finished");
        assert_eq!(filters[0]["options"].as_array().unwrap().len(), 2);
        assert_eq!(filters[1]["options"].as_array().unwrap().len(), 1);
        assert_eq!(filters[1]["options"][0]["id"], "s_online_in_past_one_year");

        let parsed = parse_home_filters(Some(r#"{"v2_GengXinZhuangTai":"s_finished"}"#))
            .expect("valid v2 home filter");
        assert_eq!(parsed.selected_items, ["finished"]);
    }
}
