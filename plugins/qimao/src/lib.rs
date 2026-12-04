use base64::{engine::general_purpose::STANDARD, Engine as _};
use serde::Deserialize;
use serde_json::{json, Value};

mod chapter;
mod comments;
mod discovery;
mod qimao;

const MAX_BODY: usize = 8 * 1024 * 1024;
type SourceResult<T> = Result<T, (u16, &'static str)>;

#[link(wasm_import_module = "fq_novel_v1")]
extern "C" {
    fn invoke(operation: i32, pointer: *const u8, length: usize) -> i32;
    fn receive(pointer: *mut u8, length: usize) -> i32;
}

#[derive(Deserialize)]
struct HttpReply<'a> {
    status: u16,
    body: &'a str,
}

fn https_request(
    url: &str,
    headers: &[(&str, &str)],
    body: Option<&str>,
    timeout_ms: u32,
) -> SourceResult<Vec<u8>> {
    let invalid = (502, "书源宿主返回了无效的网络响应");
    let request = json!({
        "method": if body.is_some() { "POST" } else { "GET" },
        "url": url, "headers": headers, "body": body.map(|body| STANDARD.encode(body)),
        "timeoutMs": timeout_ms, "limit": MAX_BODY,
    })
    .to_string();
    let length = unsafe { invoke(0, request.as_ptr(), request.len()) };
    if length == -2 {
        return Err((502, "七猫响应超出书源大小限制"));
    }
    if length < 0 {
        return Err((502, "七猫网络请求失败"));
    }
    // The host encodes the body in Base64 and includes the HTTP headers.
    if length as usize > MAX_BODY * 3 / 2 + 64 * 1024 {
        return Err(invalid);
    }
    let mut output = vec![0; length as usize];
    if unsafe { receive(output.as_mut_ptr(), output.len()) } != length {
        return Err(invalid);
    }
    let reply: HttpReply<'_> = serde_json::from_slice(&output).map_err(|_| invalid)?;
    if !(200..300).contains(&reply.status) {
        return Err(qimao::upstream_error(reply.status));
    }
    STANDARD.decode(reply.body).map_err(|_| invalid)
}

#[derive(Deserialize)]
struct Request {
    method: Option<String>,
    path: String,
    query: String,
}

fn dispatch(input: &[u8]) -> SourceResult<Value> {
    let request: Request = serde_json::from_slice(input).map_err(|_| (400, "无效的书源请求"))?;
    if request.method.as_deref().unwrap_or("GET") != "GET" {
        return Err((405, "书源接口仅接受 GET"));
    }
    if request.query.len() > 4096 {
        return Err((400, "书源查询过长"));
    }
    match request.path.split('/').collect::<Vec<_>>().as_slice() {
        ["", "v1", "meta"] => Ok(discovery::metadata()),
        ["", "v1", "home", channel] => discovery::home(channel),
        ["", "v1", "rankings"] => Ok(discovery::rank_catalog()),
        ["", "v1", "rankings", rank] => discovery::rank_board(rank, &request.query),
        ["", "v1", "search"] => qimao::search(&request.query),
        ["", "v1", "books", book] => qimao::book(book),
        ["", "v1", "books", book, "chapters"] => qimao::directory(book),
        ["", "v1", "books", book, "chapters", chapter] => qimao::chapter(book, chapter),
        ["", "v1", "books", book, "chapters", chapter, "reviews"] => comments::index(book, chapter),
        ["", "v1", "books", book, "chapters", chapter, "paragraphs", index, "reviews"] => {
            comments::page(book, chapter, index, &request.query)
        }
        ["", "v1", "books", book, "chapters", chapter, "reviews", comment, "replies"] => {
            comments::replies(book, chapter, comment, &request.query)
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
    // The host passes back the original address and length of our allocation.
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
