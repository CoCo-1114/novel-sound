//! A transport with the same shape as the native implementation. The guest
//! produces the complete request and the host owns its HTTPS connection.

use std::{io::Read, time::Duration};

use base64::{engine::general_purpose::STANDARD, Engine as _};
use serde::Deserialize;
use serde_json::json;

use crate::novel_guest::capability;

pub const API_BODY_LIMIT_BYTES: usize = 8 * 1024 * 1024;

#[derive(Debug, Clone)]
pub struct RawResponse {
    pub status: u16,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

impl RawResponse {
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers
            .iter()
            .find(|(key, _)| key.eq_ignore_ascii_case(name))
            .map(|(_, value)| value.as_str())
    }
}

#[derive(Debug, Clone)]
pub enum TransportError {
    Network(String),
    TooLarge(String),
}

pub struct HttpTransport(Duration);

#[derive(Deserialize)]
struct Reply {
    status: u16,
    headers: Vec<(String, String)>,
    body: String,
}

impl HttpTransport {
    pub fn new(secs: u64) -> Result<Self, String> {
        Ok(Self(Duration::from_secs(secs)))
    }

    pub async fn request(
        &self,
        method: &str,
        url: &str,
        headers: &[(String, String)],
        body: Option<Vec<u8>>,
        timeout: Option<Duration>,
    ) -> Result<RawResponse, TransportError> {
        self.request_with_limit(method, url, headers, body, timeout, None)
            .await
    }

    pub async fn request_with_limit(
        &self,
        method: &str,
        url: &str,
        headers: &[(String, String)],
        body: Option<Vec<u8>>,
        timeout: Option<Duration>,
        limit: Option<usize>,
    ) -> Result<RawResponse, TransportError> {
        let timeout = super::budget::cap_timeout(timeout.unwrap_or(self.0));
        let limit = limit
            .unwrap_or(API_BODY_LIMIT_BYTES)
            .min(API_BODY_LIMIT_BYTES);
        let headers: Vec<_> = headers
            .iter()
            .filter(|(name, _)| {
                !["host", "connection", "content-length", "transfer-encoding"]
                    .iter()
                    .any(|managed| name.eq_ignore_ascii_case(managed))
            })
            .collect();
        let input = json!({
            "method": method, "url": url, "headers": headers,
            "body": body.map(|body| STANDARD.encode(body)),
            "timeoutMs": timeout.as_millis() as u64, "limit": limit,
        });
        let network_error = || TransportError::Network("plugin HTTPS request failed".into());
        let reply = capability(0, input.to_string().as_bytes()).map_err(|error| {
            if error == -2 {
                TransportError::TooLarge("response exceeds size limit".into())
            } else {
                network_error()
            }
        })?;
        let reply: Reply = serde_json::from_slice(&reply).map_err(|_| network_error())?;
        let mut body = STANDARD.decode(reply.body).map_err(|_| network_error())?;
        if body.starts_with(&[0x1f, 0x8b]) {
            let mut plain = Vec::new();
            flate2::read::GzDecoder::new(body.as_slice())
                .take(limit as u64 + 1)
                .read_to_end(&mut plain)
                .map_err(|_| network_error())?;
            body = plain;
        }
        if body.len() > limit {
            return Err(TransportError::TooLarge(
                "response exceeds size limit".into(),
            ));
        }
        Ok(RawResponse {
            status: reply.status,
            headers: reply.headers,
            body,
        })
    }
}

#[cfg(feature = "novel-wasm-fanqie")]
pub fn account_transport() -> Result<HttpTransport, String> {
    HttpTransport::new(12)
}

#[cfg(feature = "novel-wasm-fanqie")]
impl HttpTransport {
    pub async fn request_bounded(
        &self,
        method: &str,
        url: &str,
        headers: &[(String, String)],
        limit: usize,
    ) -> Result<RawResponse, TransportError> {
        self.request_with_limit(method, url, headers, None, None, Some(limit))
            .await
    }

    pub async fn request_body_bounded(
        &self,
        method: &str,
        url: &str,
        headers: &[(String, String)],
        body: Vec<u8>,
        limit: usize,
    ) -> Result<RawResponse, TransportError> {
        self.request_with_limit(method, url, headers, Some(body), None, Some(limit))
            .await
    }
}
