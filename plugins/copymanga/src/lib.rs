use base64::{engine::general_purpose::STANDARD, Engine as _};
use serde_json::{json, Value};

mod copymanga;

const MAX_BODY: usize = 8 * 1024 * 1024;
type SourceResult<T> = Result<T, (u16, &'static str)>;

#[link(wasm_import_module = "fq_novel_v1")]
extern "C" {
    fn invoke(operation: i32, pointer: *const u8, length: usize) -> i32;
    fn receive(pointer: *mut u8, length: usize) -> i32;
}

pub(crate) struct RawHttpReply {
    pub status: u16,
    pub body: Vec<u8>,
}

pub(crate) fn https_raw(
    method: &str,
    url: &str,
    headers: &[(&str, &str)],
    body: Option<&[u8]>,
    timeout_ms: u32,
) -> SourceResult<RawHttpReply> {
    let invalid = (502, "书源宿主返回了无效的网络响应");
    let request = json!({
        "method": method,
        "url": url,
        "headers": headers,
        "body": body.map(|bytes| STANDARD.encode(bytes)),
        "timeoutMs": timeout_ms,
        "limit": MAX_BODY,
    })
    .to_string();
    let length = unsafe { invoke(0, request.as_ptr(), request.len()) };
    if length == -2 {
        return Err((502, "拷贝漫画响应超出书源大小限制"));
    }
    if length < 0 {
        return Err((502, "拷贝漫画网络请求失败"));
    }
    if length as usize > MAX_BODY * 3 / 2 + 64 * 1024 {
        return Err(invalid);
    }
    let mut output = vec![0; length as usize];
    if unsafe { receive(output.as_mut_ptr(), output.len()) } != length {
        return Err(invalid);
    }
    let reply: Value = serde_json::from_slice(&output).map_err(|_| invalid)?;
    let status = reply["status"]
        .as_u64()
        .and_then(|value| u16::try_from(value).ok())
        .ok_or(invalid)?;
    let body_str = reply["body"].as_str().ok_or(invalid)?;
    let decoded = STANDARD.decode(body_str).map_err(|_| invalid)?;
    Ok(RawHttpReply {
        status,
        body: decoded,
    })
}

fn dispatch(input: &[u8]) -> SourceResult<Value> {
    let request: Value = serde_json::from_slice(input).map_err(|_| (400, "无效的书源请求"))?;
    let path = request["path"].as_str().ok_or((400, "无效的书源请求"))?;
    let query = request["query"].as_str().ok_or((400, "无效的书源请求"))?;
    if query.len() > 4096 {
        return Err((400, "书源查询过长"));
    }
    let method = request["method"].as_str().unwrap_or("GET");
    if method != "GET" {
        return Err((405, "拷贝漫画接口仅接受 GET"));
    }
    let segments: Vec<_> = path.split('/').collect();
    match segments.as_slice() {
        ["", "v1", "meta"] => Ok(copymanga::metadata()),
        ["", "v1", "home", channel] => copymanga::home(channel, query),
        ["", "v1", "rankings"] => Ok(copymanga::rank_catalog()),
        ["", "v1", "rankings", rank] => copymanga::rank_board(rank, query),
        ["", "v1", "categories"] => copymanga::categories(query),
        ["", "v1", "category-results"] => copymanga::category_results(query),
        ["", "v1", "search"] => Ok(json!({"items": [], "nextCursor": null})),
        ["", "v1", "books", book] => copymanga::book_v1(book),
        ["", "v1", "books", book, "chapters"] => copymanga::directory(book),
        ["", "api", "v1", "search", "media"] => copymanga::search_media(query),
        ["", "api", "v1", "books", book, "detail"] => copymanga::detail_media(book),
        ["", "api", "v1", "books", book, "directory"] => copymanga::directory(book),
        ["", "api", "v1", "manga", item] => copymanga::comic_images(item, query),
        _ => Err((404, "书源接口不存在")),
    }
}

#[no_mangle]
pub extern "C" fn novel_alloc(length: usize) -> *mut u8 {
    Box::into_raw(vec![0; length].into_boxed_slice()) as *mut u8
}

#[no_mangle]
pub unsafe extern "C" fn novel_free(pointer: *mut u8, length: usize) {
    drop(Box::from_raw(std::ptr::slice_from_raw_parts_mut(
        pointer, length,
    )));
}

#[no_mangle]
pub unsafe extern "C" fn novel_request(pointer: *const u8, length: usize) -> u64 {
    let (mut status, value) = match dispatch(std::slice::from_raw_parts(pointer, length)) {
        Ok(value) => (200, value),
        Err((status, message)) => (status, json!({"error": message})),
    };
    let mut body = value.to_string();
    if body.len() > MAX_BODY {
        status = 502;
        body = json!({"error": "书源输出超出大小限制"}).to_string();
    }
    let mut frame = (status as i32).to_be_bytes().to_vec();
    frame.extend_from_slice(body.as_bytes());
    let length = frame.len() as u64;
    let pointer = Box::into_raw(frame.into_boxed_slice()) as *mut u8;
    ((pointer as u64) << 32) | length
}
