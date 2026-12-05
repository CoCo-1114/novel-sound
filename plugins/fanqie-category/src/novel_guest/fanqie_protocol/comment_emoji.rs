use base64::{engine::general_purpose::STANDARD, Engine as _};
use serde_json::{Map, Value};

use crate::endpoints::comments::COMMENT_EMOJI_ALIASES;

// Order matches COMMENT_EMOJI_ALIASES and the official emoji asset numbers.
static ARTWORK: [&[u8]; COMMENT_EMOJI_ALIASES.len()] = [
    include_bytes!("comment_emoji_assets/emoji_01.webp"),
    include_bytes!("comment_emoji_assets/emoji_02.webp"),
    include_bytes!("comment_emoji_assets/emoji_03.webp"),
    include_bytes!("comment_emoji_assets/emoji_04.webp"),
    include_bytes!("comment_emoji_assets/emoji_05.webp"),
    include_bytes!("comment_emoji_assets/emoji_06.webp"),
    include_bytes!("comment_emoji_assets/emoji_07.webp"),
    include_bytes!("comment_emoji_assets/emoji_08.webp"),
    include_bytes!("comment_emoji_assets/emoji_09.webp"),
    include_bytes!("comment_emoji_assets/emoji_10.webp"),
    include_bytes!("comment_emoji_assets/emoji_11.webp"),
    include_bytes!("comment_emoji_assets/emoji_12.webp"),
    include_bytes!("comment_emoji_assets/emoji_13.webp"),
    include_bytes!("comment_emoji_assets/emoji_14.webp"),
    include_bytes!("comment_emoji_assets/emoji_15.webp"),
    include_bytes!("comment_emoji_assets/emoji_16.webp"),
    include_bytes!("comment_emoji_assets/emoji_17.webp"),
    include_bytes!("comment_emoji_assets/emoji_18.webp"),
    include_bytes!("comment_emoji_assets/emoji_19.webp"),
    include_bytes!("comment_emoji_assets/emoji_20.webp"),
    include_bytes!("comment_emoji_assets/emoji_21.webp"),
    include_bytes!("comment_emoji_assets/emoji_22.webp"),
    include_bytes!("comment_emoji_assets/emoji_23.webp"),
    include_bytes!("comment_emoji_assets/emoji_24.webp"),
    include_bytes!("comment_emoji_assets/emoji_25.webp"),
    include_bytes!("comment_emoji_assets/emoji_26.webp"),
    include_bytes!("comment_emoji_assets/emoji_27.webp"),
    include_bytes!("comment_emoji_assets/emoji_28.webp"),
    include_bytes!("comment_emoji_assets/emoji_29.webp"),
    include_bytes!("comment_emoji_assets/emoji_30.webp"),
    include_bytes!("comment_emoji_assets/emoji_31.webp"),
    include_bytes!("comment_emoji_assets/emoji_32.webp"),
    include_bytes!("comment_emoji_assets/emoji_33.webp"),
    include_bytes!("comment_emoji_assets/emoji_34.webp"),
    include_bytes!("comment_emoji_assets/emoji_35.webp"),
    include_bytes!("comment_emoji_assets/emoji_36.webp"),
    include_bytes!("comment_emoji_assets/emoji_37.webp"),
    include_bytes!("comment_emoji_assets/emoji_38.webp"),
    include_bytes!("comment_emoji_assets/emoji_39.webp"),
    include_bytes!("comment_emoji_assets/emoji_40.webp"),
    include_bytes!("comment_emoji_assets/emoji_41.webp"),
    include_bytes!("comment_emoji_assets/emoji_42.webp"),
    include_bytes!("comment_emoji_assets/emoji_43.webp"),
    include_bytes!("comment_emoji_assets/emoji_44.webp"),
    include_bytes!("comment_emoji_assets/emoji_45.webp"),
    include_bytes!("comment_emoji_assets/emoji_46.webp"),
    include_bytes!("comment_emoji_assets/emoji_47.webp"),
    include_bytes!("comment_emoji_assets/emoji_48.webp"),
    include_bytes!("comment_emoji_assets/emoji_49.webp"),
    include_bytes!("comment_emoji_assets/emoji_50.webp"),
    include_bytes!("comment_emoji_assets/emoji_51.webp"),
    include_bytes!("comment_emoji_assets/emoji_52.webp"),
    include_bytes!("comment_emoji_assets/emoji_53.webp"),
];

pub(super) fn images(items: &[Value]) -> Map<String, Value> {
    let originals: Vec<_> = items
        .iter()
        .filter_map(|item| item["emojiText"].as_str())
        .collect();
    COMMENT_EMOJI_ALIASES
        .iter()
        .zip(ARTWORK)
        .filter(|((token, _), _)| originals.iter().any(|text| text.contains(token)))
        .map(|((token, _), image)| ((*token).to_owned(), Value::String(STANDARD.encode(image))))
        .collect()
}
