import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/pages/legado_book_pages.dart';
import 'package:fqapp/pages/reader_page.dart';
import 'package:fqapp/services/aggregated_novel_search.dart';
import 'package:fqapp/services/book_open_preferences.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_reader_bridge.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:fqapp/services/library_store.dart';
import 'package:fqapp/services/shelf_cover_store.dart';
import 'package:fqapp/services/shelf_store.dart';

import 'support/fakes.dart';

const _source = LegadoBookSource(
  bookSourceName: '书库',
  bookSourceUrl: 'https://books.example.test',
  searchUrl: '/search?q={{key}}',
  exploreUrl: '热读::/hot',
  ruleSearch: LegadoSearchRule(bookList: '.row'),
  ruleToc: LegadoTocRule(chapterList: 'li'),
  ruleContent: LegadoContentRule(content: 'body'),
);
const _book = LegadoBookItem(
  name: '山河有信',
  author: '张甲',
  bookUrl: 'https://books.example.test/book',
  sourceUrl: 'https://books.example.test',
  sourceName: '书库',
);
const _chapters = [
  LegadoChapterItem(index: 0, title: '一', url: '/1'),
  LegadoChapterItem(index: 1, title: '二', url: '/2'),
];

class _Service extends LegadoBookService {
  bool fail = false;
  @override
  Future<LegadoBookItem> bookInfo(
    LegadoBookSource source,
    LegadoBookItem book,
  ) async {
    if (fail) throw StateError('加载详情失败');
    return book;
  }

  @override
  Future<List<LegadoChapterItem>?> cachedToc(
    LegadoBookSource source,
    LegadoBookItem book,
  ) async => null;

  @override
  Future<List<LegadoChapterItem>> toc(
    LegadoBookSource source,
    LegadoBookItem book,
  ) async => _chapters;

  @override
  Future<LegadoChapterContent> content(
    LegadoBookSource source,
    LegadoBookItem book,
    LegadoChapterItem chapter,
  ) async => LegadoChapterContent(
    title: chapter.title,
    paragraphs: const ['重读正文。'],
    rawText: '重读正文。',
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDownAll(disposeReaderPortTestConfiguration);
  late Directory directory;
  late _Service service;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('fq-discovery-');
    Hive.init(directory.path);
    SharedPreferences.setMockInitialValues({});
    await LibraryStore.instance.init();
    await ShelfStore.instance.init();
    BookOpenPreferences.instance.resetForTest();
    LegadoSourceStore.instance.resetForTest();
    await LegadoSourceStore.instance.upsertAll([_source]);
    service = _Service();
  });
  tearDown(() async {
    service.close();
    await directory.delete(recursive: true);
  });

  const retries = {
    '作者冲突 200 同页重试 403': 403,
    '作者冲突 200 同页重试 503': 503,
    '作者冲突 200 同页重试 200 原作者': 200,
    '作者冲突 200 同页重试 200 缺作者': 200,
  };
  for (final mode in [
    '独立目录',
    '同址目录',
    '作者冲突',
    '作者冲突 403',
    '作者冲突 200',
    '作者冲突 200 canReName',
    ...retries.keys,
    '书架别名',
    'canReName',
    '拒绝访问',
    '登录检查失败',
  ]) {
    testWidgets('列表详情核对已存书籍和进度 · $mode', (tester) async {
      await prepareReaderPortTestConfiguration(tester, localBookUpdates: true);
      final rename = mode == 'canReName';
      final success = rename || mode.startsWith('作者冲突 200');
      final retryStatus = retries[mode];
      final recovered = mode.endsWith('原作者');
      await BookOpenPreferences.instance.setDiscoverDirectReader(!rename);
      final loginFailure = mode == '登录检查失败';
      final source = _source.copyWith(
        loginCheckJs: loginFailure
            ? 'result.body() === "invalid" ? null : result'
            : 'result',
        ruleBookInfo: LegadoBookInfoRule(
          tocUrl: '.toc@href',
          name: 'h1@text',
          author: '.author@text',
          intro: '.intro@text',
          canReName: mode.endsWith('canReName') ? '1' : '',
        ),
        ruleToc: const LegadoTocRule(
          chapterList: 'li',
          chapterName: 'a@text',
          chapterUrl: 'a@href',
        ),
      );
      await LegadoSourceStore.instance.upsertAll([source]);
      final same = mode == '同址目录';
      final denied = mode == '拒绝访问' || mode == '作者冲突 403';
      final conflict = mode.startsWith('作者冲突');
      final saved = _book.copyWith(
        intro: '在架版本的完整简介',
        lastChapter: same || denied ? '' : '二',
        tocUrl: same || denied ? '' : '${source.sourceId}/toc',
      );
      // A 200 response can reveal an author missing from the list.
      final other = _book.copyWith(author: '另一位作者');
      final listed = !conflict
          ? _book
          : !success
          ? other
          : LegadoBookItem(
              sourceUrl: _book.sourceUrl,
              sourceName: _book.sourceName,
              bookUrl: _book.bookUrl,
              name: _book.name,
            );
      final requests = <String>[];
      final pending = mode == '作者冲突 200' ? Completer<void>() : null;
      final api = LegadoBookService(
        tocCacheDirectoryProvider: () async => null,
        client: MockClient((request) async {
          requests.add(request.url.path);
          if (requests.length == 1 ||
              (conflict && requests.length == 2) ||
              (success && request.url.path == '/toc')) {
            return http.Response(
              '<li><a href="/1">One</a></li><li><a href="/2">Two</a></li>',
              200,
            );
          }
          if (success) {
            if (pending != null) await pending.future;
            final retry = retryStatus != null && requests.length == 4;
            if (retry && retryStatus != 200) {
              return http.Response('', retryStatus);
            }
            final author = retry
                ? (recovered ? saved.author : '')
                : rename
                ? '张甲本名'
                : other.author;
            return http.Response(
              '<h1>${rename ? '山河有信（修订版）' : _book.name}</h1>'
              '<span class="author">$author</span>'
              '<div class="intro">${retry && recovered ? saved.intro : '新详情'}</div>'
              '<a class="toc" href="/toc">目录</a>',
              200,
              headers: {'content-type': 'text/html; charset=utf-8'},
            );
          }
          if (loginFailure) return http.Response('invalid', 200);
          return http.Response('', denied ? 403 : 503);
        }),
      );
      addTearDown(api.close);
      final toc = await api.toc(source, saved);
      expect(toc, hasLength(2));
      // A recycled URL can have two cached catalogues with the same chapter
      // links. The shelf history belongs only to the saved author.
      if (conflict) expect(await api.toc(source, listed), hasLength(2));
      expect(await LegadoReaderBridge.rememberBook(source, saved), isTrue);
      final shelf = ShelfStore.instance;
      final item = LegadoReaderBridge.toShelfMediaItem(source, saved);
      final image = File('${directory.path}/mine.png');
      await completeReaderIo(tester, () async {
        if (conflict) {
          await image.writeAsBytes(
            base64Decode(
              'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
            ),
          );
        }
        await shelf.add(item);
        if (mode == '书架别名' || conflict) {
          final record = shelf.recordOf(item)!;
          await shelf.updateRecord(
            record.copyWith(
              item: mode == '书架别名'
                  ? item.copyWith(title: '我的书名', author: '我的署名')
                  : item.copyWith(cover: image.path),
              editedFields: mode == '书架别名' ? {'title', 'author'} : {'cover'},
            ),
          );
        }
        await LibraryStore.instance.addHistory({
          'id': saved.scopedBookId,
          'bookId': saved.scopedBookId,
          'kind': 'book',
          'title': saved.name,
          'chapterId': toc.last.chapterId,
          'episode': 1,
          'progress': .5,
          'time': DateTime.now().millisecondsSinceEpoch,
        });
      });
      final original = shelf.recordOf(item)!;
      final history = await LibraryStore.instance.historyEntry(item.id);
      expect(history?['chapterId'], toc.last.chapterId);
      await tester.pumpWidget(
        MaterialApp(
          home: same
              ? Scaffold(
                  body: LegadoSourceHomeBody(
                    source: source,
                    exploreLoader: (_, _) async => [listed],
                    detailService: api,
                  ),
                )
              : LegadoSearchPage(
                  initialQuery: '山河',
                  initialSource: source,
                  detailService: api,
                  searchService: AggregatedNovelSearchService(
                    legadoCatalogLoader: () async => [source],
                    legadoSearchLoader: (_, _) async => [listed],
                  ),
                ),
        ),
      );
      await tester.pumpAndSettle();
      // A custom cover's placeholder can repeat the title before the row.
      await tester.tap(find.text(listed.name).last);
      final cover = find.byKey(const Key('legado-detail-cover'));
      final coverInput = find.byKey(const Key('book-edit-cover-input'));
      if (pending != null) {
        try {
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          expect(requests, ['/toc', '/book', '/book']);
          await tester.tap(find.text('已在书架'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          expect(shelf.recordOf(item)?.addedAt, original.addedAt);
          await tester.tap(cover);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          expect(coverInput, findsNothing);
          expect(shelf.editedCoverOf(item), image.path);
        } finally {
          pending.complete();
        }
      }
      await pumpReaderAndSettle(tester);
      expect(find.byType(LegadoBookDetailPage), findsOneWidget);
      expect(find.byType(ReaderPage), findsNothing);
      if (!rename) {
        expect(requests, [
          same || denied ? '/book' : '/toc',
          if (conflict) '/book',
          '/book',
        ]);
      }
      final shelfAction = find.text('书架版本不同');
      if (retryStatus != null) {
        expect(shelfAction, findsOneWidget);
        await tester.tap(find.text('目录'));
        await pumpReaderAndSettle(tester);
        await tester.tap(find.text('重试'));
        await pumpReaderAndSettle(tester);
        expect(requests.take(4), ['/toc', '/book', '/book', '/book']);
        expect(find.byType(ReaderPage), findsNothing);
        await tester.tap(find.text('简介'));
        await pumpReaderAndSettle(tester);
        if (recovered) {
          expect(shelfAction, findsNothing);
          expect(find.text('目录 · 共 2 章'), findsOneWidget);
          expect(find.text('继续阅读 · 第2章'), findsOneWidget);
          expect(shelf.editedCoverOf(item), image.path);
        } else {
          expect(requests, hasLength(4));
          expect(shelfAction, findsOneWidget);
          if (retryStatus != 200) {
            expect(find.textContaining('$retryStatus'), findsWidgets);
          }
          expect(find.text('目录 · 共 2 章'), findsNothing);
          expect(find.text('开始阅读'), findsNothing);
          expect(find.text(saved.intro), findsNothing);
        }
      }
      if (conflict && !recovered) {
        expect(shelfAction, findsOneWidget);
        expect(find.text('已在书架'), findsNothing);
        await tester.ensureVisible(shelfAction);
        await tester.tap(shelfAction);
        await pumpReaderAndSettle(tester);
        expect(shelf.recordOf(item)?.addedAt, original.addedAt);
        await tester.ensureVisible(cover);
        await tester.tap(cover);
        await pumpReaderAndSettle(tester);
        expect(coverInput, findsNothing);
        await expectLater(
          LegadoReaderBridge.toggleShelf(source, other),
          throwsFormatException,
        );
        await expectLater(
          LegadoReaderBridge.saveShelfCover(
            LegadoReaderBridge.toShelfMediaItem(source, other),
            const ShelfCoverDraft.link('https://books.example.test/other.jpg'),
            original: original,
          ),
          throwsFormatException,
        );
        expect(shelf.recordOf(item)?.addedAt, original.addedAt);
        expect(shelf.editedCoverOf(item), image.path);
        expect(await LibraryStore.instance.historyEntry(item.id), history);
        expect(await LegadoReaderBridge.savedChapterIndex(item.id, toc), 1);
        expect(find.text('继续阅读 · 第2章'), findsNothing);
      } else {
        expect(find.text('已在书架'), findsOneWidget);
      }
      final remembered = await LegadoReaderBridge.loadRememberedBook(
        saved.scopedBookId,
      );
      expect(remembered?.author, rename ? '张甲本名' : saved.author);
      expect(remembered?.name, rename ? '山河有信（修订版）' : saved.name);
      if (!rename) expect(remembered?.intro, saved.intro);
      expect(remembered?.tocUrl, saved.tocUrl);
      if (mode == '书架别名') {
        expect(shelf.recordOf(item)?.item.title, '我的书名');
        expect(shelf.recordOf(item)?.item.author, '我的署名');
      }
      if (success) {
        if (rename) expect(find.text('继续阅读 · 第2章'), findsOneWidget);
      } else if (conflict || denied || loginFailure) {
        final message = loginFailure
            ? '登录检查未返回有效响应'
            : denied
            ? '403'
            : '503';
        expect(find.textContaining(message), findsWidgets);
        expect(find.text('继续阅读 · 第2章'), findsNothing);
      } else {
        expect(find.text(saved.intro), findsOneWidget);
        expect(find.text('继续阅读 · 第2章'), findsOneWidget);
      }
      expect(tester.takeException(), isNull);
    });
  }

  for (final (search, mode) in [
    (true, '继续'),
    (false, '继续'),
    (true, '无进度'),
    (false, '进度失效'),
    (true, '偏好关闭'),
    (false, '加载失败'),
    (true, '手动详情'),
    (false, '手动详情'),
  ]) {
    testWidgets('${search ? "社区搜索" : "发现"} • $mode', (tester) async {
      await BookOpenPreferences.instance.setDiscoverDirectReader(
        mode != '偏好关闭',
      );
      if (mode != '无进度') {
        await completeReaderIo(
          tester,
          () => LibraryStore.instance.addHistory({
            'id': _book.scopedBookId,
            'bookId': _book.scopedBookId,
            'kind': 'book',
            'title': _book.name,
            'chapterId': mode == '进度失效' ? 'removed' : _chapters.last.chapterId,
            'episode': 1,
            'progress': .5,
            'time': DateTime.now().millisecondsSinceEpoch,
          }),
        );
      }
      service.fail = mode == '加载失败';
      // Opening ReaderPage starts lazy bookmark and underline reads. Drain
      // these queues in the widget zone before closing Hive on Windows.
      await prepareReaderPortTestConfiguration(tester, localBookUpdates: true);
      await tester.pumpWidget(
        MaterialApp(
          home: search
              ? LegadoSearchPage(
                  initialQuery: '山河',
                  initialSource: _source,
                  detailService: service,
                  searchService: AggregatedNovelSearchService(
                    legadoCatalogLoader: () async => [_source],
                    legadoSearchLoader: (_, _) async => [_book],
                  ),
                )
              : Scaffold(
                  body: LegadoSourceHomeBody(
                    source: _source,
                    exploreLoader: (_, _) async => [_book],
                    detailService: service,
                  ),
                ),
        ),
      );
      await tester.pumpAndSettle();
      final target = mode == '手动详情'
          ? find.byTooltip('查看详情')
          : find.text(_book.name);
      await tester.ensureVisible(target);
      await tester.tap(target);
      await pumpReaderAndSettle(tester);
      if (mode == '继续') {
        final reader = tester.widget<ReaderPage>(find.byType(ReaderPage));
        expect(reader.bookId, _book.scopedBookId);
        expect(reader.startIndex, 1);
      } else {
        expect(find.byType(LegadoBookDetailPage), findsOneWidget);
        expect(find.byType(ReaderPage), findsNothing);
        if (mode == '加载失败') {
          expect(find.textContaining('加载详情失败'), findsWidgets);
        } else if (mode == '无进度' || mode == '进度失效') {
          expect(find.text('开始阅读'), findsOneWidget);
        } else {
          expect(find.text('继续阅读 · 第2章'), findsOneWidget);
        }
      }
      expect(tester.takeException(), isNull);
    });
  }
}
