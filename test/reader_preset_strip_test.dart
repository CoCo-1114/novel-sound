import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fqapp/services/app_theme.dart';
import "package:flutter_test/flutter_test.dart";
import "package:shared_preferences/shared_preferences.dart";
import "package:fqapp/services/app_theme_style.dart";
import "package:fqapp/services/reader_preferences.dart";
import "package:fqapp/services/reader_style_store.dart";
import "package:fqapp/widgets/reader/reader_appearance_sheet.dart";
import "package:fqapp/widgets/reader/reader_theme.dart";

import 'support/fakes.dart' show completeReaderIo;

const _captureDirectory = String.fromEnvironment('READER_CAPTURE_DIR');
const _previewFont = String.fromEnvironment('READER_PREVIEW_FONT');
const _boundary = Key('reader-preset-preview');

Future<void> _fonts(WidgetTester tester) async {
  if (_captureDirectory.isEmpty) return;
  final previous = debugDisableShadows;
  addTearDown(() => debugDisableShadows = previous);
  debugDisableShadows = false;
  await tester.runAsync(() async {
    final font = _previewFont.isNotEmpty
        ? ByteData.sublistView(await File(_previewFont).readAsBytes())
        : await rootBundle.load('assets/fonts/NotoSerifSC-Regular.otf');
    await (FontLoader('Roboto')..addFont(Future.value(font))).load();
    for (final (family, asset) in [
      ('Home Serif', 'assets/fonts/NotoSerifSC-Regular.otf'),
      ('Home Mono', 'assets/fonts/RobotoMono-Medium.ttf'),
      ('monospace', 'assets/fonts/RobotoMono-Medium.ttf'),
      ('MaterialIcons', 'fonts/MaterialIcons-Regular.otf'),
      (
        'packages/flutter_lucide/lucide',
        'packages/flutter_lucide/lib/fonts/lucide.ttf',
      ),
      (
        'packages/cupertino_icons/CupertinoIcons',
        'packages/cupertino_icons/assets/CupertinoIcons.ttf',
      ),
    ]) {
      await (FontLoader(family)..addFont(rootBundle.load(asset))).load();
    }
  });
}

ThemeData _theme(
  Brightness brightness, [
  AppThemeStyle style = AppThemeStyle.classic,
]) {
  final theme = AppTheme.createTheme(brightness, style: style);
  if (_captureDirectory.isEmpty) return theme;
  // Classic leaves these families to the OS, which resolves to Ahem in tests.
  TextStyle? withFont(TextStyle? style) =>
      style?.copyWith(fontFamily: 'Roboto');
  return theme.copyWith(
    appBarTheme: theme.appBarTheme.copyWith(
      titleTextStyle: withFont(theme.appBarTheme.titleTextStyle),
    ),
    listTileTheme: theme.listTileTheme.copyWith(
      titleTextStyle: withFont(theme.listTileTheme.titleTextStyle),
      subtitleTextStyle: withFont(theme.listTileTheme.subtitleTextStyle),
    ),
  );
}

Future<void> _capture(WidgetTester tester, String name) async {
  await tester.pumpAndSettle();
  expect(tester.takeException(), isNull, reason: name);
  if (_captureDirectory.isEmpty) return;
  final surface = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_boundary),
  );
  await tester.runAsync(() async {
    final image = await surface.toImage(pixelRatio: 2);
    try {
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      final destination = File('$_captureDirectory/$name.png');
      await destination.parent.create(recursive: true);
      await destination.writeAsBytes(png!.buffer.asUint8List());
    } finally {
      image.dispose();
    }
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final style in [AppThemeStyle.archive, AppThemeStyle.classic]) {
    testWidgets('预设快捷切换、管理与本书独立排版 ${style.name}', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);
      await _fonts(tester);
      SharedPreferences.setMockInitialValues({});
      final store = ReaderStyleStore.instance;
      const initial = ReaderPreferences(
        fontSize: 20,
        lineHeight: 1.65,
        builtinSerifFont: true,
      );
      final dark = initial
          .selectPaperPreset(ReaderThemePreset.dark)
          .copyWith(fontSize: 18);
      final green = initial
          .selectPaperPreset(ReaderThemePreset.eyeCare)
          .copyWith(fontSize: 21);
      final paper = initial.copyWith(
        style: initial.style.update({'bgType': 1, 'bgStr': '秋山书意-日间.webp'}),
      );
      final dir = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('readerStyles'),
      ))!;
      addTearDown(() async {
        await store.drainWritesForTesting();
        store.resetForTesting();
        await dir.delete(recursive: true);
      });
      await tester.runAsync(() async {
        store.resetForTesting(supportDirectoryProvider: () async => dir);
        await store.load();
        await store.saveForBook('book', initial);
        await store.create('松绿', green, activate: false);
        await store.create('秋山', paper, activate: false);
        await store.create('夜读', dark, activate: false);
        await store.create(
          '暖纸',
          initial.selectPaperPreset(ReaderThemePreset.parchment),
          activate: false,
        );
      });
      var current = initial;
      await tester.pumpWidget(
        RepaintBoundary(
          key: _boundary,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: _theme(Brightness.light, style),
            home: StatefulBuilder(
              builder: (context, refresh) => Scaffold(
                backgroundColor: current.effectiveBackgroundColor,
                body: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => showReaderSettingsSheet(
                    context: context,
                    initialValue: current,
                    initialSection: ReaderSettingsSection.appearance,
                    presetBookId: 'book',
                    onChanged: (v) => refresh(() => current = v),
                    onPickFont: () async => null,
                    deviceAvailable: true,
                    systemBrightness: .5,
                    onBrightness: (_) {},
                    onBrightnessEnd: () {},
                    onFollowSystem: () {},
                    autoTurnActive: false,
                    onAutoTurn: () {},
                    onAdvanced: () {},
                  ),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(24, 40, 24, 0),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          '山中手记     /     第三章',
                          style: TextStyle(
                            fontSize: 13,
                            color: current.effectiveTextColor.withValues(
                              alpha: .65,
                            ),
                          ),
                        ),
                        const SizedBox(height: 26),
                        Text(
                          '山间清风',
                          style: TextStyle(
                            fontFamily: 'Home Serif',
                            fontWeight: FontWeight.bold,
                            fontSize: 25,
                            color: current.effectiveTextColor,
                          ),
                        ),
                        const SizedBox(height: 22),
                        Expanded(
                          child: Text(
                            '　　清晨的风掠过树梢，远处的山在薄雾中渐渐露出轮廓。沿着溪边的小路往上走，石阶上还留着昨夜的雨水。\n\n　　转过一道弯，忽然听见竹林深处传来几声鸟鸣。阳光透过枝叶，在小径上洒下一片细碎的光。\n\n　　我在一块平整的石头上坐了下来，慢慢翻开随身带来的那本书。',
                            style: TextStyle(
                              fontFamily: 'Home Serif',
                              fontSize: current.fontSize,
                              height: current.lineHeight,
                              color: current.effectiveTextColor,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      Future<void> settle() async {
        await tester.pumpAndSettle();
        // The store notifies before the file rename and preference write.
        // Until they finish the strip is still busy and ignores the next tap.
        await completeReaderIo(tester, store.drainWritesForTesting);
        await tester.pumpAndSettle();
      }

      await tester.tap(find.text('山间清风'));
      await settle();
      expect(find.text('阅读预设'), findsOneWidget);
      await _capture(tester, '${style.name}-strip');
      expect(
        find.byKey(const ValueKey('reader-preset-add-false')).hitTestable(),
        findsOneWidget,
      );
      await tester.tap(find.text('管理'));
      await settle();
      await _capture(tester, '${style.name}-light-manage');
      await tester.tap(find.byTooltip('关闭').last);
      await settle();
      await tester.tap(
        find.byKey(ValueKey('reader-quick-preset-${store.presets[1].id}')),
      );
      await settle();
      expect(current.fontSize, 21);
      expect(find.text('管理'), findsOneWidget);
      await tester.drag(
        find.byKey(ValueKey('reader-quick-preset-${store.presets[1].id}')),
        const Offset(-110, 0),
      );
      await settle();
      await tester.tap(
        find.byKey(ValueKey('reader-quick-preset-${store.presets[3].id}')),
      );
      await settle();
      expect(current.themePreset, ReaderThemePreset.dark);
      await _capture(tester, '${style.name}-dark');
      await tester.tap(find.text('管理'));
      await settle();
      await _capture(tester, '${style.name}-manage');
      final active = store.readStyleSelect;
      await tester.tap(find.text('本书独立排版'));
      await settle();
      expect(store.isIndependent('book'), isTrue);
      await tester.tap(
        find.byKey(ValueKey('reader-preset-${store.presets[1].id}')),
      );
      await settle();
      expect(current.fontSize, 21);
      expect(store.readStyleSelect, active);
      await tester.tap(find.text('本书独立排版'));
      await settle();
      expect(current.themePreset, ReaderThemePreset.dark);
      await tester.tap(find.byTooltip('关闭').last);
      await settle();
      await tester.tap(find.byKey(const ValueKey('reader-preset-add-false')));
      await settle();
      await tester.enterText(find.byType(TextFormField), '我的夜读');
      await tester.tap(find.text('确定'));
      await settle();
      expect(store.presets.last.name, '我的夜读');
      expect(
        store.presets.last.preferences.themePreset,
        ReaderThemePreset.dark,
      );
      await tester.longPress(
        find.byKey(ValueKey('reader-quick-preset-${store.presets.last.id}')),
      );
      await settle();
      expect(find.text('重命名'), findsOneWidget);
      await tester.tap(find.text('重命名'));
      await settle();
      await tester.enterText(find.byType(TextFormField), '睡前');
      await tester.tap(find.text('确定'));
      await settle();
      expect(store.presets.last.name, '睡前');
      tester.view.physicalSize = const Size(320, 568);
      tester.platformDispatcher.textScaleFactorTestValue = 1.6;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await settle();
      await tester.tap(find.text('管理'));
      await settle();
      expect(find.text('本书独立排版'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }
}
