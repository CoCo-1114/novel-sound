//! JNI entry point for the separately installed Android novel source APKs.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use jni::objects::{JByteArray, JClass, JString};
use jni::EnvUnowned;
use once_cell::sync::OnceCell;
use serde_json::json;
use tokio::runtime::Runtime;

use crate::device::DevicePool;
use crate::dispatch::{dispatch, Request, Response, ResponseBody};
use crate::endpoints::{Ctx, Server};
use crate::novel_profile::NovelPluginProfile;
use crate::novel_source_config::SourceConfig;

static RUNTIME: OnceCell<Runtime> = OnceCell::new();
static SERVER: tokio::sync::OnceCell<Server> = tokio::sync::OnceCell::const_new();

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_fqapp_novel_NovelSourceProvider_request<'local>(
    mut env: EnvUnowned<'local>,
    _class: JClass<'local>,
    source: JString<'local>,
    files: JString<'local>,
    pool_key: JByteArray<'local>,
    method: JString<'local>,
    path: JString<'local>,
    query: JString<'local>,
) -> JByteArray<'local> {
    env.with_env(|env| -> jni::errors::Result<_> {
        let key = zeroize::Zeroizing::new(env.convert_byte_array(&pool_key)?);
        let response = request(
            &source.to_string(),
            &files.to_string(),
            &key,
            &method.to_string(),
            &path.to_string(),
            &query.to_string(),
        );
        let mut payload = (i32::from(response.status)).to_be_bytes().to_vec();
        if let ResponseBody::Bytes(body) = response.body {
            payload.extend(body);
        }
        env.byte_array_from_slice(&payload)
    })
    .resolve::<jni::errors::LogErrorAndDefault>()
}

fn request(
    source: &str,
    files: &str,
    key: &[u8],
    method: &str,
    path: &str,
    query: &str,
) -> Response {
    let profile = match source {
        #[cfg(feature = "novel-android-fanqie")]
        "fanqie" => NovelPluginProfile::Fanqie,
        #[cfg(feature = "novel-android-shuqi")]
        "shuqi" => NovelPluginProfile::Shuqi,
        _ => return failure(404, "书源不匹配"),
    };
    if path == "/v1/meta" && method == "GET" {
        return Response::json(200, &profile.meta());
    }
    if !profile.allows(path) || !profile.allows_method(path, method) || query.len() > 4096 {
        return failure(404, "不支持此书源请求");
    }
    let Ok(runtime) = RUNTIME.get_or_try_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
    }) else {
        return failure(502, "书源初始化失败");
    };
    runtime.block_on(async {
        let server = match SERVER
            .get_or_try_init(|| init(profile, Path::new(files), key))
            .await
        {
            Ok(server) => server,
            Err(error) => {
                log::warn!("novel source initialization failed: {error}");
                return failure(502, "书源初始化失败");
            }
        };
        let request = Request {
            method: method.into(),
            path: path.to_owned(),
            query: profile.query(path, query),
            ..Request::default()
        };
        crate::upstream::budget::within(
            crate::upstream::budget::HTTP_REQUEST_TIMEOUT,
            dispatch(server, &request),
        )
        .await
        .unwrap_or_else(|()| failure(504, "书源请求超时"))
    })
}

async fn init(profile: NovelPluginProfile, files: &Path, key: &[u8]) -> Result<Server, String> {
    crate::core_log::install(files);
    let config = SourceConfig::default();
    let pool = match profile {
        #[cfg(feature = "novel-android-fanqie")]
        NovelPluginProfile::Fanqie => {
            crate::device::register::set_upstream_identity(config.upstream.clone());
            crate::device::pool_crypto::provision_pool_key(key.to_vec())?;
            DevicePool::for_runtime(files.join("device_pool.json")).await?
        }
        _ => DevicePool::new(PathBuf::new()).await?,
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

fn failure(status: u16, message: &str) -> Response {
    Response::json(status, &json!({"success": false, "error": message}))
}
