import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/pages/legado_book_pages.dart';
import 'package:fqapp/services/aggregated_novel_search.dart';
import 'package:fqapp/services/book_cover_preferences.dart';
import 'package:fqapp/services/chapter_cache_store.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_candidates.dart';
import 'package:fqapp/services/legado_cover_albums.dart';
import 'package:fqapp/services/legado_cover_search.dart';
import 'package:fqapp/services/legado_reader_bridge.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:fqapp/services/library_store.dart';
import 'package:fqapp/services/search_history_store.dart';
import 'package:fqapp/services/shelf_cover_store.dart';
import 'package:fqapp/services/shelf_store.dart';
import 'package:fqapp/widgets/detail/legado_cover_picker.dart';
import 'package:fqapp/widgets/shelf/shelf_cover_image.dart';

import 'support/fakes.dart' show completeReaderIo;

LegadoBookSource _source(
  String id, {
  String group = '中文',
  bool enabled = true,
  int type = 0,
}) => LegadoBookSource(
  bookSourceUrl: 'https://$id.example.test',
  bookSourceName: id,
  bookSourceGroup: group,
  bookSourceType: type,
  enabled: enabled,
  searchUrl: '/books?q={{key}}',
  ruleSearch: const LegadoSearchRule(bookList: '.row', coverUrl: 'img@src'),
  ruleToc: const LegadoTocRule(chapterList: 'li'),
  ruleContent: const LegadoContentRule(content: 'body'),
);

LegadoBookItem _book(
  LegadoBookSource source, {
  String title = '山河',
  String author = '林一',
  String cover = '',
  String path = '/book',
}) => LegadoBookItem(
  sourceUrl: source.sourceId,
  sourceName: source.bookSourceName,
  bookUrl: '${source.bookSourceUrl}$path',
  name: title,
  author: author,
  coverUrl: cover,
);

class _Service extends LegadoBookService {
  @override
  Future<LegadoBookItem> bookInfo(
    LegadoBookSource source,
    LegadoBookItem book,
  ) async => book;
  @override
  Future<List<LegadoChapterItem>> toc(
    LegadoBookSource source,
    LegadoBookItem book,
  ) async => const [LegadoChapterItem(index: 0, title: '序章', url: '/1')];
}

final _pixel = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

class _Picker extends ShelfCoverStore {
  @override
  Future<({Uint8List bytes, String extension})?> pickNormalizedCover() async =>
      (bytes: _pixel, extension: 'png');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final store = LegadoSourceStore.instance;
  final current = _source('current', group: '常用');
  final other = _source('other');
  const image = 'https://cdn.example.test/image.jpg';
  late Directory root;
  late LegadoCoverAlbums albums;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('legado-covers-');
    SharedPreferences.setMockInitialValues({});
    albums = LegadoCoverAlbums(supportDirectory: () async => root);
    store.resetForTest();
    await store.upsertAll([current, other]);
    await store.setActiveSource(current.sourceId);
  });

  tearDown(() async {
    await root.delete(recursive: true);
  });

  test('缓存可直接选图，按分组刷新并去重，不写换源候选或搜索历史', () async {
    final book = _book(current);
    const previous = 'https://cdn.example.test/old.jpg';
    await LegadoCandidates.save(book, [_book(other, cover: previous)]);
    await SearchHistoryStore.instance.add('原查询');
    await store.upsertAll([
      _source('same'),
      _source('wrong'),
      _source('invalid'),
      _source('failed'),
      _source('disabled', enabled: false),
      _source('audio', type: 1),
    ]);
    final calls = <String>[];
    final search = LegadoCoverSearch(
      book,
      search: AggregatedNovelSearchService(
        legadoCatalogLoader: () async => store.sources,
        legadoSearchLoader: (source, query) async {
          expect(query, book.name);
          calls.add(source.bookSourceName);
          return switch (source.bookSourceName) {
            'same' => [
              _book(source, title: '《山河》', author: '作者：林一', cover: '$image#x'),
            ],
            'wrong' => [
              _book(source, author: '其他', cover: '$image?w=1'),
              _book(source, title: '山河续', cover: '$image?w=2', path: '/2'),
              _book(source, author: '', cover: '$image?w=3', path: '/3'),
            ],
            'invalid' => [
              _book(source, cover: 'file:///bad.png'),
              _book(source, cover: 'https://name@example.test/a', path: '/2'),
            ],
            'failed' => throw StateError('离线'),
            _ => [_book(source, cover: image)],
          };
        },
      ),
    );
    await search.load();
    expect(calls, isEmpty);
    expect(search.visible(null).single.url, previous);
    expect(search.visible('常用'), isEmpty);
    final progress = <(int, int)>[];
    final failed = await search.refresh(
      group: '中文',
      cancellation: AggregatedNovelSearchCancellation(),
      progress: (done, total) => progress.add((done, total)),
    );
    expect(failed, 1);
    expect(progress.last, (5, 5));
    expect(
      calls,
      unorderedEquals(['other', 'same', 'wrong', 'invalid', 'failed']),
    );
    expect(search.visible('中文'), [(source: 'other', url: image)]);
    final reopened = LegadoCoverSearch(book);
    await reopened.load();
    expect(reopened.visible(null), search.visible(null));
    expect(store.activeSourceUrl, current.sourceId);
    expect((await LegadoCandidates.load(book)).last.coverUrl, previous);
    expect(await SearchHistoryStore.instance.load(), ['原查询']);
  });

  test('旧署名书籍搜封面只使用书名，过滤同名异作者并复用同一作品的结果', () async {
    final old = _book(
      current,
      title: '山河 作者：林一',
      author: '作者：林一 著',
      path: '/old',
    );
    final queries = <String>[];
    final lookup = LegadoCoverSearch(
      old,
      search: AggregatedNovelSearchService(
        legadoCatalogLoader: () async => [other],
        legadoSearchLoader: (source, query) async {
          queries.add(query);
          return [
            _book(source, author: '林二', path: '/wrong', cover: '$image?wrong'),
            _book(source, cover: image),
          ];
        },
      ),
    );
    await lookup.refresh(
      group: null,
      cancellation: AggregatedNovelSearchCancellation(),
      progress: (_, _) {},
    );
    expect(queries, ['山河']);
    expect(lookup.visible(null).single.url, image);
    final reopened = LegadoCoverSearch(_book(current, path: '/old'));
    await reopened.load();
    expect(reopened.visible(null).single.url, image);
  });

  test('仅详情有封面的普通列表不发请求，保留可直达详情的搜索源', () async {
    const detail = LegadoBookInfoRule(name: 'h1', coverUrl: 'img@src');
    final list = _source('list').copyWith(
      ruleSearch: const LegadoSearchRule(bookList: '.row'),
      ruleBookInfo: detail,
    );
    final direct = _source(
      'direct',
    ).copyWith(ruleSearch: const LegadoSearchRule(), ruleBookInfo: detail);
    final redirect = _source('redirect').copyWith(
      ruleSearch: list.ruleSearch,
      ruleBookInfo: detail,
      bookUrlPattern: '/book/.*',
    );
    final sources = [list, direct, redirect];
    await store.upsertAll(sources);
    final calls = <String>[];
    final search = LegadoCoverSearch(
      _book(current, path: '/direct'),
      search: AggregatedNovelSearchService(
        legadoCatalogLoader: () async => sources,
        legadoSearchLoader: (source, _) async {
          calls.add(source.bookSourceName);
          return [_book(source, cover: image)];
        },
      ),
    );
    await search.refresh(
      group: null,
      cancellation: AggregatedNovelSearchCancellation(),
      progress: (_, _) {},
    );
    expect(calls, unorderedEquals(['direct', 'redirect']));
    expect(search.visible(null).single.url, image);
  });

  test('作者未知不发请求，取消后迟到的书源不能替换封面', () async {
    final started = Completer<void>();
    final result = Completer<List<LegadoBookItem>>();
    final loader = AggregatedNovelSearchService(
      legadoCatalogLoader: () async => [other],
      legadoSearchLoader: (_, _) {
        started.complete();
        return result.future;
      },
    );
    final unknown = LegadoCoverSearch(
      _book(current, author: ''),
      search: loader,
    );
    expect(unknown.canMatch, isFalse);
    final cancel = AggregatedNovelSearchCancellation();
    await unknown.refresh(
      group: null,
      cancellation: cancel,
      progress: (_, _) {},
    );
    expect(started.isCompleted, isFalse);
    final book = _book(current, path: '/cancel');
    final search = LegadoCoverSearch(book, search: loader);
    final pending = search.refresh(
      group: null,
      cancellation: cancel,
      progress: (_, _) {},
    );
    await started.future;
    cancel.cancel();
    result.complete([_book(other, cover: image)]);
    await pending;
    expect(search.visible(null), isEmpty);
    final reopened = LegadoCoverSearch(book);
    await reopened.load();
    expect(reopened.visible(null), isEmpty);
  });

  test('相册可重命名、重开，同图去重，删除最后一份后保留已选的独立书架封面', () async {
    await albums.load();
    await albums.saveAlbum('收藏');
    await albums.saveAlbum('备选');
    final picked = (bytes: _pixel, extension: 'png');
    await albums.add('收藏', picked);
    await albums.add('备选', picked);
    await expectLater(albums.add('收藏', picked), throwsFormatException);
    await expectLater(
      albums.saveAlbum('收藏', previous: '备选'),
      throwsFormatException,
    );
    await albums.saveAlbum('风景', previous: '收藏');
    final reopen = LegadoCoverAlbums(supportDirectory: () async => root);
    await reopen.load();
    expect(reopen.albums, albums.albums);
    final name = reopen.albums['风景']!.single;
    final original = reopen.file(name);
    final selected = await reopen.select('风景', name);
    expect(selected.picked?.bytes, _pixel);
    expect(selected.picked?.bytes, isNot(same(_pixel)));
    final shelf = ShelfCoverStore(supportDirectory: () async => root);
    final saved = await shelf.saveNormalizedCover(
      contentKey: 'book',
      bytes: selected.picked!.bytes,
      extension: selected.picked!.extension,
      commit: (_) async {},
    );
    await reopen.remove('风景');
    expect(await original.exists(), isTrue);
    await reopen.remove('备选', image: name);
    expect(await original.exists(), isFalse);
    expect(await File(saved).readAsBytes(), _pixel);
    await albums.load();
    expect(albums.albums, {'备选': <String>[]});
    await expectLater(albums.select('备选', name), throwsFormatException);
    expect(() => albums.file('../cover.png'), throwsFormatException);
  });

  test('相册不接受无效输入，也不把损坏的副本送到书架', () async {
    await albums.load();
    await albums.saveAlbum('本地');
    await expectLater(
      albums.add('本地', (bytes: Uint8List(0), extension: 'png')),
      throwsFormatException,
    );
    await albums.add('本地', (bytes: _pixel, extension: 'png'));
    final name = albums.albums['本地']!.single;
    await albums.file(name).writeAsBytes([0]);
    await expectLater(albums.select('本地', name), throwsFormatException);
    await albums.remove('本地');
    expect(albums.albums, isEmpty);
  });

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  final choose = find.byKey(const Key('legado-cover-choice-0'));
  testWidgets('窄屏深色大字从详情选同书封面，关闭保留草稿，恢复不换源不改进度', (tester) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(320, 740);
    addTearDown(tester.view.reset);
    tester.platformDispatcher.textScaleFactorTestValue = 1.45;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final book = _book(current, path: '/detail');
    final service = _Service();
    final history = LibraryStore.instance;
    final item = LegadoReaderBridge.toShelfMediaItem(current, book);
    Hive.init(root.path);
    addTearDown(() async {
      service.close();
      await tester.pumpWidget(const SizedBox.shrink());
      await completeReaderIo(tester, () async {
        await ChapterCacheStore.instance.closeForTesting();
        await Hive.close();
      });
    });
    await completeReaderIo(tester, () async {
      await ShelfStore.instance.init();
      await history.init();
      await history.addHistory({
        'id': book.scopedBookId,
        'bookId': book.scopedBookId,
        'kind': 'book',
        'title': book.name,
        'chapterId': 'saved',
        'progress': .25,
        'time': DateTime.now().millisecondsSinceEpoch,
      });
    });
    final previous = await history.historyEntry(book.scopedBookId);
    expect(previous, isNotNull);
    await LegadoCandidates.save(book, [_book(other, cover: image)]);
    final settings = BookCoverPreferences(
      observeWifi: (_) => () {},
      lookupCached: (_) async => null,
    );
    addTearDown(settings.dispose);
    await settings.save(const BookCoverOptions(wifiOnly: true));
    await tester.pumpWidget(
      BookCoverScope(
        notifier: settings,
        child: MaterialApp(
          theme: ThemeData.dark(),
          home: LegadoBookDetailPage(
            source: current,
            book: book,
            service: service,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final cover = find.byKey(const Key('legado-detail-cover'));
    final browse = find.byKey(const Key('book-edit-browse-covers'));
    final save = find.byKey(const Key('book-edit-save'));
    await tap(tester, cover);
    await tap(tester, browse);
    await tap(tester, choose);
    await tap(tester, save);
    expect(find.text('加入书架后保存封面'), findsOneWidget);
    expect(
      tester.widget<ShelfCoverImage>(find.byType(ShelfCoverImage)).item.cover,
      image,
    );
    await tap(tester, cover);
    await tap(tester, browse);
    await tap(tester, find.byTooltip('关闭选图'));
    await tap(tester, save);
    expect(find.text('加入书架后保存封面'), findsOneWidget);
    await tap(tester, cover);
    await tap(tester, find.byKey(const Key('book-edit-clear-cover')));
    await tap(tester, save);
    expect(find.text('加入书架后保存封面'), findsNothing);
    expect(ShelfStore.instance.recordOf(item), isNull);
    expect(await history.historyEntry(book.scopedBookId), previous);
    expect(store.activeSourceUrl, current.sourceId);
    expect(tester.takeException(), isNull);
  });

  testWidgets('在选图页创建相册并导入本地封面，选图返回独立草稿', (tester) async {
    // The album tab stays busy while the naming dialog awaits user input.
    // Wait for the next control and let real file operations make progress.
    Future<void> waitFor(Finder control) async {
      final clock = Stopwatch()..start();
      while (control.evaluate().isEmpty &&
          clock.elapsed < const Duration(seconds: 10)) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(control, findsOneWidget);
      await tester.pump(const Duration(milliseconds: 350));
    }

    albums = LegadoCoverAlbums(supportDirectory: () async => root);
    final book = _book(current, author: '');
    ShelfCoverDraft? draft;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                draft = await showLegadoCoverPicker(
                  context,
                  book: book,
                  item: LegadoReaderBridge.toShelfMediaItem(current, book),
                  albums: albums,
                  picker: _Picker(),
                );
              },
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tap(tester, find.text('打开'));
    await tester.tap(find.text('我的相册'));
    final create = find.byTooltip('新建相册');
    await waitFor(create);
    await tester.tap(create);
    final field = find.byType(TextFormField);
    await waitFor(field);
    await tester.enterText(field, '相册一');
    await tester.tap(find.text('保存'));
    final add = find.byTooltip('添加图片');
    await waitFor(add);
    await tester.tap(add);
    await waitFor(choose);
    expect(albums.albums['相册一'], hasLength(1));
    await tester.tap(choose);
    await waitFor(find.text('打开').hitTestable());
    expect(draft?.picked?.bytes, _pixel);
    final reopened = LegadoCoverAlbums(supportDirectory: () async => root);
    await reopened.load();
    expect(reopened.albums, albums.albums);
    expect(tester.takeException(), isNull);
  });
}
