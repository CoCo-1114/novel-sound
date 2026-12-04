import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/app_theme.dart';
import 'package:fqapp/services/appearance_prewarm.dart';
import 'package:fqapp/widgets/home/home_theme_toggle.dart';
import 'package:fqapp/widgets/theme/liquid_reveal_path.dart';
import 'package:fqapp/widgets/theme/liquid_theme_reveal.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _oldFrame = ValueKey('old-theme-frame');
const _toggle = Key('home_theme_button');
const _field = Key('preview-input');
const _fixed = Key('preview-fixed-header');
const _activePalette = Key('preview-palette');
const _viewport = Key('preview-viewport');

class _Fixture {
  final mode = ValueNotifier(ThemeMode.light);
  final position = ScrollController(initialScrollOffset: 174);
  final text = TextEditingController();
  final focus = FocusNode();
  final commits = <Brightness>[];

  Widget app({bool reduceMotion = false}) => ValueListenableBuilder<ThemeMode>(
    valueListenable: mode,
    builder: (context, value, _) => MaterialApp(
      theme: ThemeData.light(),
      darkTheme: ThemeData.dark(),
      themeMode: value,
      themeAnimationDuration: Duration.zero,
      builder: (context, child) => RepaintBoundary(
        key: _viewport,
        child: LiquidThemeReveal(
          systemOverlayStyle: SystemUiOverlayStyle(
            statusBarIconBrightness: value == ThemeMode.dark
                ? Brightness.light
                : Brightness.dark,
            systemNavigationBarIconBrightness: value == ThemeMode.dark
                ? Brightness.light
                : Brightness.dark,
          ),
          duration: const Duration(seconds: 1),
          onApply: (brightness) => mode.value = modeForBrightness(brightness),
          onCommit: commits.add,
          reduceMotion: reduceMotion,
          child: child!,
        ),
      ),
      home: Scaffold(
        resizeToAvoidBottomInset: false,
        body: Stack(
          children: [
            Positioned.fill(
              top: 100,
              child: ListView.builder(
                controller: position,
                itemExtent: 80,
                itemCount: 32,
                itemBuilder: (_, i) => ListTile(title: Text('Row $i')),
              ),
            ),
            Positioned(
              left: 16,
              right: 16,
              top: 12,
              child: Row(
                key: _fixed,
                children: [
                  Expanded(
                    child: TextField(
                      key: _field,
                      controller: text,
                      focusNode: focus,
                    ),
                  ),
                  const HomeThemeToggle(),
                ],
              ),
            ),
            Positioned(
              top: 70,
              left: 16,
              child: Builder(
                builder: (context) => Text(
                  Theme.of(context).brightness.name,
                  key: _activePalette,
                ),
              ),
            ),
          ],
        ),
      ),
    ),
  );

  Future<void> mount(
    WidgetTester tester,
    Size size, {
    bool reduce = false,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      mode.dispose();
      position.dispose();
      text.dispose();
      focus.dispose();
    });
    await tester.pumpWidget(app(reduceMotion: reduce));
    await tester.pump();
  }
}

Future<void> _waitForOldFrame(WidgetTester tester) async {
  for (var attempt = 0; attempt < 20; attempt++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
    await tester.pump();
    if (find.byKey(_oldFrame).evaluate().isNotEmpty) return;
  }
  fail('The old appearance was not composited.');
}

Future<({int top, int bottom})> _viewportPixels(WidgetTester tester) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_viewport),
  );
  final result = await tester.runAsync(() async {
    final image = await boundary.toImage();
    try {
      final raw = (await image.toByteData())!;
      final x = image.width ~/ 2;
      int pixel(int y) => raw.getUint32((y * image.width + x) * 4);
      return (top: pixel(3), bottom: pixel(image.height - 4));
    } finally {
      image.dispose();
    }
  });
  return result!;
}

void main() {
  test(
    'the stream falls, gathers at the bottom and fills both viewport shapes',
    () {
      for (final size in [const Size(390, 844), const Size(1366, 768)]) {
        final x = size.width - 30;
        final origin = Offset(x, 38);
        final early = liquidRevealPath(size, origin, .24);
        expect(early.contains(Offset(x, 70)), true);
        expect(early.contains(Offset(x - 6, 145)), true);
        expect(early.contains(Offset(x + 6, 145)), true);
        expect(early.contains(Offset(0, size.height - 10)), false);
        final splash = liquidRevealPath(size, origin, .43);
        expect(splash.contains(Offset(x - 22, size.height - 20)), true);
        expect(
          splash.contains(Offset(size.width / 2, size.height - 50)),
          false,
        );
        final pool = liquidRevealPath(size, origin, .65);
        expect(pool.contains(Offset(size.width / 2, size.height - 20)), true);
        expect(pool.contains(Offset(size.width / 2, 20)), false);
        final rising = liquidRevealPath(size, origin, .8);
        expect(rising.contains(Offset(size.width / 2, size.height / 2)), true);
        final complete = liquidRevealPath(size, origin, 1);
        expect(complete.contains(const Offset(1, 1)), true);
        expect(
          complete.contains(Offset(size.width - 1, size.height - 1)),
          true,
        );
      }
    },
  );

  test('the stream stays attached until the pool rises back to its source', () {
    for (final (size, origin) in [
      (const Size(390, 844), const Offset(360, 72)),
      (const Size(1280, 800), const Offset(1220, 54)),
      (const Size(390, 844), const Offset(195, 160)),
    ]) {
      for (final progress in [.68, .75, .8, .85, .9, .94]) {
        final path = liquidRevealPath(size, origin, progress);
        expect(
          path.contains(origin + const Offset(0, 1)),
          isTrue,
          reason: 'The source should stay connected at $progress for $size.',
        );
      }
    }
  });

  testWidgets('system bars take their style from the visible layer', (
    tester,
  ) async {
    final fixture = _Fixture();
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 24);
    addTearDown(tester.view.resetPadding);
    await fixture.mount(tester, const Size(390, 844));

    for (final target in [Brightness.dark, Brightness.light]) {
      expect(SystemChrome.latestStyle?.statusBarIconBrightness, target);
      await tester.tap(find.byKey(_toggle));
      await tester.pump();
      await _waitForOldFrame(tester);
      await tester.pump();
      expect(SystemChrome.latestStyle?.statusBarIconBrightness, target);
      expect(
        SystemChrome.latestStyle?.systemNavigationBarIconBrightness,
        target,
      );

      final newIcons = target == Brightness.dark
          ? Brightness.light
          : Brightness.dark;
      await tester.pump(const Duration(milliseconds: 650));
      expect(SystemChrome.latestStyle?.statusBarIconBrightness, target);
      expect(
        SystemChrome.latestStyle?.systemNavigationBarIconBrightness,
        newIcons,
      );

      await tester.pump(const Duration(milliseconds: 325));
      expect(find.byKey(_oldFrame), findsOneWidget);
      expect(SystemChrome.latestStyle?.statusBarIconBrightness, newIcons);
      await tester.pumpAndSettle();
      expect(find.byKey(_oldFrame), findsNothing);
      expect(SystemChrome.latestStyle?.statusBarIconBrightness, newIcons);
    }
  });

  for (final size in [const Size(390, 844), const Size(1280, 800)]) {
    testWidgets(
      'keeps live state and layer alignment at $size in both directions',
      (tester) async {
        final fixture = _Fixture();
        await fixture.mount(tester, size);
        await tester.enterText(find.byKey(_field), '保留这段内容');
        await tester.pump();
        final header = tester.getRect(find.byKey(_fixed));
        final scroll = fixture.position.offset;
        expect(scroll, greaterThan(0));
        expect(fixture.focus.hasFocus, true);

        for (final target in [Brightness.dark, Brightness.light]) {
          final before = await _viewportPixels(tester);
          await tester.tap(find.byKey(_toggle));
          // A second activation before capture should be ignored.
          LiquidThemeReveal.request(
            tester.element(find.byKey(_toggle)),
            target,
          );
          await tester.pump();
          await _waitForOldFrame(tester);
          expect(tester.getSize(find.byKey(_oldFrame)), size);
          expect(tester.getRect(find.byKey(_fixed)), header);
          expect(
            tester.widget<Text>(find.byKey(_activePalette)).data,
            target.name,
          );
          expect(fixture.position.offset, scroll);
          expect(fixture.text.text, '保留这段内容');
          expect(fixture.commits.contains(target), false);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 355));
          await tester.pump(const Duration(milliseconds: 295));
          final partial = await _viewportPixels(tester);
          expect(partial.top, before.top);
          expect(partial.bottom, isNot(before.bottom));
          await tester.pump(const Duration(milliseconds: 430));
          await tester.pump();
          expect(find.byKey(_oldFrame), findsNothing);
          expect(fixture.commits.last, target);
          expect((await _viewportPixels(tester)).bottom, partial.bottom);
          expect(fixture.focus.hasFocus, true);
        }
      },
    );
  }

  testWidgets(
    'programmatic scrolling and inset changes keep the reveal running',
    (tester) async {
      final fixture = _Fixture();
      await fixture.mount(tester, const Size(390, 844));
      addTearDown(tester.view.resetPadding);
      await tester.tap(find.byKey(_toggle));
      await tester.pump();
      await _waitForOldFrame(tester);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 160));

      fixture.position.jumpTo(fixture.position.offset + 20);
      await tester.pump();
      await tester.pump();
      expect(find.byKey(_oldFrame), findsOneWidget);

      tester.view.padding = const FakeViewPadding(top: 24);
      await tester.pump(const Duration(milliseconds: 220));
      expect(find.byKey(_oldFrame), findsOneWidget);
      expect(fixture.commits, isEmpty);

      await tester.pumpAndSettle();
      expect(fixture.commits, [Brightness.dark]);
    },
  );

  testWidgets('resize and background commit a running transition', (
    tester,
  ) async {
    final fixture = _Fixture();
    await fixture.mount(tester, const Size(390, 844));
    await tester.tap(find.byKey(_toggle));
    await tester.pump();
    await _waitForOldFrame(tester);
    await tester.pump(const Duration(milliseconds: 550));
    tester.view.physicalSize = const Size(844, 390);
    await tester.pump();
    expect(find.byKey(_oldFrame), findsNothing);
    expect(fixture.commits, [Brightness.dark]);

    await tester.tap(find.byKey(_toggle));
    await tester.pump();
    await _waitForOldFrame(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(find.byKey(_oldFrame), findsNothing);
    expect(fixture.commits, [Brightness.dark, Brightness.light]);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  });

  testWidgets('reduced motion commits immediately', (tester) async {
    final fixture = _Fixture();
    await fixture.mount(tester, const Size(390, 844), reduce: true);
    await tester.tap(find.byKey(_toggle));
    await tester.pump();
    expect(fixture.mode.value, ThemeMode.dark);
    expect(fixture.commits, [Brightness.dark]);
    expect(find.byKey(_oldFrame), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('unmount releases the old frame during a transition', (
    tester,
  ) async {
    final fixture = _Fixture();
    await fixture.mount(tester, const Size(390, 844));
    await tester.tap(find.byKey(_toggle));
    await tester.pump();
    await _waitForOldFrame(tester);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 650));
    await tester.pumpWidget(const SizedBox.shrink());
    expect(find.byKey(_oldFrame), findsNothing);
    await tester.pump(const Duration(seconds: 2));
    expect(tester.takeException(), isNull);
  });

  test('saved appearance restores the theme', () async {
    SharedPreferences.setMockInitialValues({});
    final originalMode = themeModeNotifier.value;
    addTearDown(() => themeModeNotifier.value = originalMode);
    expect(await saveAppAppearance(ThemeMode.dark, eink: false), true);
    await primeAppearance();
    expect(themeModeNotifier.value, ThemeMode.dark);
  });
}
