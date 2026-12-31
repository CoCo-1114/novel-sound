# HTTP 朗读：跨章预热、角色与规则管理

对照 listen-time `05b984d0accea8dd35e2fcf33ce1c24486e8e073`：

- `app/src/main/kotlin/io/github/marckuku/listentime/book/BookReadAloudController.kt`：跨章预热、角色绑定、整次合成失败重试。
- `core/book/src/main/kotlin/io/github/marckuku/listentime/core/book/engine/HttpTtsSynthesizer.kt`：正文空白规范化。
- `core/book/src/main/kotlin/io/github/marckuku/listentime/core/book/store/HttpTtsStore.kt`：规则管理。

## 本批行为

普通 HTTP 朗读在 75% 或剩余 6 段时（取较早者）预热下一章前三段；多角色在
60% 或剩余 15 段时预热前四段。本章普通提前两段，多角色提前三段。
正文替换、章节编辑和 EPUB 逻辑章节切分复用正式播放路径；切章复用已预热正文及音频。
暂停、切章、章节排序变化、角色编辑、远端语速变更和关闭会取消旧预取；
“听完本章”阻止跨章预热。预热失败不终止当前播放，正式切章可重新加载。

HTTP 角色编辑支持独立音源、音色、情绪与试听，使用现有角色管理和手动校正流程。
绑定保存在现有角色配置内；缓存按实际请求配置隔离。角色引用的音源被删除或改动时
终止旧播放会话，避免把正文发送到替代服务。音源新增后需重开播放会话后选择。
本地调速不因其他角色使用远端语速而重建当前音频，暂停后保留原毫秒位置。

规则页增加选中规则 JSON 导出到剪贴板、多选删除、全部来源刷新。
全部来源先完整获取、统一预览再提交；网络失败、取消或配置快照过时不覆盖已有规则。
删除默认项不自动选中其他服务。导出保留请求头等配置，页面提示可能包含密钥。

发往服务的正文将 CR/LF/TAB 转空格、合并重复空白并 trim；缓存 key 同步规范化并升级版本。
缓存合成失败后等待 400 ms 再重试一次，取消可立即终止等待。
该重试在请求描述符的传输重试之外，最多两轮整次合成；不重试播放器解码错误。

## 范围边界

仍不执行任意 JavaScript，不移植登录页/Cookie 自动管理。
本批最初仅支持 HTTP 角色绑定；后续混合音源池见 [系统 TTS / HTTP 混合角色音源](tts-mixed-voice-pool.md)。
listen-time 的自动分窗 AI 分析和跨章后台 AI 分析仍未移植。现有项目的手动角色分配及主动触发 AI 识别流程继续使用。
缓存容量和原生播放器架构沿用本项目实现，不宣称与 listen-time 完全一致。

## 验证

使用 Flutter 3.50.0 / Dart 3.14.0。回归覆盖 HTTP 请求、规则管理页面、角色选择页面、缓存、
跨章预热、EPUB 切分、角色缓存隔离、精确暂停续播、系统 TTS 和听书定时边界。
播放集成测试使用可控原生播放器替身，尚未做 Android/iOS 真机验证。
之前的全库测试在开始本批修改前中止；本批以受影响测试组合及全项目静态分析为验证依据。

最终分批验证共 249 个不同用例通过：基础回归组合 241 项，最终 HTTP 管理/播放测试
44 项（替代组合中原 43 项，含新增音源撤销用例），规则页面 6 项，角色页面 1 项。
全项目 `flutter analyze --no-pub` 无问题，`git diff --check` 和改动文件格式检查通过。

```sh
flutter test --no-pub \
  test/legado_http_tts_management_test.dart test/legado_http_tts_cache_test.dart \
  test/legado_http_tts_voice_test.dart test/legado_http_tts_selection_test.dart \
  test/legado_http_tts_request_compatibility_test.dart test/legado_http_tts_test.dart \
  test/p1_system_tts_enhancements_test.dart test/system_tts_test.dart \
  test/reader_epub_navigation_test.dart test/audio_listening_boundaries_test.dart \
  test/legado_http_tts_page_test.dart test/legado_http_tts_roles_ui_test.dart
flutter analyze --no-pub
```
