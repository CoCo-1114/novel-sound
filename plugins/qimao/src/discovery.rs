use std::collections::{BTreeMap, HashSet};

use serde_json::{json, Value};

use crate::{qimao, SourceResult};

const RANK_ID: &str = "novel";
const BOARDS: [(&str, &str); 4] = [
    ("rec_list", "推荐榜"),
    ("must_read_list", "必读榜"),
    ("craft_list", "匠心榜"),
    ("reward_value_list", "礼物榜"),
];
const CHANNELS: [(&str, &str, &str, usize); 8] = [
    ("recommended", "男生推荐", "1", 0),
    ("girl-recommended", "女生推荐", "2", 0),
    ("boy-must-read", "男生必读", "1", 1),
    ("girl-must-read", "女生必读", "2", 1),
    ("boy-craft", "男生匠心", "1", 2),
    ("girl-craft", "女生匠心", "2", 2),
    ("boy-gifts", "男生礼物", "1", 3),
    ("girl-gifts", "女生礼物", "2", 3),
];

pub(crate) fn metadata() -> Value {
    let channels: Vec<_> = CHANNELS
        .iter()
        .map(|(id, title, _, _)| json!({"id": id, "title": title, "kind": "book"}))
        .collect();
    json!({
        "sourceId": "qimao",
        "apiVersion": 1,
        "capabilities": {"home": 1, "rankings": 1, "chapterReviews": 1, "commentReplies": 1},
        "channels": channels,
        "searchFilters": [
            {"id": "score", "title": "评分不限", "field": "score", "options": [
                {"id": "nine", "title": "9 分及以上", "min": 9},
                {"id": "eight", "title": "8 分及以上", "min": 8}
            ]},
            {"id": "status", "title": "状态不限", "field": "creationStatus", "options": [
                {"id": "ongoing", "title": "连载中", "min": 1, "max": 2},
                {"id": "completed", "title": "已完结", "min": 2, "max": 3}
            ]},
            {"id": "length", "title": "字数不限", "field": "wordNumber", "options": [
                {"id": "short", "title": "50 万字以下", "max": 500_000},
                {"id": "medium", "title": "50–100 万字", "min": 500_000, "max": 1_000_000},
                {"id": "long", "title": "100 万字及以上", "min": 1_000_000}
            ]}
        ]
    })
}

pub(crate) fn home(channel: &str) -> SourceResult<Value> {
    let (_, _, tab, board) = CHANNELS
        .iter()
        .find(|(id, _, _, _)| *id == channel)
        .ok_or((404, "七猫首页栏目不存在"))?;
    let books = board_books(tab, BOARDS[*board].0)?;
    let mut result = json!({
        "items": books.iter().map(|entry| &entry.book).collect::<Vec<_>>(),
        "nextCursor": null,
    });
    if !books.is_empty() {
        let mut preview = rank_catalog();
        preview["algo"] = json!(board + 1);
        preview["categoryId"] = json!(if *tab == "1" { 0 } else { 1 });
        preview["entries"] = json!(rank_entries(&books));
        result["rankPreview"] = preview;
    }
    Ok(result)
}

pub(crate) fn rank_catalog() -> Value {
    let tabs: Vec<_> = BOARDS
        .iter()
        .enumerate()
        .map(|(index, (_, name))| json!({"name": name, "algo": index + 1}))
        .collect();
    json!({
        "rankId": RANK_ID, "tabs": tabs,
        "categories": [{"name": "男生榜", "id": 0}, {"name": "女生榜", "id": 1}],
    })
}

pub(crate) fn rank_board(rank_id: &str, query: &str) -> SourceResult<Value> {
    if rank_id != RANK_ID {
        return Err((404, "七猫排行榜不存在"));
    }
    let params: BTreeMap<_, _> = form_urlencoded::parse(query.as_bytes()).collect();
    let algo = match params.get("algo") {
        None => 1,
        Some(value) => value.parse::<usize>().map_err(|_| (400, "七猫榜单无效"))?,
    };
    let (board, _) = algo
        .checked_sub(1)
        .and_then(|index| BOARDS.get(index))
        .ok_or((400, "七猫榜单无效"))?;
    let tab = match params.get("categoryId").map(|value| value.as_ref()) {
        None | Some("0") => "1",
        Some("1") => "2",
        _ => return Err((400, "七猫榜单分类无效")),
    };
    let offset = match params.get("offset") {
        None => 0,
        Some(value) => value
            .parse::<usize>()
            .map_err(|_| (400, "七猫榜单偏移无效"))?,
    };
    if offset > 0 {
        return Ok(json!({"entries": [], "hasMore": false}));
    }
    let books = board_books(tab, board)?;
    Ok(json!({"entries": rank_entries(&books), "hasMore": false}))
}

fn rank_entries(books: &[RankedBook]) -> Vec<Value> {
    books
        .iter()
        .enumerate()
        .map(|(index, entry)| {
            let book = &entry.book;
            let status = if book["creationStatus"] == 2 {
                0
            } else {
                book["creationStatus"].as_i64().unwrap_or(-1)
            };
            json!({
                "position": index + 1, "id": book["bookId"], "title": book["title"],
                "cover": book["coverUrl"], "author": book["author"], "abstract": book["intro"],
                "category": book["tags"][0], "creationStatus": status,
                "wordNumber": book["wordNumber"], "kind": "book", "tags": entry.rank_tags,
            })
        })
        .collect()
}

struct RankedBook {
    book: Value,
    rank_tags: Vec<String>,
}

fn board_books(tab: &str, board: &str) -> SourceResult<Vec<RankedBook>> {
    let rows = qimao::leader_board(tab, board)?;
    let mut seen = HashSet::new();
    let items = rows
        .iter()
        .filter_map(|row| {
            let mut book = qimao::book_item(row, false)?;
            if !seen.insert(book["bookId"].as_str()?.to_owned()) {
                return None;
            }
            if !book["coverUrl"]
                .as_str()
                .is_some_and(|url| url.starts_with("https://cdn.wtzw.com/"))
            {
                book["coverUrl"] = Value::Null;
            }
            let subtitle = qimao::text(&row["sub_title"]);
            let mut genres = Vec::new();
            for part in subtitle.split(['・', '·']).map(str::trim) {
                match part {
                    "完结" | "已完结" => book["creationStatus"] = json!(2),
                    "连载" | "连载中" => book["creationStatus"] = json!(1),
                    _ if part.is_empty() => {}
                    _ => {
                        if let Some(words) = word_count(part) {
                            book["wordNumber"] = json!(words);
                        } else {
                            genres.push(part);
                        }
                    }
                }
            }
            if !genres.is_empty() {
                book["tags"] = json!(genres);
            }
            let rank_tags = std::iter::once(qimao::text(&row["heat_number"]))
                .chain(
                    row["read_tags"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .map(qimao::text),
                )
                .filter(|tag| !tag.is_empty())
                .map(str::to_owned)
                .collect();
            Some(RankedBook { book, rank_tags })
        })
        .collect();
    Ok(items)
}

fn word_count(text: &str) -> Option<u64> {
    if let Some(value) = text.strip_suffix("万字") {
        let value = value.parse::<f64>().ok()?;
        return (value.is_finite() && value > 0.0).then_some((value * 10_000.0).round() as u64);
    }
    text.strip_suffix('字')?.parse().ok()
}
