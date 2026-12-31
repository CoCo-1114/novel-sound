# Android 系统 TTS 文件播放

对照 listen-time 固定提交
`05b984d0accea8dd35e2fcf33ce1c24486e8e073`，
`BookReadAloudController.kt` 的 `runMultiRoleTts`、
`synthesizeMultiRoleClipToCache`、`scheduleMultiRolePrefetch`、
`synthesizeSystemToFile`。此文记录 PR #1066 后继续补齐的 Android 路径。

## 对照与实现

| 上游行为 | 本项目实现 |
| --- | --- |
| 系统语音合成文件后交给播放器 | Android `synthesizeToFile` → 私有临时 WAV → 公共音频缓存 → NativePlayer / Media3 |
| 系统与 HTTP 混合片段 | 同一片段调度器、播放器生命周期、缓存租约；系统文本不发送给 HTTP 服务 |
| 系统合成串行化 | Dart 跨会话串行队列，Android 独立文件合成引擎；同引擎复用，切换时关闭旧引擎 |
| 按引擎、音色、语速、音调、文本缓存 | 含提供方版本的独立摘要键，默认引擎先解析为具体包名；继承已有原子发布、40 MiB LRU 和解码失败失效机制 |
| 提前合成片段 | 普通模式提前两段、多角色三段；章末预热下一章开头三/四段，复用现有阈值和取消机制 |
| 系统语速写入音频 | 合成时应用语速、音调及角色表达参数；播放器保持 1 倍，角色音量及保守响度衰减在播放时应用 |
| 暂停恢复文件与时间点 | 保留缓存租约与毫秒位置，重新创建解码器时传入 startMs；创建过程中再次暂停仍保留该位置 |
| 合成等待与异常 | 原生 30 秒总截止时间覆盖初始化与文件合成；拒绝、空输出、错误、取消均结算请求并清理临时文件 |

系统角色试听也使用文件合成与播放器。修改语速、音调、音色、引擎或角色配置会撤销过时预取；
音频参数变化后从当前文字位置重新合成，不把旧文件的毫秒位置套用到新文件。
普通暂停/恢复则保留原文件和精确毫秒位置。

## 生命周期与平台边界

- 文件引擎不申请音频焦点、不调用 speak，也不停止直接朗读或正在播放的 Media3。
- 原生回调同时校验任务对象和 utterance ID。取消旧任务不会停止新任务；重复完成回调不删除已交付文件。
- 临时文件由原生生成随机路径，成功交付后由 Dart 在读完后删除；取消/失败由原生删除。
  进程异常退出遗留的暂存文件在文件引擎首次创建时清理。
- 已发布缓存继续受播放/暂停租约保护；合成失败不产生缓存，解码失败后重新合成。
- Android 桥接支持文件合成时，默认系统朗读和混合系统角色都使用此路径。
  引擎实际不支持 synthesizeToFile 时会暂停并报告错误，不偷偷改用 HTTP 或降低为直接朗读。
- iOS、macOS、Linux 仍走原有系统直接朗读路径。旧桥接未声明文件能力时也保留原路径。
- 毫秒恢复指同一播放会话内的暂停/恢复；退出应用后的阅读历史仍保存文字位置。
- 系统默认会话的锁屏进度继续采用整章估算坐标；片段播放器的位置不能直接当作整章时间。
- 文件播放中文字高亮依赖片段时长估算，不提供引擎逐字 onRangeStart 的精确时序。

## 验证

`test/android_system_file_playback_test.dart` 覆盖默认系统文件播放、预取复用、
两种默认音源下混合播放、暂停中断解码器创建、合成取消及排队任务撤销、
暂停后切换引擎/音调、解码失败重试、跨章缓存复用、试听取消、失败不切换提供方、
缓存键隔离和 PCM 响度处理。

`TtsFileSynthesizerTest.kt` 测试真实文件与可控引擎回调，覆盖取消、迟到初始化、
重复/迟到完成、超时、切换引擎、空输出/拒绝/失败、关闭和忙碌请求。
它会随 Android CI 的 `:app:testDebugUnitTest` 一起运行。

集成测试使用 MethodChannel 与 NativePlayer 替身；原生单元测试使用引擎接口替身。
这些测试不等于实体 Android 设备上各厂商 TTS 引擎的兼容性验证。
真机长时间播放、来电/蓝牙和系统引擎实际文件输出仍需实机验收。

本地分批验证：232 项原有 Flutter 回归，以及新增 13 项播放专项通过；
原生合成器与 Android API 编译检查通过，8 项 JUnit 生命周期测试通过。
`flutter analyze --no-pub` 无问题，改动 Dart 文件格式检查与 `git diff --check` 通过。
未在本地执行完整 APK 构建，由新 PR 的 Android CI 继续验证。

```sh
flutter test --no-pub test/android_system_file_playback_test.dart
flutter test --no-pub   test/mixed_tts_playback_test.dart test/legado_http_tts_cache_test.dart   test/legado_http_tts_roles_ui_test.dart test/legado_http_tts_management_test.dart   test/system_tts_test.dart test/p1_system_tts_enhancements_test.dart   test/reader_epub_navigation_test.dart test/audio_listening_boundaries_test.dart
flutter analyze --no-pub
# 配置完整 Android SDK 后：
cd android
./gradlew :app:testDebugUnitTest --tests '*TtsFileSynthesizerTest'
```

## PR 审查修复

- 300 是 Dart 句段预取目标，不是原生输入硬上限；句段器会将句末标点和闭引号归入前段。
  原生现在读取 Android 的 `TextToSpeech.getMaxSpeechInputLength()` 校验，
  允许合法的 301/303 字符边界片段，同时拒绝超出平台上限的输入。
- 默认引擎查询先在局部完成，只有最新设置版本才能发布结果并更改播放状态；
  旧查询成功或失败都不会覆盖新选择，连续两次选择默认引擎也不丢失更新。
- 文件合成与现有设置试听共用音色选择策略：未指定音色时选择简体中文，
  显式音色保持原选择；缺少中文时报告失败，不改用英文默认音色。
  这保留本项目的中文默认行为，与上游直接采用引擎默认音色的策略不同。
- 系统文件缓存键升级到 `android-system-file-v2-zh-default`，
  旧默认语言策略生成的音频不再命中；旧文件由现有 LRU 清理。

新增永久测试覆盖长句标点/闭引号、平台上限、查询交叠及迟到失败、
默认英文引擎选择中文、缺少中文与显式音色失败。

审查修复验证：六文件组合 137 项通过，最终 Android 文件专项 17 项通过
（替代组合中的 16 项，共 138 个不同用例）；原生生命周期与音色选择共 13 项通过。
完整 `flutter analyze --no-pub` 无问题，格式检查和 `git diff --check` 通过。

## 后台加载与切换保活

继续对照同一上游提交的 `PlaybackTransport.kt`、`PlaybackService.kt` 和
`BookReadAloudController.kt`：播放器启用 `WAKE_MODE_NETWORK`，媒体会话以
`playWhenReady` 表示加载/切换期间的持续播放意图，前台服务持有独立 CPU 与 Wi-Fi 锁，
覆盖没有解码器的正文加载、系统文件合成、HTTP 请求、切段及跨章间隙。
首次正文加载之前先完成播放交接并取得媒体会话所有权，再提交加载通知；
正文请求与片段合成等待通知桥接请求返回。桥接返回代表服务启动请求已提交，
不等于系统已经完成 `onStartCommand`；实际前台通知和锁在服务主线程建立。

锁为非引用计数，状态更新续期，按上游朗读锁采用 30 分钟上限。
CPU 使用系统超时，Wi-Fi 由主线程超时回调释放；过时回调不能释放新租约。
暂停、失败、完成的 `playWhenReady=false` 更新释放锁；关闭、任务移除和服务销毁也释放。
Wi-Fi 锁不可用时保留 CPU 保护。超时只解除锁，不自动恢复播放或重启服务。
播放暂停时保留已有媒体通知供恢复操作，关闭时撤销前台服务与通知。

保留本项目“移除最近任务即停止服务”的既有行为，Flutter 引擎脱离也停止服务；
不声称支持划掉任务后继续播放或系统强杀后自启。关闭后台播放选项时仍停止保活服务。
这与上游由应用级控制器和 MediaSessionService 持有播放器的架构边界不同。

新增 `ListenWakeLeaseTest.kt` 覆盖续期、迟到超时、暂停/失败/完成、重复关闭及获取失败清理；
文件播放测试覆盖首次加载所有权、加载通知先于合成、加载中暂停、切段/跨章保持播放意图、
合成失败和关闭服务。锁屏长时运行、Doze 和厂商省电策略仍需 Android 真机验证。

本次本地验证：播放回归三文件 134 项通过；最终文件播放与系统 TTS 两文件 85 项通过
（含重复的 64 项系统 TTS 用例，共 155 个不同 Flutter 用例）；新增唤醒锁 JUnit 4 项通过。
完整静态分析无问题，Dart 格式与差异空白检查通过。完整 Android 构建及 Gradle 原生测试由 CI 验证。

## 耳机断开与会话级音频焦点

对照同一 listen-time 提交的 `BookReadAloudController`：统一申请语音用途的
`AUDIOFOCUS_GAIN`，拒绝延迟授权，duck 视为临时暂停。Android 文件朗读现在由
`NarrationFocus` 持有会话级焦点，系统与 HTTP 片段的 Media3 不再各自管理焦点；
正文加载、合成、预取与切段间隙也属于同一会话。普通音视频播放器仍使用原有 Media3 焦点管理。

- 初次加载之前申请焦点；授权失败保持暂停，不启动合成或解码器。
- 临时失焦立即暂停所属原生播放器，并在同一带 owner 的事件中附上实际毫秒位置；
  Dart 先更新位置，再取消当前请求、预取与跨章预热，发布暂停状态以释放服务唤醒锁。
- 保留临时失焦的系统监听器；恢复等待旧解码器释放完成，复用原缓存及毫秒位置。
  自动恢复只核验已归还的焦点，不主动重新申请，避免迟到 gain 抢回其他应用的焦点。
- 用户暂停、耳机断开、永久失焦、失败、完成和关闭都会撤销恢复意图并释放焦点；
  原生 epoch 与 Dart owner 校验屏蔽旧监听器和旧会话事件。
- 耳机断开监听与焦点会话绑定，不依赖后台播放选项是否开启；无焦点会话时仍有
  Dart 的 noisy 回调接入。文件路径不再依赖被过滤的旧系统 TTS 中断事件。
- 已完成片段在异步释放播放器之前提交文字边界，避免此时失焦后重读上一段。
- 当前 Android 桥接声明文件合成能力时启用此路径；旧桥接保留直接 TTS 兼容逻辑。

新增测试覆盖拒绝授权、transient/duck、旧回调、永久失焦、拔耳机、手动暂停覆盖自动恢复、
加载/合成取消、预取取消、跨章创建与已完成片段释放时的中断、精确位置桥接及缓存续播。
验证仍使用可控播放器与焦点接口；来电、蓝牙切换和厂商省电策略需真机验收。

本次本地验证：四文件播放回归 162 项通过；最终文件播放/混合音源组合 48 项通过
（更新其中的文件播放专项至 30 项）；NativePlayer 桥接 41 项通过，共 205 个不同 Flutter 用例。
新增焦点状态机 JUnit 8 项通过，Android 焦点适配器通过 Android API 编译检查。
完整静态分析、Dart 格式和差异空白检查通过。完整 APK 与原生 Gradle 测试由 PR CI 验证。
