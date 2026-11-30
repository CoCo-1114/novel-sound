use std::io::{Cursor, Read};

use base64::{engine::general_purpose::STANDARD, Engine as _};
use serde::Deserialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};

pub const MAX_ARCHIVE: usize = 16 * 1024 * 1024;
const MAX_MODULE: usize = 12 * 1024 * 1024;
const MAX_MANIFEST: usize = 16 * 1024;

const DISTRIBUTION_PUBLISHER: &str = "zET8HFFNBgX3Mw1lpAMiWCD+PP9kb+ssU2iSquCoF7w=";
const PREVIOUS_DISTRIBUTION_PUBLISHER: &str = "NPH/lu1l4SHS/OUPmqhKzsmPfylQ5w7v0GV3WI5xtoU=";
const ORIGINAL_DISTRIBUTION_PUBLISHER: &str = "aPz7tpmuIW+7bHFhqMxGGdDbiHpoh/rjwCs7nVkiT5o=";
const PREVIOUS_COMPAT_PUBLISHER: &str = "KfdoJ/G3rZRopDKO2VMTOOSv5GsXhB3vBxuW0kIdvbk=";

fn official_publisher() -> &'static str {
    option_env!("FQ_NOVEL_WASM_PUBLISHER").unwrap_or(DISTRIBUTION_PUBLISHER)
}

fn previous_publisher() -> &'static str {
    option_env!("FQ_NOVEL_WASM_LEGACY_PUBLISHER").unwrap_or(PREVIOUS_DISTRIBUTION_PUBLISHER)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Manifest {
    manifest_version: u32,
    api_version: u32,
    pub source_id: String,
    name: String,
    pub version: String,
    protocol: String,
    #[serde(default)]
    pub bookstore_feed: bool,
    pub https_hosts: Vec<String>,
    pub publisher: String,
    module_sha256: String,
}

impl Manifest {
    pub fn summary(&self) -> Value {
        json!({
            "sourceId": self.source_id, "name": self.name, "version": self.version,
            "protocol": self.protocol, "bookstoreFeed": self.bookstore_feed,
            "httpsHosts": self.https_hosts, "publisher": self.publisher,
        })
    }

    pub fn revision(&self) -> Result<[u32; 3], String> {
        let chunks: Vec<_> = self.version.split('.').collect();
        if chunks.len() != 3
            || chunks.iter().any(|part| {
                part.is_empty()
                    || part.len() > 9
                    || !part.bytes().all(|byte| byte.is_ascii_digit())
                    || (part.len() > 1 && part.starts_with('0'))
            })
        {
            return Err("插件版本须为三个数字段".into());
        }
        Ok([
            chunks[0].parse().unwrap(),
            chunks[1].parse().unwrap(),
            chunks[2].parse().unwrap(),
        ])
    }
}

pub(super) struct Package {
    pub manifest: Manifest,
    pub wasm: Vec<u8>,
}

pub(super) fn read_package(data: &[u8], allow_legacy: bool) -> Result<Package, String> {
    if data.len() > MAX_ARCHIVE {
        return Err("书源 ZIP 过大".into());
    }
    let mut archive = zip::ZipArchive::new(Cursor::new(data)).map_err(|_| "无效的书源 ZIP")?;
    if archive.len() != 3 {
        return Err("书源 ZIP 必须包含清单、签名和一个 WebAssembly 模块".into());
    }
    let mut manifest = None;
    let mut signature = None;
    let mut module = None;
    for index in 0..archive.len() {
        let mut entry = archive.by_index(index).map_err(|_| "无法读取书源 ZIP")?;
        if !entry.is_file() || entry.is_symlink() {
            return Err("书源 ZIP 含无效条目".into());
        }
        let (slot, limit) = match entry.name() {
            "manifest.json" => (&mut manifest, MAX_MANIFEST),
            "manifest.sig" => (&mut signature, 64),
            "source.wasm" => (&mut module, MAX_MODULE),
            _ => return Err("书源 ZIP 含未知条目".into()),
        };
        if slot.is_some() || entry.size() > limit as u64 {
            return Err("书源 ZIP 含重复或超限条目".into());
        }
        let mut bytes = Vec::new();
        entry
            .by_ref()
            .take(limit as u64 + 1)
            .read_to_end(&mut bytes)
            .map_err(|_| "书源 ZIP 内容已损坏")?;
        if bytes.len() > limit {
            return Err("书源 ZIP 含超限条目".into());
        }
        *slot = Some(bytes);
    }
    let (manifest, signature, wasm) = (
        manifest.ok_or("缺少插件清单")?,
        signature.ok_or("缺少插件签名")?,
        module.ok_or("缺少插件模块")?,
    );
    let fields: Manifest = serde_json::from_slice(&manifest).map_err(|_| "书源清单无效")?;
    if fields.manifest_version != 1
        || fields.api_version != 1
        || !valid_id(&fields.source_id)
        || fields.name.trim().is_empty()
        || fields.name.chars().count() > 80
        || fields.https_hosts.len() > 32
        || fields.https_hosts.iter().any(|host| !valid_host(host))
    {
        return Err("书源清单的版本、来源或网络权限无效".into());
    }
    fields.revision()?;
    let trusted = fields.publisher == official_publisher();
    let legacy = allow_legacy && is_legacy(&fields.publisher);
    if (fields.protocol != "json-v1"
        && !(fields.protocol == "native-v1" && ((trusted && fields.bookstore_feed) || legacy)))
        || (is_legacy(&fields.publisher) && !allow_legacy)
    {
        return Err("插件发布者或接口类型不受支持".into());
    }
    let key = STANDARD
        .decode(&fields.publisher)
        .map_err(|_| "书源签名公钥无效")?;
    if STANDARD.encode(&key) != fields.publisher
        || key.len() != 32
        || ring::signature::UnparsedPublicKey::new(&ring::signature::ED25519, key)
            .verify(&manifest, &signature)
            .is_err()
        || hex::encode(Sha256::digest(&wasm)) != fields.module_sha256
    {
        return Err("书源 ZIP 签名或模块校验失败".into());
    }
    Ok(Package {
        manifest: fields,
        wasm,
    })
}

pub(super) fn is_legacy(publisher: &str) -> bool {
    official_publisher() != publisher
        && (previous_publisher() == publisher
            || ORIGINAL_DISTRIBUTION_PUBLISHER == publisher
            || PREVIOUS_COMPAT_PUBLISHER == publisher)
}

pub(super) fn can_replace_publisher(previous: &str, candidate: &str) -> bool {
    is_legacy(previous) && candidate == official_publisher()
}

pub(crate) fn valid_id(value: &str) -> bool {
    value.len() <= 32
        && value.as_bytes().first().is_some_and(u8::is_ascii_lowercase)
        && value.bytes().all(|byte| {
            byte.is_ascii_lowercase() || byte.is_ascii_digit() || matches!(byte, b'_' | b'-')
        })
}

fn valid_host(value: &str) -> bool {
    value.len() <= 253
        && value.contains('.')
        && value.parse::<std::net::IpAddr>().is_err()
        && value.split('.').all(|label| {
            !label.is_empty()
                && label.len() <= 63
                && !label.starts_with('-')
                && !label.ends_with('-')
                && label
                    .bytes()
                    .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'-')
        })
        && !value.ends_with(".local")
        && !value.ends_with(".localhost")
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::fs;

    #[test]
    fn previous_distribution_publishers_can_migrate_to_the_current_key() {
        let distribution = official_publisher();

        assert!(is_legacy(previous_publisher()));
        assert!(is_legacy(ORIGINAL_DISTRIBUTION_PUBLISHER));
        assert!(is_legacy(PREVIOUS_COMPAT_PUBLISHER));
        assert!(!is_legacy(distribution));
        assert!(!is_legacy("unrecognized-publisher"));

        assert!(can_replace_publisher(
            PREVIOUS_COMPAT_PUBLISHER,
            distribution
        ));
        assert!(can_replace_publisher(previous_publisher(), distribution));
        assert!(can_replace_publisher(
            ORIGINAL_DISTRIBUTION_PUBLISHER,
            distribution
        ));
        assert!(!can_replace_publisher(
            "unrecognized-publisher",
            distribution
        ));
        assert!(!can_replace_publisher(
            distribution,
            PREVIOUS_COMPAT_PUBLISHER
        ));
        assert!(!can_replace_publisher(distribution, distribution));
    }

    #[test]
    fn release_archives_keep_their_source_ids_and_use_the_distribution_key() {
        let archives = [
            (
                include_bytes!("../../../plugin/fanqie-plugin-1.0.18.zip").as_slice(),
                "fanqie",
                "native-v1",
            ),
            (
                include_bytes!("../../../plugin/fanqie-compat-plugin-1.0.18.zip").as_slice(),
                "fanqie_compat",
                "json-v1",
            ),
            (
                include_bytes!("../../../plugin/shuqi-plugin-1.0.18.zip").as_slice(),
                "shuqi",
                "json-v1",
            ),
        ];
        let root = std::env::temp_dir().join(format!(
            "novel-plugin-release-metadata-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();

        for (archive, source, protocol) in archives {
            let package = read_package(archive, false).unwrap();
            assert_eq!(package.manifest.source_id, source);
            assert_eq!(package.manifest.protocol, protocol);
            assert_eq!(package.manifest.version, "1.0.18");
            assert_eq!(package.manifest.publisher, official_publisher());

            let arguments = json!({
                "fingerprint": hex::encode(Sha256::digest(archive)),
            });
            let installed: serde_json::Value = serde_json::from_slice(
                &super::super::operate(&root, "install", &arguments.to_string(), archive).unwrap(),
            )
            .unwrap();
            assert_eq!(installed["value"]["sourceId"], source);
            assert_eq!(installed["value"]["publisher"], official_publisher());

            if source.starts_with("fanqie") {
                for capability in ["accountImport", "audioProvider", "mediaCatalog"] {
                    assert_eq!(installed["value"]["capabilities"][capability], 1);
                }
                assert!(installed["value"]["login"].is_object());
            }
        }

        let previous = read_package(
            include_bytes!("../../../plugin/fanqie-compat-plugin-1.0.14.zip"),
            true,
        )
        .unwrap();
        assert_eq!(previous.manifest.source_id, "fanqie_compat");
        assert!(is_legacy(&previous.manifest.publisher));

        let previous_native = include_bytes!("../../../plugin/fanqie-plugin-1.0.15.zip");
        assert!(read_package(previous_native, false).is_err());
        let previous_native = read_package(previous_native, true).unwrap();
        assert_eq!(previous_native.manifest.source_id, "fanqie");
        assert_eq!(previous_native.manifest.publisher, previous_publisher());

        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn compat_signer_rotation_requires_confirmation_and_preserves_source_id() {
        let old_archive =
            include_bytes!("../../../plugin/fanqie-compat-plugin-1.0.14.zip").as_slice();
        let current_archive =
            include_bytes!("../../../plugin/fanqie-compat-plugin-1.0.18.zip").as_slice();
        let old = read_package(old_archive, true).unwrap();
        let current = read_package(current_archive, false).unwrap();
        let source = old.manifest.source_id.as_str();
        let old_publisher = old.manifest.publisher.as_str();
        assert_eq!(source, current.manifest.source_id);

        let root = std::env::temp_dir().join(format!(
            "novel-plugin-signer-rotation-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();

        let old_path = super::super::package_path(&root, source, old_publisher);
        let old_data = old_path.with_extension("data");
        fs::write(&old_path, old_archive).unwrap();
        fs::write(super::super::pin_path(&root, source), old_publisher).unwrap();
        fs::write(&old_data, b"old plugin-private state").unwrap();

        let fingerprint = hex::encode(Sha256::digest(current_archive));
        let inspection: serde_json::Value = serde_json::from_slice(
            &super::super::operate(&root, "inspect", "{}", current_archive).unwrap(),
        )
        .unwrap();
        assert_eq!(inspection["value"]["sourceId"], source);
        assert_eq!(inspection["value"]["resetPublisher"], old_publisher);

        let install = |reset_publisher: Option<&str>| {
            let arguments = json!({
                "fingerprint": fingerprint,
                "resetPublisher": reset_publisher,
            });
            super::super::operate(&root, "install", &arguments.to_string(), current_archive)
        };
        assert!(install(None).is_err());
        assert_eq!(
            fs::read_to_string(super::super::pin_path(&root, source)).unwrap(),
            old_publisher
        );
        assert_eq!(fs::read(&old_data).unwrap(), b"old plugin-private state");

        let installed = install(Some(old_publisher)).unwrap();
        let installed: serde_json::Value = serde_json::from_slice(&installed).unwrap();
        assert_eq!(installed["value"]["sourceId"], source);
        assert_eq!(installed["value"]["publisher"], official_publisher());
        assert!(!old_data.exists());
        assert!(!old_path.exists());
        assert_eq!(
            fs::read_to_string(super::super::pin_path(&root, source)).unwrap(),
            official_publisher()
        );
        let duplicate = json!({"fingerprint": fingerprint});
        assert_eq!(
            super::super::operate(&root, "install", &duplicate.to_string(), current_archive,)
                .unwrap_err(),
            "插件更新需要更高版本"
        );

        let listing: serde_json::Value =
            serde_json::from_slice(&super::super::operate(&root, "list", "{}", &[]).unwrap())
                .unwrap();
        assert_eq!(listing["value"].as_array().unwrap().len(), 1);
        assert_eq!(listing["value"][0]["sourceId"], source);
        assert_eq!(listing["value"][0]["version"], "1.0.18");

        fs::remove_dir_all(root).unwrap();
    }
}
