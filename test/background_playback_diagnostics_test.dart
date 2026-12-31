import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:fqapp/pages/background_playback_diagnostics_page.dart';
import 'package:fqapp/services/background_playback_diagnostics.dart';
import 'package:fqapp/services/audio_preferences.dart';
import 'package:fqapp/services/app_theme.dart';
import 'package:fqapp/widgets/settings/settings_archive_rows.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('fqapp/native_player');
  final calls = <MethodCall>[];
  Map<String, Object?> status = {};
  Future<Object?> Function(MethodCall)? handler;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    AudioPreferences.instance.resetForTest();
    status = {
      'notificationsEnabled': true,
      'channelEnabled': null,
      'batteryExempt': false,
    };
    calls.clear();
    handler = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          if (handler != null) return handler!(call);
          return call.method == 'backgroundPlaybackStatus' ? status : true;
        });
  });
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  Future<void> show(WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: BackgroundPlaybackDiagnosticsPage()),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'opening is read only; absent channel is not a denied permission',
    (tester) async {
      await show(tester);
      expect(calls.map((c) => c.method), ['backgroundPlaybackStatus']);
      expect(find.text('应用通知已开启；听书渠道将在首次播放时创建'), findsOneWidget);
      expect(find.text('仍受系统电池优化管理'), findsOneWidget);
      await tester.tap(find.byType(SettingsToggleRow));
      await tester.pumpAndSettle();
      expect(AudioPreferences.instance.backgroundPlayback.value, false);
      expect(find.text('已关闭：切到后台或锁屏时自动暂停'), findsOneWidget);
    },
  );

  testWidgets(
    'explicit settings action and resume refresh reflect actual state',
    (tester) async {
      await show(tester);
      await tester.ensureVisible(find.text('打开电池优化设置'));
      await tester.tap(find.text('打开电池优化设置'));
      await tester.pumpAndSettle();
      expect(calls.last.arguments, {'target': 'battery'});
      expect(find.text('仍受系统电池优化管理'), findsOneWidget);
      status['batteryExempt'] = true;
      status['channelEnabled'] = false;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(find.text('已不受系统电池优化限制'), findsOneWidget);
      expect(find.text('听书通知渠道已关闭'), findsOneWidget);
      await tester.ensureVisible(find.text('打开通知设置'));
      await tester.tap(find.text('打开通知设置'));
      await tester.pumpAndSettle();
      expect(calls.last.arguments, {'target': 'notifications'});
    },
  );

  testWidgets('unavailable settings display a manual fallback', (tester) async {
    await show(tester);
    handler = (_) async => false;
    await tester.tap(find.text('打开通知设置'));
    await tester.pumpAndSettle();
    expect(find.text('无法打开系统设置，请在系统设置中找到本应用并手动调整'), findsOneWidget);
  });

  testWidgets('malformed status shows retry rather than a healthy result', (
    tester,
  ) async {
    status = {};
    await show(tester);
    expect(find.text('无法读取系统设置，请重试'), findsOneWidget);
    status = {'notificationsEnabled': false, 'batteryExempt': true};
    await tester.tap(find.text('刷新状态'));
    await tester.pumpAndSettle();
    expect(find.text('应用通知已关闭'), findsOneWidget);
  });

  testWidgets(
    'late responses cannot replace newer status or update disposed page',
    (tester) async {
      final old = Completer<Object?>();
      handler = (_) => old.future;
      await tester.pumpWidget(
        const MaterialApp(home: BackgroundPlaybackDiagnosticsPage()),
      );
      await tester.pump();
      handler = (_) async => status;
      await tester.tap(find.text('刷新状态'));
      await tester.pumpAndSettle();
      old.complete({'notificationsEnabled': false, 'batteryExempt': true});
      await tester.pumpAndSettle();
      expect(find.text('应用通知已关闭'), findsNothing);
      final late = Completer<Object?>();
      handler = (_) => late.future;
      await tester.tap(find.text('刷新状态'));
      await tester.pump();
      await tester.pumpWidget(const MaterialApp(home: SizedBox()));
      late.complete(status);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('small screens and large text remain scrollable', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 568));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await show(tester);
    await tester.scrollUntilVisible(find.text('打开电池优化设置'), 200);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('Android before notification channels shows app status only', (
    tester,
  ) async {
    status['channelSupported'] = false;
    await show(tester);
    expect(find.text('应用通知已开启；当前系统不区分通知渠道'), findsOneWidget);
  });

  testWidgets('diagnostics survives ink theme changes in both directions', (
    tester,
  ) async {
    addTearDown(() => einkModeNotifier.value = false);
    await tester.pumpWidget(
      ValueListenableBuilder<bool>(
        valueListenable: einkModeNotifier,
        builder: (context, _, _) => MaterialApp(
          theme: AppTheme.createTheme(Brightness.light),
          home: const BackgroundPlaybackDiagnosticsPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    for (final enabled in [true, false]) {
      einkModeNotifier.value = enabled;
      await tester.pumpAndSettle();
      expect(find.text('后台听书与保活'), findsOneWidget);
      expect(find.text('应用通知已开启；听书渠道将在首次播放时创建'), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
  });

  test('unsupported platforms never call native methods', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    expect(
      await BackgroundPlaybackDiagnostics.openSettings(battery: true),
      false,
    );
    await expectLater(
      BackgroundPlaybackDiagnostics.read(),
      throwsUnsupportedError,
    );
    expect(calls, isEmpty);
  });
}
