# 小说书源插件

## 安装与更新

Android、iOS、Windows、macOS 和 Linux 使用同一个 ZIP 插件协议。可从首页 **导入插件** 或 **设置 → 书源插件** 打开管理页。确认插件名称、版本、公钥和可访问的站点后，软件会启用已导入的书源。

同一份 ZIP 可在这五个平台导入。更换发行签名时，旧发行版和旧 `fanqie_compat` 签名均可在用户确认后迁移到当前受信发行签名。迁移只清空该插件的私有存储；书架、阅读进度、书签和离线缓存由稳定的 `sourceId` 与作品 ID 标识，不随签名变化。同一签名的正常更新需要更高版本。旧原生版书旗 ZIP 需要更新为 `json-v1`。登录、账号导入、听书、短剧和漫画需要插件声明并实现相应能力。

每个 ZIP 的根目录包含三个文件。

| 文件 | 内容 |
| --- | --- |
| `manifest.json` | UTF-8 清单，包含 `manifestVersion`、`apiVersion`、`sourceId`、`name`、`version`、`protocol`、`httpsHosts`、`publisher` 和 `moduleSha256`。版本字段使用三个数字段，两项协议版本均为 `1`。 |
| `manifest.sig` | 对清单原始字节生成的 64 字节 Ed25519 签名。`publisher` 为 Base64 编码的 32 字节公钥，`moduleSha256` 为模块的十六进制 SHA-256。 |
| `source.wasm` | WASI Preview 1 WebAssembly 模块，由 Wasmi 在应用内解释执行。 |

第三方 ZIP 和新版书旗 ZIP 使用 `json-v1`，在模块内实现下方的 `/v1` JSON 路径和数据模型。番茄 ZIP 使用 `native-v1` 响应格式，清单中的 `bookstoreFeed` 声明首页能力。模块导出 `memory`、`novel_alloc(i32) -> i32`、`novel_free(i32,i32)`、`novel_request(i32,i32) -> i64`。请求参数为 UTF-8 JSON 对象 `{"path":"/v1/meta","query":""}`，返回高 32 位为地址、低 32 位为长度，内存中依次写入 4 字节大端状态码和 UTF-8 JSON。宿主读取后调用 `novel_free`。

模块可导入 `fq_novel_v1.invoke(operation, pointer, length)` 和 `fq_novel_v1.receive(pointer, length)`。前者返回响应长度或负数错误码，后者将结果复制到模块内存。操作 0 接收 `method`、`url`、`headers`、`body`、`timeoutMs` 和 `limit` 字段，返回状态、头和 Base64 正文。HTTPS 仅允许清单内的域名与公网地址。操作 1、2、3 分别读取、写入、删除插件私有的键，写入以一个 NUL 字节分隔键和数据。模块可使用 WASI 的时钟和随机数，密封存储由宿主管理。每次响应最多 8 MiB，模块内存上限 64 MiB。

### 网页登录

模块可在 `GET /v1/meta` 返回 `login` 对象，声明 `entryUrl`、`cookieUrl`、`navigationHosts` 和 `sessionCookies`。入口和 Cookie 地址使用 HTTPS，域名须列入 `navigationHosts`，Cookie 域名也须列入 ZIP 清单的 `httpsHosts`。当用户点击「完成登录」且至少有一个声明的会话 Cookie 时，应用将该地址的 Cookie 经 `POST /v1/auth/complete` 交给插件。插件负责检查会话、保存状态和决定是否接受登录。退出时应用调用 `POST /v1/auth/clear`，再清理该插件的浏览器会话。两条接口成功时返回 HTTP 200。

登录窗口按书源 ID 和签名发布者隔离浏览器资料。插件可将登录态保存在加密私有存储中。支持账号导入的插件声明 `"accountImport": 1`，并处理 `POST /v1/account/records`。请求包含 `collection`（`shelf` 或 `history`）、可选的 `cursor` 和 `use_current_session`。模块返回 `items` 和可选的 `nextCursor`。每条记录包含 `bookId`、`title`、`author`、`coverUrl` 和毫秒时间 `time`。应用先预览，再由用户确认合并。

### 听书、短剧和漫画

提供听书服务的插件在 `/v1/meta` 的 `capabilities` 中声明 `"audioProvider": 1`。应用把听书搜索、频道、专辑、音色、播放及字幕时间轴请求交给该插件。插件接收 `/api/v1/audio/…`、`/api/v1/books/…`、`/api/v1/chapters/…`、`/api/v1/search/media` 和 `/api/v1/recommend/media-home` 请求，返回对应的媒体数据。设备上的播放、离线文件和系统朗读由应用处理。

插件用 `"mediaCatalog": 1` 声明短剧、漫剧和漫画接口。模块提供搜索、频道、剧集、评论、弹幕以及图片和播放地址。漫画分章请求可调用操作 4，把最多 8 MiB 的 PNG、JPEG、GIF 或 WebP 写入宿主的媒体缓存。宿主返回文件名，模块可用 `/src/<文件名>` 引用。旧版番茄 ZIP 需要更新才能提供这些媒体能力。

操作 5 接收 `{"key":"64位十六进制 AES-256 密钥","urls":["HTTPS 图片地址"],"headers":[["User-Agent","浏览器 UA"]]}`。宿主最多并发处理四张图片，使用相同的 HTTPS 域名、公网地址、请求头和响应大小校验，按 12 字节 nonce、密文、16 字节认证标签的布局执行 AES-256-GCM 校验解密，并缓存有效图片。返回与输入顺序一致的文件名数组，单张失败为 `null`。操作本身及每张图片的网络请求均计入原有 64 次调用上限，共享 18 秒请求预算；密钥和图片 URL 不写日志。番茄 1.0.17 ZIP 需要配套支持操作 5 的新版应用。

### 构建番茄和书旗 ZIP

安装 Rust 的 `wasm32-wasip1` 目标。发行版维护者分别构建各个模块，并用离线保管的发行私钥签名。首次生成 `fanqie`、`fanqie_compat` 和 `shuqi` ZIP 时应使用不同的模块；每次构建后先保存模块，再构建下一个。

```text
cargo build --manifest-path rust/Cargo.toml --locked --release --lib --target wasm32-wasip1 --no-default-features --features novel-wasm-fanqie
Copy-Item rust/target/wasm32-wasip1/release/fqapi_core.wasm $env:TEMP/fanqie.wasm
pwsh ./scripts/package_novel_zip.ps1 -Source fanqie -Module $env:TEMP/fanqie.wasm -SigningKey $env:FQ_NOVEL_WASM_SIGNING_KEY_FILE -Version 1.0.18 -Output plugin/fanqie-plugin-1.0.18.zip
$env:FQ_FANQIE_JSON_SOURCE_ID = 'fanqie_compat'
cargo build --manifest-path rust/Cargo.toml --locked --release --lib --target wasm32-wasip1 --no-default-features --features novel-wasm-fanqie-json
Copy-Item rust/target/wasm32-wasip1/release/fqapi_core.wasm $env:TEMP/fanqie-compat.wasm
pwsh ./scripts/package_novel_zip.ps1 -Source fanqie -FanqieJson -JsonSourceId fanqie_compat -Module $env:TEMP/fanqie-compat.wasm -SigningKey $env:FQ_NOVEL_WASM_SIGNING_KEY_FILE -Version 1.0.18 -Output plugin/fanqie-compat-plugin-1.0.18.zip
cargo build --manifest-path rust/Cargo.toml --locked --release --lib --target wasm32-wasip1 --no-default-features --features novel-wasm-shuqi
Copy-Item rust/target/wasm32-wasip1/release/fqapi_core.wasm $env:TEMP/shuqi.wasm
pwsh ./scripts/package_novel_zip.ps1 -Source shuqi -Module $env:TEMP/shuqi.wasm -SigningKey $env:FQ_NOVEL_WASM_SIGNING_KEY_FILE -Version 1.0.18 -Output plugin/shuqi-plugin-1.0.18.zip
```

主程序内置随发行版使用的公钥。自建变体可在编译各平台的 Rust 核心时设置 `FQ_NOVEL_WASM_PUBLISHER`。迁移自有签名时，用 `FQ_NOVEL_WASM_LEGACY_PUBLISHER` 指定旧公钥。两个变量只接收公钥。更新同一发布者的包时，递增版本并沿用对应的 Ed25519 私钥。

1.0.16 起采用维护者自有发行密钥；应用内置对应公钥，之前的发行公钥保留为需用户确认的迁移来源。私钥保存在仓库之外，通过 `FQ_NOVEL_WASM_SIGNING_KEY_FILE` 指定文件路径，后续版本沿用并离线备份。旧发布者迁入时，升级应用并导入对应的 1.0.18 ZIP，明确确认发布者迁移后才会重置插件私有登录态和设备状态；书架、阅读进度、书签和缓存的来源身份保持不变。已经使用该自有签名的 1.0.16 及以后版本，导入同一发布者的新版本 ZIP 属于正常升级，无需再次重置插件状态。

Windows 中，若当前终端在设置用户级变量前已经打开，构建前先将保存的路径读入当前进程：

```powershell
$env:FQ_NOVEL_WASM_SIGNING_KEY_FILE = [Environment]::GetEnvironmentVariable('FQ_NOVEL_WASM_SIGNING_KEY_FILE', 'User')
```

番茄 `json-v1` 适配版适用于 Android 1.0.207（2214 / 1214），通过现有的通用页面提供小说发现、搜索、详情、目录、正文和评论；清单中的 `fanqie_compat` `sourceId` 和书籍 ID 必须保持稳定。较新的客户端如需完整的账号导入、听书、短剧和漫画功能，还应导入 `native-v1` 的 `fanqie` ZIP。签名轮换后，使用与应用发行版相同的维护者密钥，递增插件版本并重新打包；不得提交私钥。旧 `fanqie_compat` ZIP 已加入需要用户明确确认的旧发布者迁移。插件签名迁移不会更改书架、进度、书签或缓存的来源 ID。

所有 ZIP 均由上述发行私钥签名；不得在本地生成临时签名者密钥、提交私钥或覆盖已有版本的 ZIP。

短剧匿名取流需要 `log5-applog-lq.fqnovel.com` 注册设备及 `log5-applog-lf.fqnovel.com` 激活设备，随后通过 `vas-lf-x.snssdk.com` 获取播放信息；加密漫画图片使用 `p3-novel1-sign.byteimg.com`、`p6-novel1-sign.byteimg.com` 和 `p9-novel1-sign.byteimg.com`。这些实测的精确域名由打包脚本写入番茄插件清单。1.0.15 的清单缺少注册及图片域名，1.0.16 仍缺少后续取流域名；须导入维护者自有密钥签发的 1.0.18 ZIP。旧发布者升级还需确认迁移；仅更新 APK 不会改变已安装插件的网络权限。

1.0.18 起，加密漫画章节中任一图片下载、认证解密或缓存失败，整章返回可重试错误，不再将成功的少数图片压缩成页数减少的“完整章节”。恢复网络后在阅读器点击“重新加载本章”，所有图片成功后才显示章节，保留原始页序与页数。

## 书籍详情与内容协议

主程序为所有书源提供相同的书籍详情布局。模块提供书名、作者、简介、封面、分卷目录和正文。受信发行签名的 `native-v1` 模块通过 `bookstoreFeed` 提供目录、首页和配套接口。评论回复列表使用 POST，ZIP 请求附带 `"method":"POST"` 并在查询字符串中传递参数。

第三方 JSON 接口使用 GET。成功返回状态 200 和 UTF-8 JSON。导入时主程序检查 `/v1/meta` 中的来源标识和接口版本。封面与正文图片使用 HTTPS 绝对 URL。

| 路径 | 参数和响应 |
| --- | --- |
| `/v1/meta` | `{"sourceId":"example_novels","apiVersion":1}` |
| `/v1/search` | 参数 `q` 和可选 `cursor`。返回 `{"items":[书籍对象],"nextCursor":null}`。 |
| `/v1/books/{bookId}` | 返回书籍对象。必填 `bookId`、`title`，可选 `author`、`intro`、`coverUrl`。 |
| `/v1/books/{bookId}/chapters` | 可选 `cursor`。按阅读顺序返回 `{"items":[章节对象],"nextCursor":null}`。章节必填 `chapterId`、`title`，可选 `volumeName`。 |
| `/v1/books/{bookId}/chapters/{chapterId}` | 返回 `{"blocks":[{"type":"paragraph","text":"正文"}],"illustrationsChecked":true}`。段落块可提供非负整数 `paraIndex`，供阅读器与同一章节的段评条目匹配。图片块为 `{"type":"image","url":"https://…","alt":"说明"}`。 |

书籍和章节 ID 使用长度为 1 至 128 的 ASCII 字母、数字、横线或下划线。ID 应跨请求和插件版本保持稳定。`sourceId` 为以小写字母开头的 1 至 32 位小写字母、数字、横线或下划线。分页游标为字符串，最后一页返回 `null` 或省略。对于只有文本的源，`illustrationsChecked` 可省略。


## 可选能力与首页

新插件在 `/v1/meta` 返回可选的 `capabilities` 对象，键为能力名，值为实现版本。宿主目前识别版本 `1`。保留原有清单字段和包签名。旧宿主仍可安装使用基础接口。

```json
{
  "sourceId": "example_novels",
  "apiVersion": 1,
  "capabilities": {"home": 1, "bookReviews": 1},
  "channels": [
    {"id": "recommended", "title": "推荐", "kind": "book"},
    {"id": "completed", "title": "完本", "kind": "book"}
  ]
}
```

栏目 ID 在升级时保持稳定。首页保存每个插件的栏目顺序和显隐。支持 `home` 的第三方 ZIP 实现 `GET /v1/home/{channelId}?cursor=…`，返回 `{"items":[书籍对象],"nextCursor":null}`，沿用搜索结果的书籍对象和游标。只有基础小说能力的插件仍可搜索和阅读。

| 能力 | 第三方接口 |
| --- | --- |
| `bookReviews` | `GET /v1/books/{bookId}/reviews?offset=0` 返回 `items`、`totalCount` 和可选整数 `nextOffset`。条目包含 `id`、`text`，可提供 `imageUrls`、`userName`、`userAvatar`、`score` 和 `replyCount`。 |
| `commentReplies`、`chapterReviews` | `GET /v1/books/{bookId}/reviews/{commentId}/replies`、`GET /v1/books/{bookId}/chapters/{chapterId}/reviews` 和 `GET /v1/books/{bookId}/chapters/{chapterId}/paragraphs/{index}/reviews`。在章节内读回复时，回复路径在 `{bookId}` 后带 `/chapters/{chapterId}`。回复和段落评论响应包含 `items`、可选的 `totalCount` 与字符串 `nextCursor`，后续请求用 `cursor` 回传。章节段评索引包含 `version` 和 `items`，每项至少提供非负 `index` 与 `count`。可用 `chapterEndIndex` 指定章末评论的索引。 |
| `audio` | `GET /v1/books/{bookId}/voices` 返回 `items`，每个声音包含 `id` 和 `title`。 `GET /v1/books/{bookId}/chapters/{chapterId}/audio?voice=…` 返回 HTTPS `url`，可提供正整数 `durationMs` 和媒体密钥字段 `keyHex`。 |
| `audioTimeline` | `GET /v1/books/{bookId}/chapters/{chapterId}/subtitles?voice=…` 返回 `items`，每项为 `startMs` 和 `text`。可用 `timepoints` 同级接口提供正文定位时间点。 |
| `searchCue`、`searchSuggestions`、`hotSearch` | `GET /v1/search/cue`、`GET /v1/search/suggestions?q=…` 和 `GET /v1/search/hot`。提示词返回字符串数组 `words`，建议返回 `items` 中的 `text`，热搜返回 `items` 中的 `title`、可选 `hotValue` 和 `badge`。 |
| `categories`、`rankings`、`author`、`relatedWorks`、`adaptation` | `GET /v1/categories?tab=…`、`GET /v1/rankings`、`GET /v1/rankings/{rankId}`、`GET /v1/authors/{authorId}`、`GET /v1/books/{bookId}/related` 和 `GET /v1/books/{bookId}/adaptation`。分类返回 `tabs`、`dims` 和 `tiles`，各项包含 `name`。榜单返回 `rankId`、`tabs`、`categories`，榜单页返回 `entries` 和 `hasMore`。作者返回 `name` 和 `works`，相关作品返回 `items`。改编匹配返回 `seriesId` 和可选的 `chapters`。 |

应用按接口能力查找已安装的模块。发布者签名按协议和安装记录检查。旧的来源专用本地 API 已移除，书源可通过插件协议提供相同内容。

新可选接口返回的封面、评论图片和音频 URL 应使用清单中的 HTTPS 域名。旧版基础书源的插图格式继续按原协议读取。

插件应在评论、回复和弹幕的正文中直接返回 Unicode 表情。宿主按收到的正文显示，未识别的方括号内容会作为普通文字保留。

## 搜索筛选

主程序提供统一的搜索输入、书源切换、结果布局和筛选菜单。插件可在 `/v1/meta` 通过 `searchFilters` 声明筛选组及选项。未声明时界面直接显示搜索结果。每组单选，选项及分组按插件返回顺序显示。一份插件最多提供 8 组，每组最多 24 个选项。

```json
{
  "searchFilters": [
    {"id":"rating","title":"评分不限","field":"score","options":[
      {"id":"nine","title":"9 分及以上","min":9}
    ]},
    {"id":"period","title":"时间不限","options":[
      {"id":"recent","title":"近期作品"}
    ]}
  ]
}
```

- 带 `field` 的分组由主程序对已加载的搜索项筛选。支持 `score`、`creationStatus` 和 `wordNumber`。JSON 搜索结果的 `score` 使用大于 0 且不超过 10 的数值。数值范围含 `min`，不含 `max`，至少填写一端。缺少该字段的作品不命中。番茄原生格式使用这种声明。
- 省略 `field` 的分组由 `json-v1` 插件处理。主程序在 `GET /v1/search` 的 `filters` 查询参数传递 JSON 对象，例如 `{"period":"recent"}`。修改条件从第一页重新请求，后续页继续传递相同条件。不选任何远端条件时省略 `filters`。

## 独立服务

`fqapi_server` 使用同一套签名 ZIP 和 WebAssembly 运行时。构建命令适用于服务的 Windows 和 Linux 工作流。

```sh
cargo build --manifest-path rust/Cargo.toml --locked --release --no-default-features --features service --bin fqapi_server
```

给服务准备独立的插件目录和密钥文件。密钥文件是 32 字节随机数据的 Base64 文本，可用 `openssl rand -base64 32` 生成。保留同一份密钥以读取已加密的插件状态。升级旧服务时，启动参数改用 `--plugin-dir` 和 `--storage-key-file`，再安装新版 ZIP。旧设备池、过滤文件和来源选择参数已退役。

```sh
fqapi_server --plugin-dir ./sources --storage-key-file ./storage.key plugin-inspect ./source.zip
fqapi_server --plugin-dir ./sources --storage-key-file ./storage.key plugin-install ./source.zip
fqapi_server --plugin-dir ./sources --storage-key-file ./storage.key plugin-list
fqapi_server --plugin-dir ./sources --storage-key-file ./storage.key --listen 127.0.0.1:18081
```

通过 `GET /sources/{sourceId}` 加插件原有路径访问内容。例如，`json-v1` 搜索用 `/sources/{sourceId}/v1/search?q=作品名`，`native-v1` 搜索用 `/sources/{sourceId}/api/v1/search?query=作品名`。媒体接口沿用插件声明的路径。旧通用书籍详情和目录 URL 交给声明 `bookstoreFeed` 的受信插件。缺插件或模块执行失败时服务返回错误，插件正常返回的 HTTP 状态和正文原样转发。

HTTP 仅在回环地址提供读取接口。管理员先停止服务，再用 `plugin-remove SOURCE` 卸载，或用 `plugin-post SOURCE PATH --body-stdin` 将会话和账号操作的 JSON 从标准输入交给指定插件。登录入口和会话格式仍由插件定义。迁移受信发布者时，先用 `plugin-inspect` 核对发布者，再将旧发布者公钥作为 `plugin-install` 的第二个参数确认迁移。
