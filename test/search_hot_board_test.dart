import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/search_discovery.dart';
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/widgets/search/classic_search_discovery.dart';
import 'package:fqapp/widgets/search/search_discovery.dart';

import 'support/app_ui_host.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('HotSearchBoard', () {
    testWidgets('renders words and reports selection', (tester) async {
      String? picked;
      await tester.pumpWidget(
        _host(
          const HotSearch(
            entries: [
              HotSearchEntry(
                title: '洞房夜，摸到了老婆的狐狸耳朵',
                hotValue: '183.8万',
                badge: '巅峰榜',
              ),
              HotSearchEntry(title: '看过的书'),
            ],
          ),
          onSelect: (value) => picked = value,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('search_hot_words')), findsOneWidget);
      expect(find.text('183.8万'), findsOneWidget);
      expect(find.text('巅峰榜'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('search_hot_看过的书')));
      await tester.pumpAndSettle();
      expect(picked, '看过的书');
    });

    testWidgets('shows only the top ten rows of a long board', (tester) async {
      await tester.pumpWidget(
        _host(
          HotSearch(
            entries: [
              for (var i = 0; i < 50; i++)
                HotSearchEntry(title: '词$i', hotValue: '${50 - i}.0万'),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('词9'), findsOneWidget);
      expect(find.text('词10', skipOffstage: false), findsNothing);
      expect(find.text('1'), findsOneWidget);
    });

    testWidgets('an empty board renders nothing', (tester) async {
      await tester.pumpWidget(_host(HotSearch.empty));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('search_hot_words')), findsNothing);
    });
  });

  testWidgets('cycles local ranking batches with their original rank', (
    tester,
  ) async {
    final selected = <String>[];
    final hot = _hot(25);
    final initial = List<HotSearchEntry>.of(hot.entries);
    await tester.pumpWidget(_host(hot, onSelect: selected.add));
    await tester.pumpAndSettle();

    expect(find.text('词条1'), findsOneWidget);
    expect(find.text('词条10'), findsOneWidget);
    expect(find.text('词条11'), findsNothing);
    await tester.tap(find.byKey(const Key('search_hot_next')));
    await tester.pumpAndSettle();
    expect(find.text('词条1'), findsNothing);
    expect(find.text('词条11'), findsOneWidget);
    expect(find.text('词条20'), findsOneWidget);
    expect(find.text('11'), findsOneWidget);

    await tester.tap(find.byKey(const Key('search_hot_next')));
    await tester.pumpAndSettle();
    expect(find.text('词条21'), findsOneWidget);
    expect(find.text('词条25'), findsOneWidget);
    expect(find.text('21'), findsOneWidget);
    expect(find.text('词条20'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('search_hot_词条21')));
    await tester.pumpAndSettle();
    expect(selected, ['词条21']);

    await tester.tap(find.byKey(const Key('search_hot_next')));
    await tester.pumpAndSettle();
    expect(find.text('词条1'), findsOneWidget);
    expect(hot.entries, orderedEquals(initial));
    expect(tester.takeException(), isNull);
  });

  testWidgets('hiding and showing survive a different theme board', (
    tester,
  ) async {
    final selected = <String>[];
    final hot = _hot(12);
    await tester.pumpWidget(_host(hot, onSelect: selected.add));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('隐藏热搜榜'));
    await tester.pumpAndSettle();
    expect(find.text('词条1'), findsNothing);
    expect(find.text('显示热搜榜'), findsOneWidget);
    expect(
      (await SharedPreferences.getInstance()).getBool('search.showHotBoard.v1'),
      isFalse,
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(
      _host(hot, style: AppThemeStyle.expressive, onSelect: selected.add),
    );
    await tester.pumpAndSettle();
    expect(find.text('词条1'), findsNothing);
    await tester.tap(find.text('显示热搜榜'));
    await tester.pumpAndSettle();
    expect(find.text('词条1'), findsOneWidget);
    expect(
      (await SharedPreferences.getInstance()).getBool('search.showHotBoard.v1'),
      isTrue,
    );
    expect(selected, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('one batch omits rotation and empty board omits all controls', (
    tester,
  ) async {
    await tester.pumpWidget(_host(_hot(10)));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('search_hot_next')), findsNothing);
    expect(find.byTooltip('隐藏热搜榜'), findsOneWidget);

    await tester.pumpWidget(_host(HotSearch.empty));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('search_hot_words')), findsNothing);
    expect(find.byTooltip('隐藏热搜榜'), findsNothing);
    expect(find.text('显示热搜榜'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('updated ranking keeps a valid page and wraps safely', (
    tester,
  ) async {
    final hot = ValueNotifier(_hot(25));
    addTearDown(hot.dispose);
    await tester.pumpWidget(
      ValueListenableBuilder<HotSearch>(
        valueListenable: hot,
        builder: (_, value, _) => _host(value),
      ),
    );
    await tester.pumpAndSettle();
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.byKey(const Key('search_hot_next')));
      await tester.pumpAndSettle();
    }
    expect(find.text('词条21'), findsOneWidget);
    hot.value = _hot(3);
    await tester.pumpAndSettle();
    expect(find.text('词条1'), findsOneWidget);
    expect(find.text('词条3'), findsOneWidget);
    expect(find.byKey(const Key('search_hot_next')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  for (final style in AppThemeStyle.values) {
    for (final brightness in Brightness.values) {
      testWidgets('$style $brightness narrow large-text hot board', (
        tester,
      ) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(320, 1000);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);
        await tester.pumpWidget(
          _host(
            _hot(15, longText: true),
            style: style,
            brightness: brightness,
            textScale: 1.8,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('search_hot_next')), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.tap(find.byKey(const Key('search_hot_next')));
        await tester.pumpAndSettle();
        expect(find.text('11'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.tap(find.byTooltip('隐藏热搜榜'));
        await tester.pumpAndSettle();
        expect(find.text('显示热搜榜'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }
  }
}

HotSearch _hot(int count, {bool longText = false}) => HotSearch(
  entries: List.generate(
    count,
    (index) => HotSearchEntry(
      title: longText ? '词条${index + 1}一段很长的真实搜索词用于检查布局' : '词条${index + 1}',
      badge: longText ? '一段很长的热搜榜单标签' : '新',
      hotValue: longText ? '12345678901234567890万' : '${index + 1}万',
    ),
  ),
);

Widget _host(
  HotSearch hot, {
  AppThemeStyle style = AppThemeStyle.archive,
  Brightness brightness = Brightness.light,
  double textScale = 1,
  ValueChanged<String>? onSelect,
}) => AppUiHost(
  store: AppThemeStyleStore()..value = style,
  brightness: brightness,
  home: Builder(
    builder: (context) => MediaQuery(
      data: MediaQuery.of(
        context,
      ).copyWith(textScaler: TextScaler.linear(textScale)),
      child: Scaffold(
        body: SingleChildScrollView(
          child: style == AppThemeStyle.archive
              ? Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 24),
                  child: HotSearchBoard(hot: hot, onSelect: onSelect ?? (_) {}),
                )
              : ClassicHotSearchBoard(hot: hot, onSelect: onSelect ?? (_) {}),
        ),
      ),
    ),
  ),
);
