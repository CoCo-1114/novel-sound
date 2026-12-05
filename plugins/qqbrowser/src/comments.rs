use std::{
    cell::RefCell,
    collections::{HashMap, HashSet, VecDeque},
};

use serde_json::{json, Value};

use crate::{
    books,
    protocol::{
        https_url, number, require_digits, require_id, rpc, signed_number, text, SVC_COMMENTS,
        SVC_INTERACTIVE,
    },
    SourceResult,
};

const BAD_RESPONSE: (u16, &str) = (502, "QQ浏览器评论接口返回了无效数据");

thread_local! {
    static PARAGRAPH_ROWKEYS: RefCell<VecDeque<(String, String, HashMap<u32, String>)>> =
        const { RefCell::new(VecDeque::new()) };
    static BOOK_REVIEW_CURSORS: RefCell<VecDeque<(String, usize, String)>> =
        const { RefCell::new(VecDeque::new()) };
}

pub(crate) fn chapter_index(book_id: &str, chapter_id: &str) -> SourceResult<Value> {
    require_digits(book_id)?;
    let (seq, _) = books::parse_chapter_id(chapter_id)?;
    let meta = books::chapter_meta(book_id, chapter_id)?;
    let params = json!({
        "book_id": book_id,
        "chapter_id": seq.to_string(),
        "chapter_uniq_id": meta.uid,
        "qb_ctx": {},
    });
    let response = rpc(
        SVC_INTERACTIVE,
        "/trpc.pcg_novel.reader_backend.Share/GetInteractiveInfo",
        &params,
        &[("qb_context", "{}")],
        4_000,
    )?;
    let sections = response["sections"].as_object();
    let mut rowkeys = HashMap::new();
    let mut items = Vec::new();
    if let Some(sections) = sections {
        for (key, section) in sections {
            let Ok(sec_idx) = key.parse::<u32>() else {
                continue;
            };
            if sec_idx == 0 {
                continue;
            }
            let comment = &section["comment"];
            let unique_id = text(&comment["unique_id"]);
            let count = number(&comment["comment_num"]).unwrap_or(0);
            let checksum = text(&comment["checksum"]);
            if unique_id.is_empty() || count == 0 || checksum.is_empty() {
                continue;
            }
            if !meta.paragraphs.is_empty() {
                let Some(paragraph) = meta.paragraphs.get((sec_idx - 1) as usize) else {
                    continue;
                };
                if !paragraph.starts_with(checksum) {
                    continue;
                }
            }
            rowkeys.insert(sec_idx, unique_id.to_owned());
            items.push((sec_idx, count));
        }
    }
    items.sort_by_key(|&(idx, _)| idx);

    PARAGRAPH_ROWKEYS.with(|cache| {
        let mut cache = cache.borrow_mut();
        cache.retain(|(b, c, _)| b != book_id || c != chapter_id);
        cache.push_back((book_id.to_owned(), chapter_id.to_owned(), rowkeys));
        if cache.len() > 16 {
            cache.pop_front();
        }
    });

    let items_json: Vec<Value> = items
        .into_iter()
        .map(|(index, count)| json!({"index": index, "count": count}))
        .collect();
    Ok(json!({
        "version": meta.uid,
        "items": items_json,
    }))
}

pub(crate) fn paragraph_page(
    book_id: &str,
    chapter_id: &str,
    index_str: &str,
    query: &str,
) -> SourceResult<Value> {
    require_digits(book_id)?;
    require_id(chapter_id)?;
    let index = index_str
        .parse::<u32>()
        .ok()
        .filter(|&value| value > 0)
        .ok_or((400, "QQ浏览器段评标识无效"))?;

    let mut rowkey = lookup_rowkey(book_id, chapter_id, index);
    if rowkey.is_none() {
        chapter_index(book_id, chapter_id)?;
        rowkey = lookup_rowkey(book_id, chapter_id, index);
    }
    let rowkey = rowkey.ok_or((404, "未找到该段的QQ浏览器评论"))?;
    let cursor = query_param(query, "cursor");
    let page = fetch_comment_list(&rowkey, 1005, "GetHotCommentList", &cursor, None)?;
    Ok(json!({
        "items": page.items,
        "totalCount": page.total,
        "nextCursor": page.next_cursor,
    }))
}

pub(crate) fn book_reviews(book_id: &str, query: &str) -> SourceResult<Value> {
    require_digits(book_id)?;
    let offset = query_param(query, "offset")
        .parse::<usize>()
        .unwrap_or(0);
    let cookie = if offset == 0 {
        String::new()
    } else {
        let cached = BOOK_REVIEW_CURSORS.with(|cache| {
            cache
                .borrow()
                .iter()
                .find(|(b, off, _)| b == book_id && *off == offset)
                .map(|(_, _, cookie)| cookie.clone())
        });
        let Some(cookie) = cached else {
            return Ok(json!({"items": [], "totalCount": 0, "nextOffset": offset}));
        };
        cookie
    };
    let page = fetch_comment_list(book_id, 1004, "GetHotCommentList", &cookie, None)?;
    let next_offset = if page.next_cursor.is_some() && !page.items.is_empty() {
        let next = offset + page.items.len();
        if let Some(next_cookie) = &page.next_cursor {
            BOOK_REVIEW_CURSORS.with(|cache| {
                let mut cache = cache.borrow_mut();
                cache.retain(|(b, off, _)| b != book_id || *off != next);
                cache.push_back((book_id.to_owned(), next, next_cookie.clone()));
                if cache.len() > 32 {
                    cache.pop_front();
                }
            });
        }
        Some(next)
    } else {
        None
    };
    let mut out = json!({
        "items": page.items,
        "totalCount": page.total,
    });
    if let Some(next) = next_offset {
        out["nextOffset"] = json!(next);
    }
    Ok(out)
}

pub(crate) fn replies(
    book_id: &str,
    chapter_id: Option<&str>,
    comment_id: &str,
    query: &str,
) -> SourceResult<Value> {
    require_digits(book_id)?;
    if let Some(ch) = chapter_id {
        require_id(ch)?;
    }
    require_id(comment_id)?;
    let (rowkey, raw_comment_id) = comment_id
        .split_once('_')
        .filter(|(rk, cid)| !rk.is_empty() && !cid.is_empty())
        .ok_or((400, "QQ浏览器评论标识无效"))?;
    let content_src = if chapter_id.is_some() { 1005 } else { 1004 };
    let cursor = query_param(query, "cursor");
    let page = fetch_comment_list(
        rowkey,
        content_src,
        "GetSubCommentList",
        &cursor,
        Some(raw_comment_id),
    )?;
    Ok(json!({
        "items": page.items,
        "totalCount": page.total,
        "nextCursor": page.next_cursor,
    }))
}

fn lookup_rowkey(book_id: &str, chapter_id: &str, index: u32) -> Option<String> {
    PARAGRAPH_ROWKEYS.with(|cache| {
        cache
            .borrow()
            .iter()
            .find(|(b, c, _)| b == book_id && c == chapter_id)
            .and_then(|(_, _, map)| map.get(&index).cloned())
    })
}

fn query_param(query: &str, target: &str) -> String {
    form_urlencoded::parse(query.as_bytes())
        .find(|(key, _)| key == target)
        .map(|(_, value)| value.into_owned())
        .unwrap_or_default()
}

struct CommentPage {
    items: Vec<Value>,
    total: u64,
    next_cursor: Option<String>,
}

fn is_empty_hot(response: &Value, method: &str, cookie: &str) -> bool {
    method == "GetHotCommentList"
        && !cookie.is_empty()
        && response["result"].is_null()
        && signed_number(&response["retcode"]) == Some(0)
        && text(&response["retmsg"]).is_empty()
        && text(&response["msg"]).is_empty()
}

fn fetch_comment_list(
    rowkey: &str,
    content_src: u32,
    method: &str,
    cookie: &str,
    parent_id: Option<&str>,
) -> SourceResult<CommentPage> {
    let mut params = json!({
        "rowkey": rowkey,
        "page_cookie": cookie,
        "page_size": 10,
        "content_src": content_src,
        "scene_id": content_src,
        "with_first_comment_detail": 1,
        "req_param": {
            "with_author_reply": 1,
            "with_sub_comments": 1,
            "with_style_data": 0,
            "platform": 1,
        },
        "device_info": {
            "app_type": 3,
            "app_version": "20.6.2.2049",
            "os": 1,
        },
    });
    if let Some(pid) = parent_id {
        params["comment_id"] = json!(pid);
    }

    let mut response = rpc(SVC_COMMENTS, method, &params, &[("unifyAuth", "1")], 8_000)?;
    if is_empty_hot(&response, method, cookie) {
        response = rpc(SVC_COMMENTS, method, &params, &[("unifyAuth", "1")], 8_000)?;
        if is_empty_hot(&response, method, cookie) {
            return Ok(CommentPage {
                items: Vec::new(),
                total: 0,
                next_cursor: None,
            });
        }
    }
    let result = response["result"].as_object().ok_or(BAD_RESPONSE)?;
    let rows_key = if method == "GetHotCommentList" {
        "hot_comment_list"
    } else {
        "comment_list"
    };
    let rows = result
        .get(rows_key)
        .and_then(|v| v.as_array())
        .ok_or(BAD_RESPONSE)?;
    let has_next = result.get("next").and_then(number) == Some(1);
    let next_cookie = result
        .get("page_cookie")
        .map(text)
        .unwrap_or_default()
        .to_owned();
    let total = result
        .get("article_info")
        .and_then(|info| number(&info["comment_count"]))
        .unwrap_or(0);

    let mut seen = HashSet::new();
    let mut items = Vec::with_capacity(rows.len());
    let is_reply = parent_id.is_some();
    for row in rows {
        let raw_id = text(&row["comment_id"]);
        if raw_id.is_empty() || !crate::protocol::valid_id(raw_id) {
            continue;
        }
        let scoped_id = format!("{rowkey}_{raw_id}");
        if scoped_id.len() > 128 || !seen.insert(scoped_id.clone()) {
            continue;
        }
        let body = text(&row["content"]).to_owned();
        if body.is_empty() {
            continue;
        }
        let user_name = {
            let nick = text(&row["nick_name"]);
            if !nick.is_empty() { nick } else { text(&row["user_name"]) }
        }
        .to_owned();
        let avatar = https_url(text(&row["avatar"]));
        let created_at = number(&row["create_time"]).unwrap_or(0);
        let likes = number(&row["like_num"]).unwrap_or(0);
        let reply_count = if is_reply {
            0
        } else {
            number(&row["sub_comments_total"]).unwrap_or(0)
        };
        let is_author = number(&row["is_author_reply"]) == Some(1);
        let novel_score = number(&row["personal_ext_info"]["novel_score"])
            .filter(|&s| (1..=5).contains(&s))
            .map(|s| s * 2);

        let mut item = json!({
            "id": scoped_id,
            "text": body,
            "userName": if user_name.is_empty() { "书友" } else { &user_name },
            "userAvatar": avatar,
            "diggCount": likes,
            "replyCount": reply_count,
            "isAuthor": is_author,
        });
        if created_at > 0 {
            item["createdAt"] = json!(created_at);
        }
        if let Some(score) = novel_score {
            item["score"] = json!(score);
        }
        if is_reply {
            let reply_to = text(&row["replied_user_nick_name"]);
            if !reply_to.is_empty() {
                item["replyToUserName"] = json!(reply_to);
            }
        }
        items.push(item);
    }

    let next_cursor = (has_next
        && !next_cookie.is_empty()
        && next_cookie != cookie
        && next_cookie.len() <= 1024
        && !items.is_empty())
    .then_some(next_cookie);

    Ok(CommentPage {
        items,
        total,
        next_cursor,
    })
}
