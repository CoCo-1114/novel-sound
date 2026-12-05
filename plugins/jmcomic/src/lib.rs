use serde_json::{json, Value};

mod catalog;
mod images;
#[path = "../../../rust/src/manga_strip.rs"]
mod manga_strip;
mod upstream;

type SourceResult<T> = Result<T, (u16, &'static str)>;

#[cfg(target_arch = "wasm32")]
#[link(wasm_import_module = "fq_novel_v1")]
extern "C" {
    fn invoke(operation: i32, pointer: *const u8, length: usize) -> i32;
    fn receive(pointer: *mut u8, length: usize) -> i32;
}

fn host(operation: i32, input: &[u8], limit: usize) -> SourceResult<Vec<u8>> {
    #[cfg(target_arch = "wasm32")]
    {
        let size = unsafe { invoke(operation, input.as_ptr(), input.len()) };
        if size == -2 {
            return Err((502, "上游响应超过宿主大小限制"));
        }
        if size < 0 || size as usize > limit {
            return Err((502, "书源宿主操作失败"));
        }
        let mut output = vec![0; size as usize];
        if unsafe { receive(output.as_mut_ptr(), output.len()) } != size {
            return Err((502, "书源宿主响应无效"));
        }
        Ok(output)
    }
    #[cfg(not(target_arch = "wasm32"))]
    {
        let _ = (operation, input, limit);
        Err((502, "需要书源 WASM 宿主"))
    }
}

fn dispatch(input: &[u8]) -> SourceResult<Value> {
    let invalid = (400, "无效的书源请求");
    let request: Value = serde_json::from_slice(input).map_err(|_| invalid)?;
    let path = request["path"].as_str().ok_or(invalid)?;
    let query = request["query"]
        .as_str()
        .filter(|s| s.len() <= 4096)
        .ok_or(invalid)?;
    if request["method"].as_str().unwrap_or("GET") != "GET" {
        return Err((405, "书源接口仅接受 GET"));
    }
    let parameters = form_urlencoded::parse(query.as_bytes()).collect::<catalog::Query<'_>>();
    let segments: Vec<_> = path.split('/').collect();
    match segments.as_slice() {
        ["", "v1", "meta"] => Ok(catalog::metadata()),
        ["", "v1", "home", channel] => catalog::home(channel, &parameters),
        ["", "v1", "categories"] => Ok(catalog::categories()),
        ["", "v1", "category-results"] => catalog::category_results(&parameters),
        ["", "v1", "search"] => Ok(json!({"items": [], "nextCursor": null})),
        ["", "v1", "books", book] => catalog::detail(book, false),
        ["", "v1", "books", book, "chapters"] => catalog::directory(book, false, &parameters),
        ["", "api", "v1", "search", "media"] => catalog::search(&parameters),
        ["", "api", "v1", "books", book, "detail"] => catalog::detail(book, true),
        ["", "api", "v1", "books", book, "directory"] => {
            catalog::directory(book, true, &parameters)
        }
        ["", "api", "v1", "manga", chapter] => images::chapter(chapter, &parameters),
        _ => Err((404, "书源接口不存在")),
    }
}

#[no_mangle]
pub extern "C" fn novel_alloc(length: usize) -> *mut u8 {
    Box::into_raw(vec![0; length].into_boxed_slice()) as *mut u8
}

#[no_mangle]
/// Releases a request or response buffer.
///
/// # Safety
/// The pointer and length must describe a live allocation returned by this module.
/// Each allocation must be released once.
pub unsafe extern "C" fn novel_free(pointer: *mut u8, length: usize) {
    drop(Box::from_raw(std::ptr::slice_from_raw_parts_mut(
        pointer, length,
    )));
}

#[no_mangle]
/// Runs a plugin request and returns the packed address and length of its response.
///
/// # Safety
/// The pointer must reference at least `length` readable bytes in guest memory.
pub unsafe extern "C" fn novel_request(pointer: *const u8, length: usize) -> u64 {
    let (status, body) = match dispatch(std::slice::from_raw_parts(pointer, length)) {
        Ok(value) => (200i32, value.to_string()),
        Err((status, message)) => (i32::from(status), json!({"error": message}).to_string()),
    };
    let mut frame = status.to_be_bytes().to_vec();
    frame.extend_from_slice(body.as_bytes());
    let length = frame.len() as u64;
    let pointer = Box::into_raw(frame.into_boxed_slice()) as *mut u8;
    ((pointer as u64) << 32) | length
}
