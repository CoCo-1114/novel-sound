use std::collections::BTreeMap;

use serde_json::{json, Value};

use crate::catalog;
use crate::crypto::{
    default_device_params, encode_query, identity_map, obtain_device, CommentSignature, Signer,
    COMMENT_UA,
};
use crate::host;

const COMMENT_BASE: &str = "https://api5-normal-sinfonlineb.fqnovel.com/novel/commentapi/comment/list";

fn is_numeric_id(s: &str) -> bool {
    !s.is_empty() && s.len() <= 30 && s.bytes().all(|b| b.is_ascii_digit())
}

fn str_v<'a>(v: &'a Value, k: &str) -> &'a str {
    v.get(k).and_then(|x| x.as_str()).unwrap_or("")
}

fn fetch_app_comment_list(
    series_id: &str,
    episode_id: &str,
    source: i64,
    channel: i64,
    comment_type: i64,
    payload: &Value,
    use_v5_device: bool,
) -> Result<Value, String> {
    let body = payload.to_string().into_bytes();
    let base_url = format!("{COMMENT_BASE}/{episode_id}/v1/");

    let (url, mut headers) = if use_v5_device {
        let device = obtain_device()?;
        let mut raw_params = default_device_params(&device);
        for (k, v) in &mut raw_params {
            if matches!(
                *k,
                "version_code" | "manifest_version_code" | "update_version_code" | "pv_player"
            ) {
                *v = "74332".to_string();
            } else if *k == "version_name" {
                *v = "7.4.3.32".to_string();
            }
        }
        let params_ref: Vec<(&str, &str)> =
            raw_params.iter().map(|(k, v)| (*k, v.as_str())).collect();
        let id_map = identity_map(&device, "7.4.3.32");
        let signer = Signer::new(true);
        let (signed_url, mut h) = signer.sign_v5(&base_url, &params_ref, Some(&body), &id_map, false)?;
        let cookie = device.cookie_header();
        if !cookie.is_empty() {
            h.push(("Cookie".to_string(), cookie));
        }
        h.push(("User-Agent".to_string(), "com.phoenix.read/74332 (Linux; U; Android 16; zh_CN; 25053RT47C; Build/BP2A.250605.031.A3)".to_string()));
        (signed_url, h)
    } else {
        let now_ms = host::now_ms();
        let rticket = now_ms.to_string();
        let mut qmap: BTreeMap<&str, &str> = BTreeMap::new();
        qmap.insert("_rticket", &rticket);
        qmap.insert("ac", "wifi");
        qmap.insert("aid", "8662");
        qmap.insert("app_name", "novelread");
        qmap.insert("channel", "update_64");
        qmap.insert("device_brand", "Redmi");
        qmap.insert("device_id", "7397450988462912345");
        qmap.insert("device_platform", "android");
        qmap.insert("device_type", "25053RT47C");
        qmap.insert("dpi", "520");
        qmap.insert("iid", "7397450988462912346");
        qmap.insert("language", "zh");
        qmap.insert("manifest_version_code", "73532");
        qmap.insert("os", "android");
        qmap.insert("os_api", "36");
        qmap.insert("os_version", "16");
        qmap.insert("resolution", "1280*2772");
        qmap.insert("ssmix", "a");
        qmap.insert("update_version_code", "73532");
        qmap.insert("version_code", "73532");
        qmap.insert("version_name", "7.3.5.32");
        let pairs: Vec<(&str, &str)> = qmap.into_iter().collect();
        let encoded = encode_query(&pairs);
        let full_url = format!("{base_url}?{encoded}");
        let mut h = CommentSignature::headers(&encoded, now_ms)?;
        h.push(("User-Agent".to_string(), COMMENT_UA.to_string()));
        (full_url, h)
    };

    headers.push(("Accept".to_string(), "application/json".to_string()));
    headers.push(("X-XS-From-Web".to_string(), "0".to_string()));
    headers.push(("Sdk-Version".to_string(), "2".to_string()));
    headers.push(("Comment-Source".to_string(), source.to_string()));
    headers.push(("Server-Channel".to_string(), channel.to_string()));
    if !headers.iter().any(|(k, _)| k.eq_ignore_ascii_case("content-type")) {
        headers.push(("Content-Type".to_string(), "application/json; charset=utf-8".to_string()));
    }

    let _ = (series_id, comment_type);
    let resp = host::https_request_with_timeout("POST", &url, &headers, Some(&body), 5_500)?;
    if !(200..300).contains(&resp.status) {
        return Err(format!("commentapi HTTP {}", resp.status));
    }
    let root: Value = serde_json::from_slice(&resp.body)
        .map_err(|e| format!("commentapi invalid JSON: {e}"))?;
    if root.get("code").and_then(|v| v.as_i64()).unwrap_or(-1) != 0 {
        return Err("commentapi returned non-zero code".to_string());
    }
    Ok(root)
}

fn resolve_episode_for_series(series_id: &str, supplied_ep: &str) -> Option<String> {
    if is_numeric_id(supplied_ep) {
        return Some(supplied_ep.to_string());
    }
    let detail_obj = catalog::fetch_web_detail_object(series_id).ok();
    let eps = catalog::fetch_directory_ids(series_id, detail_obj.as_ref()).ok()?;
    eps.into_iter().next().map(|(id, _, _)| id)
}

fn web_fallback_reviews(series_id: &str) -> Vec<Value> {
    let Ok(html) = host::https_get_text(
        &format!("https://hongguoduanju.com/detail?series_id={series_id}"),
        &[],
    ) else {
        return Vec::new();
    };
    let Ok(router) = catalog::extract_router_data(&html) else {
        return Vec::new();
    };
    let Some(loaders) = router.get("loaderData").and_then(|v| v.as_object()) else {
        return Vec::new();
    };
    for node in loaders.values() {
        if let Some(reviews) = node
            .get("seriesSocialInfo")
            .and_then(|s| s.get("reviews"))
            .and_then(|v| v.as_array())
        {
            return reviews.clone();
        }
    }
    Vec::new()
}

pub fn api_series_comments(series_id: &str, episode_id: &str, cursor: &str) -> Result<Value, String> {
    if !is_numeric_id(series_id) {
        return Err("invalid series_id".to_string());
    }
    if let Some(ep) = resolve_episode_for_series(series_id, episode_id) {
        let payload = json!({
            "comment_source": 4,
            "server_channel": 18,
            "group_id": ep,
            "group_type": 30,
            "comment_type": 4,
            "sort": 1,
            "need_count": true,
            "count": 20,
            "cursor": cursor,
            "aid": 8662,
            "compliance_status": 0,
            "business_param": {
                "book_id": series_id,
                "req_type": 0,
            }
        });
        if let Ok(resp) = fetch_app_comment_list(series_id, &ep, 4, 18, 4, &payload, false) {
            return Ok(resp);
        }
    }

    let reviews = web_fallback_reviews(series_id);
    let data_list: Vec<Value> = reviews
        .iter()
        .enumerate()
        .filter_map(|(i, r)| {
            let text = str_v(r, "content").trim();
            if text.is_empty() {
                return None;
            }
            Some(json!({
                "data_type": 1,
                "comment": {
                    "comment_id": format!("web_{series_id}_{i}"),
                    "common": {
                        "content": { "text": text },
                        "create_timestamp": r.get("create_time").and_then(|v| v.as_i64()).unwrap_or(0),
                        "user_info": {
                            "base_info": {
                                "user_name": str_v(r, "user_name"),
                                "user_avatar": str_v(r, "user_avatar"),
                            }
                        }
                    },
                    "stat": {
                        "digg_count": r.get("like_count").and_then(|v| v.as_i64()).unwrap_or(0),
                        "reply_count": 0,
                    },
                    "expand": { "book_id": series_id },
                }
            }))
        })
        .collect();
    let total = data_list.len();
    Ok(json!({
        "code": 0,
        "data": {
            "common_list_info": {
                "total": total,
                "has_more": false,
                "cursor": "",
            },
            "data_list": data_list,
        }
    }))
}

pub fn api_series_hot_comments(series_id: &str, episode_id: &str) -> Result<Value, String> {
    api_series_comments(series_id, episode_id, "")
}

pub fn api_book_comments(book_id: &str, count: usize, offset: usize) -> Result<Value, String> {
    let raw = api_series_comments(book_id, "", "").unwrap_or_else(|_| json!({ "code": 0, "data": {} }));
    let data = &raw["data"];
    let total = data["common_list_info"]["total"].as_i64().unwrap_or(0);
    let list = data["data_list"]
        .as_array()
        .cloned()
        .unwrap_or_default();

    let mut comments = Vec::new();
    for entry in list.into_iter().skip(offset).take(count.max(1)) {
        let c = &entry["comment"];
        let common = &c["common"];
        let text = str_v(&common["content"], "text").trim();
        if text.is_empty() {
            continue;
        }
        let user_base = &common["user_info"]["base_info"];
        comments.push(json!({
            "comment_id": str_v(c, "comment_id"),
            "text": text,
            "score": 5,
            "digg_count": c["stat"]["digg_count"].as_i64().unwrap_or(0),
            "reply_count": c["stat"]["reply_count"].as_i64().unwrap_or(0),
            "create_timestamp": common["create_timestamp"].as_i64().unwrap_or(0),
            "user_info": {
                "user_name": str_v(user_base, "user_name"),
                "user_avatar": str_v(user_base, "user_avatar"),
            }
        }));
    }
    Ok(json!({
        "code": 0,
        "data": {
            "comment": comments,
            "comment_cnt": total,
            "has_more": false,
            "next_offset": offset + count,
        }
    }))
}

pub fn api_comment_replies() -> Value {
    json!({
        "code": 0,
        "data": {
            "replies": [],
            "has_more": false,
        }
    })
}

pub fn api_video_danmaku(
    video_id: &str,
    series_id: &str,
    start_ms: i64,
    duration_ms: i64,
    cursor: &str,
) -> Result<Value, String> {
    if !is_numeric_id(video_id) {
        return Err("invalid video_id".to_string());
    }
    let dur = if duration_ms > start_ms {
        duration_ms
    } else {
        start_ms + 180_000
    };
    let book = if is_numeric_id(series_id) {
        series_id
    } else {
        video_id
    };
    let payload = json!({
        "comment_source": 601,
        "server_channel": 1000,
        "group_id": video_id,
        "group_type": 30,
        "comment_type": 20,
        "sort": 1,
        "count": 90,
        "cursor": cursor,
        "aid": 8662,
        "compliance_status": 0,
        "business_param": {
            "book_id": book,
            "start_offset_time": start_ms.max(0),
            "playlet_item_duration": dur,
            "need_danmaku_guide_type": [1, 3, 4, 2],
        }
    });
    match fetch_app_comment_list(book, video_id, 601, 1000, 20, &payload, true) {
        Ok(resp) => Ok(resp),
        Err(_) => Ok(json!({
            "code": 0,
            "data": {
                "common_list_info": { "has_more": false, "cursor": "" },
                "extra": { "next_query_danmaku_list_time": dur },
                "data_list": [],
            }
        })),
    }
}
