import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/models/search_scope.dart';
import 'package:fqapp/pages/legado_book_pages.dart';
import 'package:fqapp/services/aggregated_novel_search.dart';
import 'package:fqapp/services/drama_feature_preferences.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:fqapp/services/reader_content_config.dart';
import 'package:fqapp/services/search_history_store.dart';
import 'package:fqapp/widgets/search/expressive_search.dart';
import 'package:fqapp/widgets/search/novel_search_preview.dart';

Future<void> _openFilters(WidgetTester tester) async {
  if (find.byKey(const Key('search-filter-panel')).evaluate().isEmpty) {
    await tester.tap(find.byKey(const Key('search-filter-toggle')));
    await tester.pumpAndSettle();
  }
}

Future<void> _tapFilter(WidgetTester tester, Finder control) async {
  await _openFilters(tester);
  await tester.ensureVisible(control);
  await tester.tap(control);
  await tester.pumpAndSettle();
}

Future<void> _sourceAction(WidgetTester tester, String label) async {
  await tester.tap(find.byTooltip('来源操作'));
  await tester.pumpAndSettle();
  await tester.tap(find.text(label));
  await tester.pumpAndSettle();
}

LegadoBookSource _source(String id) => LegadoBookSource(
  bookSourceName: '书库$id',
  bookSourceUrl: 'https://$id.example.test',
  searchUrl: '/search?q={{key}}',
  ruleSearch: const LegadoSearchRule(
    bookList: 'li',
    name: 'a@text',
    bookUrl: 'a@href',
  ),
);

LegadoBookItem _book(
  LegadoBookSource source, {
  String title = '山河',
  String id = 'book',
}) => LegadoBookItem(
  sourceName: source.bookSourceName,
  sourceUrl: source.sourceId,
  bookUrl: '${source.sourceId}/$id',
  name: title,
  author: '林一',
  intro: '山河的故事',
);

class _PreviewBooks extends LegadoBookService {
  final calls = <String>[];
  @override
  Future<LegadoBookItem> bookInfo(
    LegadoBookSource source,
    LegadoBookItem book,
  ) async {
    calls.add('detail');
    return book;
  }

  @override
  Future<List<LegadoChapterItem>> toc(
    LegadoBookSource source,
    LegadoBookItem book,
  ) async {
    calls.add('toc');
    return const [
      LegadoChapterItem(index: 0, title: '第一卷', url: '/volume', isVolume: true),
      LegadoChapterItem(index: 1, title: '第一章 山河', url: '/1'),
    ];
  }

  @override
  Future<LegadoChapterContent> content(
    LegadoBookSource source,
    LegadoBookItem book,
    LegadoChapterItem chapter,
  ) async {
    calls.add(chapter.url);
    return const LegadoChapterContent(
      title: '第一章 山河',
      paragraphs: ['江上起了大雾。'],
      rawText: '江上起了大雾。',
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final store = LegadoSourceStore.instance;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    store.resetForTest();
    ReaderChineseConverter.loadTableForTest(1, '龍=龙');
    ReaderChineseConverter.loadTableForTest(2, '龙=龍');
  });
  tearDown(store.resetForTest);
  tearDown(ReaderChineseConverter.resetForTest);

  testWidgets('嵌入结果只执行指定范围，不写入父级搜索历史，展开候选可首章试读', (tester) async {
    final a = _source('a'), b = _source('b'), c = _source('c');
    await store.upsertAll([a, b, c]);
    final calls = <String>[];
    final preview = _PreviewBooks();
    addTearDown(preview.close);
    final engine = AggregatedNovelSearchService(
      pluginCatalogLoader: () async => [],
      shuqiSearchLoader: (_) async => {'data': []},
      legadoCatalogLoader: () async => [a, b, c],
      legadoSearchLoader: (source, _) async {
        calls.add(source.sourceId);
        return [_book(source)];
      },
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LegadoSearchPage(
            initialQuery: '山河',
            embeddedScope: SearchScope.selection(
              ids: {'legado:${a.sourceId}', 'legado:${b.sourceId}'},
              label: '自选',
            ),
            searchService: engine,
            detailService: preview,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(calls.toSet(), {a.sourceId, b.sourceId});
    expect(find.byType(TextField), findsNothing);
    expect(find.byType(Scaffold), findsOneWidget);
    expect(find.text('山河'), findsOneWidget);
    expect(find.textContaining('2 个书源'), findsOneWidget);
    expect(find.textContaining('来源 ID：'), findsNothing);
    expect(find.textContaining('条目 ID：'), findsNothing);
    expect(await SearchHistoryStore.instance.load(), isEmpty);
    await tester.tap(find.textContaining('2 个书源'));
    await tester.pumpAndSettle();
    expect(find.text('试读'), findsNWidgets(2));
    expect(find.textContaining('来源 ID：'), findsNothing);
    expect(find.textContaining('条目 ID：'), findsNothing);
    await tester.ensureVisible(find.text('试读').first);
    await tester.tap(find.text('试读').first);
    await tester.pumpAndSettle();
    expect(find.text('江上起了大雾。'), findsOneWidget);
    expect(preview.calls, ['detail', 'toc', '/1']);
    await tester.tap(find.byTooltip('关闭试读'));
    await tester.pumpAndSettle();
    expect(find.text('山河'), findsOneWidget);
    expect(calls, hasLength(2));
  });

  testWidgets('来源状态实时更新，停止保留已有结果并拒收迟到来源', (tester) async {
    final a = _source('fast'), b = _source('slow');
    await store.upsertAll([a, b]);
    final delayed = Completer<List<LegadoBookItem>>();
    final engine = AggregatedNovelSearchService(
      pluginCatalogLoader: () async => [],
      legadoCatalogLoader: () async => [a, b],
      shuqiSearchLoader: (_) async => {'data': []},
      legadoSearchLoader: (source, _) async =>
          source == a ? [_book(a)] : delayed.future,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LegadoSearchPage(
            initialQuery: '山河',
            embeddedScope: const SearchScope.all(),
            searchService: engine,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('山河'), findsOneWidget);
    await tester.tap(find.byTooltip('来源状态'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('书库slow'), findsOneWidget);
    expect(find.textContaining('搜索中 ·'), findsOneWidget);
    await tester.tap(find.byTooltip('关闭来源状态'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.text('停止'));
    await tester.pumpAndSettle();
    delayed.complete([_book(b, title: '迟到')]);
    await tester.pumpAndSettle();
    expect(find.text('山河'), findsOneWidget);
    expect(find.text('迟到'), findsNothing);
    await tester.tap(find.byTooltip('来源状态'));
    await tester.pumpAndSettle();
    expect(find.textContaining('已停止 ·'), findsOneWidget);
  });

  testWidgets('窄屏大字深色结果保持可用，选择排序不发起重复查询', (tester) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(320, 740);
    addTearDown(tester.view.reset);
    tester.platformDispatcher.textScaleFactorTestValue = 1.8;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final a = _source('a');
    await store.upsertAll([a]);
    var calls = 0;
    final engine = AggregatedNovelSearchService(
      pluginCatalogLoader: () async => [],
      legadoCatalogLoader: () async => [a],
      shuqiSearchLoader: (_) async => {'data': []},
      legadoSearchLoader: (source, _) async {
        ++calls;
        return [
          _book(a, title: '一场雨', id: 'rain'),
          _book(a, title: '山河', id: 'river'),
        ];
      },
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: Scaffold(
          body: LegadoSearchPage(
            resultLayout: SearchResultLayout.detailed,
            initialQuery: '山河',
            embeddedScope: const SearchScope.all(),
            searchService: engine,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
      tester.getTopLeft(find.text('山河')).dy,
      lessThan(tester.getTopLeft(find.text('一场雨')).dy),
    );
    await _tapFilter(tester, find.byTooltip('结果排序'));
    await tester.tap(
      find.ancestor(
        of: find.text('书名排序'),
        matching: find.byWidgetPredicate(
          (widget) => widget is CheckedPopupMenuItem,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(calls, 1);
    expect(
      tester.getTopLeft(find.text('山河')).dy,
      greaterThan(tester.getTopLeft(find.text('一场雨')).dy),
    );
    expect(tester.takeException(), isNull);
  });

  for (final size in [const Size(320, 740), const Size(740, 320)]) {
    testWidgets('聚合筛选默认收起，${size.width}×${size.height} 两倍文字面板可滚动和收起', (
      tester,
    ) async {
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = size;
      addTearDown(tester.view.reset);
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final source = _source('compact-controls');
      await store.upsertAll([source]);
      var requests = 0;
      final engine = AggregatedNovelSearchService(
        pluginCatalogLoader: () async => [],
        legadoCatalogLoader: () async => [source],
        shuqiSearchLoader: (_) async => {'data': []},
        legadoSearchLoader: (source, _) async {
          requests++;
          return [_book(source)];
        },
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: LegadoSearchPage(
              initialQuery: '山河',
              embeddedScope: SearchScope.selection(
                ids: {'legado:${source.sourceId}'},
                label: source.bookSourceName,
              ),
              searchService: engine,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final panel = find.byKey(const Key('search-filter-panel'));
      expect(panel, findsNothing);
      expect(find.widgetWithText(FilterChip, '精确匹配'), findsNothing);
      expect(find.text('山河'), findsOneWidget);
      await _tapFilter(tester, find.widgetWithText(FilterChip, '精确匹配'));
      expect(
        tester
            .widget<FilterChip>(find.widgetWithText(FilterChip, '精确匹配'))
            .selected,
        isTrue,
      );
      expect(
        tester.getSize(panel).height,
        lessThanOrEqualTo(size.height * .28 + 8),
      );
      await _tapFilter(tester, find.byTooltip('搜索并发数'));
      final parallelism = find.widgetWithText(
        CheckedPopupMenuItem<int>,
        '同时搜索 2 个来源',
      );
      await tester.ensureVisible(parallelism);
      await tester.tap(parallelism);
      await tester.pumpAndSettle();
      expect(find.text('并发 2'), findsOneWidget);
      expect(requests, 1);
      await tester.tap(find.byKey(const Key('search-filter-toggle')));
      await tester.pumpAndSettle();
      expect(panel, findsNothing);
      expect(find.text('山河'), findsOneWidget);
      expect(find.byTooltip('来源状态').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('停止单源重试恢复失败状态，来源状态仍可再次重试', (tester) async {
    final source = _source('retry');
    await store.upsertAll([source]);
    var attempts = 0;
    final pending = Completer<List<LegadoBookItem>>();
    final engine = AggregatedNovelSearchService(
      pluginCatalogLoader: () async => [],
      legadoCatalogLoader: () async => [source],
      shuqiSearchLoader: (_) async => {'data': []},
      legadoSearchLoader: (source, _) async {
        switch (++attempts) {
          case 1:
            throw StateError('temporary failure');
          case 2:
            return pending.future;
          default:
            return [_book(source)];
        }
      },
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LegadoSearchPage(
            initialQuery: '山河',
            embeddedScope: SearchScope.selection(
              ids: {'legado:${source.sourceId}'},
              label: source.bookSourceName,
            ),
            searchService: engine,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('来源状态'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('重试书库retry'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.text('停止'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('来源状态'));
    await tester.pumpAndSettle();
    expect(find.textContaining('失败 ·'), findsOneWidget);
    await tester.tap(find.byTooltip('重试书库retry'));
    await tester.pumpAndSettle();
    expect(attempts, 3);
    expect(find.text('山河'), findsOneWidget);
    pending.complete([_book(source, title: '迟到')]);
    await tester.pumpAndSettle();
    expect(find.text('迟到'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('聚合媒介筛选保留原始结果且全部字面命中高亮', (tester) async {
    var requests = 0;
    final engine = AggregatedNovelSearchService(
      pluginCatalogLoader: () async => [],
      legadoCatalogLoader: () async => [],
      shuqiSearchLoader: (_) async => {'data': []},
      fanqieSearchLoader: (_, _) async {
        ++requests;
        return [
          MediaItem(
            id: 'novel',
            title: '山河山河',
            author: '山河作家',
            kind: 'book',
            cover: '',
            ep: '',
            badge: '',
          ),
          MediaItem(
            id: 'comic',
            title: '山河漫画版',
            author: '画家',
            kind: 'manga',
            cover: '',
            ep: '',
            badge: '',
          ),
        ];
      },
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LegadoSearchPage(
            initialQuery: '山河',
            embeddedScope: const SearchScope.selection(
              ids: {'fanqie'},
              label: '番茄',
            ),
            searchService: engine,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final span = tester.widget<Text>(find.text('山河山河')).textSpan! as TextSpan;
    expect(
      span.children!
          .whereType<TextSpan>()
          .where((s) => s.style?.fontWeight == FontWeight.bold)
          .map((s) => s.text),
      ['山河', '山河'],
    );
    expect(find.text('山河漫画版'), findsOneWidget);
    await _tapFilter(tester, find.widgetWithText(ChoiceChip, '漫画'));
    expect(find.text('山河山河'), findsNothing);
    expect(find.text('山河漫画版'), findsOneWidget);
    await _tapFilter(tester, find.widgetWithText(ChoiceChip, '全部类型'));
    expect(find.text('山河山河'), findsOneWidget);
    expect(find.text('山河漫画版'), findsOneWidget);
    expect(requests, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('简繁补搜失败后重试按来源条目身份合并，不重复已有候选', (tester) async {
    final source = _source('retry-merge');
    await store.upsertAll([source]);
    var requests = 0;
    final engine = AggregatedNovelSearchService(
      pluginCatalogLoader: () async => [],
      legadoCatalogLoader: () async => [source],
      shuqiSearchLoader: (_) async => {'data': []},
      legadoSearchLoader: (source, _) async {
        ++requests;
        if (requests == 2) throw StateError('补搜临时失败');
        return [
          _book(
            source,
            title: requests == 4 ? '龙之谷' : '其他书',
            id: requests == 4 ? 'target' : 'other',
          ),
        ];
      },
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LegadoSearchPage(
            initialQuery: '龙',
            embeddedScope: SearchScope.selection(
              ids: {'legado:${source.sourceId}'},
              label: source.bookSourceName,
            ),
            searchService: engine,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('其他书'), findsOneWidget);
    await _sourceAction(tester, '仅重试失败项');
    expect(requests, 4);
    expect(find.text('其他书'), findsOneWidget);
    expect(find.text('龙之谷'), findsOneWidget);
    expect(find.textContaining('2 个书源'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('首次查询等待简繁偏好，切换保存且重开后沿用', (tester) async {
    SharedPreferences.setMockInitialValues({
      'novel_search_variants_enabled_v1': false,
    });
    final source = _source('script');
    await store.upsertAll([source]);
    final queries = <String>[];
    final engine = AggregatedNovelSearchService(
      pluginCatalogLoader: () async => [],
      legadoCatalogLoader: () async => [source],
      shuqiSearchLoader: (_) async => {'data': []},
      legadoSearchLoader: (_, query) async {
        queries.add(query);
        return [];
      },
    );
    Widget page(Key key) => MaterialApp(
      home: Scaffold(
        body: LegadoSearchPage(
          key: key,
          initialQuery: '龙',
          embeddedScope: SearchScope.selection(
            ids: {'legado:${source.sourceId}'},
            label: source.bookSourceName,
          ),
          searchService: engine,
        ),
      ),
    );
    final chip = find.widgetWithText(FilterChip, '简繁同搜');
    await tester.pumpWidget(page(const ValueKey('first')));
    await tester.pumpAndSettle();
    expect(queries, ['龙']);
    expect(chip, findsNothing);
    await _openFilters(tester);
    expect(tester.widget<FilterChip>(chip).selected, isFalse);
    await tester.ensureVisible(chip);
    await tester.tap(chip);
    await tester.pumpAndSettle();
    expect(queries, ['龙', '龙', '龍']);
    expect(
      (await SharedPreferences.getInstance()).getBool(
        'novel_search_variants_enabled_v1',
      ),
      isTrue,
    );
    await tester.pumpWidget(page(const ValueKey('reopened')));
    await tester.pumpAndSettle();
    await _openFilters(tester);
    expect(tester.widget<FilterChip>(chip).selected, isTrue);
    expect(queries, ['龙', '龙', '龍', '龙', '龍']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('初搜部分失败后停止仍可从面板只重试失败来源', (tester) async {
    final failed = _source('initial-failure');
    final slow = _source('initial-pending');
    await store.upsertAll([failed, slow]);
    final pending = Completer<List<LegadoBookItem>>();
    addTearDown(() {
      if (!pending.isCompleted) pending.complete([]);
    });
    final requests = <String>[];
    final engine = AggregatedNovelSearchService(
      pluginCatalogLoader: () async => [],
      legadoCatalogLoader: () async => [failed, slow],
      shuqiSearchLoader: (_) async => {'data': []},
      legadoSearchLoader: (source, _) async {
        requests.add(source.sourceId);
        if (source == slow) return pending.future;
        if (requests.where((id) => id == failed.sourceId).length == 1) {
          throw StateError('来源暂时不可用');
        }
        return [_book(source, title: '重试成功')];
      },
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LegadoSearchPage(
            initialQuery: '山河',
            embeddedScope: SearchScope.selection(
              ids: {'legado:${failed.sourceId}', 'legado:${slow.sourceId}'},
              label: '自选',
            ),
            searchService: engine,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(requests.where((id) => id == failed.sourceId), hasLength(1));
    expect(requests.where((id) => id == slow.sourceId), hasLength(1));
    await tester.tap(find.text('停止'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('来源状态'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('重试书库initial-failure'));
    await tester.pumpAndSettle();
    expect(requests.where((id) => id == failed.sourceId), hasLength(2));
    expect(requests.where((id) => id == slow.sourceId), hasLength(1));
    expect(find.text('重试成功'), findsOneWidget);
    expect(find.textContaining('1/2 个来源'), findsOneWidget);
    expect(find.textContaining('2/2 个来源'), findsNothing);
    pending.complete([_book(slow, title: '迟到结果')]);
    await tester.pumpAndSettle();
    expect(find.text('迟到结果'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('短剧筛选在简繁重搜只剩小说及禁用短剧后恢复可见小说', (tester) async {
    final drama = DramaFeaturePreferences.instance;
    final wasEnabled = drama.enabled.value;
    drama.enabled.value = true;
    addTearDown(() => drama.enabled.value = wasEnabled);
    var requests = 0;
    MediaItem media(String id, String kind) => MediaItem(
      id: id,
      title: kind == 'book' ? '山河小说' : '山河短剧',
      author: '林一',
      kind: kind,
      cover: '',
      ep: '',
      badge: '',
    );
    final engine = AggregatedNovelSearchService(
      pluginCatalogLoader: () async => [],
      legadoCatalogLoader: () async => [],
      shuqiSearchLoader: (_) async => {'data': []},
      fanqieSearchLoader: (_, _) async => [
        media('novel', 'book'),
        if (++requests != 2) media('drama', 'video'),
      ],
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LegadoSearchPage(
            initialQuery: '山河',
            embeddedScope: const SearchScope.selection(
              ids: {'fanqie'},
              label: '番茄',
            ),
            searchService: engine,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _tapFilter(tester, find.widgetWithText(ChoiceChip, '短剧'));
    expect(find.text('山河小说'), findsNothing);
    final variants = find.widgetWithText(FilterChip, '简繁同搜');
    await tester.ensureVisible(variants);
    await tester.tap(variants);
    await tester.pumpAndSettle();
    expect(requests, 2);
    expect(find.text('山河小说'), findsOneWidget);
    expect(find.text('山河短剧'), findsNothing);
    await tester.tap(variants);
    await tester.pumpAndSettle();
    expect(requests, 3);
    await _tapFilter(tester, find.widgetWithText(ChoiceChip, '短剧'));
    expect(find.text('山河短剧'), findsOneWidget);
    await drama.setEnabled(false);
    await tester.pumpAndSettle();
    expect(find.text('山河小说'), findsOneWidget);
    expect(find.text('山河短剧'), findsNothing);
    expect(requests, 3);
    expect(tester.takeException(), isNull);
  });

  testWidgets('综合排序将繁体精确书名雲羅排在简体前缀云罗外传之前', (tester) async {
    ReaderChineseConverter.loadTableForTest(1, '雲=云\n羅=罗');
    ReaderChineseConverter.loadTableForTest(2, '云=雲\n罗=羅');
    final source = _source('traditional-exact');
    await store.upsertAll([source]);
    var requests = 0;
    final engine = AggregatedNovelSearchService(
      pluginCatalogLoader: () async => [],
      legadoCatalogLoader: () async => [source],
      shuqiSearchLoader: (_) async => {'data': []},
      legadoSearchLoader: (source, _) async {
        ++requests;
        return [
          _book(source, title: '云罗外传', id: 'fuzzy'),
          _book(source, title: '雲羅', id: 'exact'),
        ];
      },
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LegadoSearchPage(
            resultLayout: SearchResultLayout.detailed,
            initialQuery: '云罗',
            embeddedScope: SearchScope.selection(
              ids: {'legado:${source.sourceId}'},
              label: source.bookSourceName,
            ),
            searchService: engine,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('综合排序'), findsNothing);
    await _openFilters(tester);
    expect(find.text('综合排序'), findsOneWidget);
    expect(requests, 1);
    expect(
      tester.getTopLeft(find.text('雲羅')).dy,
      lessThan(tester.getTopLeft(find.text('云罗外传')).dy),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('试读关闭后不保留结果也不调用后续章节', (tester) async {
    final source = _source('preview');
    await store.upsertAll([source]);
    final live = store.findByUrl(source.sourceId)!;
    final preview = _PreviewBooks();
    addTearDown(preview.close);
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showNovelSearchPreview(
              context,
              source: live,
              book: _book(live),
              service: preview,
            ),
            child: const Text('打开'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(preview.calls, ['detail', 'toc', '/1']);
    await tester.tap(find.byTooltip('关闭试读'));
    await tester.pumpAndSettle();
    expect(find.text('江上起了大雾。'), findsNothing);
    expect(preview.calls, hasLength(3));
  });
}
