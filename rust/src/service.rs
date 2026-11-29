//! Loopback HTTP adapter for signed source plugins.

use std::fs::{self, File, OpenOptions};
use std::io::Read;
use std::net::IpAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use axum::body::Body;
use axum::extract::State;
use axum::http::{header, HeaderMap, Method, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::Router;
use base64::Engine as _;
use serde_json::{json, Value};

use crate::dispatch::{requires_capability, ACCOUNT_REQUEST_BODY_LIMIT};
use crate::novel_wasm::{self, valid_source_id, MAX_PACKAGE_BYTES};

const JSON_CONTENT_TYPE: &str = "application/json; charset=utf-8";

pub struct PluginStore {
    root: PathBuf,
    _lock: File,
}

impl PluginStore {
    pub fn open(root: &Path, key_path: &Path) -> Result<Self, String> {
        fs::create_dir_all(root).map_err(|error| format!("create plugin directory: {error}"))?;
        let root =
            fs::canonicalize(root).map_err(|error| format!("open plugin directory: {error}"))?;
        let lock = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(root.join(".service.lock"))
            .map_err(|error| format!("open plugin directory lock: {error}"))?;
        lock.try_lock().map_err(|error| {
            format!("lock plugin directory (stop the running service first): {error}")
        })?;

        let mut encoded = zeroize::Zeroizing::new(String::new());
        File::open(key_path)
            .and_then(|file| file.take(1025).read_to_string(&mut encoded))
            .map_err(|error| format!("read storage key file: {error}"))?;
        if encoded.len() > 1024 {
            return Err("storage key file is too large".into());
        }
        let key = base64::engine::general_purpose::STANDARD
            .decode(encoded.trim())
            .map_err(|_| "storage key file is not valid base64")?;
        if key.len() != 32 {
            return Err("storage key file must decode to 32 bytes".into());
        }
        crate::pool_crypto::provision_pool_key(key)?;
        Ok(Self { root, _lock: lock })
    }

    fn manage(&self, action: &str, args: Value, archive: &[u8]) -> Result<Value, String> {
        let bytes = novel_wasm::operate(&self.root, action, &args.to_string(), archive)?;
        let mut reply: Value = serde_json::from_slice(&bytes).map_err(|error| error.to_string())?;
        Ok(reply["value"].take())
    }

    pub fn list(&self) -> Result<Value, String> {
        self.manage("list", json!({}), &[])
    }

    pub fn inspect(&self, path: &Path) -> Result<Value, String> {
        self.manage("inspect", json!({}), &read_package(path)?)
    }

    pub fn install(&self, path: &Path, previous_publisher: Option<&str>) -> Result<Value, String> {
        let archive = read_package(path)?;
        let inspected = self.manage("inspect", json!({}), &archive)?;
        self.manage(
            "install",
            json!({
                "fingerprint": inspected["fingerprint"],
                "resetPublisher": previous_publisher,
            }),
            &archive,
        )
    }

    pub fn remove(&self, source: &str) -> Result<Value, String> {
        self.manage("uninstall", json!({"sourceId":source}), &[])
    }

    pub fn post(&self, source: &str, target: &str, body: &[u8]) -> Result<(u16, Vec<u8>), String> {
        let (path, query) = target.split_once('?').unwrap_or((target, ""));
        if !valid_source_id(source)
            || !plugin_path(path)
            || query.len() > 4096
            || body.len() > ACCOUNT_REQUEST_BODY_LIMIT
        {
            return Err("invalid plugin request".into());
        }
        novel_wasm::installed_request(&self.root, source, path, query, "POST", body)
    }
}

fn read_package(path: &Path) -> Result<Vec<u8>, String> {
    let mut archive = Vec::new();
    File::open(path)
        .and_then(|file| {
            file.take(MAX_PACKAGE_BYTES as u64 + 1)
                .read_to_end(&mut archive)
        })
        .map_err(|error| format!("read plugin ZIP: {error}"))?;
    if archive.len() > MAX_PACKAGE_BYTES {
        return Err("plugin ZIP exceeds the size limit".into());
    }
    Ok(archive)
}

pub async fn serve(listener: tokio::net::TcpListener, plugins: PluginStore) -> Result<(), String> {
    let local = listener
        .local_addr()
        .map_err(|error| format!("service listener address: {error}"))?;
    if !local.ip().is_loopback() {
        return Err(format!(
            "service listener must be a loopback address, got {local}"
        ));
    }
    let state = ServiceState {
        plugins: Arc::new(plugins),
        port: local.port(),
    };
    axum::serve(
        listener,
        Router::new().fallback(handle_request).with_state(state),
    )
    .await
    .map_err(|error| format!("service listener: {error}"))
}

#[derive(Clone)]
struct ServiceState {
    plugins: Arc<PluginStore>,
    port: u16,
}

fn request_refusal(headers: &HeaderMap, port: u16) -> Option<&'static str> {
    let host = headers
        .get(header::HOST)
        .and_then(|value| value.to_str().ok());
    if !host.is_some_and(|authority| is_loopback_authority(authority, port)) {
        return Some("host not allowed");
    }
    if let Some(origin) = headers.get(header::ORIGIN) {
        if !origin
            .to_str()
            .is_ok_and(|value| is_loopback_origin(value, port))
        {
            return Some("origin not allowed");
        }
    }
    None
}

fn is_loopback_authority(authority: &str, port: u16) -> bool {
    let Some((host, authority_port)) = authority.rsplit_once(':') else {
        return false;
    };
    if authority_port.parse::<u16>().ok() != Some(port) {
        return false;
    }
    let host = host
        .strip_prefix('[')
        .and_then(|value| value.strip_suffix(']'))
        .unwrap_or(host);
    host.eq_ignore_ascii_case("localhost")
        || host
            .parse::<IpAddr>()
            .is_ok_and(|address| address.is_loopback())
}

fn is_loopback_origin(origin: &str, port: u16) -> bool {
    let Some((scheme, authority)) = origin.split_once("://") else {
        return false;
    };
    (scheme.eq_ignore_ascii_case("http") || scheme.eq_ignore_ascii_case("https"))
        && is_loopback_authority(authority, port)
}

fn segment(value: &str) -> bool {
    (1..=128).contains(&value.len())
        && value
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'-'))
}

fn plugin_path(path: &str) -> bool {
    path.len() <= 512
        && path
            .strip_prefix("/v1/")
            .or_else(|| path.strip_prefix("/api/v1/"))
            .is_some_and(|rest| rest.split('/').all(segment))
}

fn private_path(path: &str) -> bool {
    let rest = path
        .strip_prefix("/v1/")
        .or_else(|| path.strip_prefix("/api/v1/"));
    rest.and_then(|value| value.split('/').next())
        .is_some_and(|first| matches!(first, "account" | "auth"))
        || requires_capability(path)
}

enum Route<'a> {
    Health,
    Named { source: &'a str, path: &'a str },
    Catalog(&'a str),
}

fn route_for(path: &str) -> Option<Route<'_>> {
    if path == "/health" {
        return Some(Route::Health);
    }
    if let Some(rest) = path.strip_prefix("/sources/") {
        let split = rest.find('/')?;
        let (source, path) = rest.split_at(split);
        return (valid_source_id(source) && plugin_path(path) && !private_path(path))
            .then_some(Route::Named { source, path });
    }

    let path = path.strip_suffix('/').unwrap_or(path);
    let parts: Vec<_> = path.strip_prefix("/api/v1/")?.split('/').collect();
    match parts.as_slice() {
        ["novels", id]
        | ["books", id]
        | ["books", id, "detail" | "directory"]
        | ["books", id, "directory", "novel" | "catalog"]
            if segment(id) =>
        {
            Some(Route::Catalog(path))
        }
        _ => None,
    }
}

async fn handle_request(
    State(state): State<ServiceState>,
    incoming: axum::extract::Request,
) -> Response {
    if let Some(reason) = request_refusal(incoming.headers(), state.port) {
        return error_response(StatusCode::FORBIDDEN, reason);
    }
    let Some(route) = route_for(incoming.uri().path()) else {
        return error_response(StatusCode::NOT_FOUND, "not found");
    };
    if incoming.method() != Method::GET {
        let mut response = error_response(StatusCode::METHOD_NOT_ALLOWED, "method not allowed");
        response
            .headers_mut()
            .insert(header::ALLOW, header::HeaderValue::from_static("GET"));
        return response;
    }
    if matches!(route, Route::Health) {
        return json_response(
            StatusCode::OK,
            json!({"status":"ok","devices":0}).to_string(),
        );
    }
    let query = incoming.uri().query().unwrap_or("").to_owned();
    if query.len() > 4096 {
        return error_response(
            StatusCode::BAD_REQUEST,
            "plugin query exceeds the size limit",
        );
    }
    let (source, path) = match route {
        Route::Named { source, path } => (Some(source.to_owned()), path.to_owned()),
        Route::Catalog(path) => (None, path.to_owned()),
        Route::Health => unreachable!(),
    };
    let result = tokio::task::spawn_blocking(move || {
        if let Some(source) = source {
            novel_wasm::installed_request(&state.plugins.root, &source, &path, &query, "GET", &[])
        } else {
            novel_wasm::request_for_capability(
                &state.plugins.root,
                "bookstoreFeed",
                &path,
                &query,
                "GET",
                &[],
                None,
            )
        }
    });
    match crate::upstream::budget::within(crate::upstream::budget::HTTP_REQUEST_TIMEOUT, result)
        .await
    {
        Ok(Ok(Ok((status, bytes)))) if (200..=599).contains(&status) => {
            json_response(StatusCode::from_u16(status).unwrap(), bytes)
        }
        Ok(Ok(Err(message))) => error_response(StatusCode::SERVICE_UNAVAILABLE, &message),
        Ok(_) => error_response(StatusCode::BAD_GATEWAY, "plugin runtime failed"),
        Err(()) => error_response(StatusCode::GATEWAY_TIMEOUT, "request deadline exceeded"),
    }
}

fn error_response(status: StatusCode, message: &str) -> Response {
    json_response(status, json!({"success":false,"error":message}).to_string())
}

fn json_response(status: StatusCode, body: impl Into<Body>) -> Response {
    Response::builder()
        .status(status)
        .header(header::CONTENT_TYPE, JSON_CONTENT_TYPE)
        .header(header::CACHE_CONTROL, "no-store")
        .header(header::REFERRER_POLICY, "no-referrer")
        .header(header::X_CONTENT_TYPE_OPTIONS, "nosniff")
        .body(body.into())
        .unwrap_or_else(|_| StatusCode::INTERNAL_SERVER_ERROR.into_response())
}
