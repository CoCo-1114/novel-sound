use std::{
    cell::RefCell,
    collections::{BTreeMap, HashSet},
    time::{SystemTime, UNIX_EPOCH},
};

use serde_json::{json, Value};

use crate::{
    auth,
    protocol::{
        book_json, creation_status_from_bool, creation_status_from_label, https_url, id_string,
        normalize_cover, novel_http_json, number, rpc, score_value, text, SVC_CATEGORY,
    },
    SourceResult,
};

const BAD_RESPONSE: (u16, &str) = (502, "QQ浏览器发现接口返回了无效数据");
const RANK_ID: &str = "qq_rank";
const LIMITED_FREE_CHANNEL: &str = "limited-free";

const RANKS: &[(u8, &str)] = &[
    (1, "推荐榜"),
    (2, "阅读榜"),
    (15, "热搜榜"),
    (13, "黑马榜"),
];

thread_local! {
    static MENU_CACHE: RefCell<Option<(u64, Value)>> = const { RefCell::new(None) };
}

fn now_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_secs())
        .unwrap_or(0)
}

pub(crate) fn metadata() -> Value {
    json!({
        "sourceId": "qqbrowser",
        "apiVersion": 1,
        "capabilities": {
            "home": 1,
            "categories": 1,
            "rankings": 1,
            "hotSearch": 1,
            "bookReviews": 1,
            "chapterReviews": 1,
            "commentReplies": 1,
            "sourceParagraphIds": 1,
            "relatedWorks": 1,
            "accountImport": 1,
        },
        "channels": [
            {"id": LIMITED_FREE_CHANNEL, "title": "当期限免", "kind": "book"}
        ],
        "searchFilters": [
            {
                "id": "status",
                "title": "状态不限",
                "field": "creationStatus",
                "options": [
                    {"id": "ongoing", "title": "连载中", "min": 1, "max": 2},
                    {"id": "completed", "title": "已完结", "min": 0, "max": 1}
                ]
            }
        ],
        "login": auth::login_spec(),
    })
}

pub(crate) fn home(channel: &str) -> SourceResult<Value> {
    if channel != LIMITED_FREE_CHANNEL {
        return Err((404, "QQ浏览器首页栏目不存在"));
    }
    let items = limited_free_books()?;
    Ok(json!({"items": items, "nextCursor": null}))
}

fn limited_free_books() -> SourceResult<Vec<Value>> {
    let response = novel_http_json(
        "/trpc.pcg_novel.operating_position.OperatingPositionHTTP/GetLimitFreeBooks",
        Some(&json!({})),
        &[],
        10_000,
    )?;
    let periods = response["limit_free_books"]
        .as_array()
        .ok_or(BAD_RESPONSE)?;
    let now = now_secs();
    let active = periods
        .iter()
        .filter(|period| {
            let start = number(&period["start_time"]).unwrap_or(0);
            let end = number(&period["end_time"]).unwrap_or(0);
            start > 0 && start <= now && now <= end
        })
        .max_by_key(|period| (number(&period["start_time"]).unwrap_or(0), number(&period["id"]).unwrap_or(0)))
        .or_else(|| {
            periods
                .iter()
                .max_by_key(|period| (number(&period["start_time"]).unwrap_or(0), number(&period["id"]).unwrap_or(0)))
        });
    let Some(period) = active else {
        return Ok(Vec::new());
    };
    let period_id = number(&period["id"]).unwrap_or(0);
    let mut seen = HashSet::new();
    let mut items = Vec::new();
    let featured = period["featured_books"].as_array().into_iter().flatten();
    let general = period["general_books"].as_array().into_iter().flatten();
    for row in featured.chain(general) {
        let Some(book_id) = id_string(&row["book_id"]) else {
            continue;
        };
        if !seen.insert(book_id.clone()) {
            continue;
        }
        let title = text(&row["name"]).to_owned();
        if title.is_empty() {
            continue;
        }
        let reason = text(&row["recommend_reason"]);
        let intro = if reason.is_empty() {
            format!("限免 · 第{period_id}期")
        } else {
            format!("限免 · 第{period_id}期\n{reason}")
        };
        let badge = {
            let tag = text(&row["operation_tag"]);
            if !tag.is_empty() {
                tag
            } else {
                text(&row["recommendation"])
            }
        };
        let cat = text(&row["category_l2"]);
        let tags = if cat.is_empty() {
            Vec::new()
        } else {
            vec![cat.to_owned()]
        };
        items.push(book_json(
            book_id,
            title,
            text(&row["author"]).to_owned(),
            intro,
            https_url(text(&row["cover"])),
            tags,
            score_value(&row["score"]),
            creation_status_from_bool(&row["is_finished"]),
            0,
            None,
            (!badge.is_empty()).then(|| badge.to_owned()),
        ));
    }
    Ok(items)
}

struct RankedBook {
    book: Value,
    rank_tags: Vec<String>,
}

pub(crate) fn rank_catalog() -> Value {
    let tabs: Vec<_> = RANKS
        .iter()
        .map(|&(algo, name)| json!({"name": name, "algo": algo}))
        .collect();
    json!({
        "rankId": RANK_ID,
        "tabs": tabs,
        "categories": [
            {"name": "男生榜", "id": 1},
            {"name": "女生榜", "id": 2}
        ],
    })
}

pub(crate) fn rank_board(rank_id: &str, query: &str) -> SourceResult<Value> {
    if rank_id != RANK_ID {
        return Err((404, "QQ浏览器排行榜不存在"));
    }
    let params: BTreeMap<_, _> = form_urlencoded::parse(query.as_bytes()).collect();
    let algo = match params.get("algo") {
        None => 1u8,
        Some(value) => value.parse::<u8>().map_err(|_| (400, "QQ浏览器榜单无效"))?,
    };
    if !RANKS.iter().any(|&(id, _)| id == algo) {
        return Err((400, "QQ浏览器榜单无效"));
    }
    let gender = match params.get("categoryId").map(|v| v.as_ref()) {
        None | Some("0") | Some("1") => 1u8,
        Some("2") => 2u8,
        _ => return Err((400, "QQ浏览器榜单分类无效")),
    };
    let offset = match params.get("offset") {
        None => 0usize,
        Some(value) => value.parse::<usize>().map_err(|_| (400, "QQ浏览器榜单偏移无效"))?,
    };
    if offset > 0 {
        return Ok(json!({"entries": [], "hasMore": false}));
    }
    let books = fetch_rank_books(gender, algo)?;
    Ok(json!({"entries": rank_entries(&books), "hasMore": false}))
}

fn fetch_rank_books(gender: u8, rank_id: u8) -> SourceResult<Vec<RankedBook>> {
    let mut rank_info = json!({"type": 1, "id": rank_id});
    if rank_id == 1 {
        rank_info["recommend"] = json!({"card_id": "0929"});
    }
    let body = json!({
        "query": {
            "rank_info": rank_info,
            "condition": [{"key": 1, "value": gender}],
            "gender": gender,
            "start": 0,
            "limit": if rank_id == 1 { 30 } else { 50 },
        }
    });
    let response = novel_http_json(
        "/cgi-bin/qbnovel/rank/list",
        Some(&body),
        &[("x-qb-url", "qb://ext/novel/search")],
        10_000,
    )?;
    let rows = response["rank"]["books"].as_array().ok_or(BAD_RESPONSE)?;
    let mut seen = HashSet::new();
    let mut out = Vec::with_capacity(rows.len());
    for row in rows {
        let Some(book_id) = id_string(&row["id"]) else {
            continue;
        };
        if !seen.insert(book_id.clone()) {
            continue;
        }
        let title = text(&row["name"]).to_owned();
        if title.is_empty() {
            continue;
        }
        let base = &row["base"];
        let author = text(&base["author"]).to_owned();
        let intro = {
            let s = text(&base["introduction"]);
            if !s.is_empty() { s } else { text(&row["desc"]) }
        }
        .to_owned();
        let cover = https_url(text(&row["cover_url"]));
        let mut tags = Vec::new();
        for candidate in [text(&row["category_two"]), text(&row["category_three"])] {
            if !candidate.is_empty() && !tags.iter().any(|t| t == candidate) {
                tags.push(candidate.to_owned());
            }
        }
        for part in text(&row["tag"]).split('|').map(str::trim) {
            if !part.is_empty() && !tags.iter().any(|t| t == part) {
                tags.push(part.to_owned());
            }
        }
        let status = match creation_status_from_bool(&base["finished"]) {
            -1 => creation_status_from_label(text(&row["status"])),
            value => value,
        };
        let score = score_value(&base["show_score"]).or_else(|| score_value(&base["score"]));
        let word_number = number(&row["words_count"]).unwrap_or(0);
        let mut rank_tags = Vec::new();
        if let Some(mtags) = row["marketing_tags"].as_array() {
            for tag in mtags {
                let label = text(&tag["tag"]);
                if !label.is_empty() {
                    rank_tags.push(label.to_owned());
                }
            }
        }
        let rec = text(&row["book_recommend_text"]);
        if rank_tags.is_empty() && !rec.is_empty() {
            rank_tags.push(rec.to_owned());
        }
        let book = book_json(
            book_id,
            title,
            author,
            intro,
            cover,
            tags,
            score,
            status,
            word_number,
            None,
            None,
        );
        out.push(RankedBook { book, rank_tags });
    }
    Ok(out)
}

fn rank_entries(books: &[RankedBook]) -> Vec<Value> {
    books
        .iter()
        .enumerate()
        .map(|(index, entry)| {
            let book = &entry.book;
            json!({
                "position": index + 1,
                "id": book["bookId"],
                "title": book["title"],
                "cover": book["coverUrl"],
                "author": book["author"],
                "abstract": book["intro"],
                "category": book["tags"][0],
                "creationStatus": book["creationStatus"],
                "wordNumber": book["wordNumber"],
                "kind": "book",
                "tags": entry.rank_tags,
            })
        })
        .collect()
}

pub(crate) fn hot_search() -> SourceResult<Value> {
    let books = fetch_rank_books(1, 15)?;
    let items: Vec<Value> = books
        .into_iter()
        .enumerate()
        .take(30)
        .map(|(index, entry)| {
            let title = entry.book["title"].as_str().unwrap_or_default();
            let cat = entry.book["tags"][0].as_str().unwrap_or_default();
            let badge = if index < 3 {
                "热搜"
            } else if !cat.is_empty() {
                cat
            } else {
                ""
            };
            json!({
                "title": title,
                "hotValue": "",
                "badge": badge,
            })
        })
        .collect();
    Ok(json!({"items": items}))
}

fn fetch_menu() -> SourceResult<Value> {
    let now = now_secs();
    if let Some(cached) = MENU_CACHE.with(|cache| {
        cache
            .borrow()
            .as_ref()
            .filter(|(exp, _)| *exp > now)
            .map(|(_, value)| value.clone())
    }) {
        return Ok(cached);
    }
    let menu = rpc(
        SVC_CATEGORY,
        "GetMenu",
        &json!({"scene_id": 0, "qb_ctx": {}}),
        &[("qb_context", "{}")],
        12_000,
    )?;
    if menu["category1_tab_list"]
        .as_array()
        .is_none_or(|list| list.is_empty())
    {
        return Err(BAD_RESPONSE);
    }
    MENU_CACHE.with(|cache| *cache.borrow_mut() = Some((now + 3600, menu.clone())));
    Ok(menu)
}

fn category_filters_for_gender(gender: u8) -> Value {
    let mut sort_options = vec![
        json!({"id": "10", "title": "热度"}),
        json!({"id": "11", "title": "评分"}),
    ];
    if gender != 3 {
        sort_options.push(json!({"id": "12", "title": "最新上架"}));
        sort_options.push(json!({"id": "13", "title": "更新时间"}));
    }
    json!([
        {
            "id": "over",
            "title": "状态不限",
            "options": [
                {"id": "200", "title": "完结"},
                {"id": "201", "title": "连载"}
            ]
        },
        {
            "id": "words",
            "title": "字数不限",
            "options": [
                {"id": "103", "title": "少于30万字"},
                {"id": "104", "title": "30-50万字"},
                {"id": "105", "title": "50-100万字"},
                {"id": "101", "title": "100-300万字"},
                {"id": "102", "title": "300万字以上"}
            ]
        },
        {
            "id": "sort",
            "title": "综合排序",
            "options": sort_options
        }
    ])
}

pub(crate) fn categories(query: &str) -> SourceResult<Value> {
    let tab: u8 = form_urlencoded::parse(query.as_bytes())
        .find(|(k, _)| k == "tab")
        .and_then(|(_, v)| v.parse::<u8>().ok())
        .filter(|&v| matches!(v, 1..=3))
        .unwrap_or(1);
    let menu = fetch_menu()?;
    let channel_list = menu["category1_tab_list"].as_array().ok_or(BAD_RESPONSE)?;

    let mut tabs = Vec::new();
    let mut target_channel = None;
    for channel in channel_list {
        let gender = number(&channel["category1"]["category1"])
            .and_then(|v| u8::try_from(v).ok())
            .filter(|&v| matches!(v, 1..=3));
        let Some(gender) = gender else {
            continue;
        };
        let label = match gender {
            1 => "男频",
            2 => "女频",
            3 => "出版",
            _ => continue,
        };
        tabs.push(json!({"name": label, "value": gender.to_string()}));
        if gender == tab || target_channel.is_none() {
            target_channel = Some((gender, channel));
        }
    }
    let (active_gender, active_channel) = target_channel.ok_or(BAD_RESPONSE)?;
    let mut groups = Vec::new();
    let mut dims = Vec::new();
    let mut all_tiles = Vec::new();

    for group in active_channel["tab_info_list"]
        .as_array()
        .into_iter()
        .flatten()
    {
        let group_name = text(&group["tab_name"]);
        if group_name.is_empty() {
            continue;
        }
        let mut tiles = Vec::new();
        let mut seen = HashSet::new();
        for elem in group["element_list"].as_array().into_iter().flatten() {
            let elem_type = number(&elem["element_type"]).unwrap_or(99);
            if elem_type > 2 {
                continue;
            }
            let basic = &elem["basic_info"];
            let Some(elem_id) = number(&basic["id"]).filter(|&id| id > 0) else {
                continue;
            };
            let name = text(&basic["name"]);
            if name.is_empty() || !seen.insert((elem_type, elem_id)) {
                continue;
            }
            let selection = format!("{active_gender}_{elem_type}_{elem_id}");
            let tile = json!({
                "name": name,
                "dim": group_name,
                "id": elem_id.to_string(),
                "selection": selection,
            });
            all_tiles.push(tile.clone());
            tiles.push(tile);
        }
        if !tiles.is_empty() {
            dims.push(json!({"name": group_name, "value": group_name}));
            groups.push(json!({"name": group_name, "tiles": tiles}));
        }
    }

    Ok(json!({
        "tabs": tabs,
        "dims": dims,
        "tiles": all_tiles,
        "groups": groups,
        "filters": category_filters_for_gender(active_gender),
    }))
}

pub(crate) fn category_results(query: &str) -> SourceResult<Value> {
    let params: BTreeMap<_, _> = form_urlencoded::parse(query.as_bytes()).collect();
    let selection = params
        .get("selection")
        .map(|v| v.as_ref())
        .ok_or((400, "缺少分类标识"))?;
    let mut parts = selection.split('_');
    let gender: u8 = parts
        .next()
        .and_then(|s| s.parse().ok())
        .filter(|&v| matches!(v, 1..=3))
        .ok_or((400, "分类频道无效"))?;
    let elem_type: u64 = parts
        .next()
        .and_then(|s| s.parse().ok())
        .filter(|&v| v <= 2)
        .ok_or((400, "分类类型无效"))?;
    let elem_id: u64 = parts
        .next()
        .and_then(|s| s.parse().ok())
        .filter(|&v| v > 0)
        .ok_or((400, "分类标签无效"))?;
    if parts.next().is_some() {
        return Err((400, "分类标识格式无效"));
    }

    let start: u64 = match params.get("cursor") {
        None => 0,
        Some(v) => v.parse::<u64>().map_err(|_| (400, "分类分页游标无效"))?,
    };
    let filters_map: BTreeMap<String, String> = match params.get("filters") {
        None => BTreeMap::new(),
        Some(raw) => serde_json::from_str(raw).map_err(|_| (400, "分类筛选参数无效"))?,
    };
    let over: u64 = filters_map
        .get("over")
        .and_then(|v| v.parse().ok())
        .filter(|&v| matches!(v, 200 | 201))
        .unwrap_or(0);
    let words: u64 = filters_map
        .get("words")
        .and_then(|v| v.parse().ok())
        .filter(|&v| matches!(v, 101..=105))
        .unwrap_or(0);
    let sort: u64 = filters_map
        .get("sort")
        .and_then(|v| v.parse().ok())
        .filter(|&v| {
            if gender == 3 {
                matches!(v, 10 | 11)
            } else {
                matches!(v, 10..=13)
            }
        })
        .unwrap_or(0);

    let mut filter_conditions = Vec::new();
    if over > 0 {
        filter_conditions.push(json!({"filterType": 1, "filterValue": over}));
    }
    if words > 0 {
        filter_conditions.push(json!({"filterType": 2, "filterValue": words}));
    }
    if filter_conditions.is_empty() {
        filter_conditions.push(json!({"filterType": 0, "filterValue": 0}));
    }

    let body = json!({
        "category1": {"category1": gender, "category1Name": ""},
        "elementInfo": {
            "basicInfo": {"desc": "", "id": elem_id, "name": ""},
            "cornerMark": "",
            "elementType": elem_type,
            "icon": "",
        },
        "pageInfo": {"num": 20, "start": start},
        "sceneId": 0,
        "category2Selects": [{
            "selectDetail": {"desc": "", "id": 0, "name": ""},
            "selectType": 0,
        }],
        "sortConditions": [{"sortType": 0, "sortValue": sort}],
        "filterConditions": filter_conditions,
    });
    let response = novel_http_json("/cgi-bin/category/detail", Some(&body), &[], 12_000)?;
    let rows = response["book_list"].as_array().ok_or(BAD_RESPONSE)?;
    let mut seen = HashSet::new();
    let mut items = Vec::with_capacity(rows.len());
    for row in rows {
        let Some(book_id) = id_string(&row["book_id"]) else {
            continue;
        };
        if !seen.insert(book_id.clone()) {
            continue;
        }
        let basic = &row["basic_info"];
        let title = text(&basic["name"]).to_owned();
        if title.is_empty() {
            continue;
        }
        let author = text(&basic["owner"]).to_owned();
        let intro = text(&basic["summary"]).to_owned();
        let cover = normalize_cover(text(&basic["original_pic_url"]), text(&basic["pic_url"]));
        let mut tags = Vec::new();
        for candidate in [
            text(&basic["category_level2_name"]),
            text(&basic["category_level3_name"]),
        ] {
            if !candidate.is_empty() && !tags.iter().any(|t| t == candidate) {
                tags.push(candidate.to_owned());
            }
        }
        for part in text(&basic["tag"]).split('|').map(str::trim) {
            if !part.is_empty() && !tags.iter().any(|t| t == part) {
                tags.push(part.to_owned());
            }
        }
        let status = creation_status_from_bool(&basic["is_finished"]);
        let word_number = number(&basic["content_size"]).unwrap_or(0);
        let score = score_value(&row["feature_info"]["book_score"]);
        let read_count = number(&row["feature_info"]["read_uv"])
            .filter(|&uv| uv > 0)
            .map(|uv| uv.to_string());
        items.push(book_json(
            book_id,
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
        ));
    }
    let next_cursor = (response["next_page"] == true && !items.is_empty())
        .then(|| (start + 20).to_string());
    Ok(json!({
        "items": items,
        "nextCursor": next_cursor,
        "filters": category_filters_for_gender(gender),
    }))
}
