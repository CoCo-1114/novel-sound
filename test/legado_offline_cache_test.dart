import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/pages/reader_page.dart';
import 'package:fqapp/services/api_client.dart' show EmptyChapterException;
import 'package:fqapp/services/backend_transport.dart';
import 'package:fqapp/services/book_export_service.dart';
import 'package:fqapp/services/chapter_cache_store.dart';
import 'package:fqapp/services/chapter_download.dart';
import 'package:fqapp/services/chapter_text_formatter.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_reader_bridge.dart';
import 'package:fqapp/services/legado_reader_catalogue.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:fqapp/services/library_store.dart';
import 'package:fqapp/services/shelf_store.dart';
import 'package:fqapp/widgets/legado_cache_sheet.dart';

import 'support/fakes.dart';

const _source = LegadoBookSource(
  bookSourceName: '离线测试',
  bookSourceUrl: 'https://offline.example.test',
  ruleContent: LegadoContentRule(content: 'body'),
);
const _book = LegadoBookItem(
  sourceUrl: 'https://offline.example.test',
  sourceName: '离线测试',
  bookUrl: 'https://offline.example.test/book',
  name: '夜读',
);
const _toc = [
  LegadoChapterItem(index: 0, title: '上卷', url: '', isVolume: true),
  LegadoChapterItem(index: 1, title: '第一章', url: '/a'),
  LegadoChapterItem(index: 2, title: '下卷', url: '', isVolume: true),
  LegadoChapterItem(index: 3, title: '第二章', url: '/b', nextChapterUrl: '/c'),
  LegadoChapterItem(index: 4, title: '第三章', url: '/c'),
];

class _Service extends LegadoBookService {
  final requests = <int>[];
  bool emptyOnce = false;

  @override
  Future<List<LegadoChapterItem>?> cachedToc(
    LegadoBookSource source,
    LegadoBookItem book,
  ) async => _toc;

  @override
  Future<LegadoChapterContent> content(
    LegadoBookSource source,
    LegadoBookItem book,
    LegadoChapterItem chapter,
  ) async {
    requests.add(chapter.index);
    final text = emptyOnce ? '' : '缓存正文${chapter.index}';
    emptyOnce = false;
    return LegadoChapterContent(
      title: chapter.title,
      paragraphs: [text],
      rawText: text,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final sources = LegadoSourceStore.instance;
  final id = _book.scopedBookId;
  final cache = ChapterCacheStore.instance;
  late Directory root;
  late _Service service;
  setUp(() async {
    SharedPreferences.setMockInitialValues({'reader_page_mode': 'paged'});
    root = await Directory.systemTemp.createTemp('legado-offline-');
    Hive.init(root.path);
    sources.resetForTest();
    await sources.upsertAll([_source]);
    service = _Service();
  });
  tearDown(() async {
    await WholeBookDownload.cancelAndClearAll();
    service.close();
    await cache.closeForTesting();
    await Hive.close();
    await root.delete(recursive: true);
  });

  test('分卷标题保留在目录中，正文请求使用原始章节和分页边界', () async {
    final catalogue = LegadoReaderCatalogue(_toc);
    expect(catalogue.chapters.map((c) => c.volumeName), ['上卷', '下卷', '下卷']);
    expect(catalogue.readerIndex(2), 1);
    final chapter = catalogue.chapters[1];
    expect(catalogue.tocIndex(chapter), 3);
    expect(catalogue.chapterFor(chapter.itemId), same(_toc[3]));
    expect(await catalogue.load(_source, _book, chapter, service), '缓存正文3');
    await sources.setEnabled(_source.bookSourceUrl, false);
    await expectLater(
      catalogue.load(_source, _book, chapter, service),
      throwsStateError,
    );
    await sources.remove(_source.bookSourceUrl);
    await expectLater(
      catalogue.load(_source, _book, chapter, service),
      throwsStateError,
    );
    expect(service.requests, [3]);
  });

  test('换源试读复用正文，清理时拦截迟到写入，禁用后仅导出缓存', () async {
    await LegadoReaderBridge.rememberBook(_source, _book);
    Future<bool> save(String text, ChapterCacheWriteToken token) =>
        LegadoReaderCatalogue.cacheVerifiedChapter(_book, _toc, 3, text, token);
    final stale = cache.writeToken(id);
    await cache.clear(bookId: id);
    expect(await save('过时正文', stale), isFalse);
    expect(await cache.cachedBook(id), isNull);
    await expectLater(
      save('第二章', cache.writeToken(id)),
      throwsA(isA<EmptyChapterException>()),
    );
    expect(await save('缓存正文', cache.writeToken(id)), isTrue);
    await cache.closeForTesting();
    await sources.setEnabled(_source.bookSourceUrl, false);
    final catalog = await BookExportSourceResolver.loadCatalog(
      item: LegadoReaderBridge.toShelfMediaItem(_source, _book),
      refreshDirectory: true,
    );
    expect(catalog.offlineFallback, isTrue);
    expect(catalog.chapters, hasLength(3));
    expect(catalog.cachedChapterIds, {_toc[3].chapterId});
    final saved = await catalog.chapterLoader(
      catalog.chapters[1],
      BackendRequest(),
    );
    expect(ChapterContent.fromCacheText(saved).legacyText, '缓存正文');
    await expectLater(
      catalog.chapterLoader(catalog.chapters.last, BackendRequest()),
      throwsStateError,
    );
  });

  testWidgets('自选范围补下载缺章，从当前和全本缓存复用已保存的正文', (tester) async {
    final memory = MemoryChapterCache();
    final paused = WholeBookDownload.start(
      cache: memory,
      book: CachedBook(
        id: 'shuqi:paused',
        title: '另一本书',
        chapters: LegadoReaderCatalogue(_toc).chapters,
      ),
      loader: (_) async => fail('正在操作其他书的缓存，不应启动已暂停任务'),
      startIndex: 0,
      count: 3,
    );
    WholeBookDownload.pause(paused.book.id);
    service.emptyOnce = true;
    await tester.binding.setSurfaceSize(const Size(412, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showLegadoCacheSheet(
                context,
                source: _source,
                book: _book,
                chapters: _toc,
                currentIndex: 3,
                service: service,
                cache: memory,
              ),
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    Future<void> press(String title) async {
      await tester.ensureVisible(find.text(title));
      await tester.tap(find.text(title));
      await tester.pumpAndSettle();
    }

    await press('打开');
    expect(find.textContaining('当前第 2 章'), findsOneWidget);
    final end = find.byKey(const ValueKey('legado-cache-end'));
    await tester.enterText(end, '1');
    await tester.pump();
    expect(find.textContaining('结束章不能小于起始章'), findsOneWidget);
    await tester.enterText(end, '2');
    await tester.pump();
    await press('缓存所选范围');
    expect(WholeBookDownload.taskForBook(id)!.value.incomplete, isTrue);
    await press('补下载缺章');
    expect(memory.pinned[id], {_toc[3].chapterId});
    await press('从当前章到末章');
    expect(memory.pinned[id], {_toc[3].chapterId, _toc[4].chapterId});
    await press('缓存全本');
    expect(memory.pinned[id], hasLength(3));
    expect(service.requests, [3, 3, 4, 1]);
    expect(WholeBookDownload.taskForBook(id)!.value.isCompleted, isTrue);
    expect(WholeBookDownload.taskForBook(paused.book.id), same(paused));
    expect(paused.value.paused, isTrue);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.binding.setSurfaceSize(const Size(320, 640));
    await tester.pumpAndSettle();
    final start = find.byKey(const ValueKey('legado-cache-start'));
    expect(tester.getRect(start).bottom, lessThan(tester.getRect(end).top));
    expect(tester.takeException(), isNull);
    await sources.setEnabled(_source.bookSourceUrl, false);
    await tester.pumpAndSettle();
    expect(find.text('缓存全本'), findsNothing);
    expect(find.textContaining('原书源已禁用或删除'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('普通阅读正文落盘后，原源禁用仍能从书架续读且不联网', (tester) async {
    await completeReaderIo(tester, () async {
      await LibraryStore.instance.init();
      await ShelfStore.instance.init();
      await LegadoReaderBridge.toggleShelf(_source, _book);
    });
    final item = LegadoReaderBridge.toShelfMediaItem(_source, _book);
    var online = true;
    await pumpReaderWidget(
      tester,
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Column(
              children: [
                TextButton(
                  onPressed: () => LegadoReaderBridge.openInMainReader(
                    context,
                    source: _source,
                    book: _book,
                    chapters: _toc,
                    startIndex: 3,
                    service: service,
                  ),
                  child: const Text('阅读'),
                ),
                TextButton(
                  onPressed: () => LegadoReaderBridge.openFromShelfOrHistory(
                    context,
                    item,
                    resume: true,
                    service: service,
                    connectivity: () async => (online: online, metered: false),
                  ),
                  child: const Text('书架续读'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    Future<void> read(String button) async {
      await tester.tap(find.text(button));
      final body = find.textContaining('缓存正文3', findRichText: true);
      final timer = Stopwatch()..start();
      while (body.evaluate().isEmpty &&
          timer.elapsed < const Duration(seconds: 10)) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      await pumpReaderAndSettle(tester);
      expect(body, findsWidgets);
      final reader = tester.widget<ReaderPage>(find.byType(ReaderPage));
      expect(reader.startIndex, 1);
      expect(reader.shelfItem?.source, _source.sourceKey);
    }

    await read('阅读');
    Navigator.of(tester.element(find.byType(ReaderPage))).pop();
    await pumpReaderAndSettle(tester);
    await completeReaderIo(tester, () async {
      await cache.closeForTesting();
      await sources.setEnabled(_source.bookSourceUrl, false);
      expect(await LegadoReaderBridge.savedChapterIndex(id, _toc), 3);
    });
    final before = service.requests.toList();
    await read('书架续读');
    expect(service.requests, before);
    expect(
      tester.widget<ReaderPage>(find.byType(ReaderPage)).canRefreshChapter,
      isFalse,
    );
    Navigator.of(tester.element(find.byType(ReaderPage))).pop();
    await pumpReaderAndSettle(tester);
    await sources.setEnabled(_source.bookSourceUrl, true);
    online = false;
    await read('书架续读');
    expect(service.requests, before);
    expect(
      tester.widget<ReaderPage>(find.byType(ReaderPage)).canRefreshChapter,
      isFalse,
    );
  });
}
