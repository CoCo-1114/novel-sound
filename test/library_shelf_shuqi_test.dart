import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

import 'package:fqapp/models/book_detail.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/models/novel_plugin_book_id.dart';
import 'package:fqapp/models/shelf_identity.dart';
import 'package:fqapp/pages/detail_page.dart';
import 'package:fqapp/pages/library_page.dart';
import 'package:fqapp/pages/reader_page.dart';
import 'package:fqapp/services/api_client.dart';
import 'package:fqapp/services/book_open_preferences.dart';
import 'package:fqapp/services/chapter_cache_store.dart';
import 'package:fqapp/services/chapter_text_formatter.dart';
import 'package:fqapp/services/connectivity_status.dart';
import 'package:fqapp/services/library_store.dart';
import 'package:fqapp/services/novel_plugins.dart';
import 'package:fqapp/services/shelf_store.dart';
import 'package:fqapp/services/shelf_view_store.dart';
import 'package:fqapp/widgets/shelf/book_collection_tiles.dart';

import 'support/fakes.dart';

/// 书旗与番茄同数字 id 并存：身份、打开路径、历史 / 缓存 / 更新检测互不串。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;

  setUp(() async {
    setSingleChapterPrefs({
      'shelfLayout': 'list',
      'book_open_direct_reader_shelf': true,
    });
    BookOpenPreferences.instance.resetForTest();
    ShelfViewStore.instance.resetForTest();
    directory = await Directory.systemTemp.createTemp('fqapp-shelf-shuqi-');
    Hive.init(directory.path);
    await LibraryStore.instance.init();
    await ShelfStore.instance.init();
  });

  tearDown(() async {
    BookOpenPreferences.instance.resetForTest();
    await Hive.close().timeout(
      const Duration(seconds: 10),
      onTimeout: () => const <void>[],
    );
    try {
      await directory.delete(recursive: true);
    } catch (_) {
      // Temp directory cleanup is noise.
    }
  });

  testWidgets('同数字 id 的番茄与书旗条目并存', (tester) async {
    await tester.binding.setSurfaceSize(const Size(400, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final fanqie = _item('123', title: '番茄书');
    final shuqi = _item('123', title: '书旗书', source: 'shuqi');
    await tester.runAsync(() async {
      await ShelfStore.instance.add(fanqie);
      await ShelfStore.instance.add(shuqi);
    });
    await tester.pumpWidget(_app());
    await tester.pumpAndSettle();

    expect(ShelfIdentity.contentKeyOf(fanqie), 'book:123');
    expect(ShelfIdentity.contentKeyOf(shuqi), 'shuqi/book:123');
    expect(ShelfStore.keyOf(shuqi), 'shelf_v1:shuqi/book:123');
    expect(novelBookCacheId(shuqi.source, shuqi.id), 'plugin:shuqi:123');
    expect(find.byKey(const ValueKey('shelf-book-book:123')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('shelf-book-shuqi/book:123')),
      findsOneWidget,
    );
    expect(find.text('番茄书'), findsWidgets);
    expect(find.text('书旗书'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('书旗条目打开自己的详情页', (tester) async {
    await tester.binding.setSurfaceSize(const Size(400, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final item = _item('123', title: '书旗书', source: 'shuqi');
    final source = _FakePluginSource(item);
    final registry = _FakePluginRegistry(item.source, source);
    addTearDown(registry.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                key: const Key('open-plugin-detail'),
                onPressed: () => openBookDetail(
                  context,
                  item,
                  allowAutoOpen: false,
                  cache: MemoryChapterCache(),
                  readerStore: MemoryReaderStore(),
                  connectivity: () async => (online: false, metered: false),
                  novelRegistry: registry,
                ),
                child: const Text('打开书旗详情'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('open-plugin-detail')));
    await tester.pumpAndSettle();

    final page = tester.widget<DetailPage>(find.byType(DetailPage));
    expect(page.item.id, '123');
    expect(page.item.source, 'shuqi');
    expect(page.bookSource, same(source));
    expect(source.detailIds, ['123']);
    expect(source.volumeIds, ['123']);
    expect(source.detailIds, isNot(contains('plugin:shuqi:123')));
    expect(source.volumeIds, isNot(contains('plugin:shuqi:123')));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('离线书旗从书架直读来源缓存并保留原书架元数据', (tester) async {
    await tester.binding.setSurfaceSize(const Size(400, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final item = _item('123', title: '书架书旗书', source: 'shuqi').copyWith(
      author: '书旗原作者',
      badge: '完结',
      intro: '书架保存的简介',
      categories: ['仙侠'],
    );
    await tester.runAsync(() => ShelfStore.instance.add(item));
    final cache = MemoryChapterCache();
    const pluginBookId = 'plugin:shuqi:123';
    final chapter = Chapter(itemId: '10', title: '书旗第一章', volumeName: '');
    await cache.saveBook(
      CachedBook(id: pluginBookId, title: '旧缓存标题', chapters: [chapter]),
    );
    await cache.write(
      bookId: pluginBookId,
      chapterId: '10',
      title: chapter.title,
      text: '只属于书旗的离线正文。',
    );
    // A raw ID collision must neither supply the chapter nor its progress.
    await cache.saveBook(
      CachedBook(
        id: '123',
        title: '同号番茄缓存',
        chapters: [Chapter(itemId: '99', title: '番茄章', volumeName: '')],
      ),
    );
    await cache.write(
      bookId: '123',
      chapterId: '99',
      title: '番茄章',
      text: '番茄正文',
    );
    final history = _CountingReaderStore()
      ..entries['123'] = {
        'id': '123',
        'kind': 'book',
        'chapterId': '99',
        'episode': 5,
      }
      ..entries[pluginBookId] = {
        'id': pluginBookId,
        'bookId': pluginBookId,
        'contentId': '123',
        'source': 'shuqi',
        'kind': 'book',
        'chapterId': '10',
        'episode': 0,
      };
    var directoryCalls = 0;
    await tester.pumpWidget(
      _app(
        cache: cache,
        readerStore: history,
        connectivity: () async => (online: false, metered: false),
        directoryLoader: (_) async {
          directoryCalls++;
          throw StateError('书旗离线入口不得取番茄目录');
        },
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('shelf-book-shuqi/book:123')));
    await tester.pumpAndSettle();

    final reader = tester.widget<ReaderPage>(find.byType(ReaderPage));
    expect(reader.bookId, pluginBookId);
    expect(reader.title, item.title);
    expect(reader.chapters.single.itemId, '10');
    expect(reader.startIndex, 0);
    expect(reader.localOnly, isTrue);
    expect(reader.readOfflineCache, isTrue);
    expect(reader.shelfItem!.toJson(), item.toJson());
    expect(reader.readerStore, same(history));
    expect(find.byType(DetailPage, skipOffstage: false), findsNothing);
    expect(directoryCalls, 0);
    expect(history.reads, greaterThan(0));
    expect(history.entries['123']!['chapterId'], '99');
    expect(history.entries[pluginBookId]!['source'], 'shuqi');
    expect(history.entries[pluginBookId]!['contentId'], '123');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    expect(history.readSeconds, 0, reason: '书旗进度保存，但仍不计入阅读时长');
    expect(tester.takeException(), isNull);
  });

  testWidgets('番茄与书旗历史进度按来源隔离', (tester) async {
    await tester.binding.setSurfaceSize(const Size(400, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.runAsync(() async {
      await ShelfStore.instance.add(_item('123', title: '番茄书'));
      await ShelfStore.instance.add(
        _item('123', title: '书旗书', source: 'shuqi'),
      );
      await LibraryStore.instance.addHistory({
        'id': '123',
        'kind': 'book',
        'title': '番茄书',
        'episode': 4,
        'chapterCount': 10,
        'progress': 0.5,
        'time': DateTime.now().millisecondsSinceEpoch,
      });
      await LibraryStore.instance.addHistory({
        'id': 'plugin:shuqi:123',
        'bookId': 'plugin:shuqi:123',
        'contentId': '123',
        'source': 'shuqi',
        'kind': 'book',
        'title': '书旗书',
        'episode': 1,
        'chapterCount': 10,
        'progress': 0.2,
        'time': DateTime.now().millisecondsSinceEpoch - 1,
      });
    });
    await tester.pumpWidget(_app());
    await tester.pumpAndSettle();

    final fanqie = tester.widget<ShelfNovelRow>(
      find.byKey(const ValueKey('shelf-book-book:123')),
    );
    final shuqi = tester.widget<ShelfNovelRow>(
      find.byKey(const ValueKey('shelf-book-shuqi/book:123')),
    );
    expect(fanqie.progress, '第5章 · 共10章');
    expect(shuqi.progress, '第2章 · 共10章');
    expect(find.text('第5章 · 共10章'), findsOneWidget);
    expect(find.text('第2章 · 共10章'), findsOneWidget);
  });

  testWidgets('更新检测只处理番茄书，书旗条目不会出现更新角标', (tester) async {
    await tester.binding.setSurfaceSize(const Size(400, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.runAsync(() async {
      await ShelfStore.instance.add(_item('123', title: '番茄书'));
      await ShelfStore.instance.add(
        _item('123', title: '书旗书', source: 'shuqi'),
      );
      await LibraryStore.instance.addHistory({
        'id': '123',
        'kind': 'book',
        'title': '番茄书',
        'episode': 1,
        'chapterCount': 2,
        'progress': 1.0,
      });
    });
    final cache = MemoryChapterCache();
    await cache.saveBook(
      CachedBook(
        id: '123',
        title: '番茄书',
        chapters: [
          Chapter(itemId: '1', title: '第一章', volumeName: ''),
          Chapter(itemId: '2', title: '第二章', volumeName: ''),
          Chapter(itemId: '3', title: '第三章', volumeName: ''),
        ],
      ),
    );
    await tester.pumpWidget(_app(cache: cache));
    await tester.pumpAndSettle();

    expect(find.text('更新'), findsOneWidget);
    final fanqie = tester.widget<ShelfNovelRow>(
      find.byKey(const ValueKey('shelf-book-book:123')),
    );
    final shuqi = tester.widget<ShelfNovelRow>(
      find.byKey(const ValueKey('shelf-book-shuqi/book:123')),
    );
    expect(fanqie.badge, '更新');
    expect(shuqi.badge, isNull);
  });

  testWidgets('已缓存来源筛选只命中番茄书', (tester) async {
    await tester.binding.setSurfaceSize(const Size(400, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.runAsync(() async {
      await ShelfStore.instance.add(_item('123', title: '番茄书'));
      await ShelfStore.instance.add(
        _item('123', title: '书旗书', source: 'shuqi'),
      );
    });
    final cache = _SummaryCache([
      CachedBookSummary(
        CachedBook(
          id: '123',
          title: '番茄书',
          chapters: [Chapter(itemId: '1', title: '第一章', volumeName: '')],
        ),
        const ChapterCacheStats(chapterCount: 1, byteCount: 100),
      ),
    ]);
    await tester.pumpWidget(_app(cache: cache));
    await tester.pumpAndSettle();
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    expect(
      tester
          .widget<ShelfNovelRow>(
            find.byKey(const ValueKey('shelf-book-book:123')),
          )
          .cached,
      isTrue,
      reason: '缓存扫描应已完成',
    );

    await tester.tap(find.byKey(const Key('shelf-filter')));
    await tester.pumpAndSettle();
    final cached = find.byKey(const ValueKey('shelf-filter-source-cached'));
    await tester.ensureVisible(cached);
    await tester.pumpAndSettle();
    await tester.tap(cached);
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('shelf-book-book:123')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('shelf-book-shuqi/book:123')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });
}

Widget _app({
  ChapterCache? cache,
  ReaderStore? readerStore,
  Future<ConnectivityView> Function()? connectivity,
  Future<List<Chapter>> Function(String)? directoryLoader,
}) => MaterialApp(
  home: LibraryPage(
    cacheStore: cache,
    readerStore: readerStore,
    connectivity: connectivity,
    directoryLoader: directoryLoader,
  ),
);

class _CountingReaderStore extends MemoryReaderStore {
  final Map<String, Map<String, dynamic>> entries = {};
  int reads = 0;
  int writes = 0;
  double readSeconds = 0;

  @override
  Future<Map<String, dynamic>?> historyEntry(String id) async {
    reads++;
    final entry = entries[id];
    return entry == null ? null : Map<String, dynamic>.from(entry);
  }

  @override
  Future<void> addHistory(Map<String, dynamic> entry) async {
    writes++;
    entries[entry['id'].toString()] = Map<String, dynamic>.from(entry);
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
    writes++;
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

  @override
  Future<void> accumulateReadTime(
    String bookId,
    String kind,
    double seconds, {
    DateTime? at,
  }) async {
    writes++;
    readSeconds += seconds;
  }
}

/// A `ChapterCacheStore` whose catalogue summary is already in memory, so the
/// page's scan completes inside the widget test's fake-async zone.
class _SummaryCache extends ChapterCacheStore {
  _SummaryCache(this.summaries);

  final List<CachedBookSummary> summaries;

  @override
  Future<List<CachedBookSummary>> books() async => summaries;
}

class _FakePluginRegistry extends NovelPluginRegistry {
  _FakePluginRegistry(String sourceId, this.fakeSource)
    : package = NovelPlugin.fromMetadata({
        'sourceId': sourceId,
        'name': '书旗小说',
        'version': '1.0.18',
        'publisher': 'test',
        'protocol': 'json-v1',
      });

  final NovelPlugin package;
  final NovelSource fakeSource;

  @override
  Future<void> load() async {}

  @override
  NovelPlugin? plugin(String id) => id == package.id ? package : null;

  @override
  NovelSource source(String id) {
    if (id != package.id) throw StateError('unexpected source: $id');
    return fakeSource;
  }
}

class _FakePluginSource implements NovelSource {
  _FakePluginSource(this.item);

  final MediaItem item;
  final List<String> detailIds = [];
  final List<String> volumeIds = [];

  @override
  Future<NovelSearchPage> search(String query, {String? cursor}) async =>
      (items: const <MediaItem>[], nextCursor: null);

  @override
  Future<MediaItem> book(String bookId) async => item;

  @override
  Future<List<Chapter>> directory(String bookId) async =>
      (await volumes(bookId)).expand((volume) => volume).toList();

  @override
  Future<ChapterContent> chapter(String bookId, Chapter chapter) async =>
      ChapterContent.fromPlainText('${chapter.title}\n书旗正文');

  @override
  Future<BookDetail> detail(String bookId) async {
    detailIds.add(bookId);
    return BookDetail(
      bookId: item.id,
      title: item.title,
      author: BookAuthor(name: item.author),
      abstract: item.intro,
      source: item.source,
    );
  }

  @override
  Future<List<List<Chapter>>> volumes(String bookId) async {
    volumeIds.add(bookId);
    return [
      [Chapter(itemId: '10', title: '书旗第一章', volumeName: '')],
    ];
  }

  @override
  ApiClient? get fullApi => null;

  @override
  NovelSourceCapabilities get optional => const NovelSourceCapabilities();

  @override
  void close() {}
}

MediaItem _item(
  String id, {
  String? title,
  String kind = 'book',
  String source = 'catalog',
}) => MediaItem(
  id: id,
  title: title ?? id,
  cover: '',
  author: '测试作者',
  badge: '',
  ep: '120',
  kind: kind,
  source: source,
);
