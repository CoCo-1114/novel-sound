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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn app_config_reads_only_its_own_settings() {
        let config: Config = serde_json::from_str(
            r#"{"network_proxy":{"enabled":true,"url":"http://127.0.0.1:7890"},
                "upstream":[1,2],"anti_crawler":true,"algorithm_type":{},"port":18921}"#,
        )
        .unwrap();
        assert!(config.network_proxy.enabled);
        assert_eq!(config.network_proxy.url, "http://127.0.0.1:7890");
    }
}
