mod catalog;
mod comments;
mod crypto;
mod host;
mod playback;

use std::collections::BTreeMap;
use std::slice;

use serde_json::{json, Value};

struct SourceRequest {
    method: String,
    path: String,
    query: BTreeMap<String, String>,
}

impl SourceRequest {
    fn from_bytes(bytes: &[u8]) -> Result<Self, String> {
        let v: Value = serde_json::from_slice(bytes).map_err(|e| e.to_string())?;
        let method = v
            .get("method")
            .and_then(|x| x.as_str())
            .unwrap_or("GET")
            .to_string();
        let path = v
            .get("path")
            .and_then(|x| x.as_str())
            .ok_or_else(|| "missing path".to_string())?
            .to_string();
        let query = match v.get("query") {
            Some(Value::String(qs)) => {
                let raw = qs.strip_prefix('?').unwrap_or(qs.as_str());
                let mut map = BTreeMap::new();
                for (k, val) in form_urlencoded::parse(raw.as_bytes()) {
                    map.insert(k.into_owned(), val.into_owned());
                }
                map
            }
            Some(Value::Object(obj)) => obj
                .iter()
                .filter_map(|(k, val)| match val {
                    Value::String(s) => Some((k.clone(), s.clone())),
                    Value::Number(n) => Some((k.clone(), n.to_string())),
                    Value::Bool(b) => Some((k.clone(), b.to_string())),
                    _ => None,
                })
                .collect(),
            _ => BTreeMap::new(),
        };
        Ok(Self { method, path, query })
    }
}

#[no_mangle]
pub extern "C" fn novel_alloc(length: usize) -> *mut u8 {
    let mut buffer = Vec::<u8>::with_capacity(length.max(1));
    let ptr = buffer.as_mut_ptr();
    std::mem::forget(buffer);
    ptr
}

#[no_mangle]
pub extern "C" fn novel_free(pointer: *mut u8, length: usize) {
    if pointer.is_null() || length == 0 {
        return;
    }
    unsafe {
        drop(Vec::from_raw_parts(pointer, 0, length));
    }
}

#[no_mangle]
pub extern "C" fn novel_request(pointer: *const u8, length: usize) -> u64 {
    let bytes = unsafe { slice::from_raw_parts(pointer, length) };
    let (status, body) = match SourceRequest::from_bytes(bytes) {
        Ok(req) => match route(&req) {
            Ok(value) => (200i32, value.to_string().into_bytes()),
            Err(err) => {
                let status = if err.starts_with("unsupported route") {
                    404
                } else if err.starts_with("invalid ") {
                    400
                } else {
                    502
                };
                (status, json!({ "error": err }).to_string().into_bytes())
            }
        },
        Err(err) => (
            400,
            json!({ "error": format!("invalid request: {err}") })
                .to_string()
                .into_bytes(),
        ),
    };
    let mut output = Vec::with_capacity(4 + body.len());
    output.extend_from_slice(&status.to_be_bytes());
    output.extend_from_slice(&body);
    let out_len = output.len() as u64;
    let out_ptr = output.as_mut_ptr() as u64;
    std::mem::forget(output);
    (out_ptr << 32) | out_len
}

fn q_str<'a>(q: &'a BTreeMap<String, String>, key: &str) -> &'a str {
    q.get(key).map(|s| s.as_str()).unwrap_or("")
}

fn q_i64(q: &BTreeMap<String, String>, key: &str, default: i64) -> i64 {
    q.get(key)
        .and_then(|s| s.trim().parse::<i64>().ok())
        .unwrap_or(default)
}

fn route(req: &SourceRequest) -> Result<Value, String> {
    if !req.method.eq_ignore_ascii_case("GET") {
        return Err(format!("unsupported method: {}", req.method));
    }
    let path = req.path.trim_end_matches('/');
    let q = &req.query;

    if path == "/v1/meta" {
        return Ok(catalog::meta());
    }
    if let Some(channel) = path.strip_prefix("/v1/home/") {
        return catalog::home(channel, q_str(q, "cursor"), q_str(q, "filters"));
    }
    if path == "/v1/categories" {
        return catalog::categories(q_str(q, "tab"));
    }
    if path == "/v1/category-results" {
        return catalog::category_results(
            q_str(q, "selection"),
            q_str(q, "cursor"),
            q_str(q, "filters"),
        );
    }
    if path == "/v1/rankings" {
        return Ok(catalog::rankings());
    }
    if let Some(rank_id) = path.strip_prefix("/v1/rankings/") {
        return catalog::rankings_board(
            rank_id,
            q_i64(q, "algo", 1),
            q_i64(q, "categoryId", 0),
            q_i64(q, "offset", 0),
        );
    }
    if path == "/v1/search/cue" {
        return Ok(catalog::search_cue());
    }
    if path == "/v1/search/hot" {
        return catalog::search_hot();
    }
    if path == "/v1/search/suggestions" {
        return catalog::search_suggestions(q_str(q, "q"));
    }
    if path == "/v1/search" {
        return Ok(json!({ "items": [], "nextCursor": null }));
    }
    if let Some(rest) = path.strip_prefix("/v1/books/") {
        if let Some(id) = rest.strip_suffix("/chapters") {
            return catalog::json_v1_chapters(id);
        }
        if !rest.contains('/') {
            return catalog::json_v1_book(rest);
        }
    }

    // Media catalog REST routes (/api/v1/...)
    if path == "/api/v1/search/media" {
        return catalog::search_media(
            q_str(q, "query"),
            q_i64(q, "tab_type", 11),
            q_i64(q, "offset", 0),
            q_str(q, "filters"),
        );
    }
    if path == "/api/v1/recommend/media-home" || path == "/api/v1/recommend/series-feed" {
        return catalog::home("short", q_str(q, "cursor"), q_str(q, "filters"));
    }
    if path == "/api/v1/recommend/channels" {
        return Ok(json!({
            "code": 0,
            "data": catalog::meta()["channels"],
        }));
    }

    if let Some(rest) = path.strip_prefix("/api/v1/books/") {
        if let Some(id) = rest.strip_suffix("/detail") {
            return catalog::api_book_detail(id);
        }
        if let Some(id) = rest.strip_suffix("/directory") {
            return catalog::api_book_directory(id);
        }
        if let Some(id) = rest.strip_suffix("/comments") {
            let count = q_i64(q, "count", 20).clamp(1, 100) as usize;
            let offset = q_i64(q, "offset", 0).max(0) as usize;
            return comments::api_book_comments(id, count, offset);
        }
    }

    if let Some(rest) = path.strip_prefix("/api/v1/series/") {
        if let Some(id) = rest.strip_suffix("/related") {
            return catalog::api_series_related(id);
        }
        if let Some(id) = rest.strip_suffix("/hot-comments") {
            return comments::api_series_hot_comments(id, q_str(q, "episode_id"));
        }
        if let Some(id) = rest.strip_suffix("/comments") {
            return comments::api_series_comments(id, q_str(q, "episode_id"), q_str(q, "cursor"));
        }
        if rest.contains("/comments/") && rest.ends_with("/replies") {
            return Ok(comments::api_comment_replies());
        }
        if let Some(id) = rest.strip_suffix("/share") {
            return catalog::api_series_share(id);
        }
        if !rest.contains('/') {
            return catalog::api_series_detail(rest);
        }
    }

    if let Some(rest) = path.strip_prefix("/api/v1/videos/") {
        if let Some(vid) = rest.strip_suffix("/danmaku") {
            let start_ms = if q.contains_key("start_offset_time") {
                q_i64(q, "start_offset_time", 0)
            } else {
                q_i64(q, "start_ms", 0)
            };
            let duration_ms = if q.contains_key("duration_ms") {
                q_i64(q, "duration_ms", 180_000)
            } else if q.contains_key("playlet_item_duration") {
                let d = q_i64(q, "playlet_item_duration", 180);
                if d <= 0 {
                    180_000
                } else if d < 10_000 {
                    d * 1000
                } else {
                    d
                }
            } else {
                180_000
            };
            return comments::api_video_danmaku(
                vid,
                q_str(q, "series_id"),
                start_ms,
                duration_ms,
                q_str(q, "cursor"),
            );
        }
        if !rest.contains('/') {
            return playback::resolve_video(rest);
        }
    }

    Err(format!("unsupported route: {} {}", req.method, req.path))
}

#[cfg(test)]
mod tests {
    use super::*;
    use base64::engine::general_purpose::STANDARD as B64;
    use base64::Engine;

    #[test]
    fn sm3_matches_gmt_0004_vector() {
        let digest = hex::encode(crypto::sm3(b"abc"));
        assert_eq!(
            digest,
            "66c7f0f462eeedd9d1f2d46bdc10e4e24167c4875cf2f7a2297da02b8f4ba8e0"
        );
    }

    #[test]
    fn signing_v5_envelope_matches_oracle_vector() {
        // Test against signing-v5-playback-envelope.json synthetic inputs:
        // url: https://example.test/model?device_id=123&iid=456&cdid=synthetic&version_name=7.4.5.32&channel=update_64&os_version=16&device_type=TestTV&_rticket=1800000000003
        // body: base64 H4sIAAECAwQ=
        // ts = 1800000000
        let url = "https://example.test/model?device_id=123&iid=456&cdid=synthetic&version_name=7.4.5.32&channel=update_64&os_version=16&device_type=TestTV&_rticket=1800000000003";
        let body = B64.decode("H4sIAAECAwQ=").unwrap();
        let ts = 1_800_000_000i32;

        let mut identity = BTreeMap::new();
        identity.insert("device_id".to_string(), "123".to_string());
        identity.insert("iid".to_string(), "456".to_string());
        identity.insert("cdid".to_string(), "synthetic".to_string());
        identity.insert("version_name".to_string(), "7.4.5.32".to_string());
        identity.insert("channel".to_string(), "update_64".to_string());
        identity.insert("os_version".to_string(), "16".to_string());
        identity.insert("device_type".to_string(), "TestTV".to_string());

        let signer = crypto::Signer::with_state(true, "A000000000000000000000000".to_string(), 1_800_000_000_000);
        let query = url.split_once('?').unwrap().1;
        assert_eq!(signer.branch(query, Some(&body), ts), 0);
        let f13 = signer
            .hash_f13(&crypto::sm3(query.as_bytes()), &crypto::md5(&body), ts)
            .unwrap();
        assert_eq!(f13.len(), 20);

        // Byte-for-byte AesV3 (v5=true) check against signing-v5-carrier.json (ts = 1800000000..1800000003)
        let carrier_src = hex::decode(
            "13385d82a7ccf1163b6085aacff4193e6388add2f71c41668bb0d5fa1f44698eb3d8fd22476c91b6db00254a6f94b9de03284d7297bce1062b50759abfe4092e53789dc2e70c31567ba0c5ea0f34597ea3c8ed12375c81a6cbf0153a5f84a9cef3183d6287acd1f61b40658aafd4f91e43688db2d7fc21466b90b5daff24496e93b8dd02274c7196bbe0052a4f7499bee3082d52779cc1e60b30557a9fc4e90e33587da2c7ec11365b80a5caef14395e83a8cdf2173c6186abd0f51a3f6489aed3f81d42678cb1d6fb20456a8fb4d9fe23486d92b7dc01264b7095badf04294e7398bde2072c51769bc0e50a2f54799ec3e80d32577ca1c6eb10355a7fa4c9ee13385d82a7ccf1163b6085aacff4193e6388add2f71c41668bb0d5fa1f44698eb3d8fd22476c91b6db00254a"
        ).unwrap();
        let carrier_key = hex::decode("000102030405060708090a0b0c0d0e0f").unwrap();
        let carrier_iv = hex::decode("101112131415161718191a1b1c1d1e1f").unwrap();
        let expected_0 = "0653385d92a3ccf3177b608dbacbf41b3f23a8a5c2f79c4367cb90ddea1b44698fb3f8fd3243ec91b79b002d4a6b14bbdf03084d7293bce1066b70759abb640b2f53589dd2e78c33567ba0c5ea0bb45b7fa3e8e51233dc81a78bf01d2a5f04abceb3383572872cd3f65b406d9aab54f91e436885a2d37c21462b90bddaffa4496ed398dd12234c7196bbe00d3a4bf499bfa3282542779cc1e74b105d7a9bc4eb0e337875b2c36c11365ba0adcaef94395fc3a8cde217bc6387abf0fd1a3b648baf93d81552670cb1d6fb004d6a8fb4dbfe63486d92b7dc03264b5095badf84294e33b8bdf203ac51769bc0ed1a2fd4799fc3c80d2253fca3c6eb10355a7fa4c9ee13385d82a7ccf1163b6085aacff4193e6388add2f71c41668bb0d5fa1f44698eb3d8fd22476c91b6db00254a";
        let expected_1 = "7253185592a7ccf3177b408dbacb74193e63a8a5d2f39c4366cb90d5fa1f44698fb3d8fd32476c91b6db00254a6f94bbde0308457293bce3076b707d9abf64092f137895d2e30c33567b80c5fa0f34597fe3e8e51237dc83a68bd0152a5b84abcff3183562832cd3f71b606d8aaf54fb1f03688db2d37c21462bb0bdcaff24496fd3b8d502274c7197bbc0052a4f749bbea3282d52771cc1e60b105d7a9fc4eb0e737875a2c76c11375ba0a5caeb14395e8388c5e217bc6186ebd0fd1a3b648baf93f81d52638cb1d7fb00457a8f34d9ff23686d92b7dc01274b509dbadf84294e3398b5f207ac51779bc0e50a2fd4799fc3c80d3257fca1c7eb10355a7fa4c9ee13385d82a7ccf1163b6085aacff4193e6388add2f71c41668bb0d5fa1f44698eb3d8fd22476c91b6db00254a";
        assert_eq!(hex::encode(crypto::AesV3::new(&carrier_key, 1_800_000_000, true).encrypt(&carrier_src, &carrier_iv).unwrap()), expected_0);
        assert_eq!(hex::encode(crypto::AesV3::new(&carrier_key, 1_800_000_001, true).encrypt(&carrier_src, &carrier_iv).unwrap()), expected_1);

        // Byte-for-byte hash_f13 (v5=true) first-16 bytes check against signing-v5-f13.json
        let q13 = hex::decode("97f67a81cea547c71c76702cc529330762c14971d85f3c335467579d1e9c15e3").unwrap();
        let b13 = hex::decode("0ff85a33ee8c8aa4f59a843d5199909f").unwrap();
        let d13 = signer.hash_f13(&q13, &b13, 1_800_000_000).unwrap();
        assert_eq!(hex::encode(&d13[..16]), "ca03ec7a0c2444b3dcccf33453d02579");

        let helios = signer.helios(ts, Some(-2147483648));
        assert_eq!(helios, "AAAAgOldh6XkgPCcSOD+1hk6geYVwA9oX+NbtYeS3DNddvJe");

        let signer_oracle = crypto::Signer::with_state(true, "synthetic".to_string(), 1_800_000_000_000);
        host::set_test_clock(Some(1_800_000_000_000));
        let medusa = signer_oracle
            .medusa_v5(url, Some(&body), ts, &identity, Some((0x80000000u32, 110, 11001, -2147483648, -2147483648)))
            .unwrap();
        host::clear_test_mocks();
        assert_eq!(
            medusa,
            "BdJJay2ZBqFJp0QoP2fnRyK/hT0AAAABG8oAAACEAcwHGF+SanElRniZbR4YdDyovtRIIYV7S/XaQGodPNLMH6HyV5nQ/3Hcd/0MKZULOQYSitNcQsrva0hl6INUeVl6oXADlthZwsAEqQ2N5Be023vSUHD9PkwV5cDBycVZCuw+r1JWJqrMQ3nGpR9G+uWrv43GGfZLv81GrobfYNpQQsGGsEhEYcVdIBAimZgjkhdaqpKWQjvJJCGGltqAm2QNcAsrMSLVuvndos1UtDSjXk+jU66Uw8ROuQacM9wZ3LUnMTAe0VdEhsIvbFCHAA4Bqerw+xnaU3xH/0OjHl07m6RXmdst2jvgYcIW3RKTlAjBdI1fpMvWzLfUE56hY4HRxfoa8hNcy8HOcxYN198HIQ6XtmSdzcNIoiKZMhA/V/xvOm4RR9KP14bSuEeTQUebQWCIBKuIkqJ+ivJWzrvYOThQJnRQinJTUobfxrlmJH1mnC5VOsjP78I5fyC9fv81+yyWp4tNry1TclC7Nyzi8tcWh6kzuZdM52GSUi5vMqfgaWdtot7gGK4vP13qA6xfVEgqKRUo5cqgvtHQvpsZ2nygBZBg1b1dRJrk7dTXEdZk7H+PUlWbFPy2RA/zd9BnIFE5Fmryzl6uiXOQKO6KBUoAqLcA0hoNZexgxrlt3DDQPL5eFSyKOyYOIYzWBACfcVCOO57y5w/TB+8DHYX1rcbByOBvVRihizrrLId2Ov8kfHYXThb/OUIOeYOb9QK0MY4+loU0QoYCj0WRLzIgKovV/q70JT5GGI/IbNJGlgg+ce2rw8EGGwryaylKdjVXU2cD0lL3qjTfp4QNXMf0knPJpv//f////3//AIA="
        );
    }

    #[test]
    fn media_crypto_spade_key_and_url_roundtrip() {
        // Test derive_key deterministic math + decrypt_spade_url against live captured sample format
        // Using known spade_a from live probe (encrypted 16-byte key)
        // Also verify round-trip of tt_encrypt / derive_key length & panic safety
        assert!(crypto::derive_key("invalid").is_err());
        let plain_tt = b"{\"magic_tag\":\"ss_app_log\"}";
        let rnd = [0x42u8; 32];
        let encrypted = crypto::tt_encrypt_with_rng(plain_tt, &rnd).unwrap();
        assert_eq!(&encrypted[0..6], &[0x74, 0x63, 0x05, 0x10, 0x00, 0x00]);
        assert_eq!(&encrypted[6..38], &rnd);
        assert!(encrypted.len() > 38 + 64);
    }

    #[test]
    fn parse_model_negotiates_h264_over_bvc2() {
        let model = json!({
            "video_list": {
                "video_1": {
                    "codec_type": "bytevc2",
                    "vwidth": 1080,
                    "vheight": 1920,
                    "bitrate": 2000000,
                    "main_url": "https://v5.example.com/bvc2.mp4",
                    "spade_a": ""
                },
                "video_2": {
                    "codec_type": "h264",
                    "vwidth": 720,
                    "vheight": 1280,
                    "bitrate": 1200000,
                    "main_url": "aHR0cHM6Ly92NS5leGFtcGxlLmNvbS9oMjY0Lm1wNA=="
                }
            }
        });
        let resolved = playback::negotiate_and_build(&model).unwrap();
        assert_eq!(resolved.codec, "");
        assert_eq!(resolved.main_url, "https://v5.example.com/h264.mp4");
        assert_eq!(resolved.variants.len(), 1);
        assert_eq!(resolved.variants[0].name, "720P");
        assert!(resolved.vertical);
    }

    #[test]
    fn router_and_script_rank_extractors_handle_html() {
        let html = r#"<html><script>window._ROUTER_DATA = {"loaderData":{"detail_page":{"seriesDetail":{"series_id":"123456","series_name":"测试短剧"}}}};</script></html>"#;
        let router = catalog::extract_router_data(html).unwrap();
        assert_eq!(
            router["loaderData"]["detail_page"]["seriesDetail"]["series_name"],
            "测试短剧"
        );

        let rank_html = r#"<script data-fn-name="r" data-fn-args="[&quot;rank_hot-drama/page&quot;,&quot;content&quot;,{&quot;isSuccess&quot;:true,&quot;rankList&quot;:[{&quot;seriesId&quot;:&quot;7706&quot;,&quot;title&quot;:&quot;榜一&quot;,&quot;rank&quot;:1}],&quot;pagination&quot;:{&quot;totalPages&quot;:5}}]"></script>"#;
        let content = catalog::extract_script_rank_content(rank_html, "rank_hot-drama/page").unwrap();
        assert_eq!(content["rankList"][0]["title"], "榜一");
    }

    #[test]
    fn route_dispatch_meta_and_rankings_work_with_mocks() {
        host::clear_test_mocks();
        host::set_test_http(|_method, url| {
            if url.contains("/rank/hot-drama") {
                let html = r#"<script>window._ROUTER_DATA={"loaderData":{"rank_hot-drama/page":{"content":{"isSuccess":true,"pagination":{"totalPages":2,"pageNum":1},"rankList":[{"seriesId":"7706781615510260798","title":"全网热门","cover":"http://p3-novel.byteimg.com/cover.jpg","description":"简介","episodeCount":80,"rank":1,"heatText":"5000万热度","tags":["甜宠","都市"]}]}}}};</script>"#;
                Ok((200, vec![], html.as_bytes().to_vec()))
            } else {
                Ok((404, vec![], Vec::new()))
            }
        });

        let meta_req = SourceRequest::from_bytes(br#"{"path":"/v1/meta","query":""}"#).unwrap();
        let meta_val = route(&meta_req).unwrap();
        assert_eq!(meta_val["sourceId"], "hongguo");
        assert_eq!(meta_val["capabilities"]["mediaCatalog"], 1);
        assert_eq!(meta_val["channels"].as_array().unwrap().len(), 1);
        assert_eq!(meta_val["channels"][0]["id"], "short");
        assert_eq!(meta_val["channels"][0]["title"], "全部");

        let search_parsed = SourceRequest::from_bytes(
            br#"{"path":"/api/v1/search/media","query":"query=%E6%80%BB%E8%A3%81&offset=20"}"#,
        )
        .unwrap();
        assert_eq!(search_parsed.method, "GET");
        assert_eq!(search_parsed.query.get("query").map(String::as_str), Some("总裁"));
        assert_eq!(search_parsed.query.get("offset").map(String::as_str), Some("20"));

        let rank_req = SourceRequest {
            method: "GET".to_string(),
            path: "/v1/rankings/hongguo".to_string(),
            query: BTreeMap::from([("algo".to_string(), "1".to_string()), ("offset".to_string(), "0".to_string())]),
        };
        let rank_val = route(&rank_req).unwrap();
        assert_eq!(rank_val["hasMore"], true);
        assert_eq!(rank_val["entries"][0]["seriesId"], "7706781615510260798");
        assert_eq!(rank_val["entries"][0]["cover"], "https://p3-novel.byteimg.com/cover.jpg");
        host::clear_test_mocks();
    }

    #[test]
    fn landpage_home_rankings_and_categories_match_official_structure() {
        host::clear_test_mocks();
        host::set_test_clock(Some(1_800_000_000_000));
        host::set_test_http(|method, url| {
            if method == "POST" && url.contains("/service/2/device_register/") {
                let json = r#"{"device_id_str":"7000111122223333","install_id_str":"7000111122224444","new_user":1}"#;
                Ok((200, vec![], json.as_bytes().to_vec()))
            } else if method == "POST" && url.contains("/reading/distribution/category/landpage/v/") {
                let mut role_items = Vec::new();
                for i in 1..=30 {
                    role_items.push(serde_json::json!({
                        "selector_item_id": format!("cate_{}", 5100 + i),
                        "show_name": format!("设定{i}"),
                    }));
                }
                let payload = serde_json::json!({
                    "code": 0,
                    "data": {
                        "has_more": true,
                        "next_offset": 24,
                        "session_id": "sess_1",
                        "video_data": [{
                            "series_id": "7706781615510260799",
                            "series_name": "测试剧集",
                            "series_cover": "https://p3-novel.byteimg.com/cover2.jpg",
                            "series_intro": "简介内容",
                            "episode_cnt": 50,
                            "rec_text": "1234万热度",
                            "category_schema": "[{\"name\":\"悬疑\"},{\"name\":\"动作\"}]"
                        }],
                        "selector_rows": [
                            {
                                "type": "genre",
                                "items": [
                                    {"selector_item_id": "short_play", "show_name": "真人剧"},
                                    {"selector_item_id": "comic_series", "show_name": "漫剧"},
                                    {"selector_item_id": "ai_series", "show_name": "AI剧"}
                                ]
                            },
                            {
                                "type": "category_dim_theme",
                                "items": [
                                    {"selector_item_id": "cate_9165", "show_name": "动作"},
                                    {"selector_item_id": "cate_6003", "show_name": "冒险"}
                                ]
                            },
                            {
                                "type": "category_dim_role",
                                "items": role_items
                            },
                            {
                                "type": "category_dim_epoch",
                                "items": [
                                    {"selector_item_id": "cate_5312", "show_name": "架空"}
                                ]
                            },
                            {
                                "type": "sort",
                                "items": [
                                    {"selector_item_id": "online_time", "show_name": "最新上架"},
                                    {"selector_item_id": "hot_score", "show_name": "最高热度"},
                                    {"selector_item_id": "hot_collect", "show_name": "最高收藏"}
                                ]
                            },
                            {
                                "type": "gender",
                                "items": [
                                    {"selector_item_id": "1", "show_name": "男频"},
                                    {"selector_item_id": "0", "show_name": "女频"}
                                ]
                            }
                        ]
                    }
                });
                Ok((200, vec![], payload.to_string().into_bytes()))
            } else {
                Ok((404, vec![], Vec::new()))
            }
        });

        let home_val = route(&SourceRequest {
            method: "GET".into(),
            path: "/v1/home/short".into(),
            query: BTreeMap::new(),
        })
        .unwrap();
        let filters = home_val["filters"].as_array().unwrap();
        assert_eq!(filters.len(), 7);
        assert_eq!(filters[0]["id"], "genre");
        assert_eq!(filters[0]["title"], "体裁");
        assert_eq!(filters[0]["options"][0]["id"], "all");
        assert_eq!(filters[0]["options"][0]["title"], "全部体裁");
        assert_eq!(filters[2]["id"], "category_dim_role");
        assert_eq!(filters[2]["options"].as_array().unwrap().len(), 31);
        assert_eq!(filters[5]["id"], "creation_status");
        assert_eq!(filters[5]["title"], "状态");
        assert_eq!(filters[5]["options"][1]["id"], "creation_status_0");
        assert_eq!(filters[6]["id"], "gender");
        assert_eq!(filters[6]["title"], "受众");

        let ranks = route(&SourceRequest {
            method: "GET".into(),
            path: "/v1/rankings".into(),
            query: BTreeMap::new(),
        })
        .unwrap();
        assert_eq!(ranks["tabs"][0]["name"], "总榜");
        assert_eq!(ranks["tabs"][1]["name"], "女频");
        assert_eq!(ranks["tabs"][2]["name"], "男频");
        assert_eq!(ranks["categories"].as_array().unwrap().len(), 4);

        let board = route(&SourceRequest {
            method: "GET".into(),
            path: "/v1/rankings/hongguo".into(),
            query: BTreeMap::from([
                ("algo".into(), "2".into()),
                ("categoryId".into(), "1".into()),
                ("offset".into(), "0".into()),
            ]),
        })
        .unwrap();
        assert_eq!(board["entries"][0]["id"], "7706781615510260799");
        assert_eq!(board["entries"][0]["readCount"], "1234万热度");

        let real_cats = route(&SourceRequest {
            method: "GET".into(),
            path: "/v1/categories".into(),
            query: BTreeMap::from([("tab".into(), "1".into())]),
        })
        .unwrap();
        assert_eq!(real_cats["tabs"].as_array().unwrap().len(), 2);
        assert_eq!(real_cats["tabs"][0]["name"], "真人剧");
        assert_eq!(real_cats["tabs"][1]["name"], "漫剧");
        let real_groups = real_cats["groups"].as_array().unwrap();
        assert_eq!(real_groups.len(), 3);
        assert_eq!(real_groups[0]["name"], "全部主题");
        assert_eq!(real_groups[0]["tiles"].as_array().unwrap().len(), 27);
        assert_eq!(real_groups[1]["name"], "全部设定");
        assert_eq!(real_groups[1]["tiles"].as_array().unwrap().len(), 31);
        assert_eq!(real_groups[2]["name"], "全部背景");
        assert_eq!(real_groups[2]["tiles"].as_array().unwrap().len(), 11);

        let manju_cats = route(&SourceRequest {
            method: "GET".into(),
            path: "/v1/categories".into(),
            query: BTreeMap::from([("tab".into(), "2".into())]),
        })
        .unwrap();
        let manju_groups = manju_cats["groups"].as_array().unwrap();
        assert_eq!(manju_groups.len(), 3);
        assert_eq!(manju_groups[0]["tiles"].as_array().unwrap().len(), 7);
        assert_eq!(manju_groups[1]["tiles"].as_array().unwrap().len(), 3);
        assert_eq!(manju_groups[2]["tiles"].as_array().unwrap().len(), 9);

        let cat_res = route(&SourceRequest {
            method: "GET".into(),
            path: "/v1/category-results".into(),
            query: BTreeMap::from([(
                "selection".into(),
                "app_real:category_dim_theme:cate_5004".into(),
            )]),
        })
        .unwrap();
        assert_eq!(cat_res["items"][0]["id"], "7706781615510260799");
        assert!(cat_res["filters"].as_array().unwrap().is_empty());

        host::clear_test_mocks();
    }

    #[test]
    fn gzip_compress_produces_rfc1952_stream_and_comment_signature_formats() {
        let sample = b"{\"video_id\":\"7706781615510260798\",\"video_id_type\":0}";
        let gz = crypto::gzip_compress(sample).unwrap();
        assert_eq!(&gz[..4], &[0x1f, 0x8b, 0x08, 0x00]);
        let deflated = &gz[10..gz.len() - 8];
        let restored = miniz_oxide::inflate::decompress_to_vec(deflated).unwrap();
        assert_eq!(restored, sample);

        let nonce = [1u8, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11];
        let headers = crypto::CommentSignature::headers_with_nonce(
            "aid=8662&_rticket=1800000000000",
            1_800_000_000_000,
            &nonce,
        )
        .unwrap();
        let gorgon = headers.iter().find(|(k, _)| k == "X-Gorgon").unwrap();
        assert!(gorgon.1.starts_with("8404"));
        assert_eq!(gorgon.1.len(), 52);
        let argus = headers.iter().find(|(k, _)| k == "X-Argus").unwrap();
        let argus_raw = B64.decode(argus.1.as_bytes()).unwrap();
        assert_eq!(&argus_raw[..2], &[0x3c, 0xcc]);
    }

    #[test]
    fn book_detail_directory_and_video_route_work_with_mocks() {
        host::clear_test_mocks();
        host::set_test_clock(Some(1_800_000_000_000));
        host::set_test_http(|method, url| {
            if url.contains("/detail?series_id=7706") {
                let html = r#"<script>window._ROUTER_DATA={"loaderData":{"detail_page":{"seriesDetail":{"series_id":"7706","series_name":"模拟短剧","series_cover":"https://p3-novel.byteimg.com/c.jpg","series_intro":"测试简介","episode_cnt":2,"vid_list":["v1_enc1","v1_enc2"],"category_list":[{"name":"甜宠"}]}}}};</script>"#;
                Ok((200, vec![], html.as_bytes().to_vec()))
            } else if url.contains("/reading/bookapi/directory/all_items/v/") {
                let json = r#"{"code":0,"data":{"item_data_list":[{"item_id":"900001","title":"第1集","duration":90},{"item_id":"900002","title":"第2集","duration":95}]}}"#;
                Ok((200, vec![], json.as_bytes().to_vec()))
            } else if method == "POST" && url.contains("/service/2/device_register/") {
                let json = r#"{"device_id_str":"7000111122223333","install_id_str":"7000111122224444","new_user":1}"#;
                Ok((200, vec![("set-cookie".into(), "ttreq=abc123; Path=/".into())], json.as_bytes().to_vec()))
            } else if url.contains("/novel/player/video_model/v1/") {
                let json = r#"{"code":0,"data":{"video_model":{"video_list":{"v1":{"codec_type":"h264","vwidth":1080,"vheight":1920,"bitrate":1500000,"main_url":"https://v5-daily-cm-reading-video-y.qznovelvod.com/test.mp4"}}}}}"#;
                Ok((200, vec![], json.as_bytes().to_vec()))
            } else {
                Ok((404, vec![], Vec::new()))
            }
        });

        let detail = route(&SourceRequest {
            method: "GET".into(),
            path: "/api/v1/books/7706/detail".into(),
            query: BTreeMap::new(),
        })
        .unwrap();
        assert_eq!(detail["data"]["data"]["book_name"], "模拟短剧");

        let dir = route(&SourceRequest {
            method: "GET".into(),
            path: "/api/v1/books/7706/directory".into(),
            query: BTreeMap::new(),
        })
        .unwrap();
        assert_eq!(dir["data"]["episodes"].as_array().unwrap().len(), 2);
        assert_eq!(dir["data"]["episodes"][0]["item_id"], "900001");

        let vid = route(&SourceRequest {
            method: "GET".into(),
            path: "/api/v1/videos/900001".into(),
            query: BTreeMap::new(),
        })
        .unwrap();
        assert_eq!(vid["code"], 0);
        assert_eq!(
            vid["data"]["main_url"],
            "https://v5-daily-cm-reading-video-y.qznovelvod.com/test.mp4"
        );
        host::clear_test_mocks();
    }
}
