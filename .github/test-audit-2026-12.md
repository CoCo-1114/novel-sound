# 2026 年 12 月测试审查

## 十轮全量结果

每轮在独立的 Ubuntu 24.04 运行器上使用 Flutter 3.50.0 和锁定的依赖，执行 `flutter test --no-pub --concurrency=4 --reporter=json`。下表记录命令自身的耗时，不含排队和安装依赖。两批运行器没有配对。可从[测量脚本](https://github.com/ch6vip/novel-sound/blob/04e21426ce3c354fa06683ffea013fc73d213c45/.github/workflows/measure-flutter.yml)复查环境和计时方法。

| 版本 | 每轮通过 | 每轮跳过 | 中位秒数 | 累计秒数 | 失败轮次 |
| --- | ---: | ---: | ---: | ---: | ---: |
| [清理前 129a333a](https://github.com/ch6vip/novel-sound/actions/runs/52377261756) | 8,008 | 11 | 1,351.27 | 13,461.91 | 0/10 |
| [清理后 04e21426](https://github.com/ch6vip/novel-sound/actions/runs/52384631948) | 7,981 | 11 | 1,300.99 | 12,637.57 | 0/10 |

两批都发现 690 个文件，跳过的用例相同。另外一个文件只在 Windows 注册。删除 13 个用例并合并重复场景后，Linux 净减少 27 个用例。未降低断言标准或增加跳过项。备份预览等待真实 I/O 时同步推进滚动动画，文件中位耗时从 59.39 秒降到 9.08 秒。短剧页在每例初始化偏好并等待 Hive 实际写入，从 67.73 秒降到 37.20 秒。运行器速度有差异，文件耗时存在并发重叠。

## 失败与重试

30 天内共 6,694 次 PR 工作流运行。剔除取消与跳过后，301/6,193 最终失败或启动失败。57/6,193 在相同提交上同名失败作业重跑通过且工作流最终成功，其中 28 次包含 Dart 用例失败。这个口径只能识别一部分可能的偶发失败。对未重跑或没有日志的失败无法据此归因。

在这些重试中共识别出 15 个不同的 Dart 用例。经典书架网格的缓存续读涉及 13 次工作流，iOS 全屏交接与听书手动翻页各 4 次，阅读背景绘制 3 次。这 15 个用例与下列 62 个好测试都通过了前后各十轮测试。少量重复运行不能排除低频或平台特有的问题。

两批采样完成后的[分片 0](https://github.com/ch6vip/novel-sound/actions/runs/52393242768/job/162062935765) 还发现一次 10 分钟超时。[详情页封面回写](../test/cover_url_expiry_test.dart)在 20 轮中都通过，单次 CI 却卡在异步操作中，清理时又尝试进入 `runAsync`。后续修复让组件时钟在等待 Hive 写入时继续运行，并在断言短剧封面前等待写入落盘。上表未计入这项后续修复。

## 好测试

以下 62 个运行用例在过去 30 天里发现过问题，或在修复时复现过问题。修改这些场景时应核对触发条件、实际副作用和失败断言。参数化测试按运行名称区分。

- 45 个用例有公开 PR 的失败作业和后续成功记录。只收录产品修复前后该测试文件没有变化的记录。
- 另有 8 个既有用例来自本地复查，其中 3 个只能从留存的日志确认。另有 9 个用例是在修复时新增或调整的。与公开记录重复的用例只列一次。
- 证据窗口为 2026-11-28 20:00 UTC 至 2026-12-28 20:00 UTC，区间右端不含。工作流按创建时间筛选。没有证据的用例仍按能否识别行为变化独立判断。

| PR | 捕获的回归 | 失败作业 | 修复 | 后续通过 |
| --- | --- | --- | --- | --- |
| [#609](https://github.com/ch6vip/novel-sound/pull/609) | 自动阅读取消影响搜索定位和失败提示 | [1](https://github.com/ch6vip/novel-sound/actions/runs/47698272995/job/146236159841) | [e6422c86](https://github.com/ch6vip/novel-sound/commit/e6422c86) | [运行](https://github.com/ch6vip/novel-sound/actions/runs/47706724070) |
| [#643](https://github.com/ch6vip/novel-sound/pull/643) | 离线插图字节重复计入，预期 12 实际 30 | [1](https://github.com/ch6vip/novel-sound/actions/runs/48294703340/job/148270930545) | [e0f5c759](https://github.com/ch6vip/novel-sound/commit/e0f5c759) | [运行](https://github.com/ch6vip/novel-sound/actions/runs/48313318538) |
| [#679](https://github.com/ch6vip/novel-sound/pull/679) | 主页来源横幅改变了频道栏布局 | [1](https://github.com/ch6vip/novel-sound/actions/runs/48839998575/job/150177048813) | [8301596c](https://github.com/ch6vip/novel-sound/commit/8301596c) | [运行](https://github.com/ch6vip/novel-sound/actions/runs/48982223513) |
| [#696](https://github.com/ch6vip/novel-sound/pull/696) | 空 TXT 未按约定拒绝 | [1](https://github.com/ch6vip/novel-sound/actions/runs/49030293025/job/150812417959) | [20b9e1bc](https://github.com/ch6vip/novel-sound/commit/20b9e1bc) | [运行](https://github.com/ch6vip/novel-sound/actions/runs/49032023044) |
| [#700](https://github.com/ch6vip/novel-sound/pull/700) | 备份预览操作滚出可访问区域 | [1](https://github.com/ch6vip/novel-sound/actions/runs/49051461386/job/150881276354) | [2e8825eb](https://github.com/ch6vip/novel-sound/commit/2e8825eb) | [运行](https://github.com/ch6vip/novel-sound/actions/runs/49053751946) |
| [#702](https://github.com/ch6vip/novel-sound/pull/702) | 系统朗读设置按钮被挤出首屏 | [1](https://github.com/ch6vip/novel-sound/actions/runs/49048620555/job/150872024286) | [5a18936a](https://github.com/ch6vip/novel-sound/commit/5a18936a) | [运行](https://github.com/ch6vip/novel-sound/actions/runs/49050122878) |
| [#707](https://github.com/ch6vip/novel-sound/pull/707) | 渲染能力探测阻塞启动及重试 | [1](https://github.com/ch6vip/novel-sound/actions/runs/49128611735/job/151126159372)、[2](https://github.com/ch6vip/novel-sound/actions/runs/49128611735/job/151126159545) | [1a4b8856](https://github.com/ch6vip/novel-sound/commit/1a4b8856) | [运行](https://github.com/ch6vip/novel-sound/actions/runs/49165016827) |
| [#736](https://github.com/ch6vip/novel-sound/pull/736) | 书旗续读丢失来源前缀 | [1](https://github.com/ch6vip/novel-sound/actions/runs/49430515857/job/152154139901) | [2aed13d9](https://github.com/ch6vip/novel-sound/commit/2aed13d9) | [运行](https://github.com/ch6vip/novel-sound/actions/runs/49434357762) |
| [#766](https://github.com/ch6vip/novel-sound/pull/766) | 缓存扫描延后导致错误提示缺失 | [1](https://github.com/ch6vip/novel-sound/actions/runs/49995270340/job/154108442591) | [f78aec47](https://github.com/ch6vip/novel-sound/commit/f78aec47) | [运行](https://github.com/ch6vip/novel-sound/actions/runs/50000014863) |
| [#808](https://github.com/ch6vip/novel-sound/pull/808) | 跨章时出现重复正文层 | [1](https://github.com/ch6vip/novel-sound/actions/runs/50659602392/job/156319199955) | [73440a1d](https://github.com/ch6vip/novel-sound/commit/73440a1d) | [运行](https://github.com/ch6vip/novel-sound/actions/runs/50661582736) |
| [#826](https://github.com/ch6vip/novel-sound/pull/826) | 冷启动无自定义配置时等待安全存储 | [1](https://github.com/ch6vip/novel-sound/actions/runs/50866285928/job/157001090429) | [6b29b3ac](https://github.com/ch6vip/novel-sound/commit/6b29b3ac) | [运行](https://github.com/ch6vip/novel-sound/actions/runs/50873562829) |
| [#865](https://github.com/ch6vip/novel-sound/pull/865) | 进度去重影响阅读中保存和预览锚点 | [1](https://github.com/ch6vip/novel-sound/actions/runs/51249867844/job/158306359332)、[2](https://github.com/ch6vip/novel-sound/actions/runs/51249867844/job/158306359407) | [2965fcdb](https://github.com/ch6vip/novel-sound/commit/2965fcdb) | [运行](https://github.com/ch6vip/novel-sound/actions/runs/51251134763) |
| [#936](https://github.com/ch6vip/novel-sound/pull/936) | 主题切换和备份恢复交互回归 | [1](https://github.com/ch6vip/novel-sound/actions/runs/51778791561/job/160073089592) | [8a696252](https://github.com/ch6vip/novel-sound/commit/8a696252) | [运行](https://github.com/ch6vip/novel-sound/actions/runs/51781410751) |
| [#962](https://github.com/ch6vip/novel-sound/pull/962) | 无封面悬浮播放器背景跳色 | [1](https://github.com/ch6vip/novel-sound/actions/runs/51954094132/job/160632372737) | [de2b32b7](https://github.com/ch6vip/novel-sound/commit/de2b32b7) | [运行](https://github.com/ch6vip/novel-sound/actions/runs/51955743707) |
| [#1039](https://github.com/ch6vip/novel-sound/pull/1039) | 渲染设置的异步读取和写回影响已有设置页 | [1](https://github.com/ch6vip/novel-sound/actions/runs/52353505694/job/161926924525)、[2](https://github.com/ch6vip/novel-sound/actions/runs/52353505694/job/161926924613)、[3](https://github.com/ch6vip/novel-sound/actions/runs/52353505694/job/161926924659)、[4](https://github.com/ch6vip/novel-sound/actions/runs/52353505694/job/161926924718)、[5](https://github.com/ch6vip/novel-sound/actions/runs/52353505694/job/161926925238) | [b28e2d70](https://github.com/ch6vip/novel-sound/commit/b28e2d70) | [运行](https://github.com/ch6vip/novel-sound/actions/runs/52355136802) |

## 用例索引

下表使用清理前的 Flutter 运行名称，可用 `flutter test 文件路径 --plain-name "用例名"` 定向复查。表中同一行的多个 PR 代表同一用例捕获过多次回归。

| 测试文件 | 用例名 | 证据 |
| --- | --- | --- |
| [app_bootstrap_test.dart](../test/app_bootstrap_test.dart) | `main renders a retryable screen when the data directory fails` | #707、#826 |
| [audio_floating_capsule_test.dart](../test/audio_floating_capsule_test.dart) | `buffering keeps pause available, as on the listening page` | 既有用例 |
| [audio_floating_capsule_test.dart](../test/audio_floating_capsule_test.dart) | `closing stops playback and drops the stale listening page` | 既有用例 |
| [cached_shuqi_source_test.dart](../test/cached_shuqi_source_test.dart) | `recent Shuqi opening requires scoped history and refreshes with scoped ID` | #736 |
| [chapter_cache_store_test.dart](../test/chapter_cache_store_test.dart) | `offline illustration bytes follow saved images across reopen and clear` | #643 |
| [classic_home_ui_test.dart](../test/classic_home_ui_test.dart) | `360dp 下四个三字榜签与行尾更多完整同排且不裁切` | 既有用例 |
| [classic_profile_settings_ui_test.dart](../test/classic_profile_settings_ui_test.dart) | `classic settings use the flat category list and icon tiles` | #1039 |
| [classic_secondary_actions_test.dart](../test/classic_secondary_actions_test.dart) | `番茄 import real actions Linux expressive 历史 JSON 预览切主题后确认合并保留较新进度` | #936 |
| [classic_secondary_actions_test.dart](../test/classic_secondary_actions_test.dart) | `番茄 import real actions 仅含空分组的采集可直接导入 archive` | #936 |
| [classic_secondary_actions_test.dart](../test/classic_secondary_actions_test.dart) | `番茄 import real actions 仅含空分组的采集可直接导入 classic` | #936 |
| [classic_shelf_header_styles_test.dart](../test/classic_shelf_header_styles_test.dart) | `classic shelf header styles archive settings hides the classic-only selector` | #1039 |
| [classic_shelf_header_styles_test.dart](../test/classic_shelf_header_styles_test.dart) | `classic shelf header styles settings switches style immediately and persists across remount` | #1039 |
| [comprehensive_data_boundaries_test.dart](../test/comprehensive_data_boundaries_test.dart) | `theme preference 1 restores without blocking local data` | #707 |
| [comprehensive_data_boundaries_test.dart](../test/comprehensive_data_boundaries_test.dart) | `theme preference [dark] restores without blocking local data` | #707 |
| [comprehensive_data_boundaries_test.dart](../test/comprehensive_data_boundaries_test.dart) | `theme preference dark restores without blocking local data` | #707 |
| [comprehensive_data_boundaries_test.dart](../test/comprehensive_data_boundaries_test.dart) | `theme preference light restores without blocking local data` | #707 |
| [comprehensive_data_boundaries_test.dart](../test/comprehensive_data_boundaries_test.dart) | `theme preference system restores without blocking local data` | #707 |
| [comprehensive_data_boundaries_test.dart](../test/comprehensive_data_boundaries_test.dart) | `theme preference true restores without blocking local data` | #707 |
| [comprehensive_data_boundaries_test.dart](../test/comprehensive_data_boundaries_test.dart) | `theme preference unknown-mode restores without blocking local data` | #707 |
| [cover_palette_hue_test.dart](../test/cover_palette_hue_test.dart) | `the capsule background crossfades instead of jumping` | #962 |
| [download_cancel_recovery_test.dart](../test/download_cancel_recovery_test.dart) | `听书单章删除提交后压缩失败，下次写入重新核对已完成任务` | 修复时复现 |
| [download_cancel_recovery_test.dart](../test/download_cancel_recovery_test.dart) | `听书整本删除提交后压缩失败，下次写入重新核对已完成任务` | 修复时复现 |
| [drama_inline_playback_test.dart](../test/drama_inline_playback_test.dart) | `切回推荐流按新默认清晰度续播，保留当前集和进度` | 修复时复现 |
| [drama_inline_playback_test.dart](../test/drama_inline_playback_test.dart) | `点横屏钮进播放页且一进去就是全屏（官方独立横屏页）` | 既有用例，日志 |
| [home_block_cache_ownership_test.dart](../test/home_block_cache_ownership_test.dart) | `听书不再捡回推荐那套区块` | #679 |
| [imported_book_store_test.dart](../test/imported_book_store_test.dart) | `parseImportedBookBytes 拒绝不支持的格式与空正文` | #696 |
| [legado_reader_and_switcher_test.dart](../test/legado_reader_and_switcher_test.dart) | `BookSourceSwitcherChip switches between default, Legado, and WASM sources side-by-side` | 既有用例 |
| [library_backup_page_groups_test.dart](../test/library_backup_page_groups_test.dart) | `preview counts only new reading marks without writing them` | #700 |
| [library_shelf_test.dart](../test/library_shelf_test.dart) | `离线缓存扫描状态 扫描失败时显示「离线缓存暂不可用」` | #766 |
| [native_player_test.dart](../test/native_player_test.dart) | `Android drops late transport commands from a previous session` | 修复时复现 |
| [reader_auto_scroll_smoothness_test.dart](../test/reader_auto_scroll_smoothness_test.dart) | `非整数倍率下慢速滚动保留余量，拖动换向不漂移并能抵达小数边界` | 修复时复现 |
| [reader_bottom_justify_test.dart](../test/reader_bottom_justify_test.dart) | `多段正文优先用段距填满，保留原文字行和分页断点` | 修复时复现 |
| [reader_classic_chrome_test.dart](../test/reader_classic_chrome_test.dart) | `经典全文搜索选择结果才跨章并高亮精确原文位置` | 既有用例，日志 |
| [reader_classic_panels_test.dart](../test/reader_classic_panels_test.dart) | `章内查找 classic find lands on the exact hit inside replaced text` | #609 |
| [reader_find_replacement_test.dart](../test/reader_find_replacement_test.dart) | `find retains exact display coordinates inside a single expanded paragraph` | #609 |
| [reader_follow_state_test.dart](../test/reader_follow_state_test.dart) | `跟随滚动模式定期落盘进度` | #865 |
| [reader_page_test.dart](../test/reader_page_test.dart) | `chapter-turn transition keeps the outgoing page dimmed` | #808 |
| [reader_pagination_test.dart](../test/reader_pagination_test.dart) | `ink: rapid taps survive a chapter rebuild` | 既有用例，日志 |
| [reader_progress_chapter_nav_test.dart](../test/reader_progress_chapter_nav_test.dart) | `进度条拖动正文同步跳转 拖动页码进度条中途切章：松手不把上一章页码写回新章` | 修复时复现 |
| [reader_search_busy_navigation_test.dart](../test/reader_search_busy_navigation_test.dart) | `search reports a target chapter reload failure after eviction` | #609 |
| [reader_settings_sheet_test.dart](../test/reader_settings_sheet_test.dart) | `layout option chips share one line on a normal phone` | 修复时复现 |
| [reader_wenku_port_test.dart](../test/reader_wenku_port_test.dart) | `IME and viewport relayout do not invalidate a chapter search` | #609 |
| [reader_wenku_port_test.dart](../test/reader_wenku_port_test.dart) | `scroll typography preview retains one source anchor and avoids intermediate saves` | #865 |
| [reader_wenku_port_test.dart](../test/reader_wenku_port_test.dart) | `search result lands on the matching page and local bookmark returns there` | #609 |
| [settings_player_layout_test.dart](../test/settings_player_layout_test.dart) | `unread count toggle writes the shelf preference` | #1039 |
| [settings_theme_value_test.dart](../test/settings_theme_value_test.dart) | `档案外观设置把当前主题放在右侧值` | #1039 |
| [settings_theme_value_test.dart](../test/settings_theme_value_test.dart) | `经典外观设置用同样的右侧值并移除重复概述` | #1039 |
| [settings_visual_alignment_test.dart](../test/settings_visual_alignment_test.dart) | `墨水屏下设置首页与分类页保持纯黑白可读` | #1039 |
| [settings_visual_alignment_test.dart](../test/settings_visual_alignment_test.dart) | `设置首页使用平铺八分类与搜索框` | #1039 |
| [settings_visual_alignment_test.dart](../test/settings_visual_alignment_test.dart) | `设置首页搜索关键词可跨收敛分类直达子设置并高亮` | #1039 |
| [startup_prefs_failure_test.dart](../test/startup_prefs_failure_test.dart) | `a prefs read failure reaches the retryable gate and the retry reopens local data` | #707、#826 |
| [system_tts_settings_visual_test.dart](../test/system_tts_settings_visual_test.dart) | `AppThemeStyle.archive TargetPlatform.android 语音设置动作符合平台能力 (variant: TargetPlatform.android)` | #702 |
| [system_tts_settings_visual_test.dart](../test/system_tts_settings_visual_test.dart) | `AppThemeStyle.archive TargetPlatform.linux 语音设置动作符合平台能力 (variant: TargetPlatform.linux)` | #702 |
| [system_tts_settings_visual_test.dart](../test/system_tts_settings_visual_test.dart) | `AppThemeStyle.classic TargetPlatform.android 语音设置动作符合平台能力 (variant: TargetPlatform.android)` | #702 |
| [system_tts_settings_visual_test.dart](../test/system_tts_settings_visual_test.dart) | `AppThemeStyle.classic TargetPlatform.linux 语音设置动作符合平台能力 (variant: TargetPlatform.linux)` | #702 |
| [system_tts_settings_visual_test.dart](../test/system_tts_settings_visual_test.dart) | `AppThemeStyle.minimal TargetPlatform.android 语音设置动作符合平台能力 (variant: TargetPlatform.android)` | #702 |
| [system_tts_settings_visual_test.dart](../test/system_tts_settings_visual_test.dart) | `AppThemeStyle.minimal TargetPlatform.linux 语音设置动作符合平台能力 (variant: TargetPlatform.linux)` | #702 |
| [system_tts_settings_visual_test.dart](../test/system_tts_settings_visual_test.dart) | `AppThemeStyle.study TargetPlatform.android 语音设置动作符合平台能力 (variant: TargetPlatform.android)` | #702 |
| [system_tts_settings_visual_test.dart](../test/system_tts_settings_visual_test.dart) | `AppThemeStyle.study TargetPlatform.linux 语音设置动作符合平台能力 (variant: TargetPlatform.linux)` | #702 |
| [traditional_chinese_conversion_test.dart](../test/traditional_chinese_conversion_test.dart) | `SettingsPage renders Traditional Chinese language summary` | #1039 |
| [webdav_sync_test.dart](../test/webdav_sync_test.dart) | `unified WebDAV exchange compatible sync keeps peer edits when a shelf refresh races apply` | 修复时复现 |
| [webdav_sync_test.dart](../test/webdav_sync_test.dart) | `unified WebDAV exchange legacy WebDAV prefill is review-only until the real service saves` | 既有用例 |
