//! End-to-end manga chain: business request -> signed upstream -> AES-128-CBC
//! content decrypt -> per-image download -> AES-256-GCM image decrypt -> file
//! written under the runtime src dir -> served URL/HTML -> real loopback fetch.
//!
//! The chapter body and the encrypted images are produced here with the same
//! upstream wire shapes
//! (base64(iv[16] ‖ AES-128-CBC(pkcs7(json))); image: iv[12] ‖ ct ‖ tag[16]).
//! Nothing touches the network, a device or the real device pool.

mod common;

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;

use common::{build_server, pool_json, start_loopback, Loopback, MockReply, MockUpstream, TempDir};
use fqapi_core::dispatch::{dispatch, Request};
use fqapi_core::endpoints::Server;

/// Go-generated payloads and expectations (cmd/mangafix in the pinned oracle):
/// the small PNG, the 4 KiB one the endpoint's 100-byte gate accepts, and the
/// AES-256-GCM key they were sealed with.
const FIXTURE: &str = include_str!("../testdata/manga_image_fixture.json");

fn fixture() -> serde_json::Value {
    serde_json::from_str(FIXTURE).expect("manga_image_fixture.json")
}

fn fixture_bytes(f: &serde_json::Value, key: &str) -> Vec<u8> {
    use base64::Engine as _;
    base64::engine::general_purpose::STANDARD
        .decode(f[key].as_str().expect(key))
        .expect("base64 fixture")
}

fn encrypt_upstream(plain: &[u8], secret_key_hex: &str) -> String {
    use base64::Engine as _;
    let key = hex::decode(secret_key_hex).expect("key hex");
    let iv = [0x11u8; 16];
    let body =
        fqapi_core::crypto::aes_cbc_encrypt(&fqapi_core::crypto::pkcs7_pad(plain, 16), &key, &iv);
    let mut raw = Vec::with_capacity(16 + body.len());
    raw.extend_from_slice(&iv);
    raw.extend_from_slice(&body);
    base64::engine::general_purpose::STANDARD.encode(raw)
}

fn request(path: &str, query: &str) -> Request {
    Request {
        method: "GET".to_string(),
        path: path.to_string(),
        query: query.to_string(),
        body: Vec::new(),
        headers: Vec::new(),
    }
}

/// Fetches a path from the real loopback adapter, carrying its capability.
async fn http_get(lb: &Loopback, path: &str) -> (u16, Vec<(String, String)>, Vec<u8>) {
    let client = reqwest::Client::builder().build().expect("client");
    let resp = client
        .get(lb.url(path))
        .send()
        .await
        .expect("loopback request");
    let status = resp.status().as_u16();
    let headers: Vec<(String, String)> = resp
        .headers()
        .iter()
        .map(|(k, v)| {
            (
                k.as_str().to_string(),
                String::from_utf8_lossy(v.as_bytes()).into_owned(),
            )
        })
        .collect();
    let body = resp.bytes().await.expect("body").to_vec();
    (status, headers, body)
}

async fn body_string(server: &Arc<Server>, req: &Request) -> (u16, String) {
    let resp = dispatch(server, req).await;
    let status = resp.status;
    let body = resp.into_bytes().await.expect("body");
    (status, String::from_utf8_lossy(&body).into_owned())
}

/// Builds the mock that answers the chapter body and one encrypted image.
async fn manga_fixture() -> (TempDir, Arc<Server>, MockUpstream, Vec<u8>, String) {
    let dir = TempDir::new("manga-e2e");
    let mock = MockUpstream::start(|req| {
        if req.path.contains("/origin/") {
            return MockReply {
                status: 200,
                headers: vec![("content-type".to_string(), "image/png".to_string())],
                body: IMAGE.with(|i| i.borrow().clone()),
            };
        }
        MockReply::json(serde_json::json!({
            "data": { "book_id": "7000000000000000001", "content": CONTENT.with(|c| c.borrow().clone()) }
        }))
    })
    .await;

    // Go-generated: the 4 KiB payload clears the endpoint's >100-byte gate.
    let fixture = fixture();
    let f = &fixture["manga_image"];
    let image_key_hex = f["key_hex"].as_str().expect("key_hex").to_string();
    let plain =
        hex::decode(f["large_plain_hex"].as_str().expect("large_plain_hex")).expect("hex payload");
    let wire = fixture_bytes(f, "large_wire_b64");

    let chapter = serde_json::json!({
        "encrypt_key": image_key_hex,
        "picInfos": [ { "picUrl": fixture["manga_image"]["url_png"].as_str().unwrap() } ]
    })
    .to_string();
    // pool_json's least-recently-used device is index 0, whose secret_key is
    // 32 hex zeros (AES-128).
    let content = encrypt_upstream(chapter.as_bytes(), "00000000000000000000000000000000");

    IMAGE.with(|i| *i.borrow_mut() = wire);
    CONTENT.with(|c| *c.borrow_mut() = content);

    let server = build_server(&dir, Some(mock.origin.clone()), &[], &[], &pool_json(5)).await;
    (dir, server, mock, plain, image_key_hex)
}

thread_local! {
    /// The encrypted body the mock upstream returns for the image URL.
    static IMAGE: std::cell::RefCell<Vec<u8>> = const { std::cell::RefCell::new(Vec::new()) };
    /// The AES-128-CBC encrypted chapter body.
    static CONTENT: std::cell::RefCell<String> = const { std::cell::RefCell::new(String::new()) };
}

#[tokio::test]
async fn manga_chapter_is_downloaded_decrypted_written_and_served() {
    let (_dir, server, mock, plain, _key) = manga_fixture().await;

    let (status, body) =
        body_string(&server, &request("/api/v1/manga/7507512821328904729", "")).await;
    assert_eq!(status, 200, "body: {body}");
    let parsed: serde_json::Value = serde_json::from_str(&body).expect("json envelope");
    let images = parsed["images"].as_array().expect("images array");
    let seen: Vec<String> = mock.requests().iter().map(|r| r.path.clone()).collect();
    assert_eq!(
        images.len(),
        1,
        "one picture must be decrypted: {body} | upstream requests: {seen:?}"
    );
    let served = images[0].as_str().expect("served url");
    assert!(served.starts_with("/src/"), "served url: {served}");

    // The business request went out signed to the mock, and the image was
    // fetched from the URL carried inside the decrypted chapter body.
    let paths: Vec<String> = mock.requests().iter().map(|r| r.path.clone()).collect();
    assert!(
        paths.iter().any(|p| p.contains("/reading/reader/")),
        "chapter request: {paths:?}"
    );
    assert!(
        paths.iter().any(|p| p.contains("/origin/1.png")),
        "image request: {paths:?}"
    );

    // The file on disk is the decrypted plaintext, byte for byte.
    let written = std::fs::read(
        std::path::Path::new(&server.ctx.src_dir).join(served.trim_start_matches("/src/")),
    )
    .expect("written image");
    assert_eq!(
        written, plain,
        "the stored image must be the decrypted payload"
    );

    // The served URL really answers over the loopback adapter.
    let lb = start_loopback(server).await;
    let (s, _headers, fetched) = http_get(&lb, served).await;
    assert_eq!(s, 200);
    assert_eq!(
        fetched, plain,
        "the served image must match the decrypted payload"
    );
    lb.task.abort();
}

#[tokio::test]
async fn show_html_returns_img_tags_pointing_at_the_served_files() {
    let (_dir, server, _mock, plain, _key) = manga_fixture().await;

    let (status, body) = body_string(&server, &request("/api/v1/manga/1", "show_html=1")).await;
    assert_eq!(status, 200, "body: {body}");
    let html = serde_json::from_str::<serde_json::Value>(&body).expect("json")["content"]
        .as_str()
        .expect("content html")
        .to_string();
    assert!(html.contains("<img src=\"/src/"), "html: {html}");
    let name = html
        .split("<img src=\"")
        .nth(1)
        .and_then(|s| s.split('"').next())
        .expect("src");
    let written = std::fs::read(
        std::path::Path::new(&server.ctx.src_dir).join(name.trim_start_matches("/src/")),
    )
    .expect("written image");
    assert_eq!(written, plain);
}

#[tokio::test]
async fn a_tampered_image_fails_the_chapter_without_being_published() {
    let (_dir, server, _mock, _plain, _key) = manga_fixture().await;
    // Corrupt the tag of the downloaded image.
    IMAGE.with(|i| {
        let mut v = i.borrow_mut();
        let last = v.len() - 1;
        v[last] ^= 0xff;
    });

    let (status, body) = body_string(&server, &request("/api/v1/manga/1", "")).await;
    assert_eq!(status, 500, "body: {body}");
    let parsed: serde_json::Value = serde_json::from_str(&body).expect("json");
    assert_eq!(
        parsed,
        serde_json::json!({
            "success": false,
            "error": "漫画图片未完整加载，请重试本章"
        }),
        "a tampered chapter must fail as a whole and remain retryable"
    );
    let published: Vec<_> = std::fs::read_dir(&server.ctx.src_dir)
        .expect("src dir")
        .map(|entry| entry.expect("src entry").file_name())
        .collect();
    assert!(
        published.is_empty(),
        "a payload that fails authentication must not be published: {published:?}"
    );
}

/// Builds a chapter body whose picInfos list `urls` in order, encrypted for
/// the pool's first device (secret key 32 hex zeros).
fn chapter_body(urls: &[&str], encrypt_key_hex: &str) -> String {
    let pic_infos: Vec<serde_json::Value> = urls
        .iter()
        .map(|u| serde_json::json!({ "picUrl": u }))
        .collect();
    encrypt_upstream(
        serde_json::json!({
            "encrypt_key": encrypt_key_hex,
            "picInfos": pic_infos,
        })
        .to_string()
        .as_bytes(),
        "00000000000000000000000000000000",
    )
}

/// A chapter with several pictures must serve them in picInfos order, even
/// though the download pass works on a bounded batch at once.
#[tokio::test]
async fn several_pictures_are_served_in_picinfo_order() {
    let fixture = fixture();
    let f = &fixture["manga_image"];
    let image_key_hex = f["key_hex"].as_str().expect("key_hex").to_string();
    let wire = fixture_bytes(f, "large_wire_b64");
    let plain = hex::decode(f["large_plain_hex"].as_str().expect("large_plain_hex")).unwrap();

    // Same encrypted bytes under four URL extensions: each URL yields its own
    // content-addressed name, so the served order is observable without
    // re-encrypting the payload.
    let urls = [
        "https://p3-novel.byteimg.com/origin/1.png",
        "https://p3-novel.byteimg.com/origin/2.jpg?a=1&b=2",
        "https://p3-novel.byteimg.com/origin/3.gif",
        "https://p3-novel.byteimg.com/origin/4.webp",
    ];
    let content = chapter_body(&urls, &image_key_hex);

    let dir = TempDir::new("manga-order");
    let wire_for_mock = wire.clone();
    let mock = MockUpstream::start(move |req| {
        if req.path.contains("/origin/") {
            MockReply {
                status: 200,
                headers: vec![("content-type".to_string(), "image/png".to_string())],
                body: wire_for_mock.clone(),
            }
        } else {
            MockReply::json(serde_json::json!({
                "data": { "book_id": "7000000000000000001", "content": content }
            }))
        }
    })
    .await;
    let server = build_server(&dir, Some(mock.origin.clone()), &[], &[], &pool_json(5)).await;
    let (status, body) = body_string(&server, &request("/api/v1/manga/1", "")).await;
    assert_eq!(status, 200, "body: {body}");
    let parsed: serde_json::Value = serde_json::from_str(&body).expect("json");
    let images: Vec<&str> = parsed["images"]
        .as_array()
        .expect("images array")
        .iter()
        .map(|v| v.as_str().expect("served url"))
        .collect();
    assert_eq!(images.len(), urls.len(), "all pictures served: {body}");
    let formats: Vec<&str> = images
        .iter()
        .map(|u| u.rsplit_once('.').expect("extension").1)
        .collect();
    assert_eq!(
        formats,
        ["png", "jpg", "gif", "webp"],
        "the served order must follow picInfos: {images:?}"
    );
    for served in &images {
        let written = std::fs::read(
            std::path::Path::new(&server.ctx.src_dir).join(served.trim_start_matches("/src/")),
        )
        .expect("written image");
        assert_eq!(written, plain, "stored image must be the decrypted payload");
    }
}

#[tokio::test]
async fn a_failed_image_fails_the_chapter_and_remains_retryable() {
    let fixture = fixture();
    let f = &fixture["manga_image"];
    let image_key_hex = f["key_hex"].as_str().expect("key_hex").to_string();
    let wire = fixture_bytes(f, "large_wire_b64");
    let plain = hex::decode(f["large_plain_hex"].as_str().expect("large_plain_hex")).unwrap();

    let urls = [
        "https://p3-novel.byteimg.com/origin/ok-1.png",
        "https://p3-novel.byteimg.com/origin/missing.jpg",
        "https://p3-novel.byteimg.com/origin/ok-2.gif",
    ];
    let content = chapter_body(&urls, &image_key_hex);

    let dir = TempDir::new("manga-skip");
    let wire_for_mock = wire.clone();
    let missing_available = Arc::new(AtomicBool::new(false));
    let available_for_mock = missing_available.clone();
    let mock = MockUpstream::start(move |req| {
        if req.path.contains("/missing") && !available_for_mock.load(Ordering::SeqCst) {
            return MockReply::status(404);
        }
        if req.path.contains("/origin/") {
            return MockReply {
                status: 200,
                headers: vec![("content-type".to_string(), "image/png".to_string())],
                body: wire_for_mock.clone(),
            };
        }
        MockReply::json(serde_json::json!({
            "data": { "book_id": "7000000000000000001", "content": content }
        }))
    })
    .await;
    // The chapter is encrypted with one device key. Make the mock pool
    // device-agnostic so a retry still reaches the same chapter after the
    // first attempt has rotated the pool's least-recently-used device.
    let mut pool: serde_json::Value = serde_json::from_str(&pool_json(5)).expect("pool json");
    for device in pool["android"].as_array_mut().expect("android pool") {
        device["secret_key"] = serde_json::json!("00000000000000000000000000000000");
    }
    let server = build_server(&dir, Some(mock.origin.clone()), &[], &[], &pool.to_string()).await;

    let (status, body) = body_string(&server, &request("/api/v1/manga/1", "")).await;
    assert_eq!(status, 500, "body: {body}");
    let parsed: serde_json::Value = serde_json::from_str(&body).expect("json");
    assert_eq!(
        parsed,
        serde_json::json!({
            "success": false,
            "error": "漫画图片未完整加载，请重试本章"
        }),
        "an incomplete chapter must fail as a whole instead of serving missing pages"
    );
    let paths: Vec<String> = mock.requests().iter().map(|r| r.path.clone()).collect();
    for path in ["/ok-1.png", "/missing.jpg", "/ok-2.gif"] {
        assert_eq!(
            paths
                .iter()
                .filter(|request| request.contains(path))
                .count(),
            1,
            "every picture must be requested exactly once: {paths:?}"
        );
    }
    let cached: Vec<Vec<u8>> = std::fs::read_dir(&server.ctx.src_dir)
        .expect("src dir")
        .map(|entry| std::fs::read(entry.expect("src entry").path()).expect("cached image"))
        .collect();
    assert_eq!(
        cached.len(),
        2,
        "only complete, authenticated images may be cached"
    );
    assert!(
        cached.iter().all(|image| image == &plain),
        "cached images must be the complete decrypted payloads"
    );

    missing_available.store(true, Ordering::SeqCst);
    let (retry_status, retry_body) = body_string(&server, &request("/api/v1/manga/1", "")).await;
    assert_eq!(retry_status, 200, "body: {retry_body}");
    let retry_parsed: serde_json::Value = serde_json::from_str(&retry_body).expect("json");
    let retry_images = retry_parsed["images"].as_array().expect("images");
    assert_eq!(retry_images.len(), urls.len(), "body: {retry_body}");
    assert_eq!(
        mock.requests()
            .iter()
            .filter(|request| request.path.contains("/missing.jpg"))
            .count(),
        2,
        "retry must request the previously missing picture again"
    );
    for image in retry_images {
        let name = image
            .as_str()
            .expect("served URL")
            .trim_start_matches("/src/");
        assert_eq!(
            std::fs::read(std::path::Path::new(&server.ctx.src_dir).join(name))
                .expect("cached image"),
            plain,
            "retry must publish complete authenticated images"
        );
    }
}

/// Regression for issue #241: when the primary manga content path fails, the
/// chapter-specific `full` endpoint must win over the book-level `book_detail`
/// fallback. Otherwise every chapter returns the first chapter's materials.
#[tokio::test]
async fn manga_falls_back_to_full_chapter_content_instead_of_book_detail() {
    let chapter_one =
        r#"{"materials":{"img_0":{"data":{"web_uri":"novel-pic/chapter-one"},"type":"img"}}}"#;
    let chapter_two =
        r#"{"materials":{"img_0":{"data":{"web_uri":"novel-pic/chapter-two"},"type":"img"}}}"#;
    let primary = serde_json::json!({
        "data": { "content": "Invalid", "novel_data": { "book_id": "7000000000000000001" } }
    });
    let book_detail = serde_json::json!({ "data": { "content": chapter_one } });
    let full = serde_json::json!({
        "code": 0,
        "data": {
            "item_infos": {
                "chapter-two": { "content": chapter_two, "title": "第2话" }
            }
        }
    });

    let dir = TempDir::new("manga-full-fallback");
    let mock = MockUpstream::start(move |req| {
        if req.path.contains("/novelfm/playerapi/full/mget") {
            return MockReply::json(full.clone());
        }
        if req.path.contains("/reading/bookapi/detail") {
            return MockReply::json(book_detail.clone());
        }
        MockReply::json(primary.clone())
    })
    .await;
    let server = build_server(&dir, Some(mock.origin.clone()), &[], &[], &pool_json(5)).await;

    let (status, body) = body_string(&server, &request("/api/v1/manga/chapter-two", "")).await;
    assert_eq!(status, 200, "body: {body}");
    let parsed: serde_json::Value = serde_json::from_str(&body).expect("json");
    let images: Vec<&str> = parsed["images"]
        .as_array()
        .expect("images array")
        .iter()
        .map(|v| v.as_str().expect("image url"))
        .collect();
    assert_eq!(images.len(), 1, "body: {body}");
    assert!(
        images[0].contains("chapter-two"),
        "the chapter-specific image must be used: {images:?}"
    );
    assert!(
        !images[0].contains("chapter-one"),
        "book-level materials must not win: {images:?}"
    );
    assert!(
        !mock
            .requests()
            .iter()
            .any(|r| r.path.contains("/reading/bookapi/detail")),
        "book_detail must not be called when the full fallback succeeds"
    );
}
