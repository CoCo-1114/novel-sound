import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/pages/about_page.dart';
import 'package:fqapp/services/android_apk_download.dart';
import 'package:fqapp/services/android_update_check.dart';
import 'package:fqapp/services/app_build_info.dart';
import 'package:fqapp/services/app_theme.dart';
import 'package:fqapp/services/windows_update_check.dart';
import 'package:fqapp/widgets/android_update_dialog.dart';
import 'package:fqapp/widgets/settings/settings_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 关于页改版后的结构与交互：全部信息行齐备、版本行点按复制、开源许可
/// 打开框架许可页、微信赞赏打开赞赏码弹窗。
void main() {
  Future<void> pumpAbout(
    WidgetTester tester, {
    WindowsUpdateCheck? update,
    AndroidUpdateCheck? androidUpdate,
  }) async {
    // 页面内容高于默认 800x600 视口，ListView 外的行不会被构建；
    // 拉高测试视口让整页一次排完，断言才能覆盖每一行。
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(800, 1800);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.createTheme(Brightness.light),
        home: update == null
            ? AboutPage(androidUpdate: androidUpdate)
            : AboutPage(windowsUpdate: update),
      ),
    );
    await tester.pump();
  }

  testWidgets('关于页渲染出介绍与全部信息行', (tester) async {
    await pumpAbout(tester);

    expect(find.text('什锦铺'), findsOneWidget);
    expect(find.text('小说 / 短剧 / 漫剧 / 漫画 / 听书聚合客户端'), findsNothing);
    // 介绍是一段正文，不再是「项目介绍」标题行。
    expect(find.textContaining('所有签名与解密都在你的手机本地完成'), findsOneWidget);
    expect(find.text('项目介绍'), findsNothing);

    expect(find.text('当前版本'), findsOneWidget);
    expect(find.text(AppBuildInfo.label), findsOneWidget);
    expect(find.text('检查更新'), findsOneWidget);
    expect(find.text('检查 Android 更新'), findsOneWidget);
    expect(find.text('开源许可'), findsOneWidget);
    expect(find.text('GPL-3.0 与第三方组件许可'), findsOneWidget);
    expect(find.text('Source Code'), findsNothing);
    expect(find.text('源代码'), findsOneWidget);
    expect(find.text('问题反馈'), findsOneWidget);
    // 手机关于页在两种外观下共用设置外壳，五个信息行保持独立点按。
    expect(find.byType(SettingsScaffold), findsOneWidget);
    expect(find.byType(SettingsGroupCard), findsNothing);
    final rows = find.byType(SettingsRow);
    expect(rows, findsNWidgets(5));
    expect(find.byType(ListTile), findsNothing);
    expect(
      find.descendant(of: rows, matching: find.byType(InkWell)),
      findsNWidgets(5),
    );
    const infoRows = ['当前版本', '检查更新', '开源许可', '源代码', '问题反馈'];
    var previousTop = double.negativeInfinity;
    for (final title in infoRows) {
      final row = find.widgetWithText(SettingsRow, title);
      expect(row, findsOneWidget);
      final top = tester.getTopLeft(row).dy;
      expect(top, greaterThan(previousTop), reason: '$title 的行顺序');
      previousTop = top;
    }

    expect(find.text('支持作者'), findsOneWidget);
    expect(find.text('前往爱发电'), findsOneWidget);
    expect(find.text('微信赞赏'), findsOneWidget);
    expect(find.textContaining('仅限个人学习研究使用'), findsOneWidget);
  });

  testWidgets('Android 切换渠道立即重查，记住选择，按渠道打开发布页', (tester) async {
    SharedPreferences.setMockInitialValues({});
    const launcher = MethodChannel('plugins.flutter.io/url_launcher');
    final messenger = tester.binding.defaultBinaryMessenger;
    final opened = <String>[];
    messenger.setMockMethodCallHandler(launcher, (call) async {
      if (call.method == 'launch') {
        opened.add((call.arguments as Map)['url'] as String);
      }
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(launcher, null));
    final check = _AndroidCheck();
    await pumpAbout(tester, androidUpdate: check);
    expect(check.calls, 0);
    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();
    expect(check.calls, 1);
    expect(find.textContaining('修复阅读问题'), findsOneWidget);
    expect(opened, isEmpty);
    expect(find.text('下载 APK'), findsOneWidget);
    expect(check.channels, [false]);
    await tester.tap(find.text('接收预览版'));
    await tester.pumpAndSettle();
    expect(check.channels, [false, true]);
    expect(find.text('已是最新版本'), findsOneWidget);
    expect(find.text('下载 APK'), findsNothing);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();
    expect(check.channels, [false, true, true]);
    await tester.tap(find.text('查看发布页'));
    await tester.pumpAndSettle();
    expect(opened, [AndroidUpdateCheck.releasePage(true)]);
  });

  testWidgets('没有浏览器时可以复制当前渠道的发布链接', (tester) async {
    SharedPreferences.setMockInitialValues({});
    const launcher = MethodChannel('plugins.flutter.io/url_launcher');
    final messenger = tester.binding.defaultBinaryMessenger;
    String? copied;
    messenger.setMockMethodCallHandler(launcher, (_) async => false);
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = call.arguments['text'];
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(launcher, null);
      messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    });
    await pumpAbout(tester, androidUpdate: _AndroidCheck());
    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('查看发布页'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('复制链接'));
    await tester.pumpAndSettle();
    expect(copied, AndroidUpdateCheck.releasePage(false));
  });

  testWidgets('下载失败切换直连，授权和超时保留文件，包校验失败清理缓存', (tester) async {
    SharedPreferences.setMockInitialValues({});
    const channel = MethodChannel('fqapp/android_update');
    final messenger = tester.binding.defaultBinaryMessenger;
    var installs = 0;
    final ids = <int>[];
    var cancelled = false;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'cancelInstall') {
        expect(call.arguments['operationId'], ids.last);
        cancelled = true;
        return null;
      }
      expect(call.method, 'install');
      final id = call.arguments['operationId'] as int;
      expect(ids, isNot(contains(id)));
      ids.add(id);
      expect(call.arguments['abi'], 'arm64-v8a');
      installs++;
      if (installs == 1) return false;
      if (installs == 2) return Completer<bool>().future;
      if (installs == 3) {
        throw PlatformException(code: 'PARSE', message: '暂时无法读取');
      }
      throw PlatformException(code: 'SIGNATURE', message: '签名不匹配');
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final file = _TestApk();
    final downloads = <bool>[];
    final pending = Completer<File>();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AndroidUpdateDialog(
            check: _AndroidCheck(),
            createDownload: () => _Download(downloads, pending),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(downloads, isEmpty);
    await tester.tap(find.text('下载 APK'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('官方直连下载'));
    await tester.pump();
    expect(find.text('下载中 50%'), findsOneWidget);
    pending.complete(file);
    await tester.pumpAndSettle();
    expect(downloads, [false, true]);
    await tester.tap(find.text('安装更新'));
    await tester.pumpAndSettle();
    expect(find.textContaining('请允许安装'), findsOneWidget);
    await tester.tap(find.text('安装更新'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 17));
    await tester.pumpAndSettle();
    expect(cancelled, isTrue);
    expect(file.deleted, isFalse);
    await tester.tap(find.text('安装更新'));
    await tester.pumpAndSettle();
    expect(file.deleted, isTrue);
    expect(find.text('官方直连下载'), findsOneWidget);
    await tester.tap(find.text('官方直连下载'));
    await tester.pumpAndSettle();
    expect(downloads, [false, true, true]);
    await tester.tap(find.text('安装更新'));
    await tester.pumpAndSettle();
    expect(find.text('安装更新'), findsNothing);
    expect(find.text('下载 APK'), findsNothing);
  });

  testWidgets('安装包已更换时仅允许重新检查，直连检查后使用直连下载', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final attempts = <bool>[];
    final check = _AndroidCheck();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AndroidUpdateDialog(
            check: check,
            createDownload: () => _ChangedDownload(attempts),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('下载 APK'));
    await tester.pumpAndSettle();
    expect(find.text('下载 APK'), findsNothing);
    expect(find.text('官方直连下载'), findsNothing);
    expect(find.text('更新包已变化'), findsOneWidget);
    expect(find.textContaining('默认通过 v6.gh-proxy.org'), findsNothing);
    await tester.tap(find.text('直连重新检查'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('官方直连下载'));
    await tester.pumpAndSettle();
    expect(attempts, [false, true]);
    expect(find.text('官方直连下载'), findsNothing);
  });

  testWidgets('Android 小屏和大字体可以查看更新并关闭弹窗', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await pumpAbout(tester, androidUpdate: _AndroidCheck());
    tester.view.physicalSize = const Size(320, 560);
    tester.platformDispatcher.textScaleFactorTestValue = 1.6;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('检查更新'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();
    expect(find.text('下载 APK'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('预览包默认开启，关闭后只查询正式版', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final check = _AndroidCheck(channel: 'preview');
    await pumpAbout(tester, androidUpdate: check);
    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();
    expect(check.channels, [true]);
    await tester.tap(find.text('接收预览版'));
    await tester.pumpAndSettle();
    expect(check.channels, [true, false]);
    expect(find.textContaining('不会自动切换或降级'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(check.cancelled, isTrue);
  });

  testWidgets('iOS 仍然只显示发布页入口', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await pumpAbout(tester);
    expect(find.text('前往 GitHub 发布页查看新版本'), findsOneWidget);
  });

  testWidgets('Windows 只在点击时查询一次，回退时显示两个提交并且不提示升级', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final check = _PreviewCheck();
    await pumpAbout(tester, update: check);
    expect(check.calls, 0);
    expect(find.text('检查 Windows 预览版更新'), findsOneWidget);
    await tester.tap(find.text('检查更新'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    check.result.complete((
      status: UpdateStatus.behind,
      target: '1.0.207 · 811a1be',
    ));
    await tester.pumpAndSettle();
    expect(check.calls, 1);
    expect(find.textContaining('建议保留当前版本'), findsOneWidget);
    expect(find.textContaining('f209901'), findsOneWidget);
    expect(find.textContaining('811a1be'), findsOneWidget);
    expect(find.text('查看发布页'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('Windows 关闭检查后不再弹出结果', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final check = _PreviewCheck();
    await pumpAbout(tester, update: check);
    await tester.tap(find.text('检查更新'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    check.result.complete((
      status: UpdateStatus.available,
      target: '1.0.207 · 811a1be',
    ));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Windows 发现预览版更新后，确认才打开对应发布页', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    const launcher = MethodChannel('plugins.flutter.io/url_launcher');
    final messenger = tester.binding.defaultBinaryMessenger;
    final opened = <String>[];
    messenger.setMockMethodCallHandler(launcher, (call) async {
      if (call.method == 'launch') {
        opened.add((call.arguments as Map)['url'] as String);
      }
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(launcher, null));
    final check = _PreviewCheck();
    check.result.complete((
      status: UpdateStatus.available,
      target: '1.0.208 · abcdef0',
    ));
    await pumpAbout(tester, update: check);
    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();
    expect(find.text('发现新的 Windows 预览版'), findsOneWidget);
    expect(opened, isEmpty);
    await tester.tap(find.text('查看发布页'));
    await tester.pumpAndSettle();
    expect(opened, [
      'https://github.com/ch6vip/novel-sound/releases/tag/preview',
    ]);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('点当前版本行复制版本号并提示', (tester) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );

    await pumpAbout(tester);
    await tester.tap(find.text('当前版本'));
    await tester.pump();

    expect(copied, AppBuildInfo.label);
    expect(find.text('已复制版本号'), findsOneWidget);
  });

  testWidgets('点开源许可打开许可页', (tester) async {
    await pumpAbout(tester);
    await tester.tap(find.text('开源许可'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byType(LicensePage), findsOneWidget);
    // 许可页要等 LicenseRegistry 的真实异步结果，FakeAsync 推不动，
    // 用 runAsync 给它真实时间，页眉的应用名随后出现。
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 600)),
    );
    await tester.pump();
    expect(find.text('什锦铺'), findsWidgets);
  });

  testWidgets('点微信赞赏打开赞赏码弹窗', (tester) async {
    await pumpAbout(tester);
    await tester.tap(find.text('微信赞赏'));
    await tester.pumpAndSettle();

    expect(find.byType(Dialog), findsOneWidget);
    expect(find.text('微信扫一扫，赞赏作者'), findsOneWidget);
    final image = tester.widget<Image>(find.byType(Image).last);
    expect(
      (image.image as AssetImage).assetName,
      'assets/images/wechat_reward.png',
    );
  });

  testWidgets('手机浅色与墨水屏下 logo 均不投彩色阴影', (tester) async {
    final original = einkModeNotifier.value;
    addTearDown(() => einkModeNotifier.value = original);
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(800, 1800);
    addTearDown(tester.view.reset);

    Future<BoxDecoration> logoDecoration() async {
      final eink = einkModeNotifier.value;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.createTheme(Brightness.light, einkMode: eink),
          // 用 key 强制换一棵新树：同一页面在两种主题间切换时，const 子树
          // 可能复用旧 element，测不到重建后的配色。
          home: AboutPage(key: ValueKey('about-$eink')),
        ),
      );
      await tester.pump();
      final plate = tester.widget<Container>(
        find.byKey(const ValueKey('about-logo-plate')),
      );
      return plate.decoration! as BoxDecoration;
    }

    einkModeNotifier.value = true;
    expect((await logoDecoration()).boxShadow, isNull);

    einkModeNotifier.value = false;
    expect((await logoDecoration()).boxShadow, isNull);
  });
}

class _EmptyCache extends Fake implements Directory {
  @override
  Future<bool> exists() async => false;
}

class _TestApk extends Fake implements File {
  @override
  Directory get parent => _EmptyCache();
  bool deleted = false;
  @override
  String get path => '/cache/test.apk';
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    deleted = true;
    return this;
  }
}

class _ChangedDownload extends AndroidApkDownload {
  _ChangedDownload(this.attempts);
  final List<bool> attempts;
  @override
  Future<File> download(
    AndroidApk apk, {
    required void Function(double) progress,
    bool direct = false,
  }) async {
    attempts.add(direct);
    throw direct
        ? AndroidDownloadFailure.integrity
        : AndroidDownloadFailure.assetChanged;
  }
}

class _Download extends Fake implements AndroidApkDownload {
  _Download(this.attempts, this.pending);
  final List<bool> attempts;
  final Completer<File> pending;
  @override
  Future<File> download(
    AndroidApk apk, {
    required void Function(double) progress,
    bool direct = false,
  }) async {
    attempts.add(direct);
    if (!direct) throw const HttpException('offline');
    progress(0.5);
    return pending.future;
  }

  @override
  void cancel() {}
}

class _AndroidCheck extends AndroidUpdateCheck {
  _AndroidCheck({super.channel = 'release'});
  final channels = <bool>[];
  int get calls => channels.length;
  bool cancelled = false;
  @override
  void cancel() {
    cancelled = true;
  }

  @override
  Future<AndroidUpdateResult> check(bool preview, {bool direct = false}) async {
    channels.add(preview);
    if (preview) return const AndroidUpdateResult(UpdateStatus.current);
    return AndroidUpdateResult(
      UpdateStatus.available,
      target: 'v1.0.209',
      notes: '修复阅读问题',
      apk: AndroidApk(
        direct:
            'https://github.com/ch6vip/novel-sound/releases/download/v1.0.209/app-arm64-v8a-release.apk',
        digest: 'a' * 64,
        bytes: 1048576,
        version: '1.0.209',
        code: 224,
        abi: 'arm64-v8a',
      ),
    );
  }
}

class _PreviewCheck extends WindowsUpdateCheck {
  _PreviewCheck()
    : super(
        repository: 'ch6vip/novel-sound',
        channel: 'preview',
        version: '1.0.207 (213)',
        revision: 'f209901e7b4c7c42e7bc1bc4750dfd5659a9876d',
      );
  final result = Completer<WindowsUpdateResult>();
  int calls = 0;

  @override
  Future<WindowsUpdateResult> check() {
    calls++;
    return result.future;
  }
}
