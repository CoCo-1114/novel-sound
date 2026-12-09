# 书源插件开发指南

本文以「番茄（新版分类）」为例，说明如何构建、签名和验证什锦铺的书源插件。示例使用 `json-v1` 协议，书源 ID 是 `fanqie_category_v2`，提供推荐、小说、短剧、漫剧、漫画和听书六个频道。宿主根据插件声明的能力展示入口。

## 示例插件信息

| 项目 | 信息 |
| --- | --- |
| 插件名称 | 番茄（新版分类） |
| 书源 ID | `fanqie_category_v2` |
| 示例版本 | `1.0.34`，发布版本由 `manifest-template.json` 的 `version` 字段指定。 |
| 适配署名 | LGH（番茄插件源码提交署名）。 |
| 原项目与许可 | 什锦铺原项目由 ch6vip 维护；插件源代码按随附的 GPL-3.0 许可分发。详见源码包中的 `LICENSE`。 |
| 签名发布者 | ZIP 清单的 `publisher` 字段记录签名对应的 Ed25519 公钥。导入时可在应用内核对。 |

发布自己的构建时，在发布说明里填写维护者名称、插件版本和变更摘要。应用通过签名公钥确认发布者身份，文档里的署名用于标明贡献。

## 导入和更新

在什锦铺打开「设置 → 书源插件」，选择原始 ZIP，核对插件 ID、版本、发布者公钥和允许访问的域名，再确认导入。回到书城后，在书源选择器里切换到「番茄（新版分类）」。

更新同一书源时，保持 ID 和签名私钥一致，并提高三段式版本号。开发时若生成自己的签名，应使用独立的测试安装。发布用私钥保存在版本库外。

## 构建番茄插件

番茄插件源码位于 [`Plugin/fanqie-category`](Plugin/fanqie-category/README.md)。进入该目录后执行下列命令。目录包含 `Cargo.toml`、`Cargo.lock`、`manifest-template.json` 和 `package.py`。示例采用 1.0.34 源码包的工具链和文件名。准备 Rust、Python 3 和支持 Ed25519 的 OpenSSL。

首次创建开发用签名时，在版本库外运行：

```powershell
openssl genpkey -algorithm ED25519 -out C:/keys/fanqie-dev.pem
```

构建 Wasm，并用源码包内的 `package.py` 生成 ZIP：

```powershell
rustup toolchain install 1.100.1 --profile minimal --target wasm32-wasip1
$env:FQ_FANQIE_JSON_SOURCE_ID = 'fanqie_category_v2'
cargo +1.100.1 build --locked --release --target wasm32-wasip1 --no-default-features --features novel-wasm-fanqie-json --lib
python package.py --module target/wasm32-wasip1/release/fqapi_core.wasm --key C:/keys/fanqie-dev.pem --source-id fanqie_category_v2 --name '番茄（新版分类）' --output fanqie-category-v2-1.0.34.zip
Remove-Item Env:FQ_FANQIE_JSON_SOURCE_ID
```

编译时的 `FQ_FANQIE_JSON_SOURCE_ID` 与打包时的 `--source-id` 必须一致。版本取自 `manifest-template.json`，只改输出文件名不会改变插件版本。若 OpenSSL 未加入 PATH，可给 `package.py` 传入 `--openssl` 及可执行文件路径。

ZIP 根目录包含三个文件。

| 文件 | 内容 |
| --- | --- |
| `manifest.json` | UTF-8 清单，包含协议版本、书源 ID、名称、插件版本、HTTPS 域名白名单、发布者公钥和 Wasm 模块的 SHA-256。番茄示例使用 `manifestVersion: 1`、`apiVersion: 1` 和 `protocol: "json-v1"`。 |
| `manifest.sig` | Ed25519 对清单原始字节生成的 64 字节签名。 |
| `source.wasm` | WASI Preview 1 模块，由宿主在应用进程内运行。 |

## 按番茄示例实现接口

从 `/v1/meta` 起步。返回与清单一致的 `sourceId` 和 `apiVersion`，再按实际实现添加 `capabilities` 和 `channels`。能力值为 `1` 时，宿主会使用相应入口。番茄的接口分发与能力声明可参照源码包内的 `src/novel_guest/fanqie_protocol.rs`。

| 用途 | 请求和返回约定 |
| --- | --- |
| 搜索 | `GET /v1/search?q=…` 返回 `items` 和可选的 `nextCursor`。作品包含稳定的 `bookId` 和 `title`，也可提供作者、简介和封面。 |
| 详情、目录和正文 | `GET /v1/books/{bookId}` 取详情，`GET /v1/books/{bookId}/chapters` 取目录，`GET /v1/books/{bookId}/chapters/{chapterId}` 取正文。正文使用 `blocks` 提供段落和插图。 |
| 书城与分类 | 声明 `home` 后，`GET /v1/home/{channel}` 按频道返回 `items`、筛选选项和游标。分类和榜单分别由 `categories`、`rankings` 能力控制。切换筛选条件时从首页开始，续页沿用同一组条件。 |
| 评论 | 按实现声明 `bookReviews`、`chapterReviews` 和 `commentReplies`。正文段落的 `paraIndex` 要与段评索引一致，分页用 `nextCursor`。 |
| 听书、短剧、漫剧和漫画 | 番茄通过 `audioProvider` 和 `mediaCatalog` 提供扩展媒体接口。首页卡片的频道、作品类型和作品 ID 要能对应后续详情与播放请求。 |

频道 ID 和作品 ID 在更新中应保持稳定。列表最后一页省略 `nextCursor` 或返回 `null`。封面、插图和音频使用 HTTPS，域名加入清单的 `httpsHosts`。插件的网页会话及私有数据由宿主按来源和发布者隔离。

## 验证开发包

- 在番茄源码目录运行 `node --no-warnings tests/official-home.cjs target/wasm32-wasip1/release/fqapi_core.wasm`，检查六频道首屏、分页和频道位置变化。
- 导入 ZIP 后检查书源名称、版本、频道顺序和分类。至少打开一部小说确认详情、目录、正文和段评；如声明媒体能力，对已声明的听书、短剧、漫剧和漫画能力各选一项内容，验证对应入口。
- 使用同一签名构建更高版本并重新导入，核对书架条目和阅读进度仍能对应同一作品。
