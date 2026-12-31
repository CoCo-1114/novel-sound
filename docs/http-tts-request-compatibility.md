# HTTP 朗读请求兼容

本批对照 listen-time `05b984d0accea8dd35e2fcf33ce1c24486e8e073` 的
`HttpTtsModels`、`AnalyzeUrl` 和 `HttpTtsSynthesizer`，补齐非脚本请求格式。

## 请求和响应类型

顶层 `contentType` 是**预期音频响应类型**，支持 MIME 名或正则，大小写不敏感。
不再用它设置请求头。若响应未声明类型，仍使用音频识别；已有 JSON 音频包装
扩展继续支持，类型约束检查提取后的音频。

请求类型使用 URL 请求选项中的 `headers.Content-Type`。保留请求选项内的
`contentType` 扩展作为后备值。未指定时，JSON 对象/数组自动使用
`application/json`，含 `=` 的表单使用 `application/x-www-form-urlencoded`，
其余使用 `text/plain`。

**旧手工规则迁移：**如果曾利用本项目的旧行为，将顶层 `contentType` 填成请求类型
（例如 `application/json`），请移入请求选项的 `headers.Content-Type`；顶层改成
服务实际返回的音频类型，或删除该约束。无法仅凭旧字段判断用户原意，因此不静默迁移。

```json
{
  "name": "JSON 请求示例",
  "contentType": "audio/mpeg",
  "url": "https://tts.example.com/speak,{\"method\":\"POST\",\"headers\":{\"Content-Type\":\"application/json; charset=utf-8\"},\"body\":{\"text\":\"{{speakText}}\"},\"retry\":1}"
}
```

示例域名不能直接用于试听。对象/数组正文先序列化，再按 JSON 字符串规则展开变量，
正文中的引号、换行和反斜杠不会破坏 JSON。请求选项 `headers` 同时接受对象与
包含 JSON 对象的字符串；头名称和值仍须为字符串。

## 字符集

请求选项 `charset` 支持项目现有编码器，包括 UTF-8、GBK、GB18030 和 Big5。
未知编码在验证时明确报错。查询中的普通变量及字面中文、表单字段按指定字符集
编码，URL 路径保持 UTF-8；已有百分号转义不再次编码。
`java.encodeURI(speakText)` / `speakTextEncoded` 仍是显式 UTF-8 编码快捷方式。

JSON 和纯文本正文实际字节使用指定编码。未提供 `charset` 时，可从请求
`Content-Type` 的 charset 参数取得正文编码，缺省为 UTF-8；两处同时指定但不一致时
报错，避免声明编码与实际字节不同。

## 重试

`retry` 接受整数，按上游限制到 0–3 次额外重试，默认 0。
仅重试连接/传输异常及超时，等待 250、500、750 毫秒；每次重新检查目标地址。
等待期间可取消。HTTP 错误状态、内容格式错误、类型不符和策略拒绝不自动重试。
显式配置 POST 重试可能再次提交同一正文，服务的计费和重复请求语义应由配置者确认。

## 验证与范围

回归文件：`test/legado_http_tts_request_compatibility_test.dart`。
覆盖请求/响应类型分离、类型正则、结构化正文、字符串请求头、GBK 实际 HTTP
字节、Big5/GB18030、重试预算、取消和失败边界。

本批未加入脚本执行、登录表单、预取缓存、多角色或批量导出；已有网络访问限制保持生效。

本批本地验证使用 Dart 3.12.2，`http 1.6.0`、`charset 2.0.1`、
`chinese_codec 0.1.4` 与项目锁文件一致。由于未取得项目 CI 指定的 Flutter 3.50.0，
在独立目录复制四份规则/编码/合成源码，将仅用于 `@immutable` 的 foundation
导入替换为 meta，并原样提取 `BackendRequest` / `BackendRequestAborted`；
测试使用 package:test，移除 Flutter binding 初始化。

该隔离环境中新增 14 项与既有规则/传输 7 项共 **21 项通过**，使用项目的
flutter_lints 6.0.0 规则分析无诊断。仓库三份改动 Dart 文件格式检查及
`git diff --check` 通过。没有运行完整 Flutter 测试、页面测试、应用构建或真机验收。
标准 Flutter 环境下仍应运行两份原始测试文件：

```sh
flutter test test/legado_http_tts_request_compatibility_test.dart test/legado_http_tts_test.dart
```
