import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/models/search_discovery.dart';
import 'package:fqapp/pages/search_page.dart';
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/services/book_open_preferences.dart';
import 'package:fqapp/services/novel_plugins.dart';
import 'package:fqapp/widgets/home/home_media_card.dart';
import 'package:fqapp/widgets/search/classic_search_result_row.dart';
import 'package:fqapp/widgets/search/search_media_tile.dart';
import 'package:fqapp/widgets/wenku/wenku_glass.dart';

import 'support/app_ui_host.dart';

/// 搜索页在“换展示树”时不能换掉业务状态。
///
/// 这里覆盖审查提出的两类阻塞：结果区的内容锚点（换主题、列表/网格）和
/// 输入焦点/IME 会话；另外把 pending 首屏/追加请求，以及插件来源、评分筛选、
/// 视图在两次主题往返里的保持纳入回归。
void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    BookOpenPreferences.instance.resetForTest();
  });

  group('result content anchor', () {
    testWidgets('classic/archive round trip keeps the work in a loaded page', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(420, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final store = _store(AppThemeStyle.classic);
      final offsets = <int>[];
      await tester.pumpWidget(
        _host(
          store,
          SearchPage(
            initialQuery: '分页锚点',
            searchLoader: (query, {required int tabType, required int offset}) {
              offsets.add(offset);
              if (offset == 0) {
                return Future.value([
                  SearchTab(
                    title: '综合',
                    items: [for (var i = 0; i < 40; i++) _item(i)],
                    hasMore: true,
                    nextOffset: 40,
                  ),
                ]);
              }
              return Future.value([
                SearchTab(
                  title: '综合',
                  items: [for (var i = 40; i < 80; i++) _item(i)],
                  hasMore: false,
                ),
              ]);
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      final scroll = _scroll(tester);
      // Load the appended page through the real near-bottom trigger.
      scroll.jumpTo(scroll.position.maxScrollExtent);
      await tester.pump();
      await tester.pumpAndSettle();
      expect(offsets, [0, 40]);

      scroll.jumpTo(2000);
      await tester.pumpAndSettle();
      final anchor = _topVisibleClassicRow(tester);
      final before = scroll.offset;
      expect(anchor, isNotNull);
      expect(before, greaterThan(1000));

      await store.select(AppThemeStyle.archive);
      await tester.pumpAndSettle();
      expect(offsets, [0, 40], reason: '换主题不重发分页请求');
      expect(find.text(anchor!), findsOneWidget);
      expect(_isOnScreen(tester, anchor), isTrue, reason: '档案布局里锚点作品仍可见');

      await store.select(AppThemeStyle.classic);
      await tester.pumpAndSettle();
      expect(offsets, [0, 40], reason: '换回来也不重发请求');
      expect(find.text(anchor), findsOneWidget);
      expect(_isOnScreen(tester, anchor), isTrue);
      expect(scroll.offset, greaterThan(1000));
      expect(
        (scroll.offset - before).abs(),
        lessThan(120),
        reason: '同一作品回到列表中的合理行内位置',
      );
    });

    testWidgets(
      'archive startup anchor ignores rows hidden behind the header',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(420, 700));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final store = _store(AppThemeStyle.archive);
        var calls = 0;
        await tester.pumpWidget(
          _host(
            store,
            SearchPage(
              initialQuery: '档案锚点',
              searchLoader:
                  (query, {required int tabType, required int offset}) {
                    calls++;
                    return Future.value([
                      SearchTab(
                        title: '综合',
                        items: [for (var i = 0; i < 80; i++) _item(i)],
                        hasMore: false,
                      ),
                    ]);
                  },
            ),
          ),
        );
        await tester.pumpAndSettle();
        final scroll = _scroll(tester);

        // 插件筛选条高度不同，按实际行内位置复现页头遮挡，避免旧像素坐标
        // 把锚点放到较短经典行之外；三个位置仍要求精确保留行内偏移。
        for (final distance in <double>[12, 36, 60]) {
          if (store.value != AppThemeStyle.archive) {
            await store.select(AppThemeStyle.archive);
            await tester.pumpAndSettle();
          }
          scroll.jumpTo(1900);
          await tester.pumpAndSettle();
          final candidate = _topVisibleArchiveRow(tester)!;
          scroll.jumpTo(scroll.offset + distance - candidate.distance);
          await tester.pumpAndSettle();
          final point = scroll.offset;
          final before = _topVisibleArchiveRow(tester);
          expect(before, isNotNull, reason: 'archive offset $point');
          expect(before!.distance, closeTo(distance, .1));
          expect(
            before.distance,
            isNot(0),
            reason: 'archive offset $point 首条行应真的跨过有效可见顶',
          );

          await store.select(AppThemeStyle.classic);
          await tester.pumpAndSettle();
          final after = _topVisibleClassicAnchor(tester);
          expect(calls, 1, reason: 'offset $point 切换不重发请求');
          expect(after?.id, before.id, reason: 'offset $point 保留第一条实际可见作品');
          expect(
            after?.title,
            before.title,
            reason: 'offset $point 保留第一条实际可见作品',
          );
          expect(
            (after!.distance - before.distance).abs(),
            lessThan(1),
            reason: 'offset $point 保留相对有效可见顶的行内偏移',
          );
          expect(find.text(before.title), findsOneWidget);
        }
      },
    );

    testWidgets('list/grid toggle keeps the work and its row position', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(420, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final store = _store(AppThemeStyle.classic);
      await tester.pumpWidget(
        _host(
          store,
          SearchPage(
            initialQuery: '视图锚点',
            searchLoader: (query, {required int tabType, required int offset}) {
              return Future.value([
                SearchTab(
                  title: '综合',
                  items: [for (var i = 0; i < 80; i++) _item(i)],
                  hasMore: false,
                ),
              ]);
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      final scroll = _scroll(tester);
      // The toolbar scrolls away with the list; stay close enough to the top
      // that its button is still built, then invoke its handler directly.
      scroll.jumpTo(120);
      await tester.pumpAndSettle();
      final anchor = _topVisibleClassicRow(tester);
      final before = scroll.offset;
      expect(anchor, isNotNull);
      final toggle = tester
          .widget<IconButton>(
            find.byKey(const Key('search-layout-toggle'), skipOffstage: false),
          )
          .onPressed!;

      toggle();
      await tester.pumpAndSettle();
      expect(find.byType(HomeMediaCard), findsWidgets);
      expect(find.text(anchor!), findsOneWidget);
      expect(_isOnScreen(tester, anchor), isTrue);
      expect(scroll.offset, greaterThan(0));

      toggle();
      await tester.pumpAndSettle();
      expect(find.byType(ClassicSearchResultRow), findsWidgets);
      expect(find.text(anchor), findsOneWidget);
      expect(_isOnScreen(tester, anchor), isTrue);
      expect(scroll.offset, greaterThan(80));
      expect((scroll.offset - before).abs(), lessThan(160));
    });
  });

  group('input session', () {
    testWidgets('focused IME composition survives both style switches', (
      tester,
    ) async {
      final store = _store(AppThemeStyle.classic);
      var searches = 0;
      var suggestions = 0;
      await tester.pumpWidget(
        _host(
          store,
          SearchPage(
            initialQuery: '输入',
            searchLoader: (query, {required int tabType, required int offset}) {
              searches++;
              return Future.value([
                SearchTab(title: '综合', items: [_item(1)], hasMore: false),
              ]);
            },
            suggestLoader: (query) async {
              suggestions++;
              return const <SearchSuggestion>[];
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.showKeyboard(find.byKey(const Key('search-input')));
      final value = const TextEditingValue(
        text: '拼音ni',
        selection: TextSelection.collapsed(offset: 4),
        composing: TextRange(start: 2, end: 4),
      );
      tester.testTextInput.updateEditingValue(value);
      // Let the suggestion debounce run; it must not restart on style switch.
      await tester.pump(const Duration(milliseconds: 300));

      var editable = tester.state<EditableTextState>(find.byType(EditableText));
      expect(editable.widget.focusNode.hasFocus, isTrue);
      expect(editable.widget.controller.value, value);
      expect(tester.testTextInput.hasAnyClients, isTrue);
      final searchCalls = searches;
      final suggestCalls = suggestions;

      await store.select(AppThemeStyle.archive);
      await tester.pumpAndSettle();
      editable = tester.state<EditableTextState>(find.byType(EditableText));
      expect(editable.widget.focusNode.hasFocus, isTrue);
      expect(editable.widget.controller.value, value);
      expect(tester.testTextInput.hasAnyClients, isTrue);
      expect(searches, searchCalls);
      expect(suggestions, suggestCalls);

      await store.select(AppThemeStyle.classic);
      await tester.pumpAndSettle();
      editable = tester.state<EditableTextState>(find.byType(EditableText));
      expect(editable.widget.focusNode.hasFocus, isTrue);
      expect(editable.widget.controller.value, value);
      expect(tester.testTextInput.hasAnyClients, isTrue);
      expect(searches, searchCalls);
      expect(suggestions, suggestCalls);
    });

    testWidgets('an unfocused field is not refocused by a style switch', (
      tester,
    ) async {
      final store = _store(AppThemeStyle.classic);
      await tester.pumpWidget(
        _host(
          store,
          SearchPage(
            initialQuery: '未聚焦',
            searchLoader: (query, {required int tabType, required int offset}) {
              return Future.value([
                SearchTab(title: '综合', items: [_item(1)], hasMore: false),
              ]);
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      var editable = tester.state<EditableTextState>(find.byType(EditableText));
      expect(editable.widget.focusNode.hasFocus, isFalse);
      expect(tester.testTextInput.hasAnyClients, isFalse);

      await store.select(AppThemeStyle.archive);
      await tester.pumpAndSettle();
      editable = tester.state<EditableTextState>(find.byType(EditableText));
      expect(editable.widget.focusNode.hasFocus, isFalse);
      expect(tester.testTextInput.hasAnyClients, isFalse);

      await store.select(AppThemeStyle.classic);
      await tester.pumpAndSettle();
      editable = tester.state<EditableTextState>(find.byType(EditableText));
      expect(editable.widget.focusNode.hasFocus, isFalse);
      expect(tester.testTextInput.hasAnyClients, isFalse);
    });

    testWidgets('a new empty search still focuses once', (tester) async {
      final store = _store(AppThemeStyle.classic);
      await tester.pumpWidget(
        _host(
          store,
          SearchPage(
            searchLoader: (query, {required int tabType, required int offset}) {
              return Future.value([]);
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      final editable = tester.state<EditableTextState>(
        find.byType(EditableText),
      );
      expect(editable.widget.focusNode.hasFocus, isTrue);
      expect(tester.testTextInput.hasAnyClients, isTrue);
    });
  });

  group('in-flight requests', () {
    testWidgets('a pending first page lands after both switches', (
      tester,
    ) async {
      final store = _store(AppThemeStyle.classic);
      final pending = Completer<List<SearchTab>>();
      var calls = 0;
      await tester.pumpWidget(
        _host(
          store,
          SearchPage(
            initialQuery: '首屏',
            searchLoader: (query, {required int tabType, required int offset}) {
              calls++;
              return pending.future;
            },
          ),
        ),
      );
      await tester.pump();
      await store.select(AppThemeStyle.archive);
      await tester.pump(const Duration(milliseconds: 250));
      await store.select(AppThemeStyle.classic);
      await tester.pump(const Duration(milliseconds: 250));
      expect(calls, 1);

      pending.complete([
        SearchTab(title: '综合', items: [_item(1), _item(2)], hasMore: false),
      ]);
      await tester.pumpAndSettle();
      expect(calls, 1);
      expect(find.byType(ClassicSearchResultRow), findsNWidgets(2));
      expect(find.text('作品 1'), findsOneWidget);
      expect(find.text('作品 2'), findsOneWidget);
    });

    testWidgets('a pending appended page keeps its cursor across switches', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(420, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final store = _store(AppThemeStyle.classic);
      final pending = Completer<List<SearchTab>>();
      final offsets = <int>[];
      await tester.pumpWidget(
        _host(
          store,
          SearchPage(
            initialQuery: '追加',
            searchLoader: (query, {required int tabType, required int offset}) {
              offsets.add(offset);
              if (offset > 0) return pending.future;
              return Future.value([
                SearchTab(
                  title: '综合',
                  items: [_item(0)],
                  hasMore: true,
                  nextOffset: 14,
                ),
              ]);
            },
          ),
        ),
      );
      for (var i = 0; i < 8 && offsets.length < 2; i++) {
        await tester.pump();
      }
      expect(offsets, [0, 14]);

      await store.select(AppThemeStyle.archive);
      await tester.pump(const Duration(milliseconds: 250));
      await store.select(AppThemeStyle.classic);
      await tester.pump(const Duration(milliseconds: 250));
      expect(offsets, [0, 14]);

      pending.complete([
        SearchTab(title: '综合', items: [_item(1)], hasMore: false),
      ]);
      await tester.pumpAndSettle();
      expect(offsets, [0, 14]);
      expect(find.text('作品 0'), findsOneWidget);
      expect(find.text('作品 1'), findsOneWidget);
    });
  });

  testWidgets('plugin score filter and grid view survive both style switches', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(420, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final store = _store(AppThemeStyle.classic);
    final requests = <(String, String?, String?)>[];
    final registry = _pluginRegistry(const [_alphaPlugin], (arguments) async {
      final query = Uri.splitQueryString(arguments['query'] ?? '');
      requests.add((arguments['sourceId']!, query['q'], query['cursor']));
      return _httpResponse({
        'items': [
          _pluginItem('low', '低分作品', score: 8.2),
          _pluginItem('high', '高分作品', score: 9.4),
        ],
        'nextCursor': null,
      });
    });
    await tester.pumpWidget(
      _host(
        store,
        SearchPage(
          initialQuery: '组合状态',
          initialCategory: SearchCategory.book,
          novelRegistry: registry,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('低分作品'), findsOneWidget);
    expect(find.text('高分作品'), findsOneWidget);

    await _selectPluginFilter(tester, '评分筛选', '9 分及以上');
    expect(find.text('低分作品'), findsNothing);
    expect(find.text('高分作品'), findsOneWidget);
    await tester.tap(find.byKey(const Key('search-layout-toggle')));
    await tester.pumpAndSettle();
    expect(find.byType(HomeMediaCard), findsWidgets);
    final calls = requests.length;

    await store.select(AppThemeStyle.archive);
    await tester.pumpAndSettle();
    expect(requests.length, calls);
    expect(find.text('高分作品'), findsOneWidget);
    expect(find.text('低分作品'), findsNothing);
    expect(find.byType(SearchBookGridTile), findsWidgets, reason: '档案仍是网格视图');
    expect(find.text('9 分及以上'), findsOneWidget, reason: '档案评分筛选仍保留');

    await store.select(AppThemeStyle.classic);
    await tester.pumpAndSettle();
    expect(requests.length, calls);
    expect(find.text('高分作品'), findsOneWidget);
    expect(find.text('低分作品'), findsNothing);
    expect(find.byType(HomeMediaCard), findsWidgets, reason: '经典仍是网格视图');
    expect(find.text('9 分及以上'), findsOneWidget);
  });

  testWidgets('the selected plugin source survives both style switches', (
    tester,
  ) async {
    final store = _store(AppThemeStyle.classic);
    final requests = <String>[];
    final registry = _pluginRegistry(const [_alphaPlugin, _betaPlugin], (
      arguments,
    ) async {
      final source = arguments['sourceId']!;
      requests.add(source);
      return _httpResponse({
        'items': [
          _pluginItem(
            'book',
            source == 'alpha' ? '第一书源作品' : '第二书源作品',
            score: 9.1,
          ),
        ],
        'nextCursor': null,
      });
    });
    await tester.pumpWidget(
      _host(
        store,
        SearchPage(
          initialQuery: '来源',
          initialCategory: SearchCategory.book,
          novelRegistry: registry,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(requests, ['alpha']);
    expect(find.text('第一书源作品'), findsOneWidget);

    await tester.tap(find.byKey(const Key('search-plugin-source')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.widgetWithText(CheckedPopupMenuItem<NovelPlugin>, '第二书源'),
    );
    await tester.pumpAndSettle();
    expect(requests, ['alpha', 'beta']);
    expect(find.text('第二书源作品'), findsOneWidget);
    expect(
      tester
          .widget<ClassicSearchResultRow>(find.byType(ClassicSearchResultRow))
          .item
          .source,
      'beta',
    );

    await store.select(AppThemeStyle.archive);
    await tester.pumpAndSettle();
    expect(requests, ['alpha', 'beta']);
    expect(find.text('第二书源作品'), findsOneWidget);

    await store.select(AppThemeStyle.classic);
    await tester.pumpAndSettle();
    expect(requests, ['alpha', 'beta']);
    expect(find.text('第二书源作品'), findsOneWidget);
    expect(
      tester
          .widget<ClassicSearchResultRow>(find.byType(ClassicSearchResultRow))
          .item
          .source,
      'beta',
    );
  });
}

AppThemeStyleStore _store(AppThemeStyle style) =>
    AppThemeStyleStore()..value = style;

Widget _host(AppThemeStyleStore store, Widget home) =>
    AppUiHost(store: store, home: home);

ScrollController _scroll(WidgetTester tester) => tester
    .widget<CustomScrollView>(find.byType(CustomScrollView).first)
    .controller!;

String? _topVisibleClassicRow(WidgetTester tester) =>
    _topVisibleClassicAnchor(tester)?.title;

typedef _VisibleRow = ({String title, String id, double distance});

({String title, String id, double distance})? _topVisibleClassicAnchor(
  WidgetTester tester,
) {
  final viewport = tester.getRect(find.byType(CustomScrollView).first);
  return _firstVisibleRow(
    tester,
    find.byType(ClassicSearchResultRow),
    viewport.top,
    viewport.bottom,
    (widget) {
      final row = widget as ClassicSearchResultRow;
      return (title: row.item.title, id: row.item.id);
    },
  );
}

/// 档案搜索的有效可见顶是玻璃页头的实际底边，而不是滚动视口顶。
({String title, String id, double distance})? _topVisibleArchiveRow(
  WidgetTester tester,
) {
  final plane = tester.getRect(
    find.byKey(const ValueKey('frosted-navigation-plane')),
  );
  final visibleTop = plane.bottom - FrostedHeader.featherHeight;
  final viewport = tester.getRect(find.byType(CustomScrollView).first);
  return _firstVisibleRow(
    tester,
    find.byType(SearchNovelRow),
    visibleTop,
    viewport.bottom,
    (widget) {
      final row = widget as SearchNovelRow;
      return (title: row.item.title, id: row.item.id);
    },
  );
}

_VisibleRow? _firstVisibleRow(
  WidgetTester tester,
  Finder finder,
  double visibleTop,
  double visibleBottom,
  ({String title, String id}) Function(Widget widget) describe,
) {
  _VisibleRow? best;
  var bestTop = double.infinity;
  for (final element in finder.evaluate()) {
    final object = element.renderObject;
    if (object is! RenderBox || !object.hasSize) continue;
    final top = object.localToGlobal(Offset.zero).dy;
    final bottom = top + object.size.height;
    if (bottom <= visibleTop || top >= visibleBottom) continue;
    if (top < bestTop) {
      bestTop = top;
      final row = describe(element.widget);
      best = (title: row.title, id: row.id, distance: visibleTop - top);
    }
  }
  return best;
}

bool _isOnScreen(WidgetTester tester, String text) {
  final finder = find.text(text);
  if (finder.evaluate().isEmpty) return false;
  final rect = tester.getRect(finder.first);
  final size = tester.binding.renderViews.first.size;
  return rect.bottom > 0 && rect.top < size.height;
}

Future<void> _selectPluginFilter(
  WidgetTester tester,
  String filterTitle,
  String option,
) async {
  await tester.tap(find.text(filterTitle));
  await tester.pumpAndSettle();
  await tester.tap(find.text(option).last);
  await tester.pumpAndSettle();
}

MediaItem _item(int index, {String? title, double? score}) => MediaItem(
  id: '$index',
  title: title ?? '作品 $index',
  cover: '',
  author: '作者$index',
  badge: '',
  ep: '',
  kind: 'book',
  score: score,
);

NovelPluginRegistry _pluginRegistry(
  List<Map<String, Object?>> plugins,
  Future<Uint8List> Function(Map<String, String> arguments) onRequest,
) {
  final registry = NovelPluginRegistry(
    supportsZipPackages: true,
    bridge: (action, arguments, archive) async {
      if (action == 'list') return _jsonResponse({'value': plugins});
      return onRequest(arguments);
    },
  );
  addTearDown(registry.dispose);
  return registry;
}

Map<String, Object?> _pluginItem(
  String id,
  String title, {
  required double score,
}) => {'bookId': id, 'title': title, 'author': '作者', 'score': score};

const Map<String, Object?> _alphaPlugin = {
  'sourceId': 'alpha',
  'name': '第一书源',
  'version': '1.0.0',
  'publisher': 'fixture-publisher',
  'protocol': 'json-v1',
  'searchFilters': [
    {
      'id': 'rating',
      'title': '评分筛选',
      'field': 'score',
      'options': [
        {'id': 'nine', 'title': '9 分及以上', 'min': 9},
      ],
    },
  ],
};

const Map<String, Object?> _betaPlugin = {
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
