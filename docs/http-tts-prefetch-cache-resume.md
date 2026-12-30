# HTTP 朗读：预取、缓存和暂停续播

对照 `marckuku/listen-time` 的 `05b984d0accea8dd35e2fcf33ce1c24486e8e073`，主要参考
`BookReadAloudController.kt` 的 `runHttpTts`、`scheduleHttpPrefetch`、
`synthesizeHttpClipToCache`、`trimTtsCacheIfNeeded` 以及 pause/resume 流程。

## 本批行为

- 当前音频成功起播后，预取当前章节后两段。下一段接管已有 Future，避免前台重复请求。
  预取失败不打断正在播放的段落；轮到失败的段落时重新请求。
- 暂停、切章、跳句、服务端调速、删除/切换规则、关闭会话取消不再需要的任务。
  已成功生成的音频保留在磁盘；迟到的结果不会接管新一代播放器。
- 缓存使用临时目录下的 `fq-http-tts-cache-v1`。键为规范化规则 JSON、正文、有效
  服务端语速和缓存版本的 SHA-256，包含请求头、音色、情绪及权限设置。
  仅本地播放器调速时复用音频。文件名不包含原文或请求凭据。
- 音频先写临时文件，再原子重命名。空文件视为未命中；取消或失败不发布音频文件。
  缓存可跨会话复用，操作系统仍可清理临时目录。
- 沿用上游 40 MiB 上限，超过上限时按最近使用时间清理至 75%。正在播放、待播放、
  暂停保存的文件持有引用，清理跳过它们；引用释放后再尝试清理，因此受保护文件可能
  暂时使占用超过上限。原生解码器释放完成前也继续保留引用。
- 暂停保存原句范围、音频文件与 `Duration` 位置。恢复通过 `NativePlayer.create` 的
  `startMs` 在原文件中续播，不再按估算字符位置重新合成半句。重复暂停保留快照。
  本地变速保留快照；服务端变速、跳句、切章使快照失效。
- 原暂停文件若被系统删除，重新合成原句并从句首播放，不向新音频应用旧时间戳。

本批预取范围为当前章节，不包含上游的跨章节文本预加载。毫秒续播快照保存在当前会话
内存中；应用重启的阅读位置仍使用原来的文本进度。实际定位精度由原生解码器和格式决定。

## 测试

新增 `test/legado_http_tts_cache_test.dart` 的 8 项用例覆盖键隔离、跨实例复用、取消、
失败与空文件、LRU、并发写入和引用保护。

`test/legado_http_tts_management_test.dart` 新增 8 项播放用例，覆盖两段预取上限、
接管未完成预取、预取失败重试、精确续播、两类调速、暂停后跳句、缓存丢失、切章及关闭。
原有末句续播、重复完成事件和跨会话测试改为断言缓存复用；选择规则和系统焦点测试使用
隔离缓存，焦点交接延迟用解码器创建门闩控制，不再依赖每次必定发出合成请求。

Flutter 环境中的验证命令：

```sh
flutter test test/legado_http_tts_cache_test.dart test/legado_http_tts_management_test.dart test/legado_http_tts_selection_test.dart test/p1_system_tts_enhancements_test.dart test/legado_http_tts_request_compatibility_test.dart test/legado_http_tts_test.dart
```

本次环境没有 Flutter SDK，官方 Linux 发布清单地址返回 HTTP 404，因此未运行 Flutter
播放测试或原生设备测试。已使用 Dart 3.12.2 在 `/workspace/scratch/tts-compat-check`
运行独立缓存、请求兼容和原有传输测试：29 项通过，分析无问题。该临时测试包原样复制缓存、
规则和合成代码，仅将 Flutter 的 `@immutable` 导入改为 `meta`，测试导入改为 `test`，
并使用项目原有的 `BackendRequest`/`BackendRequestAborted` 定义隔离 Flutter 依赖。
这项结果不能替代完整 Flutter 播放测试。
