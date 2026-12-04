//! Series metadata and episode directories for the source module.

use futures::future::BoxFuture;
use serde_json::{json, Map, Value};

use crate::endpoints::base::{
    video_detail_headers, video_detail_url, Upstream, UpstreamMode, UpstreamRequestSpec,
    UA_ANDROID_BROWSER,
};
use crate::endpoints::util::{default_val, go_query_escape, int_default, user_agent_headers};
use crate::endpoints::{Ctx, Params, Server};
use crate::error::{ApiError, ApiResult};

/// Reading directory endpoint used as the primary pseries directory source.
const DIRECTORY_READING_URL: &str =
    "https://api5-normal-sinfonlineb.fqnovel.com/reading/bookapi/directory/all_items/v?";
const DIRECTORY_READING_QUERY_SUFFIX: &str = "&book_info_md5=&need_version=true&device_id={device_id}&ac=wifi&channel=xiaomi_1967_64&aid=1967&app_name=novelapp&version_code=65132&version_name=6.5.1.32&device_platform=android&os=android&ssmix=a&device_type=FRD-AL10&device_brand=honor&language=zh&os_api=28&os_version=9&manifest_version_code=65132&resolution=1080*1920&dpi=480&update_version_code=65132&pv_player=65132&=&need_personal_recommend=1&player_so_load=1&is_android_pad_screen=0&host_abi=arm64-v8a&dragon_device_type=phone&rom_version=FRD-AL10+8.0.0.556%28C00%29&compliance_status=0";

// ---------------------------------------------------------------------------
// video_detail.go
// ---------------------------------------------------------------------------

fn handle_video_detail<'a>(ctx: &'a Ctx, params: &'a Params) -> BoxFuture<'a, ApiResult<Value>> {
    Box::pin(async move {
        let series_id = video_detail_series_id(params)?;
        let (platform, has_platform) = optional_int(&params.get_str("video_platform"));
        let body = video_detail_body(
            &series_id,
            int_default(&params.get_str("video_id_type"), 1),
            int_default(&params.get_str("source"), 5),
            platform,
            has_platform,
        )?;

        Upstream::new(ctx.up.clone())
            .json(&UpstreamRequestSpec {
                mode: UpstreamMode::DeviceSigned,
                method: Some("POST".to_string()),
                raw_url: Some(video_detail_url()),
                body: Some(body),
                headers: video_detail_headers(),
                ..Default::default()
            })
            .await
    })
}

fn video_detail_series_id(params: &Params) -> ApiResult<String> {
    let series_id = {
        let primary = params.get_str("series_id");
        if primary.is_empty() {
            default_val(&params.get_str("video_id"), &params.get_str("item_ids"))
        } else {
            primary
        }
    };
    if series_id.is_empty() {
        return Err(ApiError::BadRequest("缺少series_id参数".to_string()));
    }
    Ok(series_id)
}

fn optional_int(raw: &str) -> (i64, bool) {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return (0, false);
    }
    (int_default(trimmed, 0), true)
}

fn video_detail_body(
    series_id: &str,
    video_id_type: i64,
    source: i64,
    video_platform: i64,
    has_platform: bool,
) -> ApiResult<Vec<u8>> {
    let mut biz_param = Map::new();
    biz_param.insert("device_level".to_string(), json!(3));
    biz_param.insert("need_all_video_definition".to_string(), json!(true));
    biz_param.insert("need_mp4_align".to_string(), json!(false));
    biz_param.insert("source".to_string(), json!(source));
    biz_param.insert("use_os_player".to_string(), json!(false));
    biz_param.insert("video_id_type".to_string(), json!(video_id_type));
    if has_platform {
        biz_param.insert("video_platform".to_string(), json!(video_platform));
    }

    let mut out = Map::new();
    out.insert(
        "series_id".to_string(),
        Value::String(series_id.to_string()),
    );
    out.insert("biz_param".to_string(), Value::Object(biz_param));
    serde_json::to_vec(&out)
        .map_err(|e| ApiError::Internal(format!("marshal video detail body: {e}")))
}

// ---------------------------------------------------------------------------
// pseries.go
// ---------------------------------------------------------------------------

fn handle_pseries<'a>(ctx: &'a Ctx, params: &'a Params) -> BoxFuture<'a, ApiResult<Value>> {
    Box::pin(async move {
        let pseries_id = params.get_str("pseries_id");
        if pseries_id.is_empty() {
            return Err(ApiError::BadRequest("缺少pseries_id参数".to_string()));
        }
        directory_reading(ctx, &pseries_id).await
    })
}

/// The directory payload shared by novel, drama and manga routes.
async fn directory_reading(ctx: &Ctx, book_id: &str) -> ApiResult<Value> {
    let u = format!(
        "{DIRECTORY_READING_URL}book_type=0&item_data_list_md5=&catalog_data_md5=&book_id={}{DIRECTORY_READING_QUERY_SUFFIX}",
        go_query_escape(book_id)
    );
    Upstream::new(ctx.up.clone())
        .json(&UpstreamRequestSpec {
            mode: UpstreamMode::DeviceSigned,
            raw_url: Some(u),
            headers: user_agent_headers(UA_ANDROID_BROWSER),
            ..Default::default()
        })
        .await
}

pub(crate) fn register(s: &mut Server) {
    s.add_route("video_detail", handle_video_detail);
    s.add_route("pseries", handle_pseries);
}
