use std::{
    collections::HashMap,
    io::{Cursor, Read},
};

use aes::cipher::{block_padding::Pkcs7, BlockDecryptMut, KeyIvInit};
use base64::{engine::general_purpose::STANDARD, Engine as _};
use ego_tree::iter::Edge;
use md5::{Digest, Md5};
use percent_encoding::percent_decode_str;
use scraper::{Html, Node};
use serde_json::{json, Value};
use zip::ZipArchive;

use crate::{qimao::https_url, SourceResult, MAX_BODY};

const CONTENT_KEY: &[u8; 16] = b"242ccb8230d709e1";
const BAD_CONTENT: (u16, &str) = (502, "七猫正文格式无效");

pub(crate) struct DecodedChapter {
    pub response: Value,
    pub paragraph_ids: Vec<(u32, u32)>,
}

pub(crate) fn decode(encoded: &str) -> SourceResult<DecodedChapter> {
    let mut bytes = STANDARD.decode(encoded).map_err(|_| BAD_CONTENT)?;
    if bytes.len() < 32 {
        return Err(BAD_CONTENT);
    }
    let (iv, encrypted) = bytes.split_at_mut(16);
    let plain = cbc::Decryptor::<aes::Aes128>::new_from_slices(CONTENT_KEY, iv)
        .map_err(|_| BAD_CONTENT)?
        .decrypt_padded_mut::<Pkcs7>(encrypted)
        .map_err(|_| BAD_CONTENT)?;
    let mut chapter = Blocks::default();
    let mut paragraph_ids = Vec::new();
    if plain.starts_with(b"PK\x03\x04") {
        read_epub(plain, &mut chapter)?;
    } else {
        let text = std::str::from_utf8(plain)
            .map_err(|_| BAD_CONTENT)?
            .trim_start_matches('\u{feff}');
        if is_html(text) {
            chapter.add_html(text);
        } else {
            for (index, line) in text
                .split('\n')
                .enumerate()
                .filter(|(_, line)| !line.trim().is_empty())
            {
                // Match the upstream hash of the original line before trimming it for display.
                let digest = Md5::digest(line.as_bytes());
                let hash = u32::from_be_bytes([digest[0], digest[1], digest[2], digest[3]]);
                paragraph_ids.push((index as u32, hash));
                chapter.items.push(json!({
                    "type": "paragraph", "text": line.trim(), "paraIndex": index,
                }));
            }
        }
    }
    if chapter.items.is_empty() {
        return Err((502, "七猫未返回可阅读的章节正文"));
    }
    Ok(DecodedChapter {
        response: json!({"blocks": chapter.items, "illustrationsChecked": !chapter.skipped_image}),
        paragraph_ids,
    })
}

#[derive(Default)]
struct Blocks {
    items: Vec<Value>,
    skipped_image: bool,
}

impl Blocks {
    fn add_paragraph(&mut self, text: &str) {
        let text = text.trim();
        if !text.is_empty() {
            self.items.push(json!({"type": "paragraph", "text": text}));
        }
    }

    fn add_html(&mut self, text: &str) {
        let document = Html::parse_document(text);
        let Some(body) = document
            .root_element()
            .child_elements()
            .find(|e| e.value().name() == "body")
        else {
            return;
        };
        let mut paragraph = String::new();
        let mut skip = None;
        for edge in body.traverse() {
            if let Some(root) = skip {
                if matches!(edge, Edge::Close(node) if node.id() == root) {
                    skip = None;
                }
                continue;
            }
            match edge {
                Edge::Open(node) => match node.value() {
                    Node::Text(text) => paragraph.push_str(text),
                    Node::Element(element) => {
                        let name = element.name();
                        if matches!(name, "script" | "style" | "noscript" | "template") {
                            skip = Some(node.id());
                        } else if matches!(name, "img" | "image") {
                            self.flush(&mut paragraph);
                            let alt = element.attr("alt").unwrap_or_default();
                            let url = element
                                .attrs()
                                .find(|(key, _)| matches!(*key, "src" | "href" | "xlink:href"))
                                .and_then(|(_, value)| https_url(value));
                            if let Some(url) = url {
                                self.items
                                    .push(json!({"type": "image", "url": url, "alt": alt}));
                            } else {
                                self.skipped_image = true;
                            }
                        } else if is_block(name) || name == "br" {
                            self.flush(&mut paragraph);
                        }
                    }
                    _ => {}
                },
                Edge::Close(node) => {
                    if matches!(node.value(), Node::Element(e) if is_block(e.name())) {
                        self.flush(&mut paragraph);
                    }
                }
            }
        }
        self.flush(&mut paragraph);
    }

    fn flush(&mut self, paragraph: &mut String) {
        // HTML line wrapping is whitespace. Paragraphs and explicit breaks are handled above.
        let text = paragraph
            .split_ascii_whitespace()
            .collect::<Vec<_>>()
            .join(" ");
        self.add_paragraph(&text);
        paragraph.clear();
    }
}

fn is_block(name: &str) -> bool {
    matches!(
        name,
        "article"
            | "blockquote"
            | "div"
            | "h1"
            | "h2"
            | "h3"
            | "h4"
            | "h5"
            | "h6"
            | "hr"
            | "li"
            | "p"
            | "pre"
            | "section"
            | "tr"
    )
}

fn is_html(text: &str) -> bool {
    text.match_indices('<').any(|(at, _)| {
        let tag = text[at + 1..].trim_start_matches('/');
        let name = tag
            .split(|c: char| c.is_ascii_whitespace() || matches!(c, '/' | '>'))
            .next()
            .unwrap_or_default()
            .to_ascii_lowercase();
        is_block(&name)
            || matches!(
                name.as_str(),
                "!doctype" | "html" | "body" | "br" | "img" | "svg" | "image"
            )
    })
}

pub(crate) fn plain_text(text: &str) -> String {
    if !text.contains(['<', '&']) {
        return text.trim().to_owned();
    }
    let mut blocks = Blocks::default();
    blocks.add_html(text);
    blocks
        .items
        .iter()
        .filter_map(|item| item["text"].as_str())
        .collect::<Vec<_>>()
        .join("\n")
}

fn read_epub(bytes: &[u8], chapter: &mut Blocks) -> SourceResult<()> {
    let mut zip = ZipArchive::new(Cursor::new(bytes)).map_err(|_| BAD_CONTENT)?;
    let mut remaining = MAX_BODY;
    let container = read_entry(&mut zip, "META-INF/container.xml", &mut remaining)?;
    let container = roxmltree::Document::parse(&container).map_err(|_| BAD_CONTENT)?;
    let package_path = container
        .descendants()
        .find(|node| node.has_tag_name("rootfile"))
        .and_then(|node| node.attribute("full-path"))
        .ok_or(BAD_CONTENT)?;
    let package = read_entry(&mut zip, package_path, &mut remaining)?;
    let package = roxmltree::Document::parse(&package).map_err(|_| BAD_CONTENT)?;
    let manifest = package
        .descendants()
        .find(|node| node.has_tag_name("manifest"))
        .ok_or(BAD_CONTENT)?;
    let spine = package
        .descendants()
        .find(|node| node.has_tag_name("spine"))
        .ok_or(BAD_CONTENT)?;
    let documents: HashMap<_, _> = manifest
        .children()
        .filter(|node| node.has_tag_name("item"))
        .filter_map(|node| Some((node.attribute("id")?, node)))
        .collect();

    for entry in spine.children().filter(|node| node.has_tag_name("itemref")) {
        if entry.attribute("linear") == Some("no") {
            continue;
        }
        let id = entry.attribute("idref").ok_or(BAD_CONTENT)?;
        let document = documents.get(id).ok_or(BAD_CONTENT)?;
        let properties = document.attribute("properties").unwrap_or_default();
        if properties
            .split_ascii_whitespace()
            .any(|property| property == "nav")
        {
            continue;
        }
        if !matches!(
            document.attribute("media-type"),
            Some("application/xhtml+xml" | "text/html")
        ) {
            return Err(BAD_CONTENT);
        }
        let path = resolve_entry(package_path, document.attribute("href").ok_or(BAD_CONTENT)?)?;
        let html = read_entry(&mut zip, &path, &mut remaining)?;
        chapter.add_html(&html);
    }
    Ok(())
}

fn resolve_entry(document: &str, href: &str) -> SourceResult<String> {
    let href = href.split(['#', '?']).next().ok_or(BAD_CONTENT)?;
    let href = percent_decode_str(href)
        .decode_utf8()
        .map_err(|_| BAD_CONTENT)?;
    if href.is_empty() || href.starts_with('/') || href.contains(['\\', ':']) {
        return Err(BAD_CONTENT);
    }
    let mut path: Vec<_> = document
        .rsplit_once('/')
        .into_iter()
        .flat_map(|(directory, _)| directory.split('/'))
        .collect();
    for part in href.split('/') {
        match part {
            "" | "." => {}
            ".." => {
                path.pop().ok_or(BAD_CONTENT)?;
            }
            name => path.push(name),
        }
    }
    Ok(path.join("/"))
}

fn read_entry(
    zip: &mut ZipArchive<Cursor<&[u8]>>,
    path: &str,
    remaining: &mut usize,
) -> SourceResult<String> {
    let mut entry = zip.by_name(path).map_err(|_| BAD_CONTENT)?;
    if !entry.is_file() || entry.size() > *remaining as u64 {
        return Err(BAD_CONTENT);
    }
    let mut text = String::new();
    entry
        .by_ref()
        .take(*remaining as u64 + 1)
        .read_to_string(&mut text)
        .map_err(|_| BAD_CONTENT)?;
    *remaining = remaining.checked_sub(text.len()).ok_or(BAD_CONTENT)?;
    Ok(text)
}
