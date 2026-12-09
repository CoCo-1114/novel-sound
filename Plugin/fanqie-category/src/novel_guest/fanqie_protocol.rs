//! Adapt the provider's novel responses to the app's published JSON v1 protocol.

use std::{borrow::Cow, collections::HashMap};

use once_cell::sync::Lazy;
use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::endpoints::{content_util::process_full_content, Params, Server};
use crate::novel_profile::NovelPluginProfile;

mod comment_emoji;
mod discovery;
mod directory;
mod media;
mod reviews;

const MAX_OFFSET: u64 = 1_000_000;

pub(super) fn meta(mut base: Value) -> Value {
    base["bookstoreFeed"] = json!(false);
    for capability in [
        "searchCue",
        "hotSearch",
        "categories",
        "rankings",
        "author",
        "relatedWorks",
        "bookReviews",
        "commentReplies",
        "chapterReviews",
        "sourceParagraphIds",
        "adaptation",
    ] {
        base["capabilities"][capability] = json!(1);
    }
    if let Some(id) = option_env!("FQ_FANQIE_JSON_SOURCE_ID") {
        base["sourceId"] = json!(id);
    }
    base["channels"] = json!([
        {"id": "recommended", "title": "推荐"},
        {"id": "novels", "title": "小说"},
        {"id": "dramas", "title": "短剧", "kind": "video"},
        {"id": "animated", "title": "漫剧", "kind": "manju"},
        {"id": "comics", "title": "漫画", "kind": "manga"},
        {"id": "audiobooks", "title": "听书", "kind": "audio"},
    ]);
    base
}

pub(super) async fn request(server: &Server, path: &str, query: &str) -> (u16, Value) {
    let Some(rest) = path.strip_prefix("/v1/") else {
        return super::failure(404, "书源接口不存在");
    };
    let path: Vec<_> = rest.split('/').collect();
    let params = Params::parse(query);
    if let ["home", channel @ ("recommended" | "novels" | "dramas" | "animated" | "comics" | "audiobooks")] =
        path.as_slice()
    {
        return match home(server, channel, &params).await {
            Ok(body) => (200, body),
            Err(response) => response,
        };
    }
    let result = match path.as_slice() {
        ["search"] => match offset(&params) {
            Some(offset) => search(server, &params, offset).await,
            None => Err(super::failure(400, "无效的分页游标")),
        },
        ["search", "cue"] => discovery::cue(server).await,
        ["search", "hot"] => discovery::hot(server).await,
        ["categories"] => discovery::categories(server, &params).await,
        ["category-results"] => discovery::category_results(server, &params).await,
        ["rankings"] => discovery::rank_catalog(server).await,
        ["rankings", id] if book_id(id) => discovery::rank_page(server, id, &params).await,
        ["authors", id] if crate::novel_profile::valid_novel_id(id) => {
            discovery::author(server, id).await
        }
        ["books", id, "related"] if book_id(id) => discovery::related(server, id).await,
        ["books", id, "adaptation"] if book_id(id) => adaptation(server, id).await,
        ["books", id, "reviews"] if book_id(id) => reviews::book(server, id, &params).await,
        ["books", id, "reviews", comment, "replies"] if book_id(id) && book_id(comment) => {
            reviews::replies(server, id, None, comment, &params).await
        }
        ["books", id, "chapters", chapter, "reviews"] if book_id(id) && book_id(chapter) => {
            reviews::ideas(server, chapter).await
        }
        ["books", id, "chapters", chapter, "paragraphs", index, "reviews"]
            if book_id(id) && book_id(chapter) =>
        {
            reviews::paragraph(server, id, chapter, index, &params).await
        }
        ["books", id, "chapters", chapter, "reviews", comment, "replies"]
            if book_id(id) && book_id(chapter) && book_id(comment) =>
        {
            reviews::replies(server, id, Some(chapter), comment, &params).await
        }
        ["books", id] if book_id(id) => detail(server, id).await,
        ["books", id, "chapters"] if book_id(id) => match offset(&params) {
            Some(offset) => directory::load(server, id, offset as usize).await,
            None => Err(super::failure(400, "无效的分页游标")),
        },
        ["books", book, "chapters", chapter] if book_id(book) && book_id(chapter) => {
            chapter_content(server, book, chapter).await
        }
        _ => return super::failure(404, "书源接口不存在"),
    };
    match result {
        Ok(body) => (200, body),
        Err(response) => response,
    }
}

type SourceResult = Result<Value, (u16, Value)>;

async fn fetch(server: &Server, path: &str, params: &[(&str, &str)]) -> SourceResult {
    let query = url::form_urlencoded::Serializer::new(String::new())
        .extend_pairs(params)
        .finish();
    let (status, response) =
        super::native_request(server, NovelPluginProfile::Fanqie, path, &query).await;
    checked_response(status, response)
}

// These parameters are constructed from bookmall responses, not from raw API queries.
async fn fetch_bookstore(server: &Server, path: &str, params: &[(&str, &str)]) -> SourceResult {
    let query = Params::from_pairs(
        params
            .iter()
            .map(|&(key, value)| (key.to_owned(), value.to_owned()))
            .collect(),
    );
    let (status, response) = super::dispatch_native(server, path, &query).await;
    checked_response(status, response)
}

fn checked_response(status: u16, response: Value) -> SourceResult {
    if status != 200 {
        return Err((status, response));
    }
    if integer(&response["code"]).is_some_and(|code| code != 0 && code != 200) {
        return Err(super::failure(502, "书源返回了错误"));
    }
    Ok(response)
}

async fn search(server: &Server, params: &Params, offset: u64) -> SourceResult {
    let query = params.get_str("q");
    let query = query.trim();
    if query.is_empty() || query.len() > 768 {
        return Err(super::failure(400, "请输入书名或作者"));
    }
    search_books(server, query, offset).await
}

async fn search_books(server: &Server, query: &str, offset: u64) -> SourceResult {
    let response = fetch(
        server,
        "/api/v1/search",
        &[("query", query), ("offset", &offset.to_string())],
    )
    .await?;
    let body = payload(&response);
    let tab = rows(&body["search_tabs"])
        .iter()
        .find(|tab| integer(&tab["tab_type"]) == Some(3));
    let items = tab
        .map(|tab| collect_books(&tab["data"], 4))
        .unwrap_or_default();
    let next = tab
        .and_then(|tab| next_offset(tab, offset))
        .map(|next| next.to_string());
    Ok(json!({"items": items, "nextCursor": next}))
}

async fn detail(server: &Server, id: &str) -> SourceResult {
    let response = fetch(server, &format!("/api/v1/books/{id}/detail"), &[]).await?;
    let data = payload(&response);
    book(data)
        .filter(|value| value["bookId"] == id)
        .ok_or_else(|| super::failure(404, "未找到该书籍"))
}

async fn adaptation(server: &Server, id: &str) -> SourceResult {
    let response = fetch(server, &format!("/api/v1/books/{id}/video-match"), &[]).await?;
    Ok(adaptation_result(payload(&response)))
}

fn adaptation_result(data: &Value) -> Value {
    let series = text(data, &["match_video_id"]);
    if !book_id(&series) {
        return json!({"seriesId": "", "chapters": []});
    }

    let last_chapter = text(data, &["novel_match_max_item_id"]);
    let chapters: Vec<_> = data["NovelToVideoMap"]
        .as_object()
        .into_iter()
        .flatten()
        .filter(|(chapter, _)| book_id(chapter))
        .filter_map(|(chapter, entries)| {
            rows(entries).iter().find_map(|entry| {
                let mapped_series = text(entry, &["series_id"]);
                let video = text(entry, &["video_id"]);
                (book_id(&mapped_series) && book_id(&video)).then(|| {
                    json!({"chapterId": chapter, "seriesId": mapped_series, "videoId": video})
                })
            })
        })
        .collect();
    let mut result = json!({"seriesId": series, "chapters": chapters});
    if book_id(&last_chapter) {
        result["lastMatchedChapterId"] = json!(last_chapter);
    }
    result
}

async fn chapter_content(server: &Server, book: &str, id: &str) -> SourceResult {
    let response = fetch(server, &format!("/api/v1/chapters/{id}"), &[]).await?;
    let data = payload(&response);
    let returned_book = text(&data["novel_data"], &["book_id", "bookId"]);
    if !returned_book.is_empty() && returned_book != book {
        return Err(super::failure(404, "书源返回了其他书籍的章节"));
    }
    let blocks = chapter_blocks(data["content"].as_str().unwrap_or_default());
    if blocks.is_empty() {
        return Err(super::failure(404, "书源未返回正文"));
    }
    Ok(json!({"blocks": blocks, "illustrationsChecked": true}))
}

#[derive(Default, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct HomeCursor {
    offset: u64,
    #[serde(default)]
    session: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    cell_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    template: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    tail: Option<HomeCellCursor>,
}

#[derive(Deserialize, Serialize)]
struct HomeCellCursor {
    id: String,
    offset: u64,
}

#[derive(Clone, Copy)]
struct TabPlacement {
    index: usize,
    template: Option<u64>,
}

static BOOKSTORE_TABS: Lazy<std::sync::Mutex<HashMap<u64, TabPlacement>>> =
    Lazy::new(|| std::sync::Mutex::new(HashMap::new()));

fn tab_placement(tab: u64) -> Option<TabPlacement> {
    BOOKSTORE_TABS.lock().ok()?.get(&tab).copied()
}

fn tab_has_cells(tab: &Value) -> bool {
    tab["cell_data"].is_array() || tab["video_view_data"].is_array()
}

fn select_home_tab(data: &Value, tab: u64) -> Option<(usize, &Value)> {
    let tabs = data["tab_item"].as_array()?;
    let requested = |row: &Value| integer(&row["tab_type"]) == Some(tab);
    let selected = integer(&data["tab_index"])
        .and_then(|i| usize::try_from(i).ok())
        .and_then(|i| tabs.get(i).filter(|row| requested(row)).map(|row| (i, row)));
    selected
        .filter(|(_, row)| tab_has_cells(row))
        .or_else(|| {
            tabs.iter()
                .enumerate()
                .find(|(_, row)| requested(row) && tab_has_cells(row))
        })
        .or(selected)
        .or_else(|| tabs.iter().enumerate().find(|(_, row)| requested(row)))
}

async fn bookstore_section(server: &Server, tab: u64, cursor: &HomeCursor) -> SourceResult {
    let mut placement = tab_placement(tab).unwrap_or(TabPlacement {
        index: 0,
        template: None,
    });
    let tab_type = tab.to_string();
    let offset = cursor.offset.to_string();
    for attempt in 0..2 {
        let index = placement.index.to_string();
        let template = cursor
            .template
            .or(placement.template)
            .map(|value| value.to_string());
        let mut params = vec![
            ("tab_type", tab_type.as_str()),
            ("tab_index", index.as_str()),
            ("offset", offset.as_str()),
            ("session_id", cursor.session.as_str()),
            (
                "client_req_type",
                if cursor.offset == 0 { "3" } else { "2" },
            ),
        ];
        if let Some(template) = template.as_deref() {
            params.push(("client_template", template));
        }
        let response = fetch_bookstore(server, "/api/v1/recommend/homepage", &params).await?;
        let data = payload(&response);
        if !data["tab_item"].is_array()
            && tab_has_cells(data)
            && integer(&data["tab_type"]).is_none_or(|value| value == tab)
        {
            return Ok(data.clone());
        }
        let Some((actual_index, section)) = select_home_tab(data, tab) else {
            return Err(super::failure(502, "书城未返回所选频道，请下拉刷新"));
        };
        if cursor.offset == 0 && rows(&data["tab_item"]).len() > 1 {
            if let Ok(mut placements) = BOOKSTORE_TABS.lock() {
                for (i, row) in rows(&data["tab_item"]).iter().enumerate().rev() {
                    if let Some(id) = integer(&row["tab_type"]) {
                        placements.insert(
                            id,
                            TabPlacement {
                                index: i,
                                template: integer(&row["client_template"]),
                            },
                        );
                    }
                }
                placements.insert(
                    tab,
                    TabPlacement {
                        index: actual_index,
                        template: integer(&section["client_template"]),
                    },
                );
            }
        }
        if tab_has_cells(section) {
            return Ok(section.clone());
        }
        // The server can return only the catalogue when the selection moved.
        if attempt != 0 || actual_index == placement.index {
            return Err(super::failure(502, "书城未返回所选频道内容，请下拉刷新"));
        }
        placement = TabPlacement {
            index: actual_index,
            template: integer(&section["client_template"]),
        };
    }
    unreachable!("the last attempt returns its result")
}

fn home_feed_cell(section: &Value, tab: u64) -> Option<HomeCellCursor> {
    let types: &[u64] = match tab {
        2 => &[385, 338, 337],
        5 => &[337, 338],
        8 => &[506, 385],
        9 => &[187],
        _ => &[385],
    };
    fn find(row: &Value, types: &[u64], parent: Option<&str>, depth: u8) -> Option<HomeCellCursor> {
        let value = text(row, &["cell_id_str", "cell_id"]);
        let id = book_id(&value).then_some(value.as_str()).or(parent);
        if depth > 0 {
            if let Some(cell) = rows(&row["cell_data"])
                .iter()
                .rev()
                .find_map(|child| find(child, types, id, depth - 1))
            {
                return Some(cell);
            }
        }
        let id = id?;
        let kind = integer(&row["show_type"])?;
        let offset = integer(&row["next_offset"]).unwrap_or(0);
        (types.contains(&kind) && row["has_more"] != false && offset <= MAX_OFFSET).then(|| {
            HomeCellCursor {
                id: id.to_owned(),
                offset,
            }
        })
    }
    rows(&section["cell_data"])
        .iter()
        .rev()
        .find_map(|row| find(row, types, None, 3))
}

#[derive(Default, Clone)]
struct NovelHomeState {
    cell_id: Option<String>,
    session: String,
    filters: Vec<Value>,
}

static NOVEL_HOME_STATE: std::sync::Mutex<Option<NovelHomeState>> = std::sync::Mutex::new(None);

fn novel_feed_cell(section: &Value) -> Option<String> {
    home_feed_cell(section, 25).map(|cell| cell.id)
}

async fn novels_filtered_stream(
    server: &Server,
    cursor: &HomeCursor,
    home_filters: &discovery::ParsedHomeFilters,
) -> SourceResult {
    let cached = NOVEL_HOME_STATE.lock().ok().and_then(|guard| guard.clone());
    let mut cell_id = cursor
        .cell_id
        .clone()
        .or_else(|| cached.as_ref().and_then(|s| s.cell_id.clone()));
    let mut session = if !cursor.session.is_empty() {
        cursor.session.clone()
    } else {
        cached
            .as_ref()
            .map(|s| s.session.clone())
            .unwrap_or_default()
    };
    let mut cached_filters = cached
        .as_ref()
        .map(|s| s.filters.clone())
        .unwrap_or_default();

    if cell_id.is_none() {
        let section = bookstore_section(server, 25, &HomeCursor::default()).await?;
        cell_id = novel_feed_cell(&section);
        session = session_id(&section, &session).to_owned();
        cached_filters = discovery::novel_home_filters(&section);
        if let Ok(mut guard) = NOVEL_HOME_STATE.lock() {
            *guard = Some(NovelHomeState {
                cell_id: cell_id.clone(),
                session: session.clone(),
                filters: cached_filters.clone(),
            });
        }
    }

    let Some(cell_id) = cell_id else {
        return Err(super::failure(502, "书源未返回小说筛选流标识"));
    };

    let offset_str = cursor.offset.to_string();
    let change_type = if cursor.offset == 0 { "2" } else { "1" };
    let selected = home_filters.selected_items.join(",");
    let sub_selected = home_filters.sub_selected_items.join(",");
    let panel_selected = home_filters.panel_selected_items.join(",");
    let bg_selected = home_filters.background_selected_items.join(",");

    let mut pairs: Vec<(&str, &str)> = vec![
        ("cell_id", &cell_id),
        ("tab_type", "25"),
        ("offset", &offset_str),
        ("session_id", &session),
        ("client_req_type", "2"),
        ("unlimited_selector_change_type", change_type),
    ];
    if !selected.is_empty() {
        pairs.push(("selected_items", &selected));
    }
    if !sub_selected.is_empty() {
        pairs.push(("sub_selected_items", &sub_selected));
    }
    if !panel_selected.is_empty() {
        pairs.push(("panel_selected_items", &panel_selected));
    }
    if !bg_selected.is_empty() {
        pairs.push(("background_selected_items", &bg_selected));
    }

    let response = fetch(server, "/api/v1/recommend/series-feed", &pairs).await?;
    let page = payload(&response);
    let items = collect_books(page, 12);
    let next_session = session_id(page, &session).to_owned();
    let fresh_filters = discovery::novel_home_filters(page);
    let active_filters = if fresh_filters.is_empty() {
        cached_filters
    } else {
        fresh_filters
    };
    let next = next_offset(page, cursor.offset).map(|offset| {
        json!({
            "offset": offset,
            "cellId": cell_id,
            "session": next_session,
        })
        .to_string()
    });
    let mut body = json!({"items": items, "nextCursor": next});
    if !active_filters.is_empty() {
        body["filters"] = json!(active_filters);
    }
    Ok(body)
}

async fn home(server: &Server, channel: &str, params: &Params) -> SourceResult {
    let cursor = match params.get("cursor") {
        None => HomeCursor::default(),
        Some(raw) => serde_json::from_str::<HomeCursor>(raw)
            .ok()
            .filter(|cursor| {
                cursor.offset <= MAX_OFFSET
                    && cursor.session.len() <= 256
                    && cursor.cell_id.as_deref().is_none_or(book_id)
                    && cursor
                        .tail
                        .as_ref()
                        .is_none_or(|cell| book_id(&cell.id) && cell.offset <= MAX_OFFSET)
            })
            .ok_or_else(|| super::failure(400, "无效的首页游标，请下拉刷新"))?,
    };
    let filters = discovery::parse_home_filters(params.get("filters"))
        .map_err(|()| super::failure(400, "无效的首页筛选条件"))?;
    if !filters.is_empty() {
        if channel == "novels" {
            return novels_filtered_stream(server, &cursor, &filters).await;
        }
        return Err(super::failure(400, "此栏目不支持筛选条件"));
    }
    let (tab, kind) = match channel {
        "novels" => (25, None),
        "dramas" => (8, Some("video")),
        "animated" => (24, Some("manju")),
        "comics" => (9, Some("manga")),
        "audiobooks" => (5, Some("audio")),
        _ => (2, None),
    };
    if let Some(cell_id) = cursor.cell_id.as_deref() {
        return home_cell_page(server, tab, kind, cell_id, &cursor).await;
    }

    let section = bookstore_section(server, tab, &cursor).await?;
    let rank_preview = if channel == "recommended" && cursor.offset == 0 {
        discovery::home_rank_preview(&section)
    } else {
        None
    };
    let items = home_items(&section, kind, rank_preview.as_ref().map(|(card, _)| *card));
    let novel_filters = if channel == "novels" {
        let filters = discovery::novel_home_filters(&section);
        if cursor.offset == 0 {
            if let Ok(mut guard) = NOVEL_HOME_STATE.lock() {
                *guard = Some(NovelHomeState {
                    cell_id: novel_feed_cell(&section),
                    session: session_id(&section, &cursor.session).to_owned(),
                    filters: filters.clone(),
                });
            }
        }
        filters
    } else {
        Vec::new()
    };
    let next = home_next_cursor(&section, tab, cursor).map(|cursor| json!(cursor).to_string());
    let mut body = json!({"items": items, "nextCursor": next});
    if let Some((_, preview)) = rank_preview {
        body["rankPreview"] = preview;
    }
    if !novel_filters.is_empty() {
        body["filters"] = json!(novel_filters);
    }
    Ok(body)
}

fn home_items(section: &Value, kind: Option<&str>, excluded: Option<&Value>) -> Vec<Value> {
    match kind {
        Some(kind @ ("video" | "manju")) => media::series_cards(section, kind),
        _ => collect_catalog(section, 12, kind, excluded),
    }
}

fn home_next_cursor(section: &Value, tab: u64, previous: HomeCursor) -> Option<HomeCursor> {
    let session = session_id(section, &previous.session).to_owned();
    let template = integer(&section["client_template"]).or(previous.template);
    let tail = match section["bottom_unlimited"].as_bool() {
        Some(true) => home_feed_cell(section, tab),
        Some(false) => None,
        None => previous.tail,
    };
    if let Some(offset) = next_offset(section, previous.offset) {
        return Some(HomeCursor {
            offset,
            session,
            template,
            tail,
            ..HomeCursor::default()
        });
    }
    // The tail has its own offset, independent of the bookstore tab offset.
    let cell = tail.filter(|_| !session.is_empty())?;
    Some(HomeCursor {
        offset: cell.offset,
        session,
        template,
        cell_id: Some(cell.id),
        ..HomeCursor::default()
    })
}

async fn home_cell_page(
    server: &Server,
    tab: u64,
    kind: Option<&str>,
    cell_id: &str,
    cursor: &HomeCursor,
) -> SourceResult {
    let tab_type = tab.to_string();
    let offset = cursor.offset.to_string();
    let template = cursor.template.map(|value| value.to_string());
    let mut params = vec![
        ("cell_id", cell_id),
        ("tab_type", tab_type.as_str()),
        ("offset", offset.as_str()),
        ("session_id", cursor.session.as_str()),
        ("client_req_type", "2"),
        ("change_type", "0"),
        ("unlimited_selector_change_type", "1"),
    ];
    if let Some(template) = template.as_deref() {
        params.push(("client_template", template));
    }
    match tab {
        2 => params.push(("limit", "10")),
        9 => params.push(("limit", "20")),
        _ => {}
    }
    let response = fetch_bookstore(server, "/api/v1/recommend/series-feed", &params).await?;
    let page = payload(&response);
    let view = page["cell_view"]
        .as_object()
        .map(|_| &page["cell_view"])
        .ok_or_else(|| super::failure(502, "书城未返回推荐区块内容"))?;
    let next = next_offset(page, cursor.offset).map(|offset| {
        json!(HomeCursor {
            offset,
            cell_id: Some(cell_id.to_owned()),
            session: session_id(page, &cursor.session).to_owned(),
            template: cursor.template,
            ..HomeCursor::default()
        })
        .to_string()
    });
    Ok(json!({"items": home_items(view, kind, None), "nextCursor": next}))
}

fn session_id<'a>(page: &'a Value, previous: &'a str) -> &'a str {
    page["session_id"].as_str()
        .filter(|id| !id.is_empty() && id.len() <= 256)
        .unwrap_or(previous)
}

fn payload(response: &Value) -> &Value {
    response
        .get("data")
        .filter(|data| data.is_object())
        .unwrap_or(response)
}

fn offset(params: &Params) -> Option<u64> {
    match params.get("cursor") {
        None => Some(0),
        Some(value) => value
            .parse::<u64>()
            .ok()
            .filter(|value| *value <= MAX_OFFSET),
    }
}

fn next_offset(row: &Value, offset: u64) -> Option<u64> {
    if row["has_more"] == false {
        return None;
    }
    advancing_offset(row, offset)
}

fn advancing_offset(row: &Value, offset: u64) -> Option<u64> {
    integer(&row["next_offset"])
        .or_else(|| integer(&row["nextOffset"]))
        .filter(|value| *value > offset && *value <= MAX_OFFSET)
}

fn rows(data: &Value) -> &[Value] {
    data.as_array().map_or(&[], Vec::as_slice)
}

fn book_id(value: &str) -> bool {
    (1..=20).contains(&value.len())
        && value.bytes().all(|byte| byte.is_ascii_digit())
        && value.bytes().any(|byte| byte != b'0')
}

fn integer(value: &Value) -> Option<u64> {
    value.as_u64().or_else(|| value.as_str()?.parse().ok())
}

fn text(data: &Value, keys: &[&str]) -> String {
    keys.iter()
        .filter_map(|key| {
            let value = data.get(key)?;
            value
                .as_str()
                .map(|value| value.trim().to_string())
                .or_else(|| value.as_u64().map(|value| value.to_string()))
        })
        .find(|value| !value.is_empty())
        .unwrap_or_default()
}

fn cover_url(value: &str) -> Option<String> {
    let url = url::Url::parse(value).ok()?;
    (url.scheme() == "https"
        && url.domain().is_some()
        && url.username().is_empty()
        && url.password().is_none())
    .then(|| url.into())
}

fn book_cover(value: &Value) -> Option<String> {
    if let Some(raw) = value.as_str() {
        let raw = raw.trim();
        if raw.starts_with("//") {
            return cover_url(&format!("https:{raw}"));
        }
        if let Some(path) = raw.strip_prefix("http://") {
            return cover_url(&format!("https://{path}"));
        }
        return cover_url(raw);
    }
    if let Some(urls) = value.as_array() {
        return urls.iter().find_map(book_cover);
    }
    ["url", "url_list"]
        .iter()
        .filter_map(|key| value.get(*key))
        .find_map(book_cover)
}

fn book_author_id(data: &Value) -> String {
    let user_id = text(&data["author_info"], &["user_id"]);
    let author_id = text(data, &["author_id"]);
    // The book API can prefix a novel author's user ID with `2_`.
    let novel_author_id = author_id.strip_prefix("2_").unwrap_or(&author_id);
    for id in [user_id.as_str(), novel_author_id] {
        if crate::novel_profile::valid_novel_id(id) && id.bytes().any(|digit| digit != b'0') {
            return id.to_owned();
        }
    }
    String::new()
}

fn book(data: &Value) -> Option<Value> {
    let id = text(data, &["book_id_str", "book_id", "bookId"]);
    let title = text(data, &["book_name", "raw_book_name", "title"]);
    if !book_id(&id) || title.is_empty() {
        return None;
    }
    let cover = ["detail_page_thumb_url", "thumb_url", "cover_url", "cover"]
        .iter()
        .find_map(|key| book_cover(&data[*key]));
    let tags: Vec<_> = rows(&data["category_tags"])
        .iter()
        .map(|tag| text(tag, &["category_name", "name"]))
        .filter(|tag| !tag.is_empty())
        .collect();
    let score = text(data, &["score", "book_score"])
        .parse::<f64>()
        .ok()
        .filter(|score| *score > 0.0 && *score <= 10.0);
    let mut author = text(data, &["author", "author_name"]);
    if author.is_empty() {
        author = text(&data["author_info"], &["user_name"]);
    }
    Some(json!({
        "bookId": id,
        "title": title,
        "author": author,
        "authorId": book_author_id(data),
        "intro": text(data, &["abstract","intro","book_abstract_v2"]),
        "coverUrl": cover,
        "tags":tags,
        "score":score,
        "creationStatus":integer(&data["creation_status"]),
        "wordNumber":integer(&data["word_number"]),
        "readCount":text(data, &["read_count", "read_count_text"]),
    }))
}

#[cfg(test)]
mod author_tests {
    use super::*;

    #[test]
    fn book_uses_the_author_profile_identity_and_name() {
        let detail = book(&json!({
            "book_id": "123",
            "book_name": "测试书籍",
            "author_id": "2_456",
            "author_info": {"user_id": 7195859804600931643_u64, "user_name": "作者"},
        }))
        .unwrap();
        assert_eq!(detail["author"], "作者");
        assert_eq!(detail["authorId"], "7195859804600931643");
    }

    #[test]
    fn book_recognizes_only_novel_author_ids_as_a_fallback() {
        for (author_id, expected) in [
            ("7195859804600931643", "7195859804600931643"),
            ("2_7195859804600931643", "7195859804600931643"),
            ("1_7195859804600931643", ""),
            ("2_other", ""),
            ("2_0", ""),
            ("", ""),
        ] {
            assert_eq!(
                book_author_id(&json!({"author_id": author_id, "author_info": {"user_id": 0}})),
                expected,
            );
        }
    }
}

fn collect_books(value: &Value, depth: usize) -> Vec<Value> {
    collect_catalog(value, depth, None, None)
}

fn collect_catalog(
    value: &Value,
    depth: usize,
    kind: Option<&str>,
    excluded: Option<&Value>,
) -> Vec<Value> {
    fn visit(
        value: &Value,
        depth: usize,
        kind: Option<&str>,
        excluded: Option<&Value>,
        seen: &mut HashMap<String, usize>,
        output: &mut Vec<Value>,
    ) {
        if output.len() >= 120 || excluded.is_some_and(|card| std::ptr::eq(value, card)) {
            return;
        }
        if let Some(mut item) = match kind {
            Some(kind) => media::catalog_card(value, kind),
            None => book(value),
        } {
            let id = item["id"].as_str()
                .or_else(|| item["bookId"].as_str())
                .unwrap_or_default();
            if let Some(index) = seen.get(id) {
                if output[*index]["coverUrl"].is_null() {
                    output[*index]["coverUrl"] = item["coverUrl"].take();
                }
            } else {
                seen.insert(id.to_string(), output.len());
                output.push(item);
            }
        }
        if depth == 0 {
            return;
        }
        if let Some(items) = value.as_array() {
            for item in items {
                visit(item, depth - 1, kind, excluded, seen, output);
            }
        } else if let Some(fields) = value.as_object() {
            for (key, value) in fields {
                if matches!(
                    key.as_str(),
                    "book_data"
                        | "book_info"
                        | "data"
                        | "items"
                        | "books"
                        | "cells"
                        | "cell_list"
                        | "book_list"
                        | "bookshelf"
                        | "cell_data"
                        | "cell_view"
                        | "book"
                        | "content" | "audio_data" | "manga_data" | "comic_data" | "album_data"
                ) {
                    visit(value, depth - 1, kind, excluded, seen, output);
                }
            }
        }
    }

    let mut output = Vec::new();
    visit(value, depth, kind, excluded, &mut HashMap::new(), &mut output);
    output
}

#[cfg(test)]
mod adaptation_tests {
    use super::*;

    #[test]
    fn adaptation_preserves_series_and_valid_chapter_mappings() {
        let data = json!({
            "match_video_id": 123,
            "novel_match_max_item_id": "456",
            "NovelToVideoMap": {
                "456": [
                    {"series_id": 0, "video_id": "765"},
                    {"series_id": "789", "video_id": 987}
                ],
                "bad-chapter": [{"series_id": 123, "video_id": 321}],
                "654": [{"series_id": 123}]
            }
        });
        assert_eq!(
            adaptation_result(&data),
            json!({
                "seriesId": "123",
                "lastMatchedChapterId": "456",
                "chapters": [{"chapterId": "456", "seriesId": "789", "videoId": "987"}]
            })
        );
    }

    #[test]
    fn adaptation_accepts_series_without_chapters_and_explicit_no_match() {
        assert_eq!(
            adaptation_result(&json!({"match_video_id": "123"})),
            json!({"seriesId": "123", "chapters": []})
        );
        for data in [Value::Null, json!({"match_video_id": 0})] {
            assert_eq!(
                adaptation_result(&data),
                json!({"seriesId": "", "chapters": []})
            );
        }
    }
}

#[cfg(test)]
mod home_cover_tests {
    use super::*;

    #[test]
    fn pagination_stops_when_has_more_is_false() {
        let page = json!({"has_more": false, "next_offset": 12});
        assert_eq!(next_offset(&page, 0), None);
    }

    #[test]
    fn first_valid_cover_wins_and_duplicate_cards_can_supply_it() {
        let payload = json!({"items": [
            {"book_id": "1", "book_name": "先出现的书"},
            {"book_id": "2", "book_name": "另一本书", "thumb_url": "http://p3-reading-sign.fqnovelpic.com/b.jpg"},
            {"book_id": "1", "book_name": "重复项", "detail_page_thumb_url": "/relative", "thumb_url": {
                "url_list": ["file:///local", "//p3-novel-sign.byteimg.com/a.jpg?token=x"]
            }}
        ]});
        let items = collect_books(&payload, 4);
        assert_eq!(items.len(), 2);
        assert_eq!(items[0]["title"], "先出现的书");
        assert_eq!(items[0]["coverUrl"], "https://p3-novel-sign.byteimg.com/a.jpg?token=x");
        assert_eq!(items[1]["coverUrl"], "https://p3-reading-sign.fqnovelpic.com/b.jpg");
    }
}

static NON_CONTENT: Lazy<Regex> = Lazy::new(|| {
    Regex::new(r"(?is)<(?:head|header|footer|script|style)\b[^>]*>.*?</(?:head|header|footer|script|style)\s*>").unwrap()
});
static IMAGES: Lazy<Regex> = Lazy::new(|| Regex::new(r"(?is)<img\b[^>]*>").unwrap());
static PARAGRAPH_TAG: Lazy<Regex> = Lazy::new(|| {
    Regex::new(r#"(?is)<(/?)p(\s(?:[^>"']|"[^"]*"|'[^']*')*|/?)>"#).unwrap()
});
static PARAGRAPH_INDEX: Lazy<Regex> = Lazy::new(|| {
    Regex::new(r#"(?i)\sidx\s*=\s*(?:"([0-9]+)"|'([0-9]+)'|([0-9]+)(?:\s|/|$))"#).unwrap()
});
static IMAGE_ATTR: Lazy<Regex> = Lazy::new(|| {
    Regex::new(r#"(?i)(?:\s|^)(src|data-src|alt)\s*=\s*(?:"([^"]*)"|'([^']*)')"#).unwrap()
});
static ENTITY: Lazy<Regex> = Lazy::new(|| {
    Regex::new(r"&(?:amp|lt|gt|quot|apos|nbsp|#(?:x[0-9A-Fa-f]{1,6}|[0-9]{1,7}));").unwrap()
});

fn entities(raw: &str) -> Cow<'_, str> {
    if !raw.contains('&') {
        return Cow::Borrowed(raw);
    }
    ENTITY.replace_all(raw, |matched: &regex::Captures<'_>| {
        let raw = &matched[0];
        let decoded = match raw {
            "&amp;" => Some('&'),
            "&lt;" => Some('<'),
            "&gt;" => Some('>'),
            "&quot;" => Some('"'),
            "&apos;" => Some('\''),
            "&nbsp;" => Some(' '),
            _ => {
                let value = &raw[2..raw.len() - 1];
                value
                    .strip_prefix('x')
                    .map_or_else(
                        || value.parse::<u32>().ok(),
                        |hex| u32::from_str_radix(hex, 16).ok(),
                    )
                    .and_then(char::from_u32)
            }
        };
        decoded.map_or_else(|| raw.to_owned(), |ch| ch.to_string())
    })
}

fn chapter_blocks(raw: &str) -> Vec<Value> {
    let content = NON_CONTENT.replace_all(raw, "");
    let mut blocks = Vec::new();
    let mut start = 0;
    let mut index = None;
    for tag in PARAGRAPH_TAG.captures_iter(&content) {
        let whole = tag.get(0).unwrap();
        append_chapter_fragment(&content[start..whole.start()], index, &mut blocks);
        let attributes = &tag[2];
        // Headings, images and empty paragraphs do not change the numbering
        // the upstream comment service uses for <p idx="...">.
        index = if tag[1].is_empty() && !attributes.trim_end().ends_with('/') {
            PARAGRAPH_INDEX.captures(attributes).and_then(|matched| {
                matched.iter().skip(1).flatten().next()?.as_str().parse().ok()
            })
        } else {
            None
        };
        start = whole.end();
    }
    append_chapter_fragment(&content[start..], index, &mut blocks);
    blocks
}

fn append_chapter_fragment(content: &str, mut index: Option<u32>, blocks: &mut Vec<Value>) {
    let mut paragraphs = |text: &str, blocks: &mut Vec<Value>| {
        let text = if text.contains('<') || text.contains("&amp;x") {
            Cow::Owned(process_full_content(text))
        } else {
            Cow::Borrowed(text)
        };
        for paragraph in text.lines() {
            let decoded = entities(paragraph);
            let value = decoded.trim();
            if !value.is_empty() {
                let mut block = json!({"type": "paragraph", "text": value});
                if let Some(index) = index.take() {
                    block["paraIndex"] = json!(index);
                }
                blocks.push(block);
            }
        }
    };
    if !content.contains('<') {
        paragraphs(content, blocks);
        return;
    }
    let mut start = 0;
    for image in IMAGES.find_iter(content) {
        paragraphs(&content[start..image.start()], blocks);
        let mut image_url = None;
        let mut alt = String::new();
        for capture in IMAGE_ATTR.captures_iter(image.as_str()) {
            let value = capture
                .get(2)
                .or_else(|| capture.get(3))
                .map_or("", |entry| entry.as_str());
            if capture[1].eq_ignore_ascii_case("alt") {
                alt = entities(value).into_owned();
            } else if image_url.is_none() {
                image_url = cover_url(&entities(value));
            }
        }
        if let Some(url) = image_url {
            blocks.push(json!({"type":"image","url":url,"alt":alt}));
        }
        start = image.end();
    }
    paragraphs(&content[start..], blocks);
}

#[cfg(test)]
mod chapter_block_tests {
    use super::*;

    #[test]
    fn paragraph_ids_survive_headings_empty_paragraphs_and_inline_images() {
        let blocks = chapter_blocks(concat!(
            r#"<h1 idx="10000">第一章</h1><p idx="0">第一段<br/>续行</p>"#,
            r#"<p idx="2"/><p idx="3">&nbsp;</p>"#,
            r#"<p idx='5'><img src="https://p3-novel-sign.byteimg.com/1.jpg"/>配图正文</p>"#,
            r#"<p>无编号</p><p idx=9>后续正文</p>"#,
        ));
        assert_eq!(json!(blocks), json!([
            {"type": "paragraph", "text": "第一章"},
            {"type": "paragraph", "text": "第一段", "paraIndex": 0},
            {"type": "paragraph", "text": "续行"},
            {"type": "image", "url": "https://p3-novel-sign.byteimg.com/1.jpg", "alt": ""},
            {"type": "paragraph", "text": "配图正文", "paraIndex": 5},
            {"type": "paragraph", "text": "无编号"},
            {"type": "paragraph", "text": "后续正文", "paraIndex": 9},
        ]));
    }

    #[test]
    fn plain_and_tagged_fragments_preserve_line_and_entity_handling() {
        let blocks = chapter_blocks(concat!(
            "<p idx=7>\r\n  第一行\r\n\r\n第二行 &amp;x123;\n\n</p>",
            r#"<p idx='8'><em>第三行 &lt;&gt;</em><br />续行&#x3002;</p>"#,
        ));
        assert_eq!(json!(blocks), json!([
            {"type": "paragraph", "text": "第一行", "paraIndex": 7},
            {"type": "paragraph", "text": "第二行 &x123;"},
            {"type": "paragraph", "text": "第三行 <>", "paraIndex": 8},
            {"type": "paragraph", "text": "续行。"},
        ]));
    }
}
