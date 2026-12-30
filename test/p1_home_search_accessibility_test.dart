import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/widgets/home/home_design.dart';
import 'package:fqapp/widgets/home/home_hero.dart';
import 'package:fqapp/widgets/search/classic_search_scope_bar.dart';

void main() {
  test('secondary copy meets 4.5 contrast across built in themes', () {
    for (final style in AppThemeStyle.values) {
      for (final dark in [false, true]) {
        final palette = HomePalette(dark, style: style);
        for (final pair in [
          (palette.body, palette.surface),
          (palette.body, palette.canvas),
          (palette.searchBarText, palette.searchBar),
        ]) {
          final a = pair.$1.computeLuminance();
          final b = pair.$2.computeLuminance();
          final ratio = ((a > b ? a : b) + .05) / ((a > b ? b : a) + .05);
          expect(ratio, greaterThanOrEqualTo(4.5), reason: '$style $dark');
        }
      }
    }
  });

  testWidgets('home search and category expose 48dp targets', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: HomeHero(onSearch: () {}, onCategory: () {}),
        ),
      ),
    );
    for (final key in ['home_search_button', 'home_category_button']) {
      final size = tester.getSize(find.byKey(Key(key)));
      expect(size.height, greaterThanOrEqualTo(48));
      expect(size.width, greaterThanOrEqualTo(48));
    }
  });

  testWidgets('disabled Shuqi channels cannot focus or activate', (
    tester,
  ) async {
    var selections = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ClassicSearchScopeBar(
            categories: const ['综合', '小说'],
            selectedIndex: 0,
            shuqi: true,
            onSelectCategory: (_) => selections++,
            onSelectSource: (_) {},
          ),
        ),
      ),
    );
    final tabs = find.descendant(
      of: find.byKey(const Key('search-category-tabs')),
      matching: find.byType(InkWell),
    );
    for (final tab in tester.widgetList<InkWell>(tabs)) {
      expect(tab.onTap, isNull);
      expect(tab.canRequestFocus, isFalse);
    }
    expect(selections, 0);
  });
}
