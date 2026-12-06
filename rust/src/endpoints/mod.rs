//! Routes and runtime state shared by the plugin host and the loopback adapter.

pub mod router;
#[cfg(not(target_os = "wasi"))]
pub mod video;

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

    /// Go's `url.Values.Set`: replaces every existing value.
    pub fn set(&mut self, key: &str, value: impl Into<String>) {
        let value = value.into();
        self.items.retain(|(k, _)| k != key);
        self.items.push((key.to_string(), value));
    }

    pub fn to_pairs(&self) -> Vec<(String, String)> {
        self.items.clone()
    }
}

#[cfg(not(target_os = "wasi"))]
pub struct Ctx {
    pub src_dir: String,
}

#[cfg(not(target_os = "wasi"))]
pub struct Server {
    #[cfg(feature = "app")]
    pub(crate) novel_root: std::path::PathBuf,
    pub ctx: Ctx,
    pub(crate) lifetime: tokio_util::sync::CancellationToken,
}

#[cfg(feature = "app")]
impl Server {
    pub fn new(ctx: Ctx, novel_root: std::path::PathBuf) -> Self {
        Self {
            novel_root,
            ctx,
            lifetime: tokio_util::sync::CancellationToken::new(),
        }
    }
}
