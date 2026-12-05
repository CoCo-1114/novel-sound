use base64::{engine::general_purpose::STANDARD, Engine as _};
use serde_json::{json, Value};

mod auth;
mod books;
mod comments;
mod discovery;
mod protocol;

const MAX_BODY: usize = 8 * 1024 * 1024;
type SourceResult<T> = Result<T, (u16, &'static str)>;

#[link(wasm_import_module = "fq_novel_v1")]
extern "C" {
    fn invoke(operation: i32, pointer: *const u8, length: usize) -> i32;
    fn receive(pointer: *mut u8, length: usize) -> i32;
}

pub(crate) struct RawHttpReply {
    pub status: u16,
    pub headers: Vec<(String, String)>,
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
        return Err((502, "QQ浏览器响应超出书源大小限制"));
    }
    if length < 0 {
        return Err((502, "QQ浏览器网络请求失败"));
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
    let headers = reply["headers"]
        .as_array()
        .map(|items| {
            items
                .iter()
                .filter_map(|pair| {
                    let pair = pair.as_array()?;
                    Some((pair.first()?.as_str()?.to_owned(), pair.get(1)?.as_str()?.to_owned()))
                })
                .collect()
        })
        .unwrap_or_default();
    let decoded = STANDARD.decode(body_str).map_err(|_| invalid)?;
    Ok(RawHttpReply {
        status,
        headers,
        body: decoded,
    })
}

pub(crate) fn https_request(
    url: &str,
    headers: &[(&str, &str)],
    body: Option<&[u8]>,
    timeout_ms: u32,
) -> SourceResult<Vec<u8>> {
    let method = if body.is_some() { "POST" } else { "GET" };
    let reply = https_raw(method, url, headers, body, timeout_ms)?;
    if !(200..300).contains(&reply.status) {
        return Err(protocol::upstream_error(reply.status));
    }
    Ok(reply.body)
}

pub(crate) fn storage_get(key: &str) -> Option<Vec<u8>> {
    let length = unsafe { invoke(1, key.as_ptr(), key.len()) };
    if length < 0 {
        return None;
    }
    let mut output = vec![0; length as usize];
    if length > 0 && unsafe { receive(output.as_mut_ptr(), output.len()) } != length {
        return None;
    }
    Some(output)
}

pub(crate) fn storage_put(key: &str, value: &[u8]) -> SourceResult<()> {
    let mut payload = Vec::with_capacity(key.len() + 1 + value.len());
    payload.extend_from_slice(key.as_bytes());
    payload.push(0);
    payload.extend_from_slice(value);
    let rc = unsafe { invoke(2, payload.as_ptr(), payload.len()) };
    if rc < 0 {
        return Err((500, "保存 QQ 登录状态失败"));
    }
    Ok(())
}

pub(crate) fn storage_del(key: &str) {
    unsafe {
        invoke(3, key.as_ptr(), key.len());
    }
}

fn dispatch(input: &[u8]) -> SourceResult<Value> {
    let request: Value = serde_json::from_slice(input).map_err(|_| (400, "无效的书源请求"))?;
    let path = request["path"].as_str().ok_or((400, "无效的书源请求"))?;
    let query = request["query"].as_str().ok_or((400, "无效的书源请求"))?;
    if query.len() > 4096 {
        return Err((400, "书源查询过长"));
    }
    let method = request["method"].as_str().unwrap_or("GET");
    let segments: Vec<_> = path.split('/').collect();
    if method == "POST" {
        return match segments.as_slice() {
            ["", "v1", "auth", "complete"] => auth::complete(&request["body"]),
            ["", "v1", "auth", "clear"] => auth::clear(),
            ["", "v1", "account", "records"] => auth::records(&request["body"]),
            _ => Err((405, "书源接口仅接受 GET")),
        };
    }
    if method != "GET" {
        return Err((405, "书源接口不支持此请求方法"));
    }
    match segments.as_slice() {
        ["", "v1", "meta"] => Ok(discovery::metadata()),
        ["", "v1", "home", channel] => discovery::home(channel),
        ["", "v1", "rankings"] => Ok(discovery::rank_catalog()),
        ["", "v1", "rankings", rank] => discovery::rank_board(rank, query),
        ["", "v1", "categories"] => discovery::categories(query),
        ["", "v1", "category-results"] => discovery::category_results(query),
        ["", "v1", "search"] => books::search(query),
        ["", "v1", "search", "hot"] => discovery::hot_search(),
        ["", "v1", "books", book] => books::book(book),
        ["", "v1", "books", book, "related"] => books::related(book),
        ["", "v1", "books", book, "reviews"] => comments::book_reviews(book, query),
        ["", "v1", "books", book, "reviews", comment, "replies"] => {
            comments::replies(book, None, comment, query)
        }
        ["", "v1", "books", book, "chapters"] => books::directory(book),
        ["", "v1", "books", book, "chapters", chapter] => books::chapter(book, chapter),
        ["", "v1", "books", book, "chapters", chapter, "reviews"] => {
            comments::chapter_index(book, chapter)
        }
        ["", "v1", "books", book, "chapters", chapter, "paragraphs", index, "reviews"] => {
            comments::paragraph_page(book, chapter, index, query)
        }
        ["", "v1", "books", book, "chapters", chapter, "reviews", comment, "replies"] => {
            comments::replies(book, Some(chapter), comment, query)
        }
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
