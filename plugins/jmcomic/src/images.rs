use image::ImageFormat;
use serde_json::{json, Value};

use crate::{
    catalog::{argument, Query},
    host,
    upstream::{
        download_image, json_get, md5_hex, scramble_id, text, uint, valid_id, IMAGE_HOSTS,
        MAX_IMAGE, REFERER, REQUESTED_WITH, UA,
    },
    SourceResult,
};

const DECODE_ERROR: (u16, &str) = (502, "漫画图片格式或尺寸无效");
const MAX_HOST_PAGES: usize = 150;

fn segment_count(chapter: u64, threshold: u64, stem: &str) -> usize {
    if chapter < threshold {
        return 0;
    }
    if chapter < 268_850 {
        return 10;
    }
    let modulus = if chapter < 421_926 { 10 } else { 8 };
    let hash = md5_hex(&format!("{chapter}{stem}"));
    (usize::from(hash.as_bytes()[31]) % modulus) * 2 + 2
}

fn filename(value: &Value) -> SourceResult<(&str, &str, bool)> {
    let file = text(value);
    let (stem, extension) = file.rsplit_once('.').ok_or(DECODE_ERROR)?;
    if stem.is_empty()
        || file.len() > 160
        || !file
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b"_.-".contains(&byte))
        || !matches!(
            extension.to_ascii_lowercase().as_str(),
            "jpg" | "jpeg" | "png" | "webp" | "gif"
        )
    {
        return Err(DECODE_ERROR);
    }
    Ok((file, stem, extension.eq_ignore_ascii_case("gif")))
}

fn cache_image(bytes: &[u8]) -> SourceResult<String> {
    if bytes.len() > MAX_IMAGE {
        return Err((502, "还原后的漫画图片超过宿主大小限制"));
    }
    let name = host(4, bytes, 128).map_err(|_| (502, "宿主未能缓存漫画图片"))?;
    let name = std::str::from_utf8(&name).map_err(|_| DECODE_ERROR)?;
    cached_url(name)
}

fn cached_url(name: &str) -> SourceResult<String> {
    if !name.starts_with("img_")
        || !name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_.".contains(&b))
    {
        return Err(DECODE_ERROR);
    }
    Ok(format!("/src/{name}"))
}

fn batch_cache(chapter: &str, jobs: &[(&str, usize)]) -> Option<SourceResult<Vec<String>>> {
    let mut images = vec![None; jobs.len()];
    let mut remaining: Vec<_> = (0..jobs.len()).collect();
    for (line, _) in IMAGE_HOSTS.iter().take(3).enumerate() {
        let selected: Vec<_> = remaining
            .iter()
            .map(|&index| {
                let (file, strips) = jobs[index];
                (image_url(line, chapter, file), strips)
            })
            .collect();
        let request = json!({
            "images": selected, "userAgent": UA, "referer": REFERER, "requestedWith": REQUESTED_WITH
        })
        .to_string();
        let reply = match host(6, request.as_bytes(), selected.len() * 128 + 16) {
            Ok(reply) => reply,
            Err(_) if line == 0 => return None,
            Err(error) => return Some(Err(error)),
        };
        let Ok(names) = serde_json::from_slice::<Vec<Option<String>>>(&reply) else {
            return Some(Err(DECODE_ERROR));
        };
        if names.len() != remaining.len() {
            return Some(Err(DECODE_ERROR));
        }
        for (&index, name) in remaining.iter().zip(names) {
            images[index] = name;
        }
        remaining.retain(|&index| images[index].is_none());
        if remaining.is_empty() {
            return Some(
                images
                    .into_iter()
                    .map(|name| cached_url(name.as_deref().ok_or(DECODE_ERROR)?))
                    .collect(),
            );
        }
    }
    Some(Err((502, "部分漫画图片加载失败，请刷新章节后重试")))
}

fn image_url(host: usize, chapter: &str, file: &str) -> String {
    format!(
        "https://{}/media/photos/{chapter}/{file}",
        IMAGE_HOSTS[host]
    )
}

fn fetch_image(chapter: &str, file: &str, preferred_host: &mut usize) -> SourceResult<Vec<u8>> {
    let mut last = (502, "漫画图片线路暂时不可用");
    for attempt in 0..3 {
        let host = (*preferred_host + attempt) % IMAGE_HOSTS.len();
        let url = image_url(host, chapter, file);
        match download_image(&url, if attempt == 0 { 4500 } else { 2000 }) {
            Ok(bytes) => match image::guess_format(&bytes) {
                Ok(ImageFormat::Jpeg | ImageFormat::Png | ImageFormat::WebP | ImageFormat::Gif) => {
                    *preferred_host = host;
                    return Ok(bytes);
                }
                _ => last = DECODE_ERROR,
            },
            Err(error) if matches!(error.0, 403 | 429) => return Err(error),
            Err(error) => last = error,
        }
    }
    Err(last)
}

pub(crate) fn chapter(chapter: &str, query: &Query<'_>) -> SourceResult<Value> {
    let book = argument(query, "book_id");
    if !valid_id(chapter) || (!book.is_empty() && !valid_id(book)) {
        return Err((400, "无效的漫画或章节 ID"));
    }
    let number = chapter.parse::<u64>().map_err(|_| (400, "无效的章节 ID"))?;
    let data = json_get("/chapter", &[("id", chapter)])?;
    if uint(&data["id"]) != Some(number) {
        return Err((502, "章节响应与请求的 ID 不一致"));
    }
    let files = data["images"]
        .as_array()
        .filter(|images| !images.is_empty())
        .ok_or((404, "该章节没有可读的漫画图片"))?;
    let files: Vec<_> = files.iter().map(filename).collect::<Result<_, _>>()?;
    let threshold = if files.iter().all(|&(_, _, gif)| gif) {
        u64::MAX
    } else {
        match ["scramble_id", "scrambleId", "scramble"]
            .iter()
            .find_map(|&key| uint(&data[key]))
        {
            Some(threshold) => threshold,
            None => scramble_id(chapter)?,
        }
    };
    let jobs: Vec<_> = files
        .into_iter()
        .map(|(file, stem, gif)| {
            let count = if gif {
                0
            } else {
                segment_count(number, threshold, stem)
            };
            (file, count)
        })
        .collect();
    if jobs.len() > MAX_HOST_PAGES && jobs.iter().any(|(_, count)| *count != 0) {
        return Err((502, "需要还原的漫画图片数量超过当前宿主的单章处理上限"));
    }
    if jobs.len() <= MAX_HOST_PAGES {
        if let Some(pages) = batch_cache(chapter, &jobs) {
            return Ok(json!({"code": 0, "data": {"images": pages?}}));
        }
    }
    if jobs.iter().filter(|(_, count)| *count != 0).count() > 1 {
        return Err((502, "当前应用版本无法批量还原漫画图片，请更新应用"));
    }
    let mut preferred_host = 0;
    let mut pages = Vec::with_capacity(jobs.len());
    for (file, count) in jobs {
        if count == 0 {
            pages.push(image_url(preferred_host, chapter, file));
        } else {
            let bytes = fetch_image(chapter, file, &mut preferred_host)?;
            let restored = crate::manga_strip::restore(&bytes, count).map_err(|_| DECODE_ERROR)?;
            pages.push(cache_image(&restored)?);
        }
    }
    Ok(json!({"code": 0, "data": {"images": pages}}))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn chapter_thresholds_match_the_source() {
        assert_eq!(segment_count(220_979, 220_980, "00001"), 0);
        assert_eq!(segment_count(268_849, 220_980, "00001"), 10);
        assert!((2..=20).contains(&segment_count(268_850, 220_980, "00001")));
        assert!((2..=16).contains(&segment_count(421_926, 220_980, "00001")));
    }
}
