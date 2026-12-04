import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/pages/settings_page.dart';
import 'package:fqapp/services/app_theme.dart';
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/widgets/app_ui/app_ui_scope.dart';
import 'package:fqapp/widgets/settings/settings_widgets.dart';
import 'package:fqapp/widgets/theme/liquid_reveal_path.dart';
import 'package:fqapp/widgets/theme/liquid_theme_reveal.dart';
import 'package:fqapp/widgets/wenku/wenku_ui.dart';

import 'support/app_ui_host.dart';

/// #315：当前主题在三套设置首页（档案手机、经典手机、Windows 双栏）都用
/// 右侧值展示，副标题固定为说明文字，不再被当前值替换或丢失。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    einkModeNotifier.value = false;
    oledModeNotifier.value = false;
    themeModeNotifier.value = ThemeMode.light;
    AppThemeStyleStore.instance.value = AppThemeStyle.archive;
  });

  tearDown(() {
    einkModeNotifier.value = false;
    oledModeNotifier.value = false;
    themeModeNotifier.value = ThemeMode.system;
    AppThemeStyleStore.instance.value = AppThemeStyle.archive;
  });

  Future<void> pumpSettings(WidgetTester tester, AppThemeStyle style) async {
    tester.view.physicalSize = const Size(400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    // SettingsPage reads the app-wide store for the value; AppUiHost drives
    // the presentation from its own store.
    AppThemeStyleStore.instance.value = style;
    final store = AppThemeStyleStore()..value = style;
    addTearDown(store.dispose);
    await tester.pumpWidget(
      AppUiHost(store: store, home: const SettingsPage()),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('档案主题首页把当前主题放在右侧值', (tester) async {
    await pumpSettings(tester, AppThemeStyle.archive);

    final entry = tester.widget<FeatureEntry>(
      find.byWidgetPredicate((w) => w is FeatureEntry && w.title == '主题'),
    );
    expect(entry.subtitle, '经典主题、档案主题');
    expect(entry.trailingText, '档案主题');
  });

  testWidgets('经典主题首页用同样的右侧值，副标题保持说明', (tester) async {
    await pumpSettings(tester, AppThemeStyle.classic);

    final row = tester.widget<SettingsRow>(
      find.byWidgetPredicate((w) => w is SettingsRow && w.title == '主题'),
    );
    expect(row.subtitle, '经典主题、档案主题');
    expect(row.value, '经典主题');
  });

  testWidgets('外观设置已移除主题切换音效和音量', (tester) async {
    await pumpSettings(tester, AppThemeStyle.archive);
    await tester.tap(find.text('外观'));
    await tester.pumpAndSettle();
    expect(find.text('主题切换音效'), findsNothing);
    expect(find.text('音量'), findsNothing);
  });

  for (final (platform, style, size) in [
    (TargetPlatform.android, AppThemeStyle.archive, const Size(400, 900)),
    (TargetPlatform.android, AppThemeStyle.classic, const Size(400, 900)),
    (TargetPlatform.windows, AppThemeStyle.archive, const Size(1280, 800)),
  ]) {
    testWidgets('$platform $style 外观菜单退出后从主题当前值下方播放动画', (tester) async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      AppThemeStyleStore.instance.value = style;
      final store = AppThemeStyleStore()..value = style;
      addTearDown(store.dispose);
      final commits = <Brightness>[];
      await tester.pumpWidget(
        ValueListenableBuilder<ThemeMode>(
          valueListenable: themeModeNotifier,
          builder: (context, mode, _) => MaterialApp(
            theme: AppTheme.createTheme(Brightness.light, style: style),
            darkTheme: AppTheme.createTheme(Brightness.dark, style: style),
            themeMode: mode,
            themeAnimationDuration: Duration.zero,
            home: const SettingsPage(),
            builder: (context, child) => LiquidThemeReveal(
              systemOverlayStyle: mode == ThemeMode.dark
                  ? SystemUiOverlayStyle.light
                  : SystemUiOverlayStyle.dark,
              onApply: (target) =>
                  applyAppAppearance(modeForBrightness(target), eink: false),
              onCommit: commits.add,
              child: AppUiScope(store: store, child: child!),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('外观'));
      await tester.pumpAndSettle();

      final oldFrame = find.byKey(const ValueKey('old-theme-frame'));
      final liveContent = find.byKey(const ValueKey('live-theme-content'));
      final liveClip = find
          .descendant(of: liveContent, matching: find.byType(ClipPath))
          .first;
      final menuItems = style == AppThemeStyle.classic
          ? find.byType(SimpleDialog)
          : find.byType(GlassMenuItem);
      for (final (label, target) in [
        ('深色', Brightness.dark),
        ('浅色', Brightness.light),
      ]) {
        final previousMode = themeModeNotifier.value;
        final valueLabel = previousMode == ThemeMode.light ? '浅色' : '深色';
        final origin =
            tester.getRect(find.text(valueLabel)).bottomCenter -
            tester.getTopLeft(liveClip);
        await tester.tap(find.text('主题模式'));
        await tester.pumpAndSettle();
        await tester.tap(
          find.descendant(of: menuItems, matching: find.text(label)),
        );
        await tester.pump();
        expect(themeModeNotifier.value, previousMode);
        expect(oldFrame, findsNothing);

        await tester.pump(const Duration(milliseconds: 450));
        await tester.pump();
        for (
          var attempt = 0;
          attempt < 20 && oldFrame.evaluate().isEmpty;
          attempt++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)),
          );
          await tester.pump();
        }
        expect(menuItems, findsNothing);
        expect(oldFrame, findsOneWidget);
        expect(themeModeNotifier.value, modeForBrightness(target));
        expect(commits, isNot(contains(target)));
        await tester.pump();
        const elapsed = Duration(milliseconds: 45);
        await tester.pump(elapsed);
        final size = tester.getSize(liveClip);
        final duration = tester
            .widget<LiquidThemeReveal>(find.byType(LiquidThemeReveal))
            .duration;
        final path = tester.widget<ClipPath>(liveClip).clipper!.getClip(size);
        final expected = liquidRevealPath(
          size,
          origin,
          elapsed.inMicroseconds / duration.inMicroseconds,
        ).getBounds();
        expect(path.getBounds().top, closeTo(origin.dy, 0.5));
        expect(path.getBounds().center.dx, closeTo(expected.center.dx, 0.5));
        await tester.pumpAndSettle();
        expect(oldFrame, findsNothing);
        expect(commits.last, target);
      }
    });
  }

  testWidgets('Windows 双栏也在右侧显示当前主题', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      AppThemeStyleStore.instance.value = AppThemeStyle.archive;
      final store = AppThemeStyleStore()..value = AppThemeStyle.archive;
      addTearDown(store.dispose);
      await tester.pumpWidget(
        AppUiHost(store: store, home: const SettingsPage()),
      );
      await tester.pumpAndSettle();

      final rowFinder = find.byWidgetPredicate(
        (w) => w is SettingsRow && w.title == '主题',
      );
      expect(rowFinder, findsOneWidget);
      expect(tester.widget<SettingsRow>(rowFinder).subtitle, '经典主题、档案主题');
      expect(
        find.descendant(of: rowFinder, matching: find.text('档案主题')),
        findsOneWidget,
      );
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
