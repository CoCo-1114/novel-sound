import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/models/search_discovery.dart';
import 'package:fqapp/pages/search_page.dart';
import 'package:fqapp/services/search_history_store.dart';

import 'support/search_finders.dart';

void main() {
  // 大部分用例检查封面网格；预置「用户选过封面视图」。
  setUp(
    () => SharedPreferences.setMockInitialValues({'search_list_view': false}),
  );

  testWidgets('typing keeps the category tabs visible', (tester) async {
    await tester.pumpWidget(
      _app(
        suggestLoader: (_) async => const [SearchSuggestion(text: '修仙精品小说')],
      ),
    );
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), '修仙');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('search_suggestions')), findsOneWidget);
    expect(find.byKey(const Key('search-category-tabs')), findsOneWidget);
    expect(searchSegment('综合'), findsOneWidget);
  });

  testWidgets('discovery shows history before hot and hides hot while typing', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        history: _MemoryHistory(['修仙', '夜行司']),
        suggestLoader: (_) async => const <SearchSuggestion>[],
        hotLoader: () async =>
            const HotSearch(entries: [HotSearchEntry(title: '热搜词')]),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text(searchRecentHeading), findsOneWidget);
    expect(find.text('热搜榜'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text(searchRecentHeading)).dy,
      lessThan(tester.getTopLeft(find.text('热搜榜')).dy),
    );

    await tester.enterText(find.byType(TextField), '修');
    await tester.pumpAndSettle();
    expect(find.text('热搜榜'), findsNothing);
    expect(find.text('修仙'), findsOneWidget);
    expect(find.text('夜行司'), findsNothing);

    await tester.enterText(find.byType(TextField), '');
    await tester.pumpAndSettle();
    expect(find.text('热搜榜'), findsOneWidget);
  });

  testWidgets('the result footer uses the muted color', (tester) async {
    await tester.pumpWidget(
      _app(
        initialQuery: '测试',
        searchLoader:
            (query, {required int tabType, required int offset}) async {
              return [
                SearchTab(
                  title: '综合',
                  items: [_item('one', '列表作品')],
                  hasMore: false,
                ),
              ];
            },
      ),
    );
    await tester.pumpAndSettle();

    final footer = tester.widget<Text>(find.text(searchEndOfResults));
    final scheme = Theme.of(
      tester.element(find.text(searchEndOfResults)),
    ).colorScheme;
    expect(footer.style?.color, scheme.onSurfaceVariant);
    expect(footer.style?.color, isNot(scheme.onSurface));
  });

  testWidgets('results default to the list layout without a saved preference', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await tester.binding.setSurfaceSize(const Size(420, 400));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      _app(
        initialQuery: '测试',
        searchLoader:
            (query, {required int tabType, required int offset}) async {
              return [
                SearchTab(
                  title: '综合',
                  items: [_item('one', '列表作品')],
                  hasMore: false,
                ),
              ];
            },
      ),
    );
    await tester.pumpAndSettle();

    expect(searchGridTiles, findsNothing);
    expect(find.text('列表作品'), findsOneWidget);
  });
}

Widget _app({
  String? initialQuery,
  SearchPageLoader? searchLoader,
  Future<MediaItem?> Function(String)? idLoader,
  SearchSuggestLoader? suggestLoader,
  HotSearchLoader? hotLoader,
  SearchHistoryRepository? history,
}) => MaterialApp(
  home: SearchPage(
    initialQuery: initialQuery,
    searchLoader: searchLoader ?? _emptySearch,
    idSearchLoader: idLoader,
    suggestLoader: suggestLoader,
    hotSearchLoader: hotLoader,
    historyStore: history ?? _MemoryHistory(),
  ),
);

Future<List<SearchTab>> _emptySearch(
  String query, {
  required int tabType,
  required int offset,
}) async => const [];

MediaItem _item(String id, String title) => MediaItem(
  id: id,
  title: title,
  cover: '',
  author: '',
  badge: '',
  ep: '',
  kind: 'book',
);

class _MemoryHistory implements SearchHistoryRepository {
  _MemoryHistory([List<String> seed = const []]) : items = [...seed];

  List<String> items;

  @override
  Future<List<String>> load() async => items;

  @override
  Future<List<String>> add(String query) async =>
      items = mergeSearchHistory(items, query);

  @override
  Future<List<String>> remove(String query) async =>
      items = items.where((value) => value != query).toList();

  @override
  Future<void> clear() async => items = [];
}
