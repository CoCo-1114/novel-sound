//! Runtime configuration for the application host.

use serde::Deserialize;

#[derive(Debug, Clone, Deserialize, Default)]
pub struct NetworkProxy {
    #[serde(default)]
    pub enabled: bool,
    #[serde(default)]
    pub url: String,
}

#[derive(Debug, Clone, Deserialize, Default)]
pub struct Config {
    #[serde(default)]
    pub network_proxy: NetworkProxy,
}

impl Config {
    pub fn load(path: &str) -> Result<Self, String> {
        let data = std::fs::read(path).map_err(|e| format!("read config {path}: {e}"))?;
        serde_json::from_slice(&data).map_err(|e| format!("parse config {path}: {e}"))
    }
}

