use std::fmt::Write as _;

use serde_json::{json, Value};

use crate::{https_raw, SourceResult};

const COPY_BASE: &str = "https://api.manga2026.xyz";
const COPY_HEADERS: &[(&str, &str)] = &[
    ("User-Agent", "COPY/3.0.9"),
    ("Accept", "application/json"),
    ("source", "copyApp"),
    ("platform", "3"),
    ("version", "3.0.9"),
    ("webp", "1"),
];

const CHAPTER_PAGE_LIMIT: usize = 200;
const MAX_CHAPTER_PAGES_PER_GROUP: usize = 25;
const MAX_TOTAL_CHAPTERS: usize = 10_000;
const LIST_PAGE_LIMIT: usize = 20;
const RECOMMEND_CHANNEL: &str = "manga-recommend";
const RANK_ID: &str = "copy_rank";

const RANKS: &[(u8, &str, &str)] = &[
    (1, "日榜", "day"),
    (2, "周榜", "week"),
    (3, "月榜", "month"),
    (4, "总榜", "total"),
];

const THEME_GROUPS: &[(&str, &[(&str, &str)])] = &[
    (
        "全部 / 热门",
        &[
            ("all", "全部"),
            ("aiqing", "爱情"),
            ("huanlexiang", "欢乐向"),
            ("maoxian", "冒险"),
            ("qihuan", "奇幻"),
            ("baihe", "百合"),
            ("xiaoyuan", "校园"),
            ("kehuan", "科幻"),
            ("dongfang", "东方"),
            ("danmei", "耽美"),
            ("shenghuo", "生活"),
            ("gedou", "格斗"),
            ("qingxiaoshuo", "轻小说"),
            ("xuanyi", "悬疑"),
            ("mengxi", "萌系"),
            ("shengui", "神鬼"),
            ("zhichang", "职场"),
            ("zhiyu", "治愈"),
            ("gaoxiao", "搞笑"),
            ("rexue", "热血"),
            ("hougong", "后宫"),
            ("yishijie", "异世界"),
            ("dushi", "都市"),
            ("chuanyue", "穿越"),
            ("chongsheng", "重生"),
        ],
    ),
    (
        "常见题材",
        &[
            ("sige", "四格"),
            ("changtiao", "长条"),
            ("jingji", "竞技"),
            ("mohuan", "魔幻"),
            ("zhentan", "侦探"),
            ("jingsong", "惊悚"),
            ("kongbu", "恐怖"),
            ("zhanzheng", "战争"),
            ("lishi", "历史"),
            ("jizhan", "机战"),
            ("shengcun", "生存"),
            ("wuxia", "武侠"),
            ("zhuansheng", "转生"),
            ("xianxia", "仙侠"),
            ("xuanhuan", "玄幻"),
            ("yineng", "異能"),
            ("youxi", "遊戲"),
            ("yinyuewudao", "音乐舞蹈"),
            ("meishi", "美食"),
            ("lizhi", "励志"),
        ],
    ),
    (
        "特色 / 风格",
        &[
            ("jianniang", "舰娘"),
            ("weiniang", "伪娘"),
            ("xingzhuanhuan", "性转换"),
            ("COLOR", "彩色"),
            ("teenslove", "TL"),
            ("aa", "AA"),
            ("zhaixi", "宅系"),
            ("jiecao", "节操"),
            ("fate", "FATE"),
            ("loveLive", "LoveLive"),
            ("zhenren", "真人"),
            ("Uncensored", "无修正"),
            ("zazhifuzengxiezhenji", "杂志附赠写真集"),
            ("qita", "其他"),
        ],
    ),
    (
        "同人 / 展会",
        &[
            ("comiket105", "C105"),
            ("comiket104", "C104"),
            ("comiket103", "C103"),
            ("comiket102", "C102"),
            ("comiket101", "C101"),
            ("comiket100", "C100"),
            ("comiket99", "C99"),
            ("C98", "C98"),
            ("comiket97", "C97"),
            ("comiket96", "C96"),
            ("comiket95", "C95"),
        ],
    ),
];

pub(crate) fn metadata() -> Value {
    json!({
        "sourceId": "copymanga",
        "apiVersion": 1,
        "capabilities": {
            "home": 1,
            "rankings": 1,
            "categories": 1,
            "mediaCatalog": 1,
        },
        "channels": [
            {"id": RECOMMEND_CHANNEL, "title": "漫画推荐", "kind": "manga"}
        ],
    })
}

fn text(value: &Value) -> &str {
    value.as_str().unwrap_or_default().trim()
}

fn number(value: &Value) -> Option<u64> {
    value
        .as_u64()
        .or_else(|| value.as_str()?.trim().parse().ok())
}

fn valid_id(value: &str) -> bool {
    (1..=128).contains(&value.len())
        && value
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'-'))
}

fn is_id_byte(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'-')
}

fn is_valid_theme_id(id: &str) -> bool {
    THEME_GROUPS
        .iter()
        .any(|(_, items)| items.iter().any(|&(code, _)| code == id))
}

fn encode_comic_id(path_word: &str) -> Option<String> {
    if path_word.is_empty() {
        return None;
    }
    if path_word.len() <= 125 && path_word.bytes().all(is_id_byte) {
        return Some(format!("cm_{path_word}"));
    }
    if path_word.len() <= 62 {
        let mut out = String::with_capacity(4 + path_word.len() * 2);
        out.push_str("cmx_");
        for byte in path_word.as_bytes() {
            let _ = write!(out, "{byte:02x}");
        }
        return Some(out);
    }
    None
}

fn decode_comic_id(id: &str) -> SourceResult<String> {
    if let Some(pw) = id.strip_prefix("cm_") {
        if !pw.is_empty() && pw.len() <= 125 && valid_id(pw) {
            return Ok(pw.to_owned());
        }
        return Err((400, "漫画标识无效"));
    }
    if let Some(hex) = id.strip_prefix("cmx_") {
        if hex.is_empty() || hex.len() % 2 != 0 || hex.len() > 124 {
            return Err((400, "漫画标识无效"));
        }
        let mut bytes = Vec::with_capacity(hex.len() / 2);
        let raw = hex.as_bytes();
        for chunk in raw.chunks_exact(2) {
            let pair = std::str::from_utf8(chunk).map_err(|_| (400, "漫画标识无效"))?;
            let byte = u8::from_str_radix(pair, 16).map_err(|_| (400, "漫画标识无效"))?;
            bytes.push(byte);
        }
        return String::from_utf8(bytes).map_err(|_| (400, "漫画标识无效"));
    }
    Err((400, "漫画标识无效"))
}

fn encode_chapter_id(path_word: &str, uuid: &str) -> Option<String> {
    if !path_word.is_empty()
        && valid_id(path_word)
        && valid_id(uuid)
        && 3 + path_word.len() + 4 + uuid.len() <= 128
    {
        return Some(format!("cm_{path_word}__u_{uuid}"));
    }
    if valid_id(uuid) {
        return Some(uuid.to_owned());
    }
    None
}

fn decode_chapter_target(
    item_id: &str,
    book_id_hint: Option<&str>,
) -> SourceResult<(String, String)> {
    if let Some(body) = item_id.strip_prefix("cm_") {
        if let Some((pw, uuid)) = body.rsplit_once("__u_") {
            if !pw.is_empty() && valid_id(pw) && valid_id(uuid) {
                return Ok((pw.to_owned(), uuid.to_owned()));
            }
        }
    }
    if valid_id(item_id) {
        if let Some(book_id) = book_id_hint.filter(|value| !value.trim().is_empty()) {
            let pw = decode_comic_id(book_id.trim())?;
            return Ok((pw, item_id.to_owned()));
        }
    }
    Err((400, "漫画章节标识无效"))
}

fn encode_uri_component(input: &str) -> String {
    let mut encoded = String::with_capacity(input.len());
    for byte in input.as_bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'~') {
            encoded.push(*byte as char);
        } else {
            let _ = write!(encoded, "%{byte:02X}");
        }
    }
    encoded
}

fn copy_get_results(path_and_query: &str, timeout_ms: u32) -> SourceResult<Value> {
    let url = format!("{COPY_BASE}{path_and_query}");
    let reply = https_raw("GET", &url, COPY_HEADERS, None, timeout_ms)?;
    if !(200..300).contains(&reply.status) {
        return Err(match reply.status {
            401 | 403 => (reply.status, "拷贝漫画访问受限"),
            404 => (404, "拷贝漫画内容不存在"),
            429 => (429, "拷贝漫画请求过于频繁，请稍后重试"),
            _ => (502, "拷贝漫画服务暂时不可用"),
        });
    }
    let payload: Value =
        serde_json::from_slice(&reply.body).map_err(|_| (502, "拷贝漫画接口未返回有效数据"))?;
    let code = payload["code"].as_i64().unwrap_or(0);
    if code != 200 || payload["results"].is_null() {
        return Err(match code {
            401 | 403 => (403, "拷贝漫画访问受限"),
            404 => (404, "拷贝漫画内容不存在"),
            429 => (429, "拷贝漫画请求过于频繁，请稍后重试"),
            _ => (502, "拷贝漫画接口返回了异常状态"),
        });
    }
    Ok(payload["results"].clone())
}

fn copy_https_url(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let normalized = if trimmed.starts_with("//") {
        format!("https:{trimmed}")
    } else if let Some(rest) = trimmed.strip_prefix("http://") {
        format!("https://{rest}")
    } else {
        trimmed.to_owned()
    };
    let rest = normalized.strip_prefix("https://")?;
    let authority = rest.split(['/', '?', '#']).next()?;
    if authority.is_empty()
        || authority.contains('@')
        || authority.contains(':')
        || normalized.contains(['\\', '<', '>', '"', '\''])
        || normalized.chars().any(char::is_whitespace)
    {
        return None;
    }
    Some(normalized)
}

fn copy_authors(comic: &Value) -> String {
    let Some(authors) = comic["author"].as_array() else {
        return String::new();
    };
    let names: Vec<&str> = authors
        .iter()
        .map(|entry| text(&entry["name"]))
        .filter(|name| !name.is_empty())
        .collect();
    names.join(" / ")
}

fn copy_status(comic: &Value) -> (i64, String) {
    let display = text(&comic["status"]["display"]);
    let normalized = display.replace("完結", "完结").replace("連載", "连载");
    if normalized.contains("完结") {
        (0, "已完结".to_owned())
    } else if normalized.contains("连载") {
        (1, "连载中".to_owned())
    } else if normalized.contains("停更")
        || normalized.contains("暂停")
        || normalized.contains("休刊")
    {
        (4, normalized)
    } else {
        (-1, normalized)
    }
}

fn copy_themes(comic: &Value) -> Vec<String> {
    let mut out = Vec::new();
    if let Some(themes) = comic["theme"].as_array() {
        for entry in themes {
            let name = text(&entry["name"]);
            if !name.is_empty() && !out.iter().any(|existing| existing == name) {
                out.push(name.to_owned());
            }
        }
    }
    out
}

fn copy_last_chapter(comic: &Value) -> String {
    let direct = text(&comic["last_chapter_name"]);
    if !direct.is_empty() {
        return direct.to_owned();
    }
    text(&comic["last_chapter"]["name"]).to_owned()
}

fn copy_popular_string(comic: &Value) -> String {
    number(&comic["popular"])
        .filter(|&count| count > 0)
        .map(|count| count.to_string())
        .unwrap_or_default()
}

fn copy_intro(comic: &Value) -> String {
    let brief = text(&comic["brief"]);
    if !brief.is_empty() {
        return brief.to_owned();
    }
    text(&comic["alias"]).to_owned()
}

fn normalize_group_name(name: &str, fallback: &str) -> String {
    let trimmed = name.trim();
    if trimmed.is_empty() {
        return fallback.to_owned();
    }
    match trimmed {
        "默認" => "默认".to_owned(),
        "單行本" => "单行本".to_owned(),
        _ => trimmed.to_owned(),
    }
}

fn home_items_from_rows(rows: &[Value]) -> Vec<Value> {
    let mut items = Vec::with_capacity(rows.len());
    for row in rows {
        let comic = if row["comic"].is_object() {
            &row["comic"]
        } else {
            row
        };
        let path_word = text(&comic["path_word"]);
        let title = text(&comic["name"]);
        if path_word.is_empty() || title.is_empty() {
            continue;
        }
        let Some(id) = encode_comic_id(path_word) else {
            continue;
        };
        let cover = copy_https_url(text(&comic["cover"])).unwrap_or_default();
        let author = copy_authors(comic);
        let intro = copy_intro(comic);
        let tags = copy_themes(comic);
        let last = copy_last_chapter(comic);
        let (_, status_label) = copy_status(comic);
        let badge = if !last.is_empty() {
            last
        } else {
            status_label
        };
        let read_count = copy_popular_string(comic);

        let mut item = json!({
            "id": id,
            "kind": "manga",
            "title": title,
            "coverUrl": cover,
            "author": author,
            "badge": badge,
            "tags": tags,
            "intro": intro,
        });
        if !read_count.is_empty() {
            item["readCount"] = json!(read_count);
        }
        items.push(item);
    }
    items
}

pub(crate) fn home(channel: &str, query: &str) -> SourceResult<Value> {
    if channel != RECOMMEND_CHANNEL {
        return Err((404, "拷贝漫画首页栏目不存在"));
    }
    let mut offset = 0usize;
    for (key, value) in form_urlencoded::parse(query.as_bytes()) {
        if key == "cursor" {
            if let Ok(parsed) = value.trim().parse::<usize>() {
                offset = parsed;
            }
            break;
        }
    }
    let path = format!(
        "/api/v3/recs?pos=3200102&limit={LIST_PAGE_LIMIT}&offset={offset}&platform=3"
    );
    let results = copy_get_results(&path, 12_000)?;
    let rows = results["list"]
        .as_array()
        .ok_or((502, "拷贝漫画推荐列表格式无效"))?;
    let items = home_items_from_rows(rows);

    let next_offset = offset + rows.len();
    let has_more = if let Some(total) = number(&results["total"]) {
        !rows.is_empty() && (next_offset as u64) < total
    } else {
        rows.len() >= LIST_PAGE_LIMIT
    };

    Ok(json!({
        "items": items,
        "nextCursor": if has_more { json!(next_offset.to_string()) } else { Value::Null },
    }))
}

pub(crate) fn rank_catalog() -> Value {
    let tabs: Vec<_> = RANKS
        .iter()
        .map(|&(algo, name, _)| json!({"name": name, "algo": algo}))
        .collect();
    json!({
        "rankId": RANK_ID,
        "tabs": tabs,
        "categories": [
            {"name": "男频榜", "id": 1},
            {"name": "女频榜", "id": 2}
        ],
    })
}

pub(crate) fn rank_board(rank_id: &str, query: &str) -> SourceResult<Value> {
    if rank_id != RANK_ID {
        return Err((404, "拷贝漫画排行榜不存在"));
    }
    let mut algo = 1u8;
    let mut category_id = 1u8;
    let mut offset = 0usize;

    for (key, value) in form_urlencoded::parse(query.as_bytes()) {
        match key.as_ref() {
            "algo" => {
                algo = value
                    .trim()
                    .parse::<u8>()
                    .map_err(|_| (400, "拷贝漫画榜单参数无效"))?;
            }
            "categoryId" => {
                let parsed = value
                    .trim()
                    .parse::<u8>()
                    .map_err(|_| (400, "拷贝漫画榜单分类无效"))?;
                category_id = match parsed {
                    0 | 1 => 1,
                    2 => 2,
                    _ => return Err((400, "拷贝漫画榜单分类无效")),
                };
            }
            "offset" => {
                offset = value
                    .trim()
                    .parse::<usize>()
                    .map_err(|_| (400, "拷贝漫画榜单偏移无效"))?;
            }
            _ => {}
        }
    }

    let date_type = RANKS
        .iter()
        .find(|&&(id, _, _)| id == algo)
        .map(|&(_, _, slug)| slug)
        .ok_or((400, "拷贝漫画榜单无效"))?;
    let audience = if category_id == 2 { "female" } else { "male" };

    let path = format!(
        "/api/v3/ranks?type=1&date_type={date_type}&audience_type={audience}&limit={LIST_PAGE_LIMIT}&offset={offset}&platform=3"
    );
    let results = copy_get_results(&path, 12_000)?;
    let rows = results["list"]
        .as_array()
        .ok_or((502, "拷贝漫画榜单列表格式无效"))?;

    let mut entries = Vec::with_capacity(rows.len());
    for (index, row) in rows.iter().enumerate() {
        let comic = if row["comic"].is_object() {
            &row["comic"]
        } else {
            row
        };
        let path_word = text(&comic["path_word"]);
        let title = text(&comic["name"]);
        if path_word.is_empty() || title.is_empty() {
            continue;
        }
        let Some(id) = encode_comic_id(path_word) else {
            continue;
        };
        let cover = copy_https_url(text(&comic["cover"])).unwrap_or_default();
        let author = copy_authors(comic);
        let intro = copy_intro(comic);
        let themes = copy_themes(comic);
        let category = themes.first().cloned().unwrap_or_default();
        let (creation_status, _) = copy_status(comic);
        let read_count = copy_popular_string(comic);
        let last = copy_last_chapter(comic);
        let mut tags = Vec::new();
        if !last.is_empty() {
            tags.push(last);
        }
        if !read_count.is_empty() {
            tags.push(format!("热度 {read_count}"));
        }
        entries.push(json!({
            "position": offset + index + 1,
            "id": id,
            "title": title,
            "cover": cover,
            "author": author,
            "abstract": intro,
            "category": category,
            "creationStatus": creation_status,
            "wordNumber": 0,
            "readCount": read_count,
            "kind": "manga",
            "tags": tags,
        }));
    }

    let next_offset = offset + rows.len();
    let has_more = if let Some(total) = number(&results["total"]) {
        !rows.is_empty() && (next_offset as u64) < total
    } else {
        rows.len() >= LIST_PAGE_LIMIT
    };

    Ok(json!({"entries": entries, "hasMore": has_more}))
}

fn category_filters_for_tab(tab: u8) -> Value {
    let mut filters = Vec::new();
    if tab == 1 {
        filters.push(json!({
            "id": "region",
            "title": "地区不限",
            "options": [
                {"id": "0", "title": "日漫"},
                {"id": "1", "title": "韩漫"},
                {"id": "2", "title": "美漫"}
            ]
        }));
    }
    filters.push(json!({
        "id": "ordering",
        "title": "更新时间↓",
        "options": [
            {"id": "-datetime_updated", "title": "更新时间↓"},
            {"id": "datetime_updated", "title": "更新时间↑"},
            {"id": "-popular", "title": "热门↓"},
            {"id": "popular", "title": "热门↑"}
        ]
    }));
    Value::Array(filters)
}

pub(crate) fn categories(query: &str) -> SourceResult<Value> {
    let tab: u8 = form_urlencoded::parse(query.as_bytes())
        .find(|(k, _)| k == "tab")
        .and_then(|(_, v)| v.trim().parse::<u8>().ok())
        .filter(|&v| matches!(v, 1..=4))
        .unwrap_or(1);

    let tabs = json!([
        {"name": "全部", "value": "1"},
        {"name": "日漫", "value": "2"},
        {"name": "韩漫", "value": "3"},
        {"name": "美漫", "value": "4"}
    ]);

    let mut dims = Vec::with_capacity(THEME_GROUPS.len());
    let mut groups = Vec::with_capacity(THEME_GROUPS.len());
    let mut all_tiles = Vec::new();

    for &(group_name, entries) in THEME_GROUPS {
        dims.push(json!({"name": group_name, "value": group_name}));
        let mut tiles = Vec::with_capacity(entries.len());
        for &(theme_id, title) in entries {
            let selection = format!("{tab}_{theme_id}");
            let tile = json!({
                "name": title,
                "dim": group_name,
                "id": theme_id,
                "selection": selection,
            });
            all_tiles.push(tile.clone());
            tiles.push(tile);
        }
        groups.push(json!({
            "name": group_name,
            "tiles": tiles,
        }));
    }

    Ok(json!({
        "tabs": tabs,
        "dims": dims,
        "tiles": all_tiles,
        "groups": groups,
        "filters": category_filters_for_tab(tab),
    }))
}

pub(crate) fn category_results(query: &str) -> SourceResult<Value> {
    let mut selection_owned: Option<String> = None;
    let mut offset = 0usize;
    let mut filters: Option<Value> = None;

    for (key, value) in form_urlencoded::parse(query.as_bytes()) {
        match key.as_ref() {
            "selection" => selection_owned = Some(value.into_owned()),
            "cursor" => {
                offset = value
                    .trim()
                    .parse::<usize>()
                    .map_err(|_| (400, "分类分页游标无效"))?;
            }
            "filters" => {
                let parsed: Value =
                    serde_json::from_str(value.as_ref()).map_err(|_| (400, "分类筛选参数无效"))?;
                if parsed.is_object() {
                    filters = Some(parsed);
                }
            }
            _ => {}
        }
    }
    let selection_owned = selection_owned.ok_or((400, "缺少分类标识"))?;
    let (tab_str, theme_id) = selection_owned
        .split_once('_')
        .ok_or((400, "分类标识格式无效"))?;
    let tab: u8 = tab_str
        .parse()
        .ok()
        .filter(|&v| matches!(v, 1..=4))
        .ok_or((400, "分类频道无效"))?;
    if !is_valid_theme_id(theme_id) {
        return Err((400, "漫画题材标识无效"));
    }

    let ordering = filters
        .as_ref()
        .and_then(|f| f["ordering"].as_str())
        .filter(|v| {
            matches!(
                *v,
                "-datetime_updated" | "datetime_updated" | "-popular" | "popular"
            )
        })
        .unwrap_or("-datetime_updated");

    let default_region = match tab {
        2 => Some("0"),
        3 => Some("1"),
        4 => Some("2"),
        _ => None,
    };
    let region = if tab == 1 {
        filters
            .as_ref()
            .and_then(|f| f["region"].as_str())
            .filter(|r| matches!(*r, "0" | "1" | "2"))
    } else {
        default_region
    };

    let mut path = format!(
        "/api/v3/comics?free_type=1&limit={LIST_PAGE_LIMIT}&offset={offset}&ordering={}&platform=3",
        encode_uri_component(ordering)
    );
    if theme_id != "all" {
        path.push_str("&theme=");
        path.push_str(&encode_uri_component(theme_id));
    }
    if let Some(region_code) = region {
        path.push_str("&region=");
        path.push_str(region_code);
    }

    let results = copy_get_results(&path, 12_000)?;
    let rows = results["list"]
        .as_array()
        .ok_or((502, "拷贝漫画分类列表格式无效"))?;
    let items = home_items_from_rows(rows);

    let next_offset = offset + rows.len();
    let has_more = if let Some(total) = number(&results["total"]) {
        !rows.is_empty() && (next_offset as u64) < total
    } else {
        rows.len() >= LIST_PAGE_LIMIT
    };

    Ok(json!({
        "items": items,
        "nextCursor": if has_more { json!(next_offset.to_string()) } else { Value::Null },
        "filters": category_filters_for_tab(tab),
    }))
}

pub(crate) fn search_media(query: &str) -> SourceResult<Value> {
    let mut offset = 0usize;
    let mut raw_query = String::new();
    let mut tab_type: Option<i64> = None;
    let mut count = LIST_PAGE_LIMIT;

    for (key, value) in form_urlencoded::parse(query.as_bytes()) {
        match key.as_ref() {
            "offset" => {
                if let Ok(parsed) = value.trim().parse::<usize>() {
                    offset = parsed;
                }
            }
            "count" => {
                if let Ok(parsed) = value.trim().parse::<usize>() {
                    count = parsed.clamp(1, LIST_PAGE_LIMIT);
                }
            }
            "tab_type" => {
                if let Ok(parsed) = value.trim().parse::<i64>() {
                    tab_type = Some(parsed);
                }
            }
            "query" => raw_query = value.into_owned(),
            _ => {}
        }
    }

    if let Some(tab) = tab_type {
        if tab != 8 {
            let title = match tab {
                11 => "短剧",
                _ => "其他",
            };
            return Ok(json!({
                "code": 0,
                "data": {
                    "search_tabs": [
                        {
                            "title": title,
                            "tab_type": tab,
                            "has_more": false,
                            "next_offset": 0,
                            "data": [],
                        }
                    ]
                }
            }));
        }
    }

    let keyword = raw_query.trim();
    if keyword.is_empty() {
        return Ok(json!({
            "code": 0,
            "data": {
                "search_tabs": [
                    {
                        "title": "漫画",
                        "tab_type": 8,
                        "has_more": false,
                        "next_offset": 0,
                        "data": [],
                    }
                ]
            }
        }));
    }

    let path = format!(
        "/api/v3/search/comic?platform=3&q={}&limit={count}&offset={offset}&free_type=1",
        encode_uri_component(keyword)
    );
    let results = copy_get_results(&path, 12_000)?;
    let rows = results["list"]
        .as_array()
        .ok_or((502, "拷贝漫画搜索返回了无效数据"))?;

    let mut items = Vec::with_capacity(rows.len());
    for row in rows {
        let comic = if row["comic"].is_object() {
            &row["comic"]
        } else {
            row
        };
        let path_word = text(&comic["path_word"]);
        let title = text(&comic["name"]);
        if path_word.is_empty() || title.is_empty() {
            continue;
        }
        let Some(manga_id) = encode_comic_id(path_word) else {
            continue;
        };
        let cover = copy_https_url(text(&comic["cover"])).unwrap_or_default();
        let author = copy_authors(comic);
        let intro = copy_intro(comic);
        let (creation_status, status_label) = copy_status(comic);
        let tags = copy_themes(comic);
        let last = copy_last_chapter(comic);
        let badge = if !last.is_empty() {
            last
        } else {
            status_label
        };
        let read_count = copy_popular_string(comic);

        let mut item = json!({
            "kind": "manga",
            "manga_id": manga_id,
            "book_name": title,
            "author": author,
            "thumb_url": cover,
            "abstract": intro,
            "creation_status": creation_status,
            "tags": tags,
            "badge": badge,
        });
        if !read_count.is_empty() {
            item["read_count"] = json!(read_count);
        }
        items.push(item);
    }

    let next_offset = offset + rows.len();
    let has_more = if let Some(total) = number(&results["total"]) {
        !rows.is_empty() && (next_offset as u64) < total
    } else {
        rows.len() >= count
    };

    Ok(json!({
        "code": 0,
        "data": {
            "search_tabs": [
                {
                    "title": "漫画",
                    "tab_type": 8,
                    "has_more": has_more,
                    "next_offset": next_offset,
                    "data": items,
                }
            ]
        }
    }))
}

fn fetch_comic2(id: &str) -> SourceResult<(String, Value)> {
    let path_word = decode_comic_id(id)?;
    let path = format!("/api/v3/comic2/{}?platform=3", encode_uri_component(&path_word));
    let results = copy_get_results(&path, 12_000)?;
    if !results["comic"].is_object() {
        return Err((404, "拷贝漫画不存在或已下架"));
    }
    Ok((path_word, results))
}

pub(crate) fn detail_media(id: &str) -> SourceResult<Value> {
    let (_, results) = fetch_comic2(id)?;
    let comic = &results["comic"];
    let title = text(&comic["name"]);
    if title.is_empty() {
        return Err((502, "拷贝漫画详情缺少作品名称"));
    }
    let cover = copy_https_url(text(&comic["cover"])).unwrap_or_default();
    let author = copy_authors(comic);
    let brief = copy_intro(comic);
    let (creation_status, status_label) = copy_status(comic);
    let themes = copy_themes(comic);
    let category = themes
        .first()
        .cloned()
        .unwrap_or_else(|| "漫画".to_owned());
    let mut serial_count = 0u64;
    if let Some(groups) = results["groups"].as_object() {
        for group in groups.values() {
            serial_count = serial_count.saturating_add(number(&group["count"]).unwrap_or(0));
        }
    }
    let popular = copy_popular_string(comic);
    let updated = text(&comic["datetime_updated"]);
    let sub_info = if !updated.is_empty() && !popular.is_empty() {
        format!("{updated} · 热度 {popular}")
    } else if !updated.is_empty() {
        updated.to_owned()
    } else if !status_label.is_empty() {
        status_label
    } else {
        String::new()
    };
    let last_chapter = copy_last_chapter(comic);

    Ok(json!({
        "code": 0,
        "data": {
            "book_id": id,
            "book_name": title,
            "author": author,
            "abstract": brief,
            "thumb_url": cover,
            "detail_page_thumb_url": cover,
            "category": category,
            "tags": themes,
            "creation_status": creation_status,
            "serial_count": serial_count,
            "read_count": popular,
            "sub_info": sub_info,
            "last_chapter_title": last_chapter,
            "source": "copymanga",
        }
    }))
}

pub(crate) fn book_v1(id: &str) -> SourceResult<Value> {
    let detail = detail_media(id)?;
    let data = &detail["data"];
    Ok(json!({
        "bookId": id,
        "title": text(&data["book_name"]),
        "author": text(&data["author"]),
        "intro": text(&data["abstract"]),
        "coverUrl": text(&data["thumb_url"]),
        "tags": data["tags"].clone(),
        "creationStatus": data["creation_status"].as_i64().unwrap_or(-1),
        "wordNumber": 0,
        "readCount": text(&data["read_count"]),
        "lastChapterTitle": text(&data["last_chapter_title"]),
    }))
}

pub(crate) fn directory(id: &str) -> SourceResult<Value> {
    let (path_word, results) = fetch_comic2(id)?;
    let groups_obj = results["groups"]
        .as_object()
        .ok_or((502, "拷贝漫画详情未返回章节分组"))?;

    let mut ordered_groups: Vec<(String, String)> = Vec::with_capacity(groups_obj.len());
    if let Some(default_group) = groups_obj.get("default") {
        let gp = text(&default_group["path_word"]);
        let gp = if gp.is_empty() { "default" } else { gp };
        let label = normalize_group_name(text(&default_group["name"]), "默认");
        ordered_groups.push((gp.to_owned(), label));
    }
    let mut extras: Vec<(String, String)> = groups_obj
        .iter()
        .filter(|(key, _)| key.as_str() != "default")
        .map(|(key, group)| {
            let gp = text(&group["path_word"]);
            let gp = if gp.is_empty() { key.as_str() } else { gp };
            let label = normalize_group_name(text(&group["name"]), gp);
            (gp.to_owned(), label)
        })
        .collect();
    extras.sort_by(|a, b| a.0.cmp(&b.0));
    for entry in extras {
        if !ordered_groups.iter().any(|(gp, _)| gp == &entry.0) {
            ordered_groups.push(entry);
        }
    }
    if ordered_groups.is_empty() {
        return Err((502, "拷贝漫画没有可用章节分组"));
    }

    let mut volumes = Vec::with_capacity(ordered_groups.len());
    let mut total_chapters = 0usize;
    let encoded_pw = encode_uri_component(&path_word);

    for (group_pw, group_name) in ordered_groups {
        if total_chapters >= MAX_TOTAL_CHAPTERS {
            break;
        }
        let encoded_group = encode_uri_component(&group_pw);
        let mut chapters = Vec::new();
        let mut offset = 0usize;

        for _ in 0..MAX_CHAPTER_PAGES_PER_GROUP {
            let path = format!(
                "/api/v3/comic/{encoded_pw}/group/{encoded_group}/chapters?limit={CHAPTER_PAGE_LIMIT}&offset={offset}"
            );
            let page = copy_get_results(&path, 12_000)?;
            let rows = page["list"]
                .as_array()
                .ok_or((502, "拷贝漫画目录列表格式无效"))?;
            let page_len = rows.len();
            let total = number(&page["total"]).unwrap_or((offset + page_len) as u64);

            for row in rows {
                if total_chapters >= MAX_TOTAL_CHAPTERS {
                    break;
                }
                let uuid = text(&row["uuid"]);
                let title = text(&row["name"]);
                if uuid.is_empty() || title.is_empty() {
                    continue;
                }
                let Some(item_id) = encode_chapter_id(&path_word, uuid) else {
                    continue;
                };
                chapters.push(json!({
                    "item_id": item_id,
                    "title": title,
                    "volume_name": group_name,
                }));
                total_chapters += 1;
            }

            let next = offset + page_len;
            if page_len == 0 || (next as u64) >= total {
                break;
            }
            offset = next;
        }

        if !chapters.is_empty() {
            volumes.push(json!({
                "volume_name": group_name,
                "chapterList": chapters,
            }));
        }
    }

    if volumes.is_empty() {
        return Err((404, "该漫画暂无可读章节"));
    }

    Ok(json!({
        "code": 0,
        "data": {
            "chapterListWithVolume": volumes,
        }
    }))
}

pub(crate) fn comic_images(item_id: &str, query: &str) -> SourceResult<Value> {
    let mut book_id_hint: Option<String> = None;
    for (key, value) in form_urlencoded::parse(query.as_bytes()) {
        if key == "book_id" {
            book_id_hint = Some(value.into_owned());
            break;
        }
    }
    let (path_word, uuid) = decode_chapter_target(item_id, book_id_hint.as_deref())?;
    let path = format!(
        "/api/v3/comic/{}/chapter/{}?platform=3",
        encode_uri_component(&path_word),
        encode_uri_component(&uuid)
    );
    let results = copy_get_results(&path, 15_000)?;
    if results["is_lock"].as_bool() == Some(true) {
        return Err((403, "该漫画章节受限，无法阅读"));
    }
    let contents = results["chapter"]["contents"]
        .as_array()
        .ok_or((502, "拷贝漫画章节未返回图片列表"))?;

    let mut images = Vec::with_capacity(contents.len());
    for entry in contents {
        if let Some(url) = copy_https_url(text(&entry["url"])) {
            images.push(json!(url));
        }
    }
    if images.is_empty() {
        return Err((404, "章节没有返回漫画图片"));
    }

    Ok(json!({
        "code": 0,
        "data": {
            "images": images,
        }
    }))
}
