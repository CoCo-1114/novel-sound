use std::{
    borrow::Cow,
    cell::RefCell,
    collections::{HashMap, HashSet},
};

use serde_json::{json, Value};

use crate::{
    upstream::{cover_url, json_get, text, timestamp, uint, valid_id},
    SourceResult,
};

pub(crate) type Query<'a> = HashMap<Cow<'a, str>, Cow<'a, str>>;

thread_local! {
    static HOME_MODULES: RefCell<Option<(u64, Value)>> = const { RefCell::new(None) };
    static LAST_ALBUM: RefCell<Option<(String, u64, Value)>> = const { RefCell::new(None) };
}
const PAGE_SIZE: u64 = 80;
const CHANNELS: &[(&str, &str, &str)] = &[
    ("updates", "连载更新", "26"),
    ("featured", "精选推荐", "29"),
    ("restored", "禁漫去码", "30"),
];
const FALLBACK_CATEGORIES: &[(&str, &str)] = &[
    ("最新A漫", "0"),
    ("同人", "doujin"),
    ("单本", "single"),
    ("短篇", "short"),
    ("其他类", "another"),
    ("韩漫", "hanman"),
    ("English Manga", "meiman"),
    ("Cosplay", "another_cosplay"),
    ("3D", "3D"),
    ("禁漫汉化组", "禁漫汉化组"),
];
const TOPICS: &[(&str, &[&str])] = &[
    (
        "主题A漫",
        &[
            "剧情向",
            "校园",
            "纯爱",
            "人妻",
            "师生",
            "近亲",
            "百合",
            "YAOI",
            "性转",
            "NTR",
            "伪娘",
            "痴女",
            "全彩",
            "女性向",
        ],
    ),
    (
        "角色/扮演",
        &[
            "萝莉",
            "御姐",
            "熟女",
            "正太",
            "巨乳",
            "贫乳",
            "女王",
            "教师",
            "女仆",
            "护士",
            "泳裝",
            "眼镜",
            "连裤袜",
            "其他制服",
            "兔女郎",
        ],
    ),
    (
        "特殊PLAY",
        &[
            "群交",
            "足交",
            "SM",
            "肛交",
            "阿黑颜",
            "药物",
            "扶他",
            "调教",
            "野外露出",
            "催眠",
            "自慰",
            "触手",
            "兽交",
        ],
    ),
    ("其他", &["CG集", "重口", "猎奇", "非H", "血腥暴力"]),
];

pub(crate) fn argument<'q>(query: &'q Query<'_>, key: &str) -> &'q str {
    query
        .get(key)
        .map(|value| value.as_ref())
        .unwrap_or_default()
}

fn page(query: &Query<'_>) -> u64 {
    argument(query, "cursor")
        .parse()
        .ok()
        .filter(|number: &u64| (1..=100_000).contains(number))
        .unwrap_or(1)
}

pub(crate) fn metadata() -> Value {
    let channels: Vec<_> = CHANNELS
        .iter()
        .map(|(id, title, _)| json!({"id": id, "title": title, "kind": "manga"}))
        .collect();
    json!({
        "sourceId": "jmcomic",
        "apiVersion": 1,
        "license": include_str!("../LICENSE"),
        "capabilities": {"mediaCatalog": 1, "home": 1, "categories": 1},
        "channels": channels,
        "searchFilters": [ordering_filter(false, true)],
    })
}

fn ordering_filter(category: bool, search: bool) -> Value {
    let options = if category {
        [
            ("mr", "最新"),
            ("tf", "最多爱心"),
            ("mv", "总排名"),
            ("mv_m", "月排名"),
        ]
    } else {
        [
            ("mr", "最新"),
            ("mv", "最多点阅"),
            ("mp", "最多图片"),
            ("tf", "最多爱心"),
        ]
    };
    let options: Vec<_> = options
        .into_iter()
        .map(|(id, title)| json!({"id": id, "title": title}))
        .collect();
    let mut filter = json!({"id": "ordering", "title": "排序", "options": options});
    if search {
        filter["categories"] = json!(["general", "manga"]);
    }
    filter
}

fn ordering(query: &Query<'_>, category: bool) -> &'static str {
    let filters: Value = serde_json::from_str(argument(query, "filters")).unwrap_or(Value::Null);
    match (category, text(&filters["ordering"])) {
        (_, "mv") => "mv",
        (_, "tf") => "tf",
        (true, "mv_m") => "mv_m",
        (false, "mp") => "mp",
        _ => "mr",
    }
}

fn id(value: &Value) -> Option<String> {
    let id = value
        .as_u64()
        .map(|id| id.to_string())
        .unwrap_or_else(|| text(value).to_owned());
    valid_id(&id).then_some(id)
}

fn strings(value: &Value) -> Vec<&str> {
    match value.as_array() {
        Some(values) => values
            .iter()
            .map(text)
            .filter(|part| !part.is_empty())
            .collect(),
        None => value
            .as_str()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .into_iter()
            .collect(),
    }
}

struct Comic<'a> {
    raw: &'a Value,
    id: String,
    name: &'a str,
    author: String,
    cover: String,
}

impl<'a> Comic<'a> {
    fn new(raw: &'a Value) -> Option<Self> {
        let id = id(&raw["id"])?;
        let name = text(&raw["name"]);
        if name.is_empty() {
            return None;
        }
        let author = strings(&raw["author"]).join(" / ");
        let cover = cover_url(raw, &id);
        Some(Self {
            raw,
            id,
            name,
            author,
            cover,
        })
    }

    fn card(&self) -> Value {
        json!({
            "id": self.id, "kind": "manga", "title": self.name, "coverUrl": self.cover,
            "author": self.author, "intro": text(&self.raw["description"])
        })
    }

    fn search_result(&self) -> Value {
        json!({
            "kind": "manga", "manga_id": self.id, "book_name": self.name, "author": self.author,
            "thumb_url": self.cover, "abstract": text(&self.raw["description"])
        })
    }
}

fn rows(data: &Value) -> SourceResult<&[Value]> {
    data.as_array()
        .or_else(|| data["content"].as_array())
        .map(Vec::as_slice)
        .ok_or((502, "上游作品列表格式无效"))
}

fn comics(data: &Value) -> SourceResult<Vec<Comic<'_>>> {
    let mut seen = HashSet::new();
    Ok(rows(data)?
        .iter()
        .filter_map(Comic::new)
        .filter(|comic| seen.insert(comic.id.clone()))
        .collect())
}

fn paginated(data: &Value, row_count: usize, current: u64) -> bool {
    let total = uint(&data["total"]);
    row_count != 0
        && current < 100_000
        && total.map_or(row_count as u64 >= PAGE_SIZE, |total| {
            current * PAGE_SIZE < total
        })
}

pub(crate) fn home(channel: &str, query: &Query<'_>) -> SourceResult<Value> {
    let &(_, _, module) = CHANNELS
        .iter()
        .find(|(id, _, _)| *id == channel)
        .ok_or((404, "首页栏目不存在"))?;
    if page(query) > 1 {
        return Ok(json!({"items": [], "nextCursor": null}));
    }
    let cached = HOME_MODULES.with_borrow(|cache| {
        cache
            .as_ref()
            .filter(|(until, _)| timestamp() < *until)
            .map(|(_, data)| data.clone())
    });
    let data = match cached {
        Some(data) => data,
        None => {
            let data = json_get("/promote", &[("page", "0")])?;
            rows(&data)?;
            HOME_MODULES.set(Some((timestamp() + 60, data.clone())));
            data
        }
    };
    let module = module.parse::<u64>().unwrap_or_default();
    let items = match rows(&data)?
        .iter()
        .find(|row| uint(&row["id"]) == Some(module) || uint(&row["filter_val"]) == Some(module))
    {
        Some(section) => comics(section)?.iter().map(Comic::card).collect::<Vec<_>>(),
        None => Vec::new(),
    };
    Ok(json!({"items": items, "nextCursor": null}))
}

fn search_id(keyword: &str) -> Option<&str> {
    let candidate = if keyword
        .get(..2)
        .is_some_and(|prefix| prefix.eq_ignore_ascii_case("jm"))
    {
        let suffix = keyword[2..].trim_start();
        let suffix = if suffix
            .get(..2)
            .is_some_and(|prefix| prefix.eq_ignore_ascii_case("id"))
        {
            &suffix[2..]
        } else {
            suffix
        };
        suffix
            .trim_start()
            .trim_start_matches([':', '：', '#', '-'])
            .trim()
    } else {
        keyword
    };
    valid_id(candidate).then_some(candidate)
}

fn text_search(keyword: &str, order: &str, current: u64) -> SourceResult<Value> {
    json_get(
        "/search",
        &[
            ("search_query", keyword),
            ("o", order),
            ("page", &current.to_string()),
        ],
    )
}

fn search_page(tab: i64, items: Vec<Value>, next: Option<u64>) -> Value {
    json!({"code": 0, "data": {"search_tabs": [{
        "title": if tab == 8 { "漫画" } else { "其他" }, "tab_type": tab,
        "has_more": next.is_some(), "next_offset": next.unwrap_or_default(), "data": items
    }]}})
}

pub(crate) fn search(query: &Query<'_>) -> SourceResult<Value> {
    let tab = argument(query, "tab_type").parse().unwrap_or(8);
    let keyword = argument(query, "query").trim();
    let current = argument(query, "offset").parse::<u64>().unwrap_or(0) / PAGE_SIZE + 1;
    if tab != 8 || keyword.is_empty() || current > 100_000 {
        return Ok(search_page(tab, vec![], None));
    }
    let album_result = |id: &str| match album(id) {
        Ok(album) => Ok(search_page(
            tab,
            Comic::new(&album)
                .iter()
                .map(Comic::search_result)
                .collect(),
            None,
        )),
        Err((404, _)) => Ok(search_page(tab, vec![], None)),
        Err(error) => Err(error),
    };
    if let Some(id) = search_id(keyword) {
        return if current == 1 {
            album_result(id)
        } else {
            Ok(search_page(tab, vec![], None))
        };
    }
    let data = text_search(keyword, ordering(query, false), current)?;
    if let Some(id) = id(&data["redirect_aid"]) {
        return if current == 1 {
            album_result(&id)
        } else {
            Ok(search_page(tab, vec![], None))
        };
    }
    let items: Vec<_> = comics(&data)?.iter().map(Comic::search_result).collect();
    let next = paginated(&data, items.len(), current).then_some(current * PAGE_SIZE);
    Ok(search_page(tab, items, next))
}

fn category_tile(group: &str, name: &str, selection: String) -> Value {
    json!({"name": name, "dim": group, "id": selection, "selection": selection})
}

fn upstream_categories() -> Vec<(String, String)> {
    let data = json_get("/categories", &[]).unwrap_or_default();
    let entries = data
        .as_array()
        .or_else(|| data["categories"].as_array())
        .or_else(|| data["content"].as_array());
    let mut seen = HashSet::new();
    let mut items: Vec<_> = entries
        .into_iter()
        .flatten()
        .filter_map(|row| {
            let name = [text(&row["title"]), text(&row["name"])]
                .into_iter()
                .find(|name| !name.is_empty())?;
            let code = [text(&row["slug"]), text(&row["code"])]
                .into_iter()
                .find(|code| !code.is_empty())
                .or_else(|| (uint(&row["id"]) == Some(0)).then_some("0"))?;
            (code.len() <= 80 && !code.chars().any(char::is_control) && seen.insert(code))
                .then(|| (name.to_owned(), code.to_owned()))
        })
        .collect();
    if items.is_empty() {
        items.extend(
            FALLBACK_CATEGORIES
                .iter()
                .map(|&(name, code)| (name.to_owned(), code.to_owned())),
        );
    }
    items
}

pub(crate) fn categories() -> Value {
    let categories: Vec<_> = upstream_categories()
        .iter()
        .map(|(name, code)| category_tile("类别", name, format!("category:{code}")))
        .collect();
    let mut groups = vec![json!({"name": "类别", "tiles": categories})];
    let mut tiles = categories;
    for &(group, topics) in TOPICS {
        let group_tiles: Vec<_> = topics
            .iter()
            .map(|topic| category_tile(group, topic, format!("topic:{topic}")))
            .collect();
        tiles.extend(group_tiles.iter().cloned());
        groups.push(json!({"name": group, "tiles": group_tiles}));
    }
    let dims: Vec<_> = groups
        .iter()
        .map(|group| json!({"name": group["name"], "value": group["name"]}))
        .collect();
    json!({"tabs": [{"name": "漫画", "value": "1"}], "dims": dims, "tiles": tiles, "groups": groups})
}

pub(crate) fn category_results(query: &Query<'_>) -> SourceResult<Value> {
    let selection = argument(query, "selection");
    let (mode, term) = selection.split_once(':').ok_or((400, "分类无效"))?;
    if term.is_empty() || term.len() > 80 || term.chars().any(char::is_control) {
        return Err((400, "分类无效"));
    }
    let current = page(query);
    let is_category = mode == "category";
    let order = ordering(query, is_category);
    let data = match mode {
        "category" => json_get(
            "/categories/filter",
            &[
                ("page", &current.to_string()),
                ("order", ""),
                ("c", term),
                ("o", order),
            ],
        )?,
        "topic" if TOPICS.iter().any(|(_, topics)| topics.contains(&term)) => {
            text_search(term, order, current)?
        }
        _ => return Err((400, "分类无效")),
    };
    if let Some(id) = id(&data["redirect_aid"]) {
        let item = if current == 1 {
            Comic::new(&album(&id)?).map(|comic| comic.card())
        } else {
            None
        };
        return Ok(
            json!({"items": item.into_iter().collect::<Vec<_>>(), "nextCursor": null,
            "filters": [ordering_filter(is_category, false)]}),
        );
    }
    let items: Vec<_> = comics(&data)?.iter().map(Comic::card).collect();
    let next = paginated(&data, items.len(), current).then(|| (current + 1).to_string());
    Ok(
        json!({"items": items, "nextCursor": next, "filters": [ordering_filter(is_category, false)]}),
    )
}

pub(crate) fn album(book: &str) -> SourceResult<Value> {
    if !valid_id(book) {
        return Err((400, "无效的漫画 ID"));
    }
    let cached = LAST_ALBUM.with_borrow(|cache| {
        cache
            .as_ref()
            .filter(|(id, until, _)| id == book && timestamp() < *until)
            .map(|(_, _, data)| data.clone())
    });
    if let Some(data) = cached {
        return Ok(data);
    }
    let data = json_get("/album", &[("id", book)])?;
    if Comic::new(&data).is_none_or(|comic| comic.id != book) {
        return Err((502, "作品详情与请求的漫画 ID 不一致"));
    }
    LAST_ALBUM.set(Some((book.to_owned(), timestamp() + 30, data.clone())));
    Ok(data)
}

fn chapters(data: &Value) -> SourceResult<Vec<(String, String)>> {
    let series = match data.get("series") {
        None | Some(Value::Null) => &[][..],
        Some(Value::Array(series)) => series.as_slice(),
        _ => return Err((502, "上游漫画目录格式无效")),
    };
    let mut seen = HashSet::new();
    let mut chapters = Vec::with_capacity(series.len());
    for chapter in series {
        let id = id(&chapter["id"]).ok_or((502, "上游目录缺少章节 ID"))?;
        if seen.insert(id.clone()) {
            chapters.push((
                uint(&chapter["sort"]).unwrap_or(u64::MAX),
                id,
                text(&chapter["name"]),
            ));
        }
    }
    if chapters.is_empty() {
        let id = id(&data["id"]).ok_or((502, "作品缺少 ID"))?;
        return Ok(vec![(id, "第一话".to_owned())]);
    }
    chapters.sort_by_key(|chapter| chapter.0);
    Ok(chapters
        .into_iter()
        .enumerate()
        .map(|(index, (_, id, name))| {
            (
                id,
                if name.is_empty() {
                    format!("第{}话", index + 1)
                } else {
                    name.to_owned()
                },
            )
        })
        .collect())
}

pub(crate) fn detail(book: &str, media: bool) -> SourceResult<Value> {
    let raw = album(book)?;
    let comic = Comic::new(&raw).ok_or((502, "上游作品详情格式无效"))?;
    let tags = strings(&raw["tags"]);
    let chapters = chapters(&raw)?;
    let last = chapters
        .last()
        .map(|(_, name)| name.as_str())
        .unwrap_or_default();
    let count = chapters.len();
    let intro = text(&raw["description"]);
    let likes = uint(&raw["likes"]);
    let views = uint(&raw["total_views"]);
    let mut sub_info = Vec::new();
    if let Some(likes) = likes {
        sub_info.push(format!("喜欢 {likes}"));
    }
    if let Some(views) = views {
        sub_info.push(format!("浏览 {views}"));
    }
    sub_info.push(format!("JMID {book}"));
    if media {
        return Ok(json!({"code": 0, "data": {
            "source": "jmcomic", "book_id": book, "book_name": comic.name, "author": comic.author,
            "abstract": intro, "thumb_url": comic.cover, "detail_page_thumb_url": comic.cover,
            "category": "漫画", "tags": tags, "serial_count": count,
            "last_chapter_title": last, "sub_info": sub_info.join(" · "),
            "read_count": views.map(|count| count.to_string())
        }}));
    }
    Ok(json!({
        "bookId": book, "title": comic.name, "author": comic.author, "intro": intro,
        "coverUrl": comic.cover, "tags": tags, "lastChapterTitle": last,
        "readCount": views.map(|count| count.to_string())
    }))
}

pub(crate) fn directory(book: &str, media: bool, query: &Query<'_>) -> SourceResult<Value> {
    if !valid_id(book) {
        return Err((400, "无效的漫画 ID"));
    }
    if !media && page(query) > 1 {
        return Ok(json!({"items": [], "nextCursor": null}));
    }
    let chapters = chapters(&album(book)?)?;
    if media {
        let items: Vec<_> = chapters
            .iter()
            .map(|(id, title)| json!({"item_id": id, "title": title, "volume_name": "目录"}))
            .collect();
        return Ok(json!({"code": 0, "data": {
            "chapterListWithVolume": [{"volume_name": "目录", "chapterList": items}]
        }}));
    }
    let items: Vec<_> = chapters
        .iter()
        .map(|(id, title)| json!({"chapterId": id, "title": title}))
        .collect();
    Ok(json!({"items": items, "nextCursor": null}))
}
