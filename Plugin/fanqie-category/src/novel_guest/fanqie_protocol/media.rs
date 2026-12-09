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
    collect(section, kind, 12, &mut HashSet::new(), &mut cards);
    cards
}

fn collect(
    node: &Value,
    kind: &str,
    depth: usize,
    seen: &mut HashSet<String>,
    cards: &mut Vec<Value>,
) {
    if depth == 0 || cards.len() >= 120 {
        return;
    }
    if let Some(entries) = node.as_array() {
        for entry in entries {
            collect(entry, kind, depth - 1, seen, cards);
        }
        return;
    }
    if !node.is_object() {
        return;
    }
    if let Some((id, card)) = series_card(node, kind) {
        if seen.insert(id) {
            cards.push(card);
        }
    }
    for key in [
        "cell_data",
        "cell_view",
        "video_data",
        "video_view_data",
        "items",
        "data",
    ] {
        if let Some(child) = node.get(key) {
            collect(child, kind, depth - 1, seen, cards);
        }
    }
}

fn series_card(row: &Value, kind: &str) -> Option<(String, Value)> {
    if row["disable_play"] == true || integer(&row["disable_play"]) == Some(1) {
        return None;
    }
    let detail = &row["video_detail"];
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
