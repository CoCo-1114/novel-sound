import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_slidable/flutter_slidable.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fqapp/models/reading_stats.dart';
import 'package:fqapp/services/app_theme.dart';
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/widgets/mine/minimal_mine_page.dart';
import 'package:fqapp/widgets/expressive/expressive_slide.dart';

void main() {
  testWidgets(
    'minimal reading summary and dates remain accessible at 320dp and double text',
    (t) async {
      final today = DateTime(2026, 12, 24);
      await t.pumpWidget(
        MaterialApp(
          theme: AppTheme.createTheme(
            Brightness.light,
            style: AppThemeStyle.minimal,
          ),
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(320, 800),
              textScaler: TextScaler.linear(2),
            ),
            child: Scaffold(
              body: SingleChildScrollView(
                child: SizedBox(
                  width: 288,
                  child: Column(
                    children: [
                      MinimalReadingOverviewCard(
                        stats: ReadingStats.from(
                          history: const [],
                          readTime: const {
                            'book': {'2026-12-21': 95640},
                          },
                        ),
                        today: today,
                      ),
                      MinimalHeatmapCard(
                        stats: ReadingStats.empty,
                        today: today,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      expect(t.takeException(), isNull);
      final duration = find.text('1天2小时34分钟');
      expect(duration, findsNWidgets(2));
      for (final text in t.widgetList<Text>(duration)) {
        expect(text.maxLines, isNull);
      }
      expect(
        t.getSize(find.byType(TextButton)).height,
        greaterThanOrEqualTo(48),
      );
      final day = find.bySemanticsLabel('2026年12月23日');
      expect(t.getSemantics(day).value, '未阅读');
      await t.ensureVisible(day);
      await t.tap(day);
      await t.pump();
      expect(t.getSemantics(day).flagsCollection.isSelected.name, 'isTrue');
    },
  );

  for (final pager in [true, false]) {
    testWidgets(
      'reduced motion reveals and closes slide actions immediately (pager $pager)',
      (t) async {
        var called = false;
        await t.pumpWidget(
          MaterialApp(
            theme: AppTheme.createTheme(
              Brightness.light,
              style: AppThemeStyle.expressive,
            ),
            home: MediaQuery(
              data: const MediaQueryData(highContrast: true),
              child: Scaffold(
                body: Align(
                  alignment: Alignment.topLeft,
                  child: SizedBox(
                    width: 340,
                    child: ListView(
                      children: [
                        SizedBox(
                          width: 340,
                          height: 90,
                          child: ExpressiveSlide(
                            inPager: pager,
                            commands: [
                              (
                                label: '置顶',
                                icon: Icons.push_pin,
                                run: () {
                                  called = true;
                                },
                              ),
                            ],
                            child: const ColoredBox(
                              color: Colors.white,
                              child: Center(child: Text('书名')),
                            ),
                          ),
                        ),
                        const SizedBox(height: 1600),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        final control = Slidable.of(t.element(find.text('书名')))!;
        await t.drag(find.text('书名'), const Offset(-58, 0));
        await t.pump();
        expect(control.ratio.abs(), closeTo(76 / 340, .001));
        await t.tap(find.text('置顶'));
        await t.pump();
        expect(called, isTrue);
        expect(control.ratio, 0);
        await t.drag(find.text('书名'), const Offset(-58, 0));
        await t.pump();
        expect(control.ratio.abs(), greaterThan(0));
        final drag = await t.startGesture(const Offset(90, 300));
        await drag.moveBy(const Offset(0, -35));
        await t.pump();
        expect(control.ratio, 0);
        await drag.up();
      },
    );
  }
}
