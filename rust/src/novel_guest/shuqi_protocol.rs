use serde_json::{json, Value};

use crate::endpoints::{Params, Server};
use crate::upstream::budget::{within, HTTP_REQUEST_TIMEOUT};

enum Operation {
    Search,
    Book,
    Directory,
    Chapter,
}

fn id(value: &str) -> bool {
    !value.is_empty() && value.len() <= 19 && value.bytes().all(|byte| byte.is_ascii_digit())
}

pub(super) async fn request(server: &Server, path: &str, query: &str) -> (u16, Value) {
    let Some(path) = path.strip_prefix("/v1/") else {
        return super::failure(404, "书源接口不存在");
    };
    let parts: Vec<_> = path.split('/').collect();
    let mut params = Params::default();
    let (handler, operation) = match parts.as_slice() {
        ["search"] => {
            params.set("key", Params::parse(query).get_str("q"));
            ("shuqi_search", Operation::Search)
        }
        ["books", book] if id(book) => {
            params.set("book_id", *book);
            ("shuqi_book", Operation::Book)
        }
        ["books", book, "chapters"] if id(book) => {
            params.set("book_id", *book);
            ("shuqi_toc", Operation::Directory)
        }
        ["books", book, "chapters", chapter] if id(book) && id(chapter) => {
            params.set("book_id", *book);
            params.set("chapter_id", *chapter);
            ("shuqi_chapter", Operation::Chapter)
        }
        _ => return super::failure(404, "书源接口不存在"),
    };
    let Some(handler) = server.handler(handler) else {
        return super::failure(404, "书源接口不存在");
    };
    match within(HTTP_REQUEST_TIMEOUT, handler(&server.ctx, &params)).await {
        Ok(Ok(response)) => (200, format_response(&response["data"], operation)),
        Ok(Err(error)) => super::failure(error.status(), "书源请求失败"),
        Err(()) => super::failure(504, "书源请求超时"),
    }
}

fn format_response(data: &Value, operation: Operation) -> Value {
    match operation {
        Operation::Search => json!({
            "items": data.as_array().into_iter().flatten().map(book).collect::<Vec<_>>()
        }),
        Operation::Book => book(data),
        Operation::Directory => json!({
            "items": data["chapters"].as_array().into_iter().flatten().map(|chapter| json!({
                "chapterId": chapter["chapterId"],
                "title": chapter["title"],
                "isVip": chapter["isVip"],
            })).collect::<Vec<_>>()
        }),
        Operation::Chapter => json!({
            "blocks": data["content"].as_str().unwrap_or_default().lines()
                .filter(|line| !line.trim().is_empty())
                .map(|line| json!({"type": "paragraph", "text": line}))
                .collect::<Vec<_>>(),
            "illustrationsChecked": true
        }),
    }
}

fn book(data: &Value) -> Value {
    let cover = data["coverUrl"].as_str().unwrap_or_default();
    let cover = if let Some(scheme_relative) = cover.strip_prefix("http://") {
        format!("https://{scheme_relative}")
    } else {
        cover.to_owned()
    };
    let tags = data["kind"]
        .as_str()
        .unwrap_or_default()
        .split(',')
        .map(str::trim)
        .filter(|tag| !tag.is_empty())
        .collect::<Vec<_>>();
    json!({
        "bookId": data["bookId"], "title": data["name"], "author": data["author"],
        "intro": data["intro"], "coverUrl": cover, "tags": tags
    })
}
