pub(crate) const SESSION_COOKIES: [&str; 3] = ["sessionid", "sessionid_ss", "sid_tt"];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NovelPluginProfile {
    Fanqie,
    Shuqi,
}

impl NovelPluginProfile {
    pub(crate) fn source_id(self) -> &'static str {
        match self {
            Self::Fanqie => "fanqie",
            Self::Shuqi => "shuqi",
        }
    }

    pub(crate) fn meta(self) -> serde_json::Value {
        let mut meta = serde_json::json!({
            "apiVersion": 1,
            "sourceId": self.source_id(),
            "bookstoreFeed": self == Self::Fanqie,
        });
        if self == Self::Fanqie {
            meta["capabilities"] = serde_json::json!({
                "home": 1, "accountImport": 1, "audioProvider": 1, "mediaCatalog": 1
            });
            meta["login"] = serde_json::json!({
                "entryUrl": "https://fanqienovel.com/main/writer/login",
                "cookieUrl": "https://fanqienovel.com/",
                "navigationHosts": [
                    "fanqienovel.com", "*.fanqienovel.com",
                    "snssdk.com", "*.snssdk.com",
                    "bytedance.com", "*.bytedance.com",
                    "zijieapi.com", "*.zijieapi.com"
                ],
                "sessionCookies": SESSION_COOKIES
            });
            meta["bookShareUrl"] = serde_json::json!("https://fanqienovel.com/page/{bookId}");
            meta["channels"] = serde_json::json!([
                {"id":"recommended","title":"推荐"},
                {"id":"novels","title":"小说"},
                {"id":"dramas","title":"短剧","kind":"video"},
                {"id":"animated","title":"漫剧","kind":"manju"},
                {"id":"comics","title":"漫画","kind":"manga"},
                {"id":"audiobooks","title":"听书","kind":"audio"},
                {"id":"stories","title":"短篇","kind":"ugc"}
            ]);
            meta["searchFilters"] = serde_json::json!([
                {"id":"rating","title":"评分不限","field":"score","options":[
                    {"id":"eight","title":"8 分及以上","min":8},
                    {"id":"nine","title":"9 分及以上","min":9}
                ]},
                {"id":"status","title":"状态不限","field":"creationStatus","options":[
                    {"id":"complete","title":"已完结","min":0,"max":1},
                    {"id":"ongoing","title":"连载中","min":1,"max":2},
                    {"id":"paused","title":"已停更","min":4,"max":5}
                ]},
                {"id":"length","title":"字数不限","field":"wordNumber","options":[
                    {"id":"under-300k","title":"30 万字以下","max":300000},
                    {"id":"300k-to-1m","title":"30–100 万字","min":300000,"max":1000000},
                    {"id":"1m-to-3m","title":"100–300 万字","min":1000000,"max":3000000},
                    {"id":"over-3m","title":"300 万字以上","min":3000000}
                ]}
            ]);
        }
        meta
    }

    pub(crate) fn allows(self, path: &str) -> bool {
        self.query_keys(path).is_some()
    }

    pub(crate) fn allows_method(self, path: &str, method: &str) -> bool {
        if self != Self::Fanqie {
            return method == "GET";
        }
        let parts: Vec<_> = path.split('/').collect();
        let required = match parts.as_slice() {
            ["", "api", "v1", "comments", _, "digg" | "reply" | "replies"]
            | ["", "api", "v1", "series", _, "comments", "add"]
            | ["", "api", "v1", "videos", _, "danmaku", "add"] => "POST",
            _ => "GET",
        };
        method == required
    }

    fn query_keys(self, path: &str) -> Option<&'static [&'static str]> {
        let path = path.strip_prefix("/api/v1/")?;
        if self == Self::Shuqi {
            return match path {
                "shuqi/search" => Some(&["key"]),
                "shuqi/book" | "shuqi/toc" => Some(&["book_id"]),
                "shuqi/chapter" => Some(&["book_id", "chapter_id"]),
                _ => None,
            };
        }

        let parts: Vec<_> = path.split('/').collect();
        match parts.as_slice() {
            ["search"] | ["search", "catalog"] => Some(&["query", "q", "offset"]),
            ["search", "media"] => Some(&["query", "offset", "tab_type"]),
            ["search", "suggest"] => Some(&["q"]),
            ["search", "hot"] => Some(&[]),
            ["search", "cue"] => Some(&["tab_name"]),
            ["category"] => Some(&["category_tab"]),
            ["recommend", "homepage"] => Some(&["offset", "session_id"]),
            ["recommend", "media-home"] => Some(&["offset", "session_id"]),
            ["recommend", "channels"] => Some(&["tab_type", "last_tab_type"]),
            ["recommend", "series-feed"] => Some(&[
                "cell_id",
                "offset",
                "session_id",
                "tab_type",
                "client_req_type",
                "unlimited_selector_change_type",
                "xigua_category_filter",
            ]),
            ["recommend", "ugc-stories"] => Some(&["offset", "session_id"]),
            ["books", id]
            | ["books", id, "detail" | "directory" | "related" | "tones" | "video-match" | "share"]
                if valid_novel_id(id) =>
            {
                Some(&[])
            }
            ["books", id, "directory", "novel" | "catalog"] if valid_novel_id(id) => Some(&[]),
            ["novels", id] if valid_novel_id(id) => Some(&[]),
            ["books", id, "comments"] if valid_novel_id(id) => Some(&["offset", "count"]),
            ["books", id, "reviews"] if valid_novel_id(id) => Some(&[
                "group_id",
                "group_type",
                "comment_source",
                "comment_type",
                "server_channel",
                "para_index",
                "item_version",
                "count",
                "cursor",
                "comment_ids",
            ]),
            ["books", id, "chapters", "summary"] if valid_novel_id(id) => Some(&["item_ids"]),
            ["items", id] if valid_novel_id(id) => Some(&[]),
            ["chapters", "batch" | "full"] => Some(&["book_id", "item_ids"]),
            ["chapters", id] | ["chapters", id, "novel"] if valid_novel_id(id) => Some(&[]),
            ["chapters", id, "reviews"] if valid_novel_id(id) => {
                Some(&["comment_source", "item_version"])
            }
            ["chapters", id, "timeline"] if valid_novel_id(id) => Some(&["genre", "tone_id"]),
            ["chapters", id, "timepoints"] if valid_novel_id(id) => {
                Some(&["book_id", "req_type", "tone_id"])
            }
            ["audio", "books", id] if valid_novel_id(id) => Some(&[]),
            ["audio", "play"] => Some(&["book_id", "item_ids", "tone_id"]),
            ["audio", "wkcontent", id] if valid_novel_id(id) => Some(&["genre", "tone_id"]),
            ["audio", "books", id, "chapters", chapter]
                if valid_novel_id(id) && valid_novel_id(chapter) =>
            {
                Some(&["tone_id"])
            }
            ["series", id] | ["videos", id, "detail"] if valid_novel_id(id) => {
                Some(&["video_platform", "video_id_type", "source"])
            }
            ["series", id, "related"] if valid_novel_id(id) => Some(&[]),
            ["manga", "videos", id] if valid_novel_id(id) => Some(&[]),
            ["manga", id] if valid_novel_id(id) => Some(&["book_id", "api_type", "show_html"]),
            ["series", id, "share"] if valid_novel_id(id) => Some(&[
                "album_id",
                "current_chapter_id",
                "first_chapter_id",
                "share_timestamp",
                "entrance",
                "video_type",
            ]),
            ["series", id, "comments"] if valid_novel_id(id) => Some(&[
                "cursor",
                "count",
                "sort",
                "need_count",
                "tag",
                "insert_comment_ids",
            ]),
            ["series", id, "comments", "add"] if valid_novel_id(id) => {
                Some(&["text", "comment_type", "data_type", "score", "vid"])
            }
            ["series", id, "comments", comment, "replies"]
                if valid_novel_id(id) && valid_novel_id(comment) =>
            {
                Some(&["cursor", "count", "ref_reply_id", "insert_reply_ids"])
            }
            ["series", id, "hot-comments"] if valid_novel_id(id) => {
                Some(&["vid", "server_channel", "insert_comment_ids"])
            }
            ["videos", vid, "danmaku"] if valid_video_id(vid) => Some(&[
                "series_id",
                "start_offset_time",
                "playlet_item_duration",
                "cursor",
            ]),
            ["videos", vid] if valid_video_id(vid) => {
                Some(&["mode", "transcode", "_playback_purpose"])
            }
            ["videos", vid, "danmaku", "add"] if valid_video_id(vid) => {
                Some(&["series_id", "text", "offset", "comment_type"])
            }
            ["comments", "short-url"] => Some(&["target"]),
            ["comments", id, "digg"] if valid_novel_id(id) => {
                Some(&["liked", "target_type", "book_id"])
            }
            ["comments", id, "reply"] if valid_novel_id(id) => {
                Some(&["text", "series_id", "reply_to_user_id", "reply_to_reply_id"])
            }
            ["comments", id, "replies"] if valid_novel_id(id) => {
                Some(&["group_id", "book_id", "comment_source", "count"])
            }
            ["authors", id] if valid_novel_id(id) => Some(&[]),
            ["rank", id] if valid_novel_id(id) => {
                Some(&["algo_type", "rank_sub_info_id", "offset"])
            }
            _ => None,
        }
    }

    pub(crate) fn query(self, path: &str, raw: &str) -> String {
        let keys = self.query_keys(path).unwrap_or_default();
        let mut query = url::form_urlencoded::Serializer::new(String::new());
        query.extend_pairs(
            url::form_urlencoded::parse(raw.as_bytes())
                .filter(|(key, _)| keys.contains(&key.as_ref())),
        );
        if self == Self::Fanqie && path == "/api/v1/search/media" {
            if !url::form_urlencoded::parse(raw.as_bytes())
                .any(|(key, value)| key == "tab_type" && matches!(value.as_ref(), "2" | "8" | "11"))
            {
                return "tab_type=3&count=0".to_owned();
            }
            query.append_pair("count", "10");
        }
        if self == Self::Fanqie && path == "/api/v1/search" {
            query.append_pair("tab_type", "3");
            query.append_pair("count", "10");
        }
        if self == Self::Fanqie && path == "/api/v1/recommend/media-home" {
            let requested = url::form_urlencoded::parse(raw.as_bytes())
                .find(|(key, _)| key == "tab_type")
                .map(|(_, value)| value.into_owned());
            let (tab, index) = match requested.as_deref() {
                Some("8") => ("8", "2"),
                Some("24") => ("24", "3"),
                Some("16") => ("16", "0"),
                Some("5") => ("5", "5"),
                _ => ("2", "0"),
            };
            query.append_pair("tab_type", tab);
            query.append_pair("tab_index", index);
        }
        if self == Self::Fanqie && path == "/api/v1/recommend/homepage" {
            let novels = url::form_urlencoded::parse(raw.as_bytes())
                .find(|(key, _)| key == "tab_type")
                .is_some_and(|(_, value)| value == "25");
            let (tab, index) = if novels { ("25", "1") } else { ("2", "0") };
            query.append_pair("tab_type", tab);
            query.append_pair("tab_index", index);
        }
        query.finish()
    }

    pub(crate) fn register(self, server: &mut crate::endpoints::Server) {
        use crate::endpoints;
        match self {
            Self::Fanqie => {
                #[cfg(legacy_catalog_handlers)]
                {
                    endpoints::search::register_media(server);
                    endpoints::search::register_novels(server);
                    endpoints::book::register_media(server);
                    endpoints::book::register_novels(server);
                    endpoints::content::register(server);
                    endpoints::full::register(server);
                    endpoints::home::register(server);
                    endpoints::home::register_bookstore(server);
                    endpoints::series::register(server);
                    endpoints::manga::register(server);
                    endpoints::video_resolver::register(server);
                    endpoints::author::register_media(server);
                    endpoints::author::register_novels(server);
                    endpoints::comments::register_novels(server);
                    endpoints::comments::register_media(server);
                    endpoints::audio::register(server);
                    endpoints::wkcontent::register(server);
                    endpoints::reader_video::register(server);
                }
            }
            Self::Shuqi => {
                #[cfg(any(
                    all(target_os = "wasi", feature = "novel-wasm-shuqi"),
                    not(any(target_os = "wasi", target_os = "android", windows)),
                    feature = "source-tests",
                    feature = "novel-android-shuqi"
                ))]
                endpoints::shuqi::register(server);
            }
        }
    }
}

#[cfg(test)]
mod novel_plugin_tests {
    use super::NovelPluginProfile::{Fanqie, Shuqi};

    #[test]
    fn profiles_only_offer_their_own_novel_routes() {
        assert!(Fanqie.allows("/api/v1/search"));
        assert!(Fanqie.allows("/api/v1/recommend/homepage"));
        assert!(!Shuqi.allows("/api/v1/recommend/homepage"));
        assert!(Fanqie.allows("/api/v1/books/42/detail"));
        assert!(Fanqie.allows("/api/v1/books/42/directory"));
        assert!(Fanqie.allows("/api/v1/chapters/9/novel"));
        assert!(Fanqie.allows("/api/v1/chapters/9"));
        assert!(Shuqi.allows("/api/v1/shuqi/chapter"));
        assert!(!Fanqie.allows("/api/v1/shuqi/chapter"));
        assert!(!Shuqi.allows("/api/v1/chapters/9/novel"));
        assert!(Fanqie.allows("/api/v1/books/42/directory/novel"));
        for path in ["/api/v1/chapters/batch", "/api/v1/chapters/full"] {
            assert!(Fanqie.allows(path));
            assert!(!Shuqi.allows(path));
        }
        assert!(!Shuqi.allows("/api/v1/account/fanqie/library"));
    }

    #[test]
    fn full_feature_routes_keep_the_novel_boundary() {
        for path in [
            "/api/v1/category",
            "/api/v1/rank/42",
            "/api/v1/authors/42",
            "/api/v1/books/42/comments",
            "/api/v1/books/42/reviews",
            "/api/v1/books/42/tones",
            "/api/v1/chapters/9/timepoints",
            "/api/v1/audio/books/42/chapters/9",
        ] {
            assert!(
                Fanqie.allows(path) && Fanqie.allows_method(path, "GET"),
                "{path}"
            );
            assert!(!Shuqi.allows(path), "{path}");
        }
        let replies = "/api/v1/comments/9/replies";
        assert!(Fanqie.allows(replies) && Fanqie.allows_method(replies, "POST"));
        assert!(!Fanqie.allows_method(replies, "GET"));
        assert!(!Fanqie.allows("/api/v1/comments/9/reply"));
        assert!(!Fanqie.allows("/api/v1/videos/42"));
        assert!(!Fanqie.allows("/api/v1/account/fanqie/library"));
        assert!(!Fanqie.allows("/api/v1/books/42/detail/extra"));
    }

    #[test]
    fn proxy_queries_scoped_to_novel_inputs() {
        assert_eq!(
            Fanqie.query(
                "/api/v1/recommend/homepage",
                "tab_type=25&tab_index=8&offset=12&session_id=abc"
            ),
            "offset=12&session_id=abc&tab_type=25&tab_index=1"
        );
        assert_eq!(
            Fanqie.query("/api/v1/search", "query=a&tab_type=11&count=999&offset=10"),
            "query=a&offset=10&tab_type=3&count=10"
        );
        assert_eq!(
            Shuqi.query(
                "/api/v1/shuqi/chapter",
                "book_id=1&chapter_id=2&url=ignored"
            ),
            "book_id=1&chapter_id=2"
        );
    }
}

fn valid_video_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 128
        && id
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'-'))
}

pub(crate) fn valid_novel_id(id: &str) -> bool {
    !id.is_empty() && id.len() <= 20 && id.bytes().all(|byte| byte.is_ascii_digit())
}
