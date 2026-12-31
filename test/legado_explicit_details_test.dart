import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/book_comment.dart';
import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/models/shelf_identity.dart';
import 'package:fqapp/pages/legado_book_pages.dart';
import 'package:fqapp/pages/library_page.dart';
import 'package:fqapp/pages/reader_page.dart';
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/services/book_cover_preferences.dart';
import 'package:fqapp/services/book_open_preferences.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_reader_bridge.dart';
import 'package:fqapp/services/legado_reader_catalogue.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:fqapp/services/library_store.dart';
import 'package:fqapp/services/shelf_store.dart';
import 'package:fqapp/services/shelf_view_store.dart';
import 'package:fqapp/widgets/detail/legado_book_directory.dart';
import 'package:fqapp/widgets/shelf/shelf_cover_image.dart';

import 'support/app_ui_host.dart';
import 'support/fakes.dart';

const _source = LegadoBookSource(
  bookSourceUrl: 'https://details.test',
  bookSourceName: '详情书站',
  ruleToc: LegadoTocRule(chapterList: 'li'),
  ruleContent: LegadoContentRule(content: 'main'),
  ruleComment: LegadoCommentRule(reviews: '/reviews'),
);
const _book = LegadoBookItem(
  sourceUrl: 'https://details.test',
  sourceName: '详情书站',
  bookUrl: 'https://details.test/book',
  name: '青山',
  author: '白云',
  intro: '已保存的故事简介。',
);
const _chapters = [
  LegadoChapterItem(index: 0, title: '前言', url: 'https://details.test/1'),
  LegadoChapterItem(index: 1, title: '归来', url: 'https://details.test/2'),
];

class _Service extends LegadoBookService {
  int cacheHits = 0;
  @override
  Future<List<LegadoChapterItem>?> cachedToc(
    LegadoBookSource source,
    LegadoBookItem book,
  ) async {
    cacheHits++;
    return _chapters;
  }

  @override
  Future<LegadoBookItem> bookInfo(
    LegadoBookSource source,
    LegadoBookItem book,
  ) async => book;

  @override
  Future<List<LegadoChapterItem>> toc(
    LegadoBookSource source,
    LegadoBookItem book,
  ) async => _chapters;

  @override
  Future<BookCommentPage> bookReviews(
    LegadoBookSource source,
    LegadoBookItem book, {
    String? cursor,
  }) async => const BookCommentPage(
    comments: [BookComment(id: '1', text: '很精彩的故事')],
    totalCount: 1,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDownAll(disposeReaderPortTestConfiguration);
  final item = LegadoReaderBridge.toShelfMediaItem(_source, _book);
  final catalogue = LegadoReaderCatalogue(_chapters);
  late Directory root;
  late MemoryChapterCache cache;

  setUp(() async {
    setSingleChapterPrefs({
      'shelfLayout': 'list',
      'reader_page_mode': 'paged',
      'reader_page_turn_style': 'none',
      BookOpenPreferences.shelfKey: true,
      BookOpenPreferences.discoverKey: true,
    });
    BookOpenPreferences.instance.resetForTest();
    await BookOpenPreferences.instance.load();
    ShelfViewStore.instance.resetForTest();
    root = await Directory.systemTemp.createTemp('legado-explicit-');
    Hive.init(root.path);
    await ShelfStore.instance.init();
    await LibraryStore.instance.init();
    LegadoSourceStore.instance.resetForTest();
    await LegadoSourceStore.instance.upsertAll([_source]);
    await LegadoReaderBridge.rememberBook(_source, _book);
    await ShelfStore.instance.add(item);
    await LibraryStore.instance.addHistory({
      'id': item.id,
      'kind': 'book',
      'title': item.title,
      'bookId': item.id,
      'contentId': item.id,
      'source': item.source,
      'chapterId': _chapters.last.chapterId,
      'episode': 1,
      'chapterCount': 2,
      'progress': .45,
      'time': DateTime.now().millisecondsSinceEpoch,
    });
    cache = MemoryChapterCache();
    await cache.saveBook(catalogue.cachedBook(_book));
    await cache.write(
      bookId: item.id,
      chapterId: _chapters.last.chapterId,
      title: '归来',
      text: '离线正文。',
    );
  });
  tearDown(() async {
    await Hive.close();
    await root.delete(recursive: true);
  });

  Future<void> expectUnchanged() async {
    final history = await LibraryStore.instance.historyEntry(item.id);
    expect(history!['chapterId'], _chapters.last.chapterId);
    expect(history['progress'], .45);
    expect(BookOpenPreferences.instance.shelfDirectReader.value, isTrue);
    expect(
      (await SharedPreferences.getInstance()).getBool(
        BookOpenPreferences.shelfKey,
      ),
      isTrue,
    );
  }

  testWidgets('直读开启且有进度时显式详情仍能看简介、书评和目录，返回不改进度', (tester) async {
    final service = _Service();
    addTearDown(service.close);
    await pumpReaderWidget(
      tester,
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => LegadoReaderBridge.openFromShelfOrHistory(
                context,
                item,
                resume: true,
                detailsOnly: true,
                service: service,
                connectivity: () async => (online: true, metered: false),
              ),
              child: const Text('书籍详情'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('书籍详情'));
    await pumpReaderAndSettle(tester);
    expect(find.byType(LegadoBookDetailPage), findsOneWidget);
    expect(find.byType(ReaderPage), findsNothing);
    expect(service.cacheHits, 0);
    expect(find.text(_book.intro), findsOneWidget);
    expect(find.text('继续阅读 · 第2章'), findsOneWidget);
    await tester.tap(find.byKey(const Key('legado_detail_reviews')));
    await pumpReaderAndSettle(tester);
    expect(find.text('很精彩的故事'), findsOneWidget);
    Navigator.of(tester.element(find.text('很精彩的故事'))).pop();
    await pumpReaderAndSettle(tester);
    await tester.tap(find.text('目录'));
    await pumpReaderAndSettle(tester);
    expect(find.byType(LegadoBookDirectory), findsOneWidget);
    await tester.pageBack();
    await pumpReaderAndSettle(tester);
    await expectUnchanged();
  });

  testWidgets('窄屏暗色大字书架单书菜单离线只展示已存信息，有缓存也不直读', (tester) async {
    await tester.binding.setSurfaceSize(const Size(340, 740));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await pumpReaderWidget(
      tester,
      MaterialApp(
        theme: ThemeData.dark(),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: const TextScaler.linear(1.3)),
          child: child!,
        ),
        home: LibraryPage(
          cacheStore: cache,
          connectivity: () async => (online: false, metered: false),
        ),
      ),
    );
    await pumpReaderAndSettle(tester);
    await tester.tap(
      find.byKey(Key('shelf-item-actions-${ShelfIdentity.contentKeyOf(item)}')),
    );
    await pumpReaderAndSettle(tester);
    final details = find.byKey(const Key('shelf-quick-details'));
    await tester.ensureVisible(details);
    await tester.tap(details);
    await pumpReaderAndSettle(tester);
    expect(find.text(_book.intro), findsOneWidget);
    expect(find.textContaining('当前无网络'), findsOneWidget);
    expect(find.text('已缓存 1 / 2 章'), findsOneWidget);
    expect(find.text('归来'), findsOneWidget);
    expect(find.byType(ReaderPage), findsNothing);
    expect(find.byType(LegadoBookDetailPage), findsNothing);
    await tester.tap(find.text('目录 · 共 2 章'));
    await pumpReaderAndSettle(tester);
    expect(find.text('共 2 章 · 已缓存 1'), findsOneWidget);
    final selected = find.widgetWithText(ListTile, '归来');
    expect(tester.widget<ListTile>(selected).selected, isTrue);
    expect(tester.widget<ListTile>(selected).onTap, isNull);
    expect(
      find.descendant(
        of: selected,
        matching: find.byIcon(Icons.offline_pin_outlined),
      ),
      findsOneWidget,
    );
    await tester.tap(find.byTooltip('搜索章节'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('legado-toc-query')), '1');
    await tester.pumpAndSettle();
    expect(find.text('前言'), findsOneWidget);
    expect(find.text('归来'), findsNothing);
    await tester.tap(find.byTooltip('退出章节搜索'));
    await tester.pumpAndSettle();
    await tester.pageBack();
    await pumpReaderAndSettle(tester);
    await expectUnchanged();
    expect(tester.takeException(), isNull);
  });

  testWidgets('只有离线目录时不把目录数当作缓存数，封面只查本机缓存', (tester) async {
    final lookedUp = <String>[];
    final covers = BookCoverPreferences(
      lookupCached: (url) async {
        lookedUp.add(url);
        return null;
      },
    );
    addTearDown(covers.dispose);
    const url = 'https://details.test/cover.jpg';
    await tester.pumpWidget(
      BookCoverScope(
        notifier: covers,
        child: MaterialApp(
          home: LegadoOfflineDetailPage(
            item: item.copyWith(cover: url),
            book: _book,
            chapters: catalogue.chapters,
            reason: '原书源已禁用或删除',
            cached: const {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(lookedUp, [url]);
    expect(
      tester.widget<ShelfCoverImage>(find.byType(ShelfCoverImage)).cacheOnly,
      isTrue,
    );
    expect(find.text('已缓存 0 / 2 章'), findsOneWidget);
    expect(find.byKey(const Key('detail_read_button')), findsNothing);
    await tester.tap(find.text('目录'));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.offline_pin_outlined), findsNothing);
    await expectUnchanged();
  });

  testWidgets('离线阅读器更多菜单可看书籍详情，返回同一阅读器', (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final style = AppThemeStyleStore();
    addTearDown(style.dispose);
    await style.select(AppThemeStyle.classic);
    await pumpReaderWidget(
      tester,
      AppUiHost(
        store: style,
        home: ReaderPage(
          bookId: item.id,
          title: item.title,
          shelfItem: item,
          chapters: catalogue.chapters,
          startIndex: 1,
          localOnly: true,
          canRefreshChapter: false,
          readerStore: MemoryReaderStore(),
          chapterCache: cache,
          chapterLoader: (_) async => '离线正文。',
        ),
      ),
    );
    await pumpReaderAndSettle(tester);
    final reader = tester.state(find.byType(ReaderPage));
    final more = find.byKey(const ValueKey('reader-classic-more'));
    if (more.evaluate().isEmpty) {
      await tester.tapAt(
        tester
            .getRect(find.byKey(const ValueKey('reader-page-surface')))
            .center,
      );
      await pumpReaderAndSettle(tester);
    }
    await tester.tap(more);
    await pumpReaderAndSettle(tester);
    await tester.tap(find.byKey(const ValueKey('classic-reader-details')));
    await pumpReaderAndSettle(tester);
    expect(find.text(_book.intro), findsOneWidget);
    expect(find.byType(ReaderPage, skipOffstage: false), findsOneWidget);
    await tester.pageBack();
    await pumpReaderAndSettle(tester);
    expect(tester.state(find.byType(ReaderPage)), same(reader));
    await expectUnchanged();
    expect(tester.takeException(), isNull);
  });
}
