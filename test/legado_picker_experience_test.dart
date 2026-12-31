import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/models/search_scope.dart';
import 'package:fqapp/pages/legado_book_pages.dart';
import 'package:fqapp/pages/reader_page.dart';
import 'package:fqapp/services/aggregated_novel_search.dart';
import 'package:fqapp/services/chapter_cache_store.dart';
import 'package:fqapp/services/home_source_preferences.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_reader_bridge.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:fqapp/services/library_store.dart';
import 'package:fqapp/services/plugin_manager.dart';
import 'package:fqapp/services/reader_bookmark_store.dart';
import 'package:fqapp/services/search_scope_store.dart';
import 'package:fqapp/services/shelf_store.dart';
import 'package:fqapp/widgets/book_source_switcher.dart';
import 'package:fqapp/widgets/search/novel_search_preview.dart';
import 'support/fakes.dart';

LegadoBookSource _source(int index, {String? name, String group = '常用'}) =>
    LegadoBookSource(
      bookSourceUrl: 'https://source$index.test',
      bookSourceName: name ?? '书源$index',
      bookSourceGroup: group,
      searchUrl: '/?q={{key}}',
      ruleSearch: const LegadoSearchRule(
        bookList: 'a',
        name: 'text',
        bookUrl: 'href',
      ),
      ruleToc: const LegadoTocRule(chapterList: 'li'),
      ruleContent: const LegadoContentRule(content: 'body'),
    );

LegadoBookItem _book(LegadoBookSource source) => LegadoBookItem(
  sourceUrl: source.sourceId,
  sourceName: source.bookSourceName,
  bookUrl: '${source.sourceId}/book',
  name: '山河',
  author: '林一',
);

class _Books extends LegadoBookService {
  int requests = 0;

  @override
  Future<LegadoBookItem> bookInfo(
    LegadoBookSource source,
    LegadoBookItem book,
  ) async => book;

  @override
  Future<List<LegadoChapterItem>?> cachedToc(
    LegadoBookSource source,
    LegadoBookItem book,
  ) async => null;

  @override
  Future<List<LegadoChapterItem>> toc(
    LegadoBookSource source,
    LegadoBookItem book,
  ) async => [
    const LegadoChapterItem(index: 0, title: '上卷', url: '', isVolume: true),
    const LegadoChapterItem(index: 1, title: '初见', url: '/1'),
  ];

  @override
  Future<LegadoChapterContent> content(
    LegadoBookSource source,
    LegadoBookItem book,
    LegadoChapterItem chapter,
  ) async {
    requests++;
    return LegadoChapterContent(
      title: chapter.title,
      paragraphs: const ['江上起了大雾。'],
      rawText: '江上起了大雾。',
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final store = LegadoSourceStore.instance;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    store.resetForTest();
    PluginManager.instance.resetForTest();
    await PluginManager.instance.init();
  });
  tearDown(() {
    store.resetForTest();
    PluginManager.instance.resetForTest();
  });
  tearDownAll(disposeReaderPortTestConfiguration);

  Future<void> openPicker(WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: Center(child: BookSourceSwitcherChip())),
      ),
    );
    await tester.tap(find.byKey(const Key('home_source_switcher_button')));
    await tester.pumpAndSettle();
  }

  testWidgets('首页书源懒加载并按唯一域名、分组和重名域名筛选', (tester) async {
    await store.upsertAll([
      for (var i = 0; i < 240; i++)
        _source(
          i,
          name: i < 2 ? '同名书库' : null,
          group: i == 239 ? '独立分组' : '常用',
        ),
    ]);
    await openPicker(tester);
    final list = find.byKey(const Key('home-source-list'));
    final sourceTiles = find.descendant(
      of: list,
      matching: find.byType(ListTile),
    );
    expect(sourceTiles.evaluate().length, lessThan(30));
    await tester.enterText(
      find.byKey(const Key('home-source-query')),
      'source239.test',
    );
    await tester.pumpAndSettle();
    expect(find.text('书源239'), findsOneWidget);
    expect(find.text('书源238'), findsNothing);
    await tester.enterText(find.byKey(const Key('home-source-query')), '同名书库');
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: list, matching: find.text('同名书库')),
      findsNWidgets(2),
    );
    expect(find.textContaining('source0.test'), findsOneWidget);
    expect(find.textContaining('source1.test'), findsOneWidget);
    await tester.tap(find.byTooltip('清空书源搜索'));
    await tester.tap(find.byKey(const Key('home-source-filter')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(
      find.widgetWithText(CheckedPopupMenuItem<String>, '独立分组'),
    );
    await tester.tap(find.widgetWithText(CheckedPopupMenuItem<String>, '独立分组'));
    await tester.pumpAndSettle();
    expect(find.text('书源239'), findsOneWidget);
    expect(find.text('同名书库'), findsNothing);
    await store.setEnabled(_source(239).sourceId, false);
    await tester.pumpAndSettle();
    expect(find.text('全部书源'), findsOneWidget);
    expect(find.text('书源239'), findsNothing);
    expect(find.text('同名书库'), findsNWidgets(2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('横屏键盘弹出后保留输入焦点，结果仍能滚动和选择', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 430);
    addTearDown(tester.view.reset);
    final source = _source(1);
    await store.upsertAll([source]);
    await openPicker(tester);
    final query = find.byKey(const Key('home-source-query'));
    final list = find.byKey(const Key('home-source-list'));
    await tester.tap(query);
    await tester.pumpAndSettle();
    for (final bottom in [240.0, 0.0, 240.0]) {
      tester.view.viewInsets = FakeViewPadding(bottom: bottom);
      await tester.pumpAndSettle();
      expect(tester.getSize(list).height, greaterThan(0));
      expect(
        tester
            .widget<EditableText>(find.byType(EditableText))
            .focusNode
            .hasFocus,
        isTrue,
      );
      expect(tester.takeException(), isNull);
    }
    tester.testTextInput.enterText('source1.test');
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(query).controller!.text, 'source1.test');
    final tile = find.byKey(ValueKey('home-source-legado:${source.sourceId}'));
    await tester.scrollUntilVisible(
      tile,
      48,
      scrollable: find
          .descendant(of: list, matching: find.byType(Scrollable))
          .first,
    );
    await tester.pumpAndSettle();
    await tester.tap(tile);
    await tester.pumpAndSettle();
    expect(store.activeSource?.sourceId, source.sourceId);
    expect(tester.takeException(), isNull);
  });

  testWidgets('切换书城后保存最近使用，保留独立搜索范围和组合', (tester) async {
    final source = _source(1);
    await store.upsertAll([source]);
    final search = SearchScopeStore();
    const scope = SearchScope.shuqi();
    await search.remember(scope);
    await search.saveCombination(
      const SearchScope.selection(ids: {'fanqie', 'shuqi'}, label: '我的组合'),
    );
    await openPicker(tester);
    await tester.enterText(
      find.byKey(const Key('home-source-query')),
      source.bookSourceName,
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(ValueKey('home-source-legado:${source.sourceId}')),
    );
    await tester.pumpAndSettle();
    expect(store.activeSourceUrl, source.sourceId);
    expect(await HomeSourcePreferences.recent(), ['legado:${source.sourceId}']);
    expect(await search.load(), scope);
    expect((await search.preferences()).combinations.single.label, '我的组合');
    await tester.tap(find.byKey(const Key('home_source_switcher_button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('home-source-filter')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(CheckedPopupMenuItem<String>, '最近使用'));
    await tester.pumpAndSettle();
    expect(find.text(source.bookSourceName), findsNWidgets(2));
    expect(
      find.widgetWithText(ListTile, source.bookSourceName),
      findsOneWidget,
    );
    expect(find.text('当前'), findsOneWidget);
  });

  testWidgets('搜索试读仅选择操作时返回明确结果，不写书架与历史', (tester) async {
    final source = _source(0);
    await store.upsertAll([source]);
    final service = _Books();
    addTearDown(service.close);
    final live = store.findByUrl(source.sourceId)!;
    NovelSearchPreviewAction? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                result = await showNovelSearchPreview(
                  context,
                  source: live,
                  book: _book(live),
                  service: service,
                );
              },
              child: const Text('试读'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('试读'));
    await tester.pumpAndSettle();
    expect(find.text('江上起了大雾。'), findsOneWidget);
    expect(
      await LegadoReaderBridge.loadRememberedBook(_book(live).scopedBookId),
      isNull,
    );
    await tester.tap(find.byKey(const Key('novel-preview-details')));
    await tester.pumpAndSettle();
    expect(result, NovelSearchPreviewAction.details);
    expect(service.requests, 1);
  });

  Future<void> prepareStorage(WidgetTester tester) async {
    late Directory root;
    await completeReaderIo(tester, () async {
      root = await Directory.systemTemp.createTemp('legado-picker-');
      Hive.init(root.path);
      await ShelfStore.instance.init();
      await LibraryStore.instance.init();
    });
    await prepareReaderPortTestConfiguration(tester);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await pumpReaderAndSettle(tester);
      await completeReaderIo(tester, () async {
        await ReaderBookmarkStore.instance.drainWritesForTesting();
        await ChapterCacheStore.instance.closeForTesting();
        await Hive.close();
        await root.delete(recursive: true);
      });
    });
  }

  testWidgets('无历史时搜索试读的开始阅读实际进入首个正文，返回仍可看详情', (tester) async {
    await prepareStorage(tester);
    final source = _source(0);
    await store.upsertAll([source]);
    final service = _Books();
    addTearDown(service.close);
    final engine = AggregatedNovelSearchService(
      pluginCatalogLoader: () async => [],
      legadoCatalogLoader: () async => [source],
      legadoSearchLoader: (source, _) async => [_book(source)],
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
            detailService: service,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.bySemanticsLabel('山河，1 个书源，当前来源 ${source.bookSourceName}，选择书源'),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('试读'));
    await tester.pumpAndSettle();
    expect(
      await LibraryStore.instance.historyEntry(_book(source).scopedBookId),
      isNull,
    );
    expect(
      ShelfStore.instance.containsItem(
        LegadoReaderBridge.toShelfMediaItem(source, _book(source)),
      ),
      isFalse,
    );
    await tester.tap(find.byKey(const Key('novel-preview-read')));
    await pumpReaderAndSettle(tester);
    final timer = Stopwatch()..start();
    while (find.byType(ReaderPage).evaluate().isEmpty &&
        timer.elapsed < const Duration(seconds: 10)) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.byType(ReaderPage), findsOneWidget);
    final reader = tester.widget<ReaderPage>(find.byType(ReaderPage));
    expect(reader.startIndex, 0);
    expect(reader.chapters.single.title, '初见');
    Navigator.of(tester.element(find.byType(ReaderPage))).pop();
    await pumpReaderAndSettle(tester);
    expect(find.byType(LegadoBookDetailPage), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
