import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/book_detail.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/models/novel_plugin_book_id.dart';
import 'package:fqapp/pages/cached_book_reader.dart';
import 'package:fqapp/pages/cached_books_page.dart';
import 'package:fqapp/pages/reader_page.dart';
import 'package:fqapp/services/api_client.dart';
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/services/book_txt_export.dart';
import 'package:fqapp/services/chapter_cache_store.dart';
import 'package:fqapp/services/chapter_text_formatter.dart';
import 'package:fqapp/services/novel_plugins.dart';

import 'support/app_ui_host.dart';
import 'support/fakes.dart';

final _first = Chapter(itemId: '10', title: '第一章', volumeName: '');
final _second = Chapter(itemId: '20', title: '第二章', volumeName: '');
final _pluginBookId = novelBookCacheId('shuqi', '34078');
final _book = CachedBook(
  id: _pluginBookId,
  title: '书旗缓存书',
  chapters: [_first, _second],
);
final _item = MediaItem(
  id: '34078',
  title: '书旗书架标题',
  cover: '',
  author: '书旗作者',
  badge: '',
  ep: '',
  kind: 'book',
  source: 'shuqi',
);

Future<_CacheStore> _cache() async {
  final cache = _CacheStore();
  await cache.saveBook(_book);
  await cache.write(
    bookId: _book.id,
    chapterId: _first.itemId,
    title: _first.title,
    text: ChapterContent.fromPlainText('第一章\n书旗缓存正文').toCacheText(),
  );
  return cache;
}

void main() {
  setUp(
    () => SharedPreferences.setMockInitialValues({
      'reader_scroll_chapter_mode': 'replace',
    }),
  );

  test('plugin cache identity accepts one valid source and content ID', () {
    expect(novelBookCacheId('shuqi', '34078'), 'plugin:shuqi:34078');
    expect(novelBookCacheId('fanqie', '34078'), 'plugin:fanqie:34078');
    expect(parseNovelPluginBookId('plugin:shuqi:34078'), (
      source: 'shuqi',
      bookId: '34078',
    ));
    expect(parseNovelPluginBookId('34078'), isNull);
    expect(parseNovelPluginBookId('plugin:shuqi:'), isNull);
    expect(parseNovelPluginBookId('plugin:shuqi:abc'), (
      source: 'shuqi',
      bookId: 'abc',
    ));
    expect(parseNovelPluginBookId('plugin:shuqi:bad/id'), isNull);
    expect(parseNovelPluginBookId('plugin:shuqi:34078:10'), isNull);
    expect(parseNovelPluginBookId('plugin:catalog:34078'), isNull);
  });

  testWidgets(
    'malformed plugin cache IDs cannot open or export through another source',
    (tester) async {
      final cache = _CacheStore();
      final invalid = CachedBook(
        id: 'plugin:shuqi:34078:10',
        title: '无效缓存',
        chapters: [_first],
      );
      await cache.saveBook(invalid);
      await cache.write(
        bookId: invalid.id,
        chapterId: '10',
        title: '第一章',
        text: '缓存正文',
      );
      final sink = _Sink();
      var fallbackCalls = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: CachedBooksPage(
            cacheStore: cache,
            exportSink: sink,
            exportSourceDirectoryLoader: (_, _) async {
              fallbackCalls++;
              return [_first];
            },
            exportSourceChapterLoader: (_, _, _) async {
              fallbackCalls++;
              return '不应请求';
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('cached_book_export_plugin:shuqi:34078:10')),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('书源缓存标识无效'), findsOneWidget);
      expect(fallbackCalls, 0);
      expect(sink.texts, isEmpty);
      final context = tester.element(find.byType(CachedBooksPage));
      await expectLater(
        openCachedBook(context, book: invalid, cache: cache.memory),
        throwsStateError,
      );
      expect(find.byType(ReaderPage), findsNothing);
    },
  );

  test('offline shelf lookup separates numeric IDs by source', () async {
    final cache = await _cache();
    final fanqieId = novelBookCacheId('fanqie', '34078');
    await cache.saveBook(
      CachedBook(id: fanqieId, title: '同号番茄书', chapters: [_second]),
    );
    await cache.write(
      bookId: fanqieId,
      chapterId: '20',
      title: '番茄章',
      text: '番茄正文',
    );

    final shuqi = await cachedBookForOfflineOpen(
      _item,
      cache: cache.memory,
      connectivity: (online: false, metered: false),
    );
    expect(shuqi!.id, _pluginBookId);
    expect(shuqi.title, _item.title);
    expect(shuqi.chapters.first.itemId, '10');
    final fanqie = await cachedBookForOfflineOpen(
      _item.copyWith(source: 'fanqie'),
      cache: cache.memory,
      connectivity: (online: false, metered: false),
    );
    expect(fanqie!.id, fanqieId);
    expect(fanqie.chapters.single.itemId, '20');
    expect(
      await cachedBookForOfflineOpen(
        _item,
        cache: cache.memory,
        connectivity: (online: true, metered: false),
      ),
      isNull,
    );
  });

  testWidgets(
    'cached opening saves and restores scoped plugin history without leakage',
    (tester) async {
      final cache = await _cache();
      final history = _CountingHistory();
      history.entries['34078'] = {
        'id': '34078',
        'kind': 'book',
        'chapterId': '20',
        'title': '同号番茄书',
      };
      bool? opened;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                opened = await openCachedBook(
                  context,
                  book: _book,
                  cache: cache.memory,
                  readerStore: history,
                );
              },
              child: const Text('打开缓存'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开缓存'));
      await tester.pumpAndSettle();
      final reader = tester.widget<ReaderPage>(find.byType(ReaderPage));
      expect(reader.bookId, _pluginBookId);
      expect(reader.startIndex, 0);
      expect(reader.localOnly, isTrue);
      expect(reader.readOfflineCache, isTrue);
      expect(reader.chapterCache, same(cache.memory));
      expect(reader.shelfItem!.id, '34078');
      expect(reader.shelfItem!.source, 'shuqi');
      expect(reader.shelfItem!.kind, 'book');
      expect(reader.readerStore, same(history));
      expect(history.readIds, isNotEmpty);
      expect(history.readIds, everyElement(_pluginBookId));
      expect(history.entries['34078']!['chapterId'], '20');
      expect(history.entries[_pluginBookId]!['id'], _pluginBookId);
      expect(history.entries[_pluginBookId]!['bookId'], _pluginBookId);
      expect(history.entries[_pluginBookId]!['contentId'], '34078');
      expect(history.entries[_pluginBookId]!['source'], 'shuqi');
      expect(history.entries[_pluginBookId]!['chapterId'], '10');
      expect(history.seconds, 0);
      // This offline entry never falls back to another source on a missing
      // chapter.
      await expectLater(
        reader.chapterLoader!(_second),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('此章节未缓存，请联网后从书源详情打开'),
          ),
        ),
      );
      Navigator.of(tester.element(find.byType(ReaderPage))).pop();
      await tester.pumpAndSettle();
      expect(opened, isTrue);

      await cache.write(
        bookId: _book.id,
        chapterId: _second.itemId,
        title: _second.title,
        text: ChapterContent.fromPlainText('第二章\n书旗缓存正文').toCacheText(),
      );
      history.entries[_pluginBookId] = {
        ...history.entries[_pluginBookId]!,
        'chapterId': '20',
        'episode': 1,
      };
      opened = null;
      await tester.tap(find.text('打开缓存'));
      await tester.pumpAndSettle();
      final restored = tester.widget<ReaderPage>(find.byType(ReaderPage));
      expect(restored.bookId, _pluginBookId);
      expect(restored.startIndex, 1);
      expect(restored.readerStore, same(history));
      expect(history.entries['34078']!['chapterId'], '20');
      expect(history.seconds, 0);
      Navigator.of(tester.element(find.byType(ReaderPage))).pop();
      await tester.pumpAndSettle();
      expect(opened, isTrue);
    },
  );

  testWidgets(
    'recent plugin opening requires scoped history and refreshes with scoped ID',
    (tester) async {
      final history = _CountingHistory();
      history.entries['34078'] = {
        'id': '34078',
        'kind': 'book',
        'chapterId': '10',
        'title': '同号番茄书',
      };
      final cache = await _cache();
      final directoryIds = <String>[];
      final source = _FakePluginSource();
      bool? opened;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                opened = await openRecentBook(
                  context,
                  _item,
                  cache: cache.memory,
                  readerStore: history,
                  bookSource: source,
                  directoryLoader: (id) async {
                    directoryIds.add(id);
                    return [_first, _second];
                  },
                );
              },
              child: const Text('最近阅读'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('最近阅读'));
      await tester.pumpAndSettle();
      expect(opened, isFalse);
      expect(history.readIds, [_pluginBookId]);
      expect(history.entries['34078']!['chapterId'], '10');
      expect(history.entries.containsKey(_pluginBookId), isFalse);
      expect(directoryIds, isEmpty);
      expect(find.byType(ReaderPage), findsNothing);

      await cache.write(
        bookId: _book.id,
        chapterId: _second.itemId,
        title: _second.title,
        text: ChapterContent.fromPlainText('第二章\n书旗缓存正文').toCacheText(),
      );
      history.entries[_pluginBookId] = {
        'id': _pluginBookId,
        'bookId': _pluginBookId,
        'contentId': '34078',
        'source': 'shuqi',
        'kind': 'book',
        'chapterId': '20',
        'title': '书旗缓存书',
      };
      await tester.tap(find.text('最近阅读'));
      await tester.pumpAndSettle();
      final reader = tester.widget<ReaderPage>(find.byType(ReaderPage));
      expect(reader.bookId, _pluginBookId);
      expect(reader.sourceBookId, '34078');
      expect(reader.startIndex, 1);
      expect(reader.shelfItem!.id, '34078');
      expect(reader.shelfItem!.source, 'shuqi');
      expect(reader.localOnly, isFalse);
      expect(reader.readOfflineCache, isFalse);
      expect(history.readIds, isNotEmpty);
      expect(history.readIds, everyElement(_pluginBookId));
      expect(history.entries['34078']!['chapterId'], '10');
      expect(history.seconds, 0);
      expect(directoryIds, [_pluginBookId]);
      Navigator.of(tester.element(find.byType(ReaderPage))).pop();
      await tester.pumpAndSettle();
      expect(opened, isTrue);
    },
  );

  for (final style in AppThemeStyle.values) {
    testWidgets(
      '${style.name} cache management labels source and deletes only plugin',
      (tester) async {
        final cache = await _cache();
        final fanqieId = novelBookCacheId('fanqie', '34078');
        await cache.saveBook(
          CachedBook(id: fanqieId, title: '同号番茄书', chapters: [_first]),
        );
        await cache.write(
          bookId: fanqieId,
          chapterId: '10',
          title: '番茄章',
          text: '番茄正文',
        );
        final styleStore = AppThemeStyleStore()..value = style;
        addTearDown(styleStore.dispose);
        await tester.pumpWidget(
          AppUiHost(
            store: styleStore,
            home: CachedBooksPage(
              cacheStore: cache,
              readerStore: MemoryReaderStore(),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('shuqi · 1/2 章'), findsOneWidget);
        expect(find.textContaining('fanqie · 1/1 章'), findsOneWidget);
        expect(find.textContaining('已缓存 2 本 · 共 2 章'), findsOneWidget);
        await tester.tap(find.byTooltip('删除《书旗缓存书》缓存'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('删除').last);
        await tester.pumpAndSettle();
        expect(cache.clearedIds, [_pluginBookId]);
        expect(cache.memory.content[fanqieId]!['10'], '番茄正文');
        expect(find.text('书旗缓存书'), findsNothing);
        expect(find.text('同号番茄书'), findsOneWidget);
        expect(find.textContaining('已缓存 1 本 · 共 1 章'), findsOneWidget);
      },
    );
  }

  testWidgets(
    'plugin whole-book export reuses cache and fetches fresh chapters only from Shuqi',
    (tester) async {
      final cache = await _cache();
      final sink = _Sink();
      final requests = <String>[];
      var fallbackCalls = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: CachedBooksPage(
            cacheStore: cache,
            exportSink: sink,
            exportDirectoryLoader: (_) async {
              fallbackCalls++;
              throw StateError('wrong source');
            },
            exportChapterLoader: (_) async {
              fallbackCalls++;
              throw StateError('wrong source');
            },
            exportSourceDirectoryLoader: (source, bookId) async {
              requests.add('toc:$source:$bookId');
              return [_first, _second];
            },
            exportSourceChapterLoader: (source, bookId, chapter) async {
              requests.add('chapter:$source:$bookId:${chapter.itemId}');
              return '书旗新章正文';
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('cached_book_export_plugin:shuqi:34078')),
      );
      await tester.pumpAndSettle();
      expect(fallbackCalls, 0);
      expect(requests, ['toc:shuqi:34078', 'chapter:shuqi:34078:20']);
      expect(sink.texts, ['# 第一章\n书旗缓存正文\n\n# 第二章\n书旗新章正文\n\n']);
      expect(await cache.cachedChapterIds(_book.id), {'10'});
      expect(find.textContaining('已导出《书旗缓存书》2 章'), findsOneWidget);
    },
  );

  testWidgets(
    'plugin cancellation during a cache read never starts a later network fetch',
    (tester) async {
      final cache = await _cache();
      final gate = Completer<String?>();
      cache.pendingRead = gate.future;
      final sink = _Sink();
      var chapterCalls = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: CachedBooksPage(
            cacheStore: cache,
            exportSink: sink,
            exportSourceDirectoryLoader: (_, _) async => [_first, _second],
            exportSourceChapterLoader: (_, _, _) async {
              chapterCalls++;
              return '不应请求';
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      final button = find.byKey(
        const Key('cached_book_export_plugin:shuqi:34078'),
      );
      await tester.tap(button);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(find.byTooltip('取消导出'), findsOneWidget);
      await tester.tap(button);
      await tester.pump();
      gate.complete(null);
      await tester.pumpAndSettle();
      expect(chapterCalls, 0);
      expect(sink.texts, isEmpty);
      expect(find.textContaining('已取消导出'), findsOneWidget);
      expect(await cache.cachedChapterIds(_book.id), {'10'});
    },
  );

  testWidgets(
    'plugin directory failure does not fall back to a cached-only or other-source export',
    (tester) async {
      final cache = await _cache();
      final sink = _Sink();
      var fallbackCalls = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: CachedBooksPage(
            cacheStore: cache,
            exportSink: sink,
            exportDirectoryLoader: (_) async {
              fallbackCalls++;
              return [_first];
            },
            exportSourceDirectoryLoader: (_, _) async =>
                throw StateError('offline'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('cached_book_export_plugin:shuqi:34078')),
      );
      await tester.pumpAndSettle();
      expect(fallbackCalls, 0);
      expect(sink.texts, isEmpty);
      expect(find.textContaining('目录获取失败'), findsOneWidget);
    },
  );
}

class _CountingHistory extends MemoryReaderStore {
  int reads = 0;
  final readIds = <String>[];
  final entries = <String, Map<String, dynamic>>{};

  @override
  Future<Map<String, dynamic>?> historyEntry(String id) async {
    reads++;
    readIds.add(id);
    final value = entries[id];
    return value == null ? null : Map<String, dynamic>.from(value);
  }

  @override
  Future<void> addHistory(Map<String, dynamic> value) async {
    final id = value['id']?.toString() ?? '';
    if (id.isNotEmpty) entries[id] = Map<String, dynamic>.from(value);
  }

  @override
  Future<void> updateProgress(
    String id,
    int episode,
    double progress, {
    String? chapterId,
    double? position,
    double? maxScroll,
  }) async {
    entries[id] = {
      ...?entries[id],
      'id': id,
      'episode': episode,
      'progress': progress,
      'chapterId': ?chapterId,
      'position': ?position,
      'maxScroll': ?maxScroll,
    };
  }
}

class _Sink implements TxtSink {
  final texts = <String>[];

  @override
  Future<ExportTarget> saveText({
    required String fileName,
    required String text,
  }) async {
    texts.add(text);
    return ExportTarget(path: '/Download/$fileName', isPublic: true);
  }
}

class _CacheStore extends ChapterCacheStore {
  final memory = MemoryChapterCache();
  final clearedIds = <String?>[];
  Future<String?>? pendingRead;

  @override
  Future<String?> read({required String bookId, required String chapterId}) =>
      pendingRead ?? memory.read(bookId: bookId, chapterId: chapterId);

  @override
  Future<void> write({
    required String bookId,
    required String chapterId,
    required String title,
    required String text,
    bool pinned = false,
  }) => memory.write(
    bookId: bookId,
    chapterId: chapterId,
    title: title,
    text: text,
    pinned: pinned,
  );

  @override
  Future<void> saveBook(CachedBook book) => memory.saveBook(book);

  @override
  Future<Set<String>> cachedChapterIds(String bookId) =>
      memory.cachedChapterIds(bookId);

  @override
  Future<List<CachedBookSummary>> books() async => [
    for (final book in memory.catalogs.values)
      if (memory.content[book.id]?.isNotEmpty ?? false)
        CachedBookSummary(
          book,
          ChapterCacheStats(
            chapterCount: memory.content[book.id]!.length,
            byteCount: 30,
          ),
        ),
  ];

  @override
  Future<void> clear({String? bookId}) async {
    clearedIds.add(bookId);
    if (bookId == null) {
      memory.content.clear();
      memory.catalogs.clear();
    } else {
      memory.content.remove(bookId);
      memory.catalogs.remove(bookId);
    }
    changes.value++;
  }
}

class _FakePluginSource implements NovelSource {
  @override
  Future<MediaItem> book(String bookId) async => _item;

  @override
  Future<ChapterContent> chapter(String bookId, Chapter chapter) async =>
      ChapterContent.fromPlainText('${chapter.title}\n正文');

  @override
  void close() {}

  @override
  Future<List<Chapter>> directory(String bookId) async => [_first, _second];

  @override
  Future<BookDetail> detail(String bookId) async => BookDetail(
    bookId: bookId,
    title: _item.title,
    author: BookAuthor(name: _item.author),
  );

  @override
  ApiClient? get fullApi => null;

  @override
  NovelSourceCapabilities get optional => const NovelSourceCapabilities();

  @override
  Future<NovelSearchPage> search(String query, {String? cursor}) async =>
      (items: <MediaItem>[], nextCursor: null);

  @override
  Future<List<List<Chapter>>> volumes(String bookId) async => [
    await directory(bookId),
  ];
}
