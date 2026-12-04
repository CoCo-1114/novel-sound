use std::collections::HashSet;

use serde_json::{json, Value};

use super::{book_cover, book_id, integer, text};
use crate::novel_profile::valid_video_id;

pub(super) fn catalog_card(row: &Value, kind: &str) -> Option<Value> {
    let id_keys: &[&str] = match kind {
        "manga" => &["manga_id", "comic_id", "book_id_str", "book_id"],
        "audio" => &[
            "audio_book_id",
            "audio_id",
            "album_id",
            "book_id_str",
            "book_id",
        ],
        _ => return None,
    };
    let id = text(row, id_keys);
    let title = text(row, &["book_name", "raw_book_name", "album_name", "title"]);
    if !book_id(&id) || title.is_empty() {
        return None;
    }
    let cover = [
        "detail_page_thumb_url",
        "thumb_url",
        "cover_url",
        "cover",
        "album_cover",
    ]
    .iter()
    .find_map(|key| book_cover(&row[*key]));
    Some(json!({
        "id": id,
        "kind": kind,
        "title": title,
        "coverUrl": cover,
        "author": text(row, &["author", "author_name", "speaker_name"]),
        "episodes": text(row, &["episode_cnt", "item_count", "chapter_count"]),
        "badge": text(row, &["badge", "tag"]),
        "intro": text(row, &["abstract", "intro", "book_abstract_v2"]),
    }))
}

/// Convert bookstore video cells into the JSON v1 cards consumed by the host.
pub(super) fn series_cards(section: &Value, kind: &str) -> Vec<Value> {
    let mut cards = Vec::new();
    collect(section, kind, false, 12, &mut HashSet::new(), &mut cards);
    cards
}

pub(super) fn search_series_cards(section: &Value, kind: &str) -> Vec<Value> {
    let mut cards = Vec::new();
    collect(section, kind, true, 12, &mut HashSet::new(), &mut cards);
    cards
}

pub(super) fn feed_cell(section: &Value) -> Option<String> {
    let cells = section["cell_data"].as_array()?;
    let id = |row: &Value| {
        let value = text(row, &["cell_id_str", "cell_id"]);
        book_id(&value).then_some(value)
    };
    cells
        .iter()
        .filter(|row| integer(&row["show_type"]) == Some(385))
        .find_map(id)
        .or_else(|| cells.iter().find_map(id))
}

fn collect(
    node: &Value,
    kind: &str,
    classify: bool,
    depth: usize,
    seen: &mut HashSet<String>,
    cards: &mut Vec<Value>,
) {
    if depth == 0 || cards.len() >= 120 {
        return;
    }
    if let Some(entries) = node.as_array() {
        for entry in entries {
            collect(entry, kind, classify, depth - 1, seen, cards);
        }
        return;
    }
    if !node.is_object() {
        return;
    }
    if let Some((id, card)) = series_card(node, kind, classify) {
        if seen.insert(id) {
            cards.push(card);
        }
    }
    for key in ["cell_data", "cell_view", "video_data", "items", "data"] {
        if let Some(child) = node.get(key) {
            collect(child, kind, classify, depth - 1, seen, cards);
        }
    }
}

fn series_card(row: &Value, kind: &str, classify: bool) -> Option<(String, Value)> {
    if row["disable_play"] == true || integer(&row["disable_play"]) == Some(1) {
        return None;
    }
    let detail = &row["video_detail"];
    if classify && (is_manju(row) || is_manju(detail)) != (kind == "manju") {
        return None;
    }
    let parts = [detail, row];
    let id = parts
        .iter()
        .map(|part| text(part, &["series_id_str", "series_id", "pseries_id"]))
        .find(|candidate| book_id(candidate))?;
    let title = parts
        .iter()
        .map(|part| text(part, &["series_title", "pseries_title", "title"]))
        .find(|candidate| !candidate.trim().is_empty())?;
    let episode = parts
        .iter()
        .map(|part| text(part, &["vid", "video_id", "item_id"]))
        .find(|candidate| valid_video_id(candidate));
    let image = parts.iter().find_map(|part| {
        ["series_cover", "cover", "thumb_url"]
            .iter()
            .find_map(|key| book_cover(&part[*key]))
    });
    let count = parts
        .iter()
        .find_map(|part| integer(&part["episode_cnt"]).or_else(|| integer(&part["episode_count"])));
    let intro = parts
        .iter()
        .map(|part| text(part, &["series_intro", "intro", "abstract"]))
        .find(|candidate| !candidate.trim().is_empty());
    let card = json!({
        "id": id,
        "seriesId": id,
        "episodeId": episode,
        "kind": kind,
        "title": title.trim(),
        "coverUrl": image,
        "episodes": count.map(|number| number.to_string()),
        "intro": intro,
    });
    Some((id, card))
}

fn is_manju(row: &Value) -> bool {
    fn has_tag(value: &Value) -> bool {
        match value {
            Value::String(text) => matches!(text.trim(), "漫剧" | "动态漫" | "动态漫画"),
            Value::Array(items) => items.iter().any(has_tag),
            Value::Object(_) => has_tag(&value["text"]),
            _ => false,
        }
    }
    integer(&row["genre"]) == Some(205)
        || ["tag_info", "cover_tag_info_list", "book_type_name", "type"]
            .iter()
            .any(|key| has_tag(&row[key]))
}
