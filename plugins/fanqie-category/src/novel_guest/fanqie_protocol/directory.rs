use std::{
    cell::RefCell,
    collections::VecDeque,
    fmt,
    marker::PhantomData,
    ops::Range,
    rc::Rc,
    time::{Duration, Instant},
};

use memchr::memmem::Finder;
use serde::{
    de::{value::MapAccessDeserializer, IgnoredAny, MapAccess, SeqAccess, Visitor},
    Deserialize, Deserializer,
};
use serde_json::{json, value::RawValue, Value};

use super::{book_id, integer, SourceResult};
use crate::{
    endpoints::{book::reading_directory, Server},
    novel_guest::failure,
    upstream::budget::{within, HTTP_REQUEST_TIMEOUT},
};

const PAGE_SIZE: usize = 300;
const CACHE_SIZE: usize = 2;
const CACHE_AGE: Duration = Duration::from_secs(60);

thread_local! {
    static DIRECTORIES: RefCell<VecDeque<DirectorySnapshot>> = const { RefCell::new(VecDeque::new()) };
}

struct DirectorySnapshot {
    book: String,
    fetched: Instant,
    directory: Rc<Directory>,
}

struct Directory {
    raw: Vec<u8>,
    rows: Vec<Range<usize>>,
}

pub(super) async fn load(server: &Server, book: &str, offset: usize) -> SourceResult {
    let directory = directory(server, book).await?;
    page(&directory, offset)
}

pub(super) async fn chapter_version(
    server: &Server,
    book: &str,
    chapter: &str,
) -> Result<String, (u16, Value)> {
    let directory = directory(server, book).await?;
    let chapter_id = Finder::new(chapter);
    let escaped_digit = Finder::new(br"\u003");
    for range in &directory.rows {
        // Numeric IDs can appear verbatim or as JSON Unicode escapes.
        let row = &directory.raw[range.clone()];
        if chapter_id.find(row).is_none() && escaped_digit.find(row).is_none() {
            continue;
        }
        if let Some(entry) = decode_entry(row)? {
            if entry.id == chapter {
                if !entry.version.is_empty() && entry.version.len() <= 128 {
                    return Ok(entry.version);
                }
                break;
            }
        }
    }
    Err(failure(404, "书源未返回此章节的版本信息"))
}

async fn directory(server: &Server, book: &str) -> Result<Rc<Directory>, (u16, Value)> {
    let cached = DIRECTORIES.with_borrow(|directories| {
        directories
            .iter()
            .find(|directory| directory.book == book && directory.fetched.elapsed() < CACHE_AGE)
            .map(|snapshot| Rc::clone(&snapshot.directory))
    });
    if let Some(cached) = cached {
        return Ok(cached);
    }

    let raw = match within(HTTP_REQUEST_TIMEOUT, reading_directory(&server.ctx, book)).await {
        Ok(Ok(raw)) => raw,
        Ok(Err(error)) => return Err(failure(error.status(), "书源请求失败")),
        Err(()) => return Err(failure(504, "书源请求超时")),
    };
    let directory = Rc::new(decode(raw)?);
    if directory.rows.len() > PAGE_SIZE {
        DIRECTORIES.with_borrow_mut(|directories| {
            directories.retain(|directory| {
                directory.book != book && directory.fetched.elapsed() < CACHE_AGE
            });
            if directories.len() == CACHE_SIZE {
                directories.pop_front();
            }
            directories.push_back(DirectorySnapshot {
                book: book.to_owned(),
                fetched: Instant::now(),
                directory: Rc::clone(&directory),
            });
        });
    }
    Ok(directory)
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct DirectoryPayload<'a> {
    code: Value,
    #[serde(borrow)]
    data: JsonObject<Box<DirectoryPayload<'a>>>,
    #[serde(borrow)]
    item_data_list: Option<Vec<&'a RawValue>>,
}

fn decode(raw: Vec<u8>) -> Result<Directory, (u16, Value)> {
    let mut root: DirectoryPayload =
        serde_json::from_slice(&raw).map_err(|_| failure(502, "书源目录格式无效"))?;
    if integer(&root.code).is_some_and(|code| code != 0 && code != 200) {
        return Err(failure(502, "书源返回了错误"));
    }
    let payload = root.data.0.take().map(|data| *data).unwrap_or(root);
    let items = payload
        .item_data_list
        .or_else(|| payload.data.0.and_then(|data| data.item_data_list))
        .ok_or_else(|| failure(502, "书源未返回目录"))?;
    // Keep offsets into the immutable response. Each page only decodes its own rows.
    let base = raw.as_ptr() as usize;
    let rows = items
        .into_iter()
        .map(|item| {
            let item = item.get();
            let start = item.as_ptr() as usize - base;
            start..start + item.len()
        })
        .collect();
    Ok(Directory { raw, rows })
}

fn page(directory: &Directory, offset: usize) -> SourceResult {
    let mut items = Vec::new();
    for (position, range) in directory.rows.iter().enumerate().skip(offset).take(PAGE_SIZE) {
        let Some(chapter) = decode_entry(&directory.raw[range.clone()])? else {
            continue;
        };
        let title = if chapter.title.is_empty() {
            format!("第 {} 章", position + 1)
        } else {
            chapter.title
        };
        items.push(json!({
            "chapterId": chapter.id,
            "title": title,
            "volumeName": chapter.volume,
            "version": chapter.version,
        }));
    }
    let next = offset + PAGE_SIZE;
    Ok(json!({
        "items": items,
        "nextCursor": (next < directory.rows.len()).then(|| next.to_string()),
    }))
}

struct DirectoryChapter {
    id: String,
    title: String,
    volume: String,
    version: String,
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct ChapterFields {
    item_id: Value,
    #[serde(rename = "itemId")]
    camel_item_id: Value,
    chapter_id: Value,
    title: Value,
    item_name: Value,
    chapter_name: Value,
    volume_name: Value,
    #[serde(rename = "volumeName")]
    camel_volume_name: Value,
    version: Value,
    item_version: Value,
    #[serde(rename = "itemVersion")]
    camel_item_version: Value,
}

fn decode_entry(raw: &[u8]) -> Result<Option<DirectoryChapter>, (u16, Value)> {
    let fields: JsonObject<ChapterFields> =
        serde_json::from_slice(raw).map_err(|_| failure(502, "书源目录格式无效"))?;
    Ok(fields.0.and_then(|fields| {
        let id = first_text([fields.item_id, fields.camel_item_id, fields.chapter_id]);
        book_id(&id).then(|| DirectoryChapter {
            id,
            title: first_text([fields.title, fields.item_name, fields.chapter_name]),
            volume: first_text([fields.volume_name, fields.camel_volume_name]),
            version: first_text([fields.version, fields.item_version, fields.camel_item_version]),
        })
    }))
}

fn first_text<const N: usize>(fields: [Value; N]) -> String {
    fields
        .into_iter()
        .filter_map(|value| match value {
            Value::String(value) if value.len() == value.trim().len() => Some(value),
            Value::String(value) => Some(value.trim().to_owned()),
            value => value.as_u64().map(|number| number.to_string()),
        })
        .find(|value| !value.is_empty())
        .unwrap_or_default()
}

// The provider may send non-object entries. Keep their positions for the
// cursor and fallback titles while skipping their values.
struct JsonObject<T>(Option<T>);

impl<T> Default for JsonObject<T> {
    fn default() -> Self {
        Self(None)
    }
}

impl<'de, T: Deserialize<'de>> Deserialize<'de> for JsonObject<T> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ObjectVisitor<T>(PhantomData<T>);

        impl<'de, T: Deserialize<'de>> Visitor<'de> for ObjectVisitor<T> {
            type Value = JsonObject<T>;

            fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
                formatter.write_str("a JSON value")
            }

            fn visit_map<A: MapAccess<'de>>(self, map: A) -> Result<Self::Value, A::Error> {
                T::deserialize(MapAccessDeserializer::new(map)).map(|value| JsonObject(Some(value)))
            }

            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                while seq.next_element::<IgnoredAny>()?.is_some() {}
                Ok(JsonObject(None))
            }

            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(JsonObject(None))
            }

            fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
                Ok(JsonObject(None))
            }

            fn visit_str<E>(self, _: &str) -> Result<Self::Value, E> {
                Ok(JsonObject(None))
            }

            fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
                Ok(JsonObject(None))
            }

            fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> {
                Ok(JsonObject(None))
            }

            fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
                Ok(JsonObject(None))
            }
        }

        deserializer.deserialize_any(ObjectVisitor(PhantomData))
    }
}
