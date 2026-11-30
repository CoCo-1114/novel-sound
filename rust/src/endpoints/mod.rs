//! Endpoint registry and request context.
//!
//! One `Server` owns the route table; the FFI bridge and the loopback HTTP
//! adapter both dispatch through it. Endpoint names and path matching are
//! identical across both dispatch paths.

#[cfg(any(test, legacy_catalog_handlers))]
pub mod account_history;
#[cfg(any(test, legacy_catalog_handlers))]
pub mod account_library;

#[cfg(all(target_os = "wasi", feature = "novel-wasm-fanqie"))]
pub(crate) struct GuestAccountResponse {
    pub status: u16,
    pub value: serde_json::Value,
    headers: Vec<(String, String)>,
}

#[cfg(all(target_os = "wasi", feature = "novel-wasm-fanqie"))]
impl GuestAccountResponse {
    fn json(status: u16, value: &serde_json::Value) -> Self {
        Self {
            status,
            value: value.clone(),
            headers: Vec::new(),
        }
    }
}
#[cfg(any(test, legacy_catalog_handlers))]
pub mod audio;
#[cfg(any(test, legacy_catalog_handlers))]
pub mod audio_text;
#[cfg(any(test, legacy_catalog_handlers))]
pub mod author;
#[cfg(any(test, source_handlers))]
pub mod base;
#[cfg(any(test, source_handlers))]
pub mod book;
#[cfg(any(test, source_handlers))]
pub mod comments;
#[cfg(any(test, source_handlers))]
pub mod content;
#[cfg(any(test, source_handlers))]
pub mod content_util;
#[cfg(any(test, legacy_catalog_handlers))]
pub mod dhcontent;
#[cfg(any(test, source_handlers))]
pub mod full;
#[cfg(any(test, source_handlers))]
pub mod home;
#[cfg(any(test, legacy_catalog_handlers))]
pub mod manga;
#[cfg(any(test, source_handlers))]
mod media_model;
#[cfg(any(test, legacy_catalog_handlers))]
pub mod reader_video;
pub mod router;
#[cfg(any(test, source_handlers))]
pub mod search;
#[cfg(any(test, legacy_catalog_handlers))]
pub(crate) mod series;
#[cfg(any(test, source_handlers))]
pub mod session;
#[cfg(any(
    all(target_os = "wasi", feature = "novel-wasm-shuqi"),
    test,
    feature = "source-tests",
    feature = "novel-android-shuqi"
))]
pub mod shuqi;
#[cfg(all(not(target_os = "wasi"), any(test, legacy_catalog_handlers)))]
pub mod toutiao;
pub mod util;
#[cfg(not(target_os = "wasi"))]
pub mod video;
#[cfg(any(test, legacy_catalog_handlers))]
pub(crate) mod video_resolver;
#[cfg(any(test, legacy_catalog_handlers))]
pub mod wkcontent;

use std::collections::HashMap;
use std::sync::Arc;

use futures::future::BoxFuture;
use serde_json::Value;

#[cfg(any(test, source_handlers))]
use crate::device::DevicePool;
use crate::error::ApiResult;
#[cfg(any(test, source_handlers))]
use crate::filter::FilterManager;
#[cfg(any(test, source_handlers))]
use crate::novel_source_config::SourceConfig;
#[cfg(any(test, source_handlers))]
use crate::upstream::UpstreamClient;

pub const INTERNAL_DEVICE_PIN_KEY: &str = "_pinned_device";

/// Query/param bag mirroring Go's `url.Values` for the operations the
/// endpoints use (Get returns the first value, Set replaces all).
#[derive(Debug, Clone, Default)]
pub struct Params {
    items: Vec<(String, String)>,
}

impl Params {
    pub fn new() -> Self {
        Params::default()
    }

    pub fn from_pairs(items: Vec<(String, String)>) -> Self {
        Params { items }
    }

    /// Parses a raw query string the way Go's `r.URL.Query()` does.
    pub fn parse(query: &str) -> Self {
        let mut items = Vec::new();
        for (k, v) in url::form_urlencoded::parse(query.as_bytes()) {
            items.push((k.into_owned(), v.into_owned()));
        }
        Params { items }
    }

    pub fn get(&self, key: &str) -> Option<&str> {
        self.items
            .iter()
            .find(|(k, _)| k == key)
            .map(|(_, v)| v.as_str())
    }

    pub fn get_str(&self, key: &str) -> String {
        self.get(key).unwrap_or("").to_string()
    }

    pub fn contains(&self, key: &str) -> bool {
        self.items.iter().any(|(k, _)| k == key)
    }

    /// Go's `url.Values.Set`: replaces every existing value.
    pub fn set(&mut self, key: &str, value: impl Into<String>) {
        let value = value.into();
        self.items.retain(|(k, _)| k != key);
        self.items.push((key.to_string(), value));
    }

    pub fn remove(&mut self, key: &str) {
        self.items.retain(|(k, _)| k != key);
    }

    pub fn get_int(&self, key: &str, default: i64) -> i64 {
        match self.get(key) {
            Some(v) if !v.is_empty() => v.parse::<i64>().unwrap_or(default),
            _ => default,
        }
    }

    pub fn iter(&self) -> impl Iterator<Item = &(String, String)> {
        self.items.iter()
    }

    pub fn to_pairs(&self) -> Vec<(String, String)> {
        self.items.clone()
    }

    /// Go's `url.Values.Encode()` with the device placeholders restored.
    pub fn encoded(&self) -> String {
        util::encode_query(&self.items)
    }
}

/// Shared state every endpoint needs.
pub struct Ctx {
    #[cfg(any(test, source_handlers))]
    pub up: Arc<UpstreamClient>,
    #[cfg(any(test, source_handlers))]
    pub pool: Arc<DevicePool>,
    #[cfg(any(test, source_handlers))]
    pub cfg: Arc<SourceConfig>,
    pub src_dir: String,
    #[cfg(any(test, source_handlers))]
    pub filters: Arc<FilterManager>,
}

pub type Handler = for<'a> fn(&'a Ctx, &'a Params) -> BoxFuture<'a, ApiResult<Value>>;

/// Output of an HTML page endpoint, which bypasses the JSON envelope.
pub struct RawOut {
    pub status: u16,
    pub content_type: String,
    pub body: Vec<u8>,
}

pub type RawHandler = for<'a> fn(&'a Ctx, &'a Params) -> BoxFuture<'a, ApiResult<RawOut>>;

pub struct Server {
    #[cfg(feature = "app")]
    pub(crate) novel_root: Option<std::path::PathBuf>,
    pub ctx: Arc<Ctx>,
    pub(crate) lifetime: tokio_util::sync::CancellationToken,
    routes: HashMap<&'static str, Handler>,
    raw: HashMap<&'static str, RawHandler>,
}

impl Server {
    #[cfg(not(target_os = "wasi"))]
    pub fn new(ctx: Arc<Ctx>) -> Self {
        let mut s = Self::empty(ctx);
        server::register_all(&mut s);
        s
    }

    #[cfg(feature = "app")]
    pub(crate) fn for_plugin_app(ctx: Arc<Ctx>, novel_root: std::path::PathBuf) -> Self {
        let mut s = Self::empty(ctx);
        s.novel_root = Some(novel_root);
        s
    }

    pub(crate) fn empty(ctx: Arc<Ctx>) -> Self {
        Self {
            #[cfg(feature = "app")]
            novel_root: None,
            ctx,
            lifetime: tokio_util::sync::CancellationToken::new(),
            routes: HashMap::new(),
            raw: HashMap::new(),
        }
    }

    pub fn add_route(&mut self, name: &'static str, handler: Handler) {
        self.routes.insert(name, handler);
    }

    pub fn add_raw(&mut self, name: &'static str, handler: RawHandler) {
        self.raw.insert(name, handler);
    }

    pub fn handler(&self, name: &str) -> Option<Handler> {
        self.routes.get(name).copied()
    }

    pub fn raw_handler(&self, name: &str) -> Option<RawHandler> {
        self.raw.get(name).copied()
    }
}

/// The single place that wires every endpoint module into the route table.
#[cfg(not(target_os = "wasi"))]
pub mod server {
    use super::*;

    pub fn register_all(s: &mut Server) {
        #[cfg(not(any(test, source_handlers)))]
        let _ = s;
        #[cfg(any(test, feature = "source-tests", feature = "novel-android-shuqi"))]
        shuqi::register(s);
        #[cfg(any(test, legacy_catalog_handlers))]
        {
            search::register_media(s);
            home::register(s);
            book::register_media(s);
            comments::register_media(s);
            series::register(s);
            manga::register(s);
            video_resolver::register(s);
            search::register_novels(s);
            book::register_novels(s);
            content::register(s);
            full::register(s);
            toutiao::register(s);
            comments::register_novels(s);
            author::register_novels(s);
            reader_video::register(s);
            home::register_bookstore(s);
            author::register_media(s);
            audio::register(s);
            wkcontent::register(s);
        }
    }
}
