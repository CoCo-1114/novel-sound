# 番茄六频道书源插件

使用什锦铺 1.0.207 构建号 2213，获取漫画和听书卡片支持。将发布 ZIP 原样导入「设置 → 书源插件」，即可在书城选择「番茄（新版分类）」，浏览推荐、小说、短剧、漫剧、漫画和听书。底栏「分类」读取插件的分类接口。

新版分类插件的 ID 为 `fanqie_category_v2`。使用同一发布者签名的新版 ZIP 可在「书源插件」中导入升级。

1.0.34 降低小说正文分块和 CM 解密回退的 WebAssembly 指令开销，保留插图与段评编号。

1.0.33 从书城下发的频道位置获取六个栏目的内容。首页按频道或推荐区块的游标续页，列表到末尾后结束。

1.0.32 在推荐首屏随书单返回首页榜单预览，支持该字段的什锦铺可以直接显示默认榜。

1.0.28 修复小说详情里的作者入口，优先使用作者资料的用户 ID，并兼容带 `2_` 前缀的小说作者 ID。

1.0.27 修复新版分类插件的段评回复加载，补齐回复列表的分页游标。

1.0.26 修复新版分类插件「首页 → 小说」筛选区缺失，按上游筛选选项加载书单，并在翻页时继续应用当前条件。

1.0.24 从分类主页移除「口碑、口味、状态、篇幅、时间」筛选属性组，改为在分类结果页解析官方下发的 `order` 与 `selector` 筛选条件并支持多条件组合筛选。

1.0.23 修正分类及筛选结果等待时间，设备初始化过慢时显示可重试的超时提示。

1.0.22 保留新版分类的分组、组内顺序和标签筛选条件。支持新接口的什锦铺可按条件加载结果。

1.0.21 请求新版分类页，分别读取频道列表和当前频道的分组，支持新版频道编号并兼容旧版响应。

1.0.20 优先读取番茄新版分类频道和标签，沿用什锦铺现有分类接口格式。上游返回旧版分类时仍可浏览。

1.0.19 添加小说改编匹配。原作有匹配的漫剧时，展开阅读菜单可看到「看」。匹配结果含有当前章节的剧集时，可按阅读设置直接跳到对应剧集。

1.0.18 补充匿名取流所需的播放设备注册、激活和视频地址解析域名权限。

频道级分页沿用书城游标。书城下发可以继续加载的推荐区块时，按区块自己的会话与偏移续页。

漫画章节由宿主并发加载图片，并按章节顺序交给阅读器。听书使用宿主的音色选择和播放进度。

## 从源码构建

1.0.34 发布包使用 Rust 1.100.1 和 `wasm32-wasip1` 目标。打包需要 Python 3 和 OpenSSL。以下为 PowerShell 示例。

```powershell
rustup toolchain install 1.100.1 --profile minimal --target wasm32-wasip1
$env:FQ_FANQIE_JSON_SOURCE_ID = 'fanqie_category_v2'
cargo +1.100.1 build --locked --release --target wasm32-wasip1 --no-default-features --features novel-wasm-fanqie-json --lib
python package.py --module target/wasm32-wasip1/release/fqapi_core.wasm --key path/to/ed25519.pem --source-id fanqie_category_v2 --name '番茄（新版分类）' --output fanqie-category-v2-1.0.34.zip
```

首次创建独立发布者时，可以使用 `openssl genpkey -algorithm ED25519 -out path/to/ed25519.pem`。给已有用户发布更新时，沿用同一私钥并提高 `manifest-template.json` 中的版本。发布 ZIP 只包含公钥、签名和 WebAssembly 模块。

可运行 `node --no-warnings tests/official-home.cjs target/wasm32-wasip1/release/fqapi_core.wasm` 回归六个频道的首屏、分页和频道位置变化。

`src/novel_guest/fanqie_protocol.rs` 声明频道、分页和分类接口。`src/novel_guest/fanqie_protocol/media.rs` 将媒体列表转换为宿主可打开的卡片。其余 Rust 模块来自原书源实现，并按随附的 GPL-3.0 许可分发。
