// #318：冷启动的两层全屏等待提示被弱化。
//
// 成功路径上，AppBootstrap（本地数据）与 RootShell（本地服务）都不再整屏
// 遮罩：界面先出来，初始化在后台静默完成，等待反馈交给页面内的骨架。
// 后端失败仅影响依赖它的短剧页；ZIP 首页仍可用，错误页保留原因与恢复入口。

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/main.dart';
import 'package:fqapp/pages/api_service_page.dart';
import 'package:fqapp/pages/cached_books_page.dart';
import 'package:fqapp/pages/drama_page.dart';
import 'package:fqapp/pages/plugin_home_page.dart';
import 'package:fqapp/widgets/shell_dock.dart';
import 'package:fqapp/widgets/home/home_skeleton.dart';

import 'support/pump_until.dart';

Future<void> openBackendFailure(WidgetTester tester) async {
  expect(find.byType(PluginHomePage), findsOneWidget);
  expect(find.text('启动失败'), findsNothing);
  await tester.tap(
    find.descendant(of: find.byType(ShellDock), matching: find.text('短剧')),
  );
  await tester.pump();
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  // 启动态骨架是无限脉动，等闸门放行只能有界推进，不能 pumpAndSettle；
  // 共享助手在 test/support/pump_until.dart，骨架相关用例沿用同一写法。

  testWidgets('本地数据就绪前只有骨架，没有整屏等待提示', (tester) async {
    final pending = Completer<void>();
    await tester.pumpWidget(
      MaterialApp(
        home: AppBootstrap(
          initializer: () => pending.future,
          child: const Text('ready'),
        ),
      ),
    );
    await tester.pump();

    // 等待文案与转圈都消失了，只剩骨架占住版式。
    expect(find.text('正在读取本地数据…'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.byType(HomeSkeleton), findsOneWidget);
    expect(find.text('ready'), findsNothing);

    pending.complete();
    await pumpUntilFound(tester, find.text('ready'));
    expect(find.text('ready'), findsOneWidget);
    expect(find.byType(HomeSkeleton), findsNothing);
  });

  testWidgets('本地服务还没起来时界面先出来，不再整屏遮罩', (tester) async {
    final pending = Completer<void>();
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: RootShell(backendStarter: () => pending.future),
        ),
      ),
    );
    await tester.pump();

    // 首页已经挂上来，等待反馈由页面内的骨架承担。
    expect(find.byType(PluginHomePage), findsOneWidget);
    expect(find.text('正在启动本地服务...'), findsNothing);
    expect(find.text('启动失败'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('本地服务失败不阻塞 ZIP 首页，短剧仍有错误页与恢复入口', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: RootShell(
            backendStarter: () async {
              throw StateError('核心起不来');
            },
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await openBackendFailure(tester);

    expect(find.text('启动失败'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(find.text('服务面板'), findsOneWidget);
    expect(find.text('离线阅读'), findsOneWidget);
    expect(find.byType(PluginHomePage), findsNothing);
    expect(find.byType(PluginHomePage, skipOffstage: false), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('启动骨架带无障碍标签：读屏用户仍知道在读本地数据', (tester) async {
    final handle = tester.ensureSemantics();
    final pending = Completer<void>();
    await tester.pumpWidget(
      MaterialApp(
        home: AppBootstrap(
          initializer: () => pending.future,
          child: const Text('ready'),
        ),
      ),
    );
    await tester.pump();

    expect(find.bySemanticsLabel('正在读取本地数据…'), findsOneWidget);

    pending.complete();
    await pumpUntilFound(tester, find.text('ready'));
    handle.dispose();
  });

  testWidgets('失败页把后端错误原因写出来', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: RootShell(
            backendStarter: () async {
              throw StateError('核心起不来：端口被占');
            },
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await openBackendFailure(tester);

    expect(find.textContaining('端口被占'), findsOneWidget);
  });

  testWidgets('失败页的「服务面板」入口能打开服务面板', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: RootShell(
            backendStarter: () async {
              throw StateError('核心起不来');
            },
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await openBackendFailure(tester);

    await tester.tap(find.text('服务面板'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byType(ApiServicePage), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('失败页的「离线阅读」入口能打开离线书库', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: RootShell(
            backendStarter: () async {
              throw StateError('核心起不来');
            },
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await openBackendFailure(tester);

    await tester.tap(find.text('离线阅读'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byType(CachedBooksPage), findsOneWidget);
    // 离线书库页会去开加密 Hive 箱，密钥读取在测试环境里没有平台实现，
    // SecureKeyProvider 的 10s 超时定时器会一直挂着（flutter_test 会因此报
    // 「还有定时器没收」）。把假时钟推过这个超时，失败照常被页面兜住。
    await tester.pump(const Duration(seconds: 11));
    expect(tester.takeException(), isNull);
  });

  testWidgets('重试成功后短剧恢复，返回 ZIP 首页保留原有状态', (tester) async {
    var attempts = 0;
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: RootShell(
            backendStarter: () async {
              attempts++;
              if (attempts == 1) throw StateError('核心起不来');
            },
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    final homeState = tester.state(find.byType(PluginHomePage));
    await openBackendFailure(tester);
    expect(find.text('启动失败'), findsOneWidget);

    await tester.tap(find.text('重试'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('启动失败'), findsNothing);
    expect(find.byType(DramaPage), findsOneWidget);
    await tester.tap(
      find.descendant(of: find.byType(ShellDock), matching: find.text('首页')),
    );
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(PluginHomePage), findsOneWidget);
    expect(tester.state(find.byType(PluginHomePage)), same(homeState));
    expect(attempts, 2);
    expect(tester.takeException(), isNull);
  });
}
