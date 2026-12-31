# 系统 TTS / HTTP 混合角色音源

对照 listen-time `05b984d0accea8dd35e2fcf33ce1c24486e8e073` 的
`BookReadAloudController.kt` 中 `resolveEffectiveVoiceForUtterance`、
`synthesizeMultiRoleClipToCache` 和 `VoiceRef` 的引擎/音源标识实现。

> 本文以下记录首次混合池实现及审查修复。后续 Android 已增加系统 TTS 文件合成、
> 缓存预取和毫秒续播，详见 [Android 系统 TTS 文件播放](android-system-tts-files.md)。
> 下文“系统片段直接朗读”的差异现仅适用于其他平台或旧桥接。

## 首次实现

- 无论默认朗读方式是系统还是 HTTP，角色均可独立选择系统 TTS 或 HTTP。
  系统选项保存引擎包名和音色名；HTTP 选项继续保存音源、音色和情绪。
- 旁白、默认对话、逐角色分配、继承、批量配音、自动分配和角色配置导入/导出沿用现有角色流程。
  默认系统音色与已配置 HTTP 音源出现在候选目录中；单独选声时可以选择其他已安装系统引擎。
- 旧配置里的未编码系统音色名继续使用原来的引擎；原有 HTTP 绑定无需迁移。
  新的系统绑定采用 `system-voice-v1`，同名音色按引擎区分。
- 每个片段按实际角色选择后端，系统和 HTTP 串行交接。
  系统初始化、试听和切换共享原生操作队列；HTTP 保留独立解码器、缓存和取消请求。
- 预取跳过系统片段，不把系统台词发到 HTTP 服务；后续 HTTP 片段仍可预取。
  暂停、跳句、修改角色和关闭会清理两类后端，旧片段回调不推进新队列。
- HTTP 片段暂停后保留毫秒位置；系统片段继续使用现有原生文字范围恢复。
  倍速按实际后端生效，服务端 HTTP 倍速不会叠加本地播放器倍速。
- 原生引擎失败时暂停并显示错误；角色引用的 HTTP 音源撤销后停止会话，
  不自动把该角色正文发给其他服务。配置导入校验系统引擎、音色和 HTTP 来源。

## 与上游的差异

listen-time 将系统 TTS 也合成为文件并交给同一个播放器。当前跨平台原生桥接只提供直接朗读，
本批采用双后端串行交接，没有新增原生“合成到文件”接口。因此系统片段尚不支持音频文件缓存、
跨章系统音频预合成或毫秒级恢复；不能宣称与上游文件播放路径完全等价。
系统原生引擎不提供文字范围回调时，恢复精度仍受原有句段级回调能力限制。

AI 自动分窗分析、跨章后台 AI 分析，以及任意 JavaScript/登录 Cookie 功能不在本批范围。

## 测试

新增 `test/mixed_tts_playback_test.dart` 覆盖两种默认引擎下的双向切换、同名音色不同引擎、
初始化中暂停、混合暂停续播、预取取消、旧回调隔离、角色实时编辑、双后端试听、引擎失败、
调速、配置校验、永久失焦与旧配置兼容。
角色页面测试分别操作 HTTP 音源/音色/情绪和指定系统引擎/音色。
集成测试使用可控原生播放器与 MethodChannel 替身，尚未执行 Android/iOS/macOS/Linux 真机音频测试。

最终分批验证覆盖 215 个不同用例：7 文件回归组合 214 项通过，混合播放专项最终
14 项通过（替代组合中先前 13 项，增加永久失焦恢复）；角色页面最终 2 项通过，
其中包含失败试听的错误提示断言。`flutter analyze --no-pub` 无问题，格式检查及
`git diff --check` 通过。

```sh
flutter test --no-pub \
  test/mixed_tts_playback_test.dart test/legado_http_tts_roles_ui_test.dart \
  test/legado_http_tts_management_test.dart test/system_tts_test.dart \
  test/p1_system_tts_enhancements_test.dart test/reader_epub_navigation_test.dart \
  test/audio_listening_boundaries_test.dart
flutter analyze --no-pub
```

## 审查修复

- Android 后端切换和系统引擎重建后的第一段使用非排队朗读，重新申请音频焦点；播放替身模拟无焦点时拒绝排队的原生行为。
- 系统默认混合会话的锁屏拖动按通知中的整章估算时长定位，避免把整章毫秒值传给当前 HTTP 短片段。
- Linux 切入系统角色和系统试听时同步桌面音量，保留静音状态。
- 默认系统引擎选择先解析应用偏好或操作系统默认引擎，音色查询与保存使用同一引擎标识。
- HTTP 解码失败使对应缓存失效；重试重新合成。旧文件在最后一个租约释放后清理，期间新文件使用独立路径。
- 关闭多角色时不校验闲置绑定，允许删除音源后直接关闭角色配置并恢复默认朗读。

新增锁屏定位、静音、默认引擎选择、禁用失效角色和解码失败重试回归，
并验证失效缓存的旧租约不会删除新文件。

审查修复后，以上七文件加上 `test/legado_http_tts_cache_test.dart` 的八文件组合
共 232 项测试全部通过；`flutter analyze --no-pub`、六个改动 Dart 文件的格式检查
和 `git diff --check` 均通过。
