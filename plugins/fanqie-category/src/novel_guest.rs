//! WebAssembly source entry points. Networking and persistence are host capabilities.

use std::{path::PathBuf, sync::Arc};

use once_cell::sync::OnceCell;
use serde::Deserialize;
use serde_json::{json, Value};

use crate::{
    device::DevicePool,
    endpoints::{self, Ctx, Params, Server},
    novel_profile::NovelPluginProfile,
};

pub(crate) mod storage;
#[cfg(feature = "novel-wasm-shuqi")]
mod shuqi_protocol;
#[cfg(feature = "novel-wasm-fanqie")]
mod account_records;
#[cfg(feature = "novel-wasm-fanqie-json")]
mod fanqie_protocol;

static RUNTIME: OnceCell<tokio::runtime::Runtime> = OnceCell::new();
static SERVER: tokio::sync::OnceCell<Server> = tokio::sync::OnceCell::const_new();

#[link(wasm_import_module = "fq_novel_v1")]
extern "C" {
    fn invoke(operation: i32, pointer: *const u8, length: usize) -> i32;
    fn receive(pointer: *mut u8, length: usize) -> i32;
}

pub(crate) fn capability(operation: i32, input: &[u8]) -> Result<Vec<u8>, i32> {
    let length = unsafe { invoke(operation, input.as_ptr(), input.len()) };
    if length < 0 || length > 24 * 1024 * 1024 {
        return Err(length);
    }
    let mut output = vec![0; length as usize];
    if unsafe { receive(output.as_mut_ptr(), output.len()) } != length {
        return Err(-1);
    }
    Ok(output)
}

#[no_mangle]
pub extern "C" fn novel_alloc(len: usize) -> *mut u8 {
    Box::into_raw(vec![0; len].into_boxed_slice()) as *mut u8
}

#[no_mangle]
pub unsafe extern "C" fn novel_free(ptr: *mut u8, len: usize) {
    drop(Box::from_raw(std::ptr::slice_from_raw_parts_mut(ptr, len)));
}

#[derive(Deserialize)]
struct Request {
    #[serde(default = "get_method")]
    method: String,
    path: String,
    query: String,
    body: Option<Value>,
}

fn get_method() -> String {
    "GET".into()
}

#[no_mangle]
pub unsafe extern "C" fn novel_request(ptr: *const u8, len: usize) -> u64 {
    let input = std::slice::from_raw_parts(ptr, len);
    let profile = if cfg!(feature = "novel-wasm-fanqie") {
        NovelPluginProfile::Fanqie
    } else {
        NovelPluginProfile::Shuqi
    };
    let (status, response) = match serde_json::from_slice::<Request>(input) {
        Ok(request) if request.path == "/v1/meta" && request.method == "GET" =>
            (200, guest_meta(profile)),
        Ok(request) if (profile.allows(&request.path)
            && profile.allows_method(&request.path, &request.method)
            && request.query.len() <= 4096 && request.body.is_none()) ||
            ((profile == NovelPluginProfile::Shuqi || cfg!(feature = "novel-wasm-fanqie-json"))
                && request.path.starts_with("/v1/")
                && request.method == "GET" && request.query.len() <= 4096 && request.body.is_none()) ||
            (profile == NovelPluginProfile::Fanqie && request.method == "POST"
                && request.query.is_empty() && request.body.is_some()
                && matches!(request.path.as_str(),
                    "/v1/account/history" | "/v1/account/library" |
                    "/v1/account/records" |
                    "/v1/auth/complete" | "/v1/auth/clear"
                )) => {
            let runtime = RUNTIME.get_or_init(|| {
                tokio::runtime::Builder::new_current_thread()
                    .enable_time()
                    .build()
                    .unwrap()
            });
            runtime.block_on(request_book(profile, request))
        }
        _ => failure(404, "不支持此书源请求"),
    };
    let mut frame = (status as i32).to_be_bytes().to_vec();
    if serde_json::to_writer(&mut frame, &response).is_err() {
        return 0;
    }
    let len = frame.len() as u64;
    let ptr = Box::into_raw(frame.into_boxed_slice()) as *mut u8;
    ((ptr as u64) << 32) | len
}

fn guest_meta(profile: NovelPluginProfile) -> Value {
    let meta = profile.meta();
    #[cfg(feature = "novel-wasm-fanqie-json")]
    if profile == NovelPluginProfile::Fanqie {
        return fanqie_protocol::meta(meta);
    }
    meta
}

async fn request_book(profile: NovelPluginProfile, request: Request) -> (u16, Value) {
    #[cfg(feature = "novel-wasm-fanqie")]
    if let Some(body) = request.body.as_ref() {
        match request.path.as_str() {
            "/v1/auth/complete" => return accept_session(body),
            "/v1/auth/clear" => {
                return match capability(3, b"account_session") {
                    Ok(_) => (200, json!({"success": true})),
                    Err(_) => failure(503, "无法清除书源登录态"),
                };
            }
            _ => {}
        }
    }
    let server = match SERVER.get_or_try_init(|| init(profile)).await {
        Ok(server) => server,
        Err(_) => return failure(502, "书源初始化失败"),
    };
    #[cfg(feature = "novel-wasm-shuqi")]
    if profile == NovelPluginProfile::Shuqi && request.path.starts_with("/v1/") {
        return shuqi_protocol::request(server, &request.path, &request.query).await;
    }
    #[cfg(feature = "novel-wasm-fanqie-json")]
    if profile == NovelPluginProfile::Fanqie && request.method == "GET"
        && request.path.starts_with("/v1/") {
        return fanqie_protocol::request(server, &request.path, &request.query).await;
    }
    #[cfg(feature = "novel-wasm-fanqie")]
    if let Some(body) = request.body.as_ref() {
        let mut body = body.clone();
        if let Some(fields) = body.as_object_mut() {
            if fields.remove("use_current_session") == Some(Value::Bool(true)) {
                let Ok(cookie) = capability(1, b"account_session") else {
                    return failure(401, "请先登录此书源");
                };
                let Ok(cookie) = String::from_utf8(cookie) else {
                    return failure(401, "请先登录此书源");
                };
                fields.insert("cookie".into(), Value::String(cookie));
            }
        }
        if request.path == "/v1/account/records" {
            return account_records::read(&server.ctx, &body).await;
        }
        let Ok(body) = serde_json::to_vec(&body) else {
            return failure(400, "账号导入参数无效");
        };
        let response = if request.path == "/v1/account/history" {
            endpoints::account_history::run(&server.ctx, &body).await
        } else {
            endpoints::account_library::run(&server.ctx, &body).await
        };
        return (response.status, response.value);
    }
    native_request(server, profile, &request.path, &request.query).await
}

async fn native_request(server: &Server, profile: NovelPluginProfile, path: &str, raw_query: &str) -> (u16, Value) {
    let query = Params::parse(&profile.query(path, raw_query));
    let route_path = match path {
        "/api/v1/search/media" => "/api/v1/search",
        "/api/v1/recommend/media-home" => "/api/v1/recommend/homepage",
        value => value,
    };
    dispatch_native(server, route_path, &query).await
}

async fn dispatch_native(server: &Server, route_path: &str, query: &Params) -> (u16, Value) {
    let Some(route) = endpoints::router::match_rest_path(route_path, query) else {
        return failure(404, "书源接口不存在");
    };
    let Some(handler) = server.handler(route.api) else {
        return failure(404, "书源接口不存在");
    };
    let mut params = route.params;
    if let Some(pin) = endpoints::router::pin_from_session(&mut params, &server.ctx.pool).await {
        params.set(endpoints::INTERNAL_DEVICE_PIN_KEY, pin);
    }
    // The native comic reader allows time to retrieve the whole chapter.
    let timeout = match route.api {
        "manga" => std::time::Duration::from_secs(60),
        #[cfg(feature = "novel-wasm-fanqie-json")]
        "category_front" => crate::upstream::budget::CATEGORY_REQUEST_TIMEOUT,
        _ => crate::upstream::budget::HTTP_REQUEST_TIMEOUT,
    };
    match crate::upstream::budget::within(
        timeout,
        handler(&server.ctx, &params),
    )
    .await
    {
        Ok(Ok(value)) => (200, value),
        Ok(Err(error)) => failure(error.status(), "书源请求失败"),
        Err(()) => failure(504, "书源请求超时"),
    }
}

#[cfg(feature = "novel-wasm-fanqie")]
fn accept_session(body: &Value) -> (u16, Value) {
    let cookie = body["cookie"].as_str().unwrap_or_default();
    if cookie.len() > 12 * 1024
        || !cookie.bytes().all(|byte| (0x20..=0x7e).contains(&byte))
        || !cookie.split(';').any(|part| {
            part.trim().split_once('=').is_some_and(|(name, value)| {
                crate::novel_profile::SESSION_COOKIES.contains(&name) && !value.is_empty()
            })
        })
    {
        return failure(400, "书源未取得有效登录态");
    }
    let input = [b"account_session\0".as_slice(), cookie.as_bytes()].concat();
    match capability(2, &input) {
        Ok(_) => (200, json!({"success": true})),
        Err(_) => failure(503, "无法保存书源登录态"),
    }
}

async fn init(profile: NovelPluginProfile) -> Result<Server, String> {
    let config = crate::novel_source_config::SourceConfig::default();
    let pool = match profile {
        NovelPluginProfile::Fanqie => {
            crate::device::register::set_upstream_identity(config.upstream.clone());
            DevicePool::for_runtime("device_pool.json").await?
        }
        NovelPluginProfile::Shuqi => DevicePool::new(PathBuf::new()).await?,
    };
    let mut server = Server::empty(Arc::new(Ctx {
        up: Arc::new(crate::upstream::UpstreamClient::new(
            pool.clone(),
            crate::sign::Manager::new(),
        )?),
        pool,
        cfg: Arc::new(config),
        src_dir: String::new(),
        filters: Arc::new(crate::filter::FilterManager::default()),
    }));
    profile.register(&mut server);
    Ok(server)
}

fn failure(status: u16, message: &str) -> (u16, Value) {
    (status, json!({"success":false, "error":message}))
}
