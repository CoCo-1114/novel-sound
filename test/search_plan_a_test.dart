import 'dart:convert';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/models/search_discovery.dart';
import 'package:fqapp/pages/search_page.dart';
import 'package:fqapp/services/novel_plugins.dart';
import 'package:fqapp/services/search_history_store.dart';

import 'support/search_finders.dart';

/// 搜索页范围与来源的回归测试（Wenku8 移植后的单行分段页签）。
///
/// 覆盖：输入时分类页签保持可见、分类切换复用状态、发现区顺序、
/// 不支持联想的插件来源不发联想请求、ID 查询不经专属提示、无筛选能力的
/// 插件不显示评分筛选、流尾配色和默认列表。
void main() {
  // 大部分用例检查封面网格；预置「用户选过封面视图」。
  setUp(
    () => SharedPreferences.setMockInitialValues({'search_list_view': false}),
  );

  const id = '7677801492920667198';

  testWidgets('typing keeps the active category and plugin source visible', (
    tester,
  ) async {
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
    expect(find.byKey(const Key('search-plugin-source')), findsNothing);

    final registry = _pluginRegistry(const [_plainPlugin]);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    await tester.pumpWidget(_app(novelRegistry: registry));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('search-plugin-source')), findsOneWidget);
    expect(find.byKey(const Key('search-category-tabs')), findsNothing);

    await tester.enterText(find.byType(TextField), '修仙');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('search-plugin-source')), findsOneWidget);
  });

  testWidgets('a category switch requests its branch and reuses its state', (
    tester,
  ) async {
    final requests = <(String, int, int)>[];
    await tester.pumpWidget(
      _app(
        searchLoader: (query, {required int tabType, required int offset}) {
          requests.add((query, tabType, offset));
          return Future.value([
            SearchTab(
              title: tabType == 3 ? '书籍' : '综合',
              items: [_item('$tabType-$offset', '$tabType 分类作品')],
              hasMore: false,
            ),
          ]);
        },
      ),
    );
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), '测试');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(requests, [('测试', 1, 0)]);

    await tester.tap(searchSegment('小说'));
    await tester.pumpAndSettle();
    expect(requests.last, ('测试', 3, 0));
    expect(find.text('3 分类作品'), findsOneWidget);

    await tester.tap(searchSegment('综合'));
    await tester.pumpAndSettle();
    expect(requests, hasLength(2), reason: '完成过的分类保留缓存');
    expect(find.text('1 分类作品'), findsOneWidget);
  });

  testWidgets(
    'discovery shows history before hot and hides hot while refining or without hot support',
    (tester) async {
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

      final registry = _pluginRegistry(const [_plainPlugin]);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await tester.pumpWidget(_app(novelRegistry: registry));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('search-plugin-source')), findsOneWidget);
      expect(find.text('热搜榜'), findsNothing);
    },
  );

  testWidgets(
    'a source without the suggestion capability never asks for them',
    (tester) async {
      final requests = <String>[];
      final registry = _pluginRegistry(const [_plainPlugin], (arguments) async {
        requests.add(arguments['path']!);
        return _httpResponse({'items': <Object?>[], 'nextCursor': null});
      });
      await tester.pumpWidget(
        _app(history: _MemoryHistory(['修仙']), novelRegistry: registry),
      );
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), '修仙');
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();

      expect(
        requests.where((path) => path == '/v1/search/suggestions'),
        isEmpty,
      );
      expect(find.byKey(const Key('search_suggestions')), findsNothing);
      expect(find.byKey(const ValueKey('search_history_修仙')), findsOneWidget);
    },
  );

  testWidgets('an ID-looking plugin query has no dedicated ID hint', (
    tester,
  ) async {
    final requests = <String>[];
    final registry = _pluginRegistry(const [_plainPlugin, _secondPlugin], (
      arguments,
    ) async {
      final source = arguments['sourceId']!;
      requests.add(source);
      return _httpResponse({
        'items': [_pluginItem(id, source == 'alpha' ? '精确作品' : '第二书源作品')],
        'nextCursor': null,
      });
    });
    await tester.pumpWidget(_app(initialQuery: id, novelRegistry: registry));
    await tester.pumpAndSettle();

    expect(find.text('按作品 ID 查找'), findsNothing);
    expect(find.text('精确作品'), findsOneWidget);
    expect(find.text(searchEndOfResults), findsOneWidget);

    await tester.tap(find.byKey(const Key('search-plugin-source')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.widgetWithText(CheckedPopupMenuItem<NovelPlugin>, '第二书源'),
    );
    await tester.pumpAndSettle();

    expect(requests, ['alpha', 'beta']);
    expect(find.text('按作品 ID 查找'), findsNothing);
    expect(find.text('第二书源作品'), findsOneWidget);
    expect(find.text(searchEndOfResults), findsOneWidget);
  });

  testWidgets('a source without filters omits the score control', (
    tester,
  ) async {
    final queries = <String>[];
    final registry = _pluginRegistry(const [_plainPlugin], (arguments) async {
      queries.add(Uri.splitQueryString(arguments['query'] ?? '')['q'] ?? '');
      return _httpResponse({
        'items': [_pluginItem(id, '无筛选作品')],
        'nextCursor': null,
      });
    });
    await tester.pumpWidget(_app(initialQuery: '关键词', novelRegistry: registry));
    await tester.pumpAndSettle();

    expect(queries, ['关键词']);
    expect(find.text('无筛选作品'), findsOneWidget);
    expect(find.text('评分筛选'), findsNothing);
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
  NovelPluginRegistry? novelRegistry,
  SearchHistoryRepository? history,
}) => MaterialApp(
  home: SearchPage(
    initialQuery: initialQuery,
    initialCategory: novelRegistry == null
        ? SearchCategory.general
        : SearchCategory.book,
    searchLoader: novelRegistry != null ? null : searchLoader ?? _emptySearch,
    idSearchLoader: idLoader,
    suggestLoader: suggestLoader,
    hotSearchLoader: hotLoader,
    novelRegistry: novelRegistry,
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

NovelPluginRegistry _pluginRegistry(
  List<Map<String, Object?>> plugins, [
  Future<Uint8List> Function(Map<String, String> arguments)? onRequest,
]) {
  final registry = NovelPluginRegistry(
    supportsZipPackages: true,
    bridge: (action, arguments, archive) async {
      if (action == 'list') return _jsonResponse({'value': plugins});
      final request = onRequest;
      if (request == null) throw StateError('unexpected plugin request');
      return request(arguments);
    },
  );
  addTearDown(registry.dispose);
  return registry;
}

Map<String, Object?> _pluginItem(String id, String title) => {
  'bookId': id,
  'title': title,
  'author': '作者',
  'score': 9.1,
};

const Map<String, Object?> _plainPlugin = {
  'sourceId': 'alpha',
  'name': '第一书源',
  'version': '1.0.0',
  'publisher': 'fixture-publisher',
  'protocol': 'json-v1',
};

const Map<String, Object?> _secondPlugin = {
  'sourceId': 'beta',
  'name': '第二书源',
  'version': '1.0.0',
  'publisher': 'fixture-publisher',
  'protocol': 'json-v1',
};

Uint8List _jsonResponse(Object value) =>
    Uint8List.fromList(utf8.encode(jsonEncode(value)));

Uint8List _httpResponse(Map<String, Object?> value) {
  final body = utf8.encode(jsonEncode(value));
  final response = Uint8List(4 + body.length);
  ByteData.sublistView(response).setInt32(0, 200);
  response.setRange(4, response.length, body);
  return response;
}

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
