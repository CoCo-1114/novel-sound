import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/services/app_style_tokens.dart';
import 'package:fqapp/services/app_theme.dart';
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/services/resume_settings.dart';
import 'package:fqapp/widgets/home/home_reading_row.dart';
import 'package:fqapp/widgets/home/resume_card.dart';

final _now = ReadingNow(
  item: MediaItem(
    id: 'book',
    title: '很长很长的书名与下一段旅程',
    cover: '',
    author: '',
    badge: '',
    ep: '',
    kind: 'book',
  ),
  verb: '继续阅读',
  detail: '读到 第三十二章 夜色中的旅人',
  progress: .375,
);

void main() {
  test('artwork tint retains hue and meets WCAG text contrast', () {
    double contrast(Color a, Color b) {
      final x = a.computeLuminance();
      final y = b.computeLuminance();
      return x > y ? (x + .05) / (y + .05) : (y + .05) / (x + .05);
    }

    for (final seed in [
      Colors.red,
      Colors.green,
      Colors.blue,
      Colors.yellow,
      Colors.purple,
      Colors.black,
      Colors.white,
    ]) {
      for (final dark in [false, true]) {
        final colors = resumeTintColors(seed, dark: dark);
        // HSLColor.fromColor uses 8-bit channels. Allow one channel
        // step per 60° hue sector at this fill's very low chroma.
        final delta =
            HSLColor.fromColor(colors.background).hue -
            HSLColor.fromColor(seed).hue;
        final chroma = 2 * (dark ? .17 : .07) * .21 * 255;
        expect(
          ((delta + 180) % 360 - 180).abs(),
          lessThanOrEqualTo(60 / chroma.floor()),
        );
        expect(
          HSLColor.fromColor(colors.accent).hue,
          closeTo(HSLColor.fromColor(seed).hue, 2),
        );
        expect(
          contrast(colors.background, colors.foreground),
          greaterThanOrEqualTo(4.5),
        );
        expect(
          contrast(
            colors.background,
            Color.alphaBlend(
              colors.foreground.withValues(alpha: .75),
              colors.background,
            ),
          ),
          greaterThanOrEqualTo(4.5),
        );
        final buttonInk = colors.accent.computeLuminance() > .35
            ? Colors.black
            : Colors.white;
        expect(contrast(colors.accent, buttonInk), greaterThanOrEqualTo(4.5));
      }
    }
  });

  Future<void> pump(
    WidgetTester tester,
    ResumeStyle style, {
    VoidCallback? onOpen,
    VoidCallback? onDismiss,
    double width = 320,
    double textScale = 1,
    AppThemeStyle themeStyle = AppThemeStyle.archive,
    bool dark = false,
    bool highContrast = false,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          brightness: dark ? Brightness.dark : Brightness.light,
          extensions: [AppStyleTokens.forStyle(themeStyle)],
        ),
        home: MediaQuery(
          data: MediaQueryData(
            size: const Size(320, 700),
            textScaler: TextScaler.linear(textScale),
            highContrast: highContrast,
          ),
          child: Scaffold(
            body: Center(
              child: SizedBox(
                width: width,
                child: Align(
                  alignment: Alignment.center,
                  child: ResumeCard(
                    now: _now,
                    style: style,
                    onOpen: onOpen ?? () {},
                    onDismiss: onDismiss ?? () {},
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  for (final style in [
    ResumeStyle.player,
    ResumeStyle.capsule,
    ResumeStyle.tinted,
    ResumeStyle.bookmark,
  ]) {
    testWidgets('${style.name} opens and can be dismissed by long press', (
      tester,
    ) async {
      var opens = 0;
      var dismisses = 0;
      await pump(
        tester,
        style,
        onOpen: () => opens++,
        onDismiss: () => dismisses++,
      );
      await tester.tap(find.byType(ResumeCard));
      expect(opens, 1);
      await tester.longPress(find.byType(ResumeCard));
      expect(dismisses, 1);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('player close does not open the book and progress is exact', (
    tester,
  ) async {
    var opens = 0;
    var dismisses = 0;
    await pump(
      tester,
      ResumeStyle.player,
      onOpen: () => opens++,
      onDismiss: () => dismisses++,
    );
    expect(
      tester
          .widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator))
          .value,
      .375,
    );
    expect(find.textContaining('38%'), findsOneWidget);
    await tester.tap(find.byTooltip('隐藏继续阅读'));
    expect(dismisses, 1);
    expect(opens, 0);
  });

  testWidgets('bookmark is 56 wide and shows progress without title', (
    tester,
  ) async {
    await pump(tester, ResumeStyle.bookmark);
    expect(tester.getSize(find.byType(Material).last).width, 56);
    expect(find.text('38%'), findsOneWidget);
  });

  testWidgets(
    'five themes, dark and high contrast fit narrow screens at large text',
    (tester) async {
      for (final theme in AppThemeStyle.values) {
        for (final dark in [false, true]) {
          for (final style in [
            ResumeStyle.player,
            ResumeStyle.capsule,
            ResumeStyle.tinted,
            ResumeStyle.bookmark,
          ]) {
            await pump(
              tester,
              style,
              width: 240,
              textScale: 2,
              themeStyle: theme,
              dark: dark,
              highContrast: true,
            );
            expect(
              tester.takeException(),
              isNull,
              reason: '$theme $dark $style',
            );
          }
        }
      }
    },
  );

  testWidgets('unknown whole progress and accessible labels', (tester) async {
    final unknown = ReadingNow.fromHistory({
      'kind': 'audio',
      'title': '无总集数',
      'progress': .4,
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ResumeCard(
            now: unknown,
            style: ResumeStyle.player,
            onOpen: () {},
            onDismiss: () {},
          ),
        ),
      ),
    );
    expect(find.textContaining('0%'), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    await pump(tester, ResumeStyle.player);
    final label = tester.getSemantics(find.byType(ResumeCard)).label;
    expect(label, '${_now.verb}，${_now.item.title}，${_now.detail}，38%');
  });

  testWidgets('eink keeps card monochrome with a visible border', (
    tester,
  ) async {
    einkModeNotifier.value = true;
    addTearDown(() => einkModeNotifier.value = false);
    await pump(tester, ResumeStyle.tinted);
    final material = tester.widget<Material>(find.byType(Material).last);
    expect(material.color, Colors.white);
    expect(material.elevation, 0);
    expect(
      (material.shape! as RoundedRectangleBorder).side.color,
      Colors.black,
    );
  });
}
