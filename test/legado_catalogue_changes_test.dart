import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/chapter_cache_store.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_reader_bridge.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:fqapp/services/legado_updates.dart';
import 'package:fqapp/services/library_store.dart';

import 'support/fakes.dart' show MemoryChapterCache;

const _host = 'https://updates.test';
const _source = LegadoBookSource(
  bookSourceUrl: _host,
  bookSourceName: '书站',
  ruleToc: LegadoTocRule(
    chapterList: r'$.rows',
    chapterName: r'$.title',
    chapterUrl: r'$.url',
    isVolume: r'$.volume',
  ),
  ruleContent: LegadoContentRule(content: 'main'),
);
const _book = LegadoBookItem(
  sourceUrl: _host,
  sourceName: '书站',
  bookUrl: '$_host/book',
  name: '山河',
);

String _id(String path) =>
    LegadoChapterItem(index: 0, title: '', url: '$_host/$path').chapterId;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final store = LegadoSourceStore.instance;
  final item = LegadoReaderBridge.toShelfMediaItem(_source, _book);
  late LegadoBookService service;
  late ChapterCache cache;
  late List<(String, String)> rows;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    store.resetForTest();
    await store.upsertAll([_source]);
    await LegadoReaderBridge.rememberBook(_source, _book);
    cache = MemoryChapterCache();
    service = LegadoBookService(
      client: MockClient((request) async {
        expect(request.url.path, '/book');
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'rows': [
                for (final (title, path) in rows)
                  {'title': title, 'url': '/$path', 'volume': path.isEmpty},
              ],
            }),
          ),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
      tocCacheDirectoryProvider: () async => null,
    );
  });
  tearDown(() {
    service.close();
    store.resetForTest();
  });

  Future<LegadoUpdateResult> check(List<(String, String)> next) async {
    rows = next;
    final results = <LegadoUpdateResult>[];
    await LegadoUpdates(service: service).check(
      [item],
      cache: cache,
      isCurrent: (_) => true,
      onUpdated: (_, _) {},
      onResult: results.add,
    );
    expect(results.single.error, isNull);
    return results.single;
  }

  test('部分改址不报新章，同次真实插章和追加章仍可识别，下一次不重复', () async {
    await check([('甲', 'a'), ('乙', 'b'), ('丙', 'c')]);
    final revised = [
      ('甲', 'a'),
      ('插章', 'x'),
      ('乙', 'b2'),
      ('丙', 'c'),
      ('新章', 'd'),
    ];
    final result = await check(revised);
    expect(result.added, [_id('x'), _id('d')]);
    expect(result.notice, isNotNull);
    final next = await check(revised);
    expect(next.added, isEmpty);
    expect(next.notice, isNull);
  });

  test('同名且重复的改址无法确认，不猜测旧章对应哪个新 ID', () async {
    await check([('同名', 'a'), ('同名', 'b')]);
    final result = await check([('同名', 'a'), ('同名', 'b1'), ('同名', 'b2')]);
    expect(result.added, isEmpty);
    expect(result.notice, isNotNull);
  });

  test('原 ID 都保留时，同名新插章仍算新增，重排、改名和分卷不重复计数', () async {
    await check([('甲', 'a'), ('乙', 'b')]);
    final result = await check([
      ('上卷', ''),
      ('乙改名', 'b'),
      ('甲', 'x'),
      ('下卷', ''),
      ('甲', 'a'),
    ]);
    expect(result.added, [_id('x')]);
    expect(result.notice, isNull);
    final saved = (await cache.savedCatalogue(item.id))!;
    expect(saved.chapters.map((row) => row.volumeName), ['上卷', '上卷', '下卷']);
  });

  test('改名和改址同时发生时仅报告稳定区间内的插章，全量换址重建基线', () async {
    await check([('甲', 'a'), ('乙', 'b'), ('丙', 'c'), ('丁', 'd')]);
    final result = await check([
      ('甲', 'a'),
      ('改名', 'b2'),
      ('丙', 'c'),
      ('插章', 'x'),
      ('丁', 'd'),
    ]);
    expect(result.added, [_id('x')]);
    expect(result.notice, isNotNull);
    final reset = await check([('甲', 'a3'), ('乙', 'b3')]);
    expect(reset.baselineMissing, isTrue);
    expect(reset.added, isEmpty);
    expect(reset.notice, isNotNull);
  });

  test('旧章受离线保护期间逐次识别新章，旧地址恢复后合回普通目录', () async {
    await check([('甲', 'a'), ('乙', 'b')]);
    await cache.write(
      bookId: item.id,
      chapterId: _id('b'),
      title: '乙',
      text: '离线正文',
    );
    final first = [('甲', 'a'), ('乙', 'b2'), ('丙', 'c')];
    final result = await check(first);
    expect(result.notice, contains('离线目录'));
    expect(result.added, [_id('c')]);
    expect(result.canCacheAdded, isFalse);
    expect((await check(first)).added, isEmpty);
    final second = [...first, ('丁', 'd')];
    expect((await check(second)).added, [_id('d')]);
    expect((await check(second)).added, isEmpty);
    final offline = (await cache.savedCatalogue(item.id))!;
    expect(offline.chapters.map((c) => c.itemId), [_id('a'), _id('b')]);
    final merged = await check([
      ('甲', 'a'),
      ('乙', 'b'),
      ('丙', 'c'),
      ('丁', 'd'),
      ('戊', 'e'),
    ]);
    expect(merged.added, [_id('e')]);
    expect(merged.canCacheAdded, isTrue);
    final saved = (await cache.savedCatalogue(item.id))!;
    expect(saved.chapters, hasLength(5));
    expect(saved.updateBaseline, isNull);
  });

  test('被改址章节已有离线正文时，重启后旧目录、正文和进度仍可取用', () async {
    final root = await Directory.systemTemp.createTemp('legado-rewrite-');
    Hive.init(root.path);
    final disk = ChapterCacheStore.instance;
    cache = disk;
    final history = LibraryStore.instance;
    addTearDown(() async {
      await disk.closeForTesting();
      await Hive.close();
      await root.delete(recursive: true);
    });
    await history.init();
    await check([('甲', 'a'), ('乙', 'b')]);
    await disk.write(
      bookId: item.id,
      chapterId: _id('b'),
      title: '乙',
      text: '原有正文',
      pinned: true,
    );
    await history.addHistory({
      'id': item.id,
      'bookId': item.id,
      'kind': 'book',
      'title': item.title,
      'source': item.source,
      'chapterId': _id('b'),
      'episode': 1,
      'progress': .45,
    });
    final result = await check([('甲', 'a'), ('乙', 'b2')]);
    expect(result.notice, contains('离线目录'));
    expect(result.added, isEmpty);
    final revised = [('甲', 'a'), ('乙', 'b2'), ('丙', 'c')];
    expect((await check(revised)).added, [_id('c')]);
    await disk.closeForTesting();
    final saved = (await disk.cachedBook(item.id))!;
    expect(saved.chapters.last.itemId, _id('b'));
    expect(saved.updateBaseline!.last.itemId, _id('c'));
    expect((await check(revised)).added, isEmpty);
    expect(await disk.read(bookId: item.id, chapterId: _id('b')), '原有正文');
    expect(await disk.read(bookId: item.id, chapterId: _id('b2')), isNull);
    final progress = await history.historyEntry(item.id);
    expect(progress!['chapterId'], _id('b'));
    expect(progress['progress'], .45);
  });

  test('新目录比查更多出一章，正文入库前旧阅读器回写也不能丢掉这一章', () async {
    final root = await Directory.systemTemp.createTemp('legado-overlap-');
    Hive.init(root.path);
    final disk = ChapterCacheStore.instance;
    cache = disk;
    addTearDown(() async {
      await disk.closeForTesting();
      await Hive.close();
      await root.delete(recursive: true);
    });
    await check([('甲', 'a'), ('乙', 'b')]);
    final original = (await disk.savedCatalogue(item.id))!;
    await disk.write(
      bookId: item.id,
      chapterId: _id('b'),
      title: '乙',
      text: '旧址正文',
      pinned: true,
    );
    final revised = [('甲', 'a'), ('乙', 'b2'), ('丙', 'c')];
    expect((await check(revised)).added, [_id('c')]);
    rows = [...revised, ('丁', 'd')];
    final chapters = LegadoReaderBridge.readerChaptersOf(
      await service.refreshToc(_source, _book),
    );
    final token = disk.writeToken(item.id);
    final online = CachedBook(
      id: item.id,
      title: item.title,
      chapters: chapters,
    );
    expect(await disk.saveBookIfCurrent(online, token: token), isTrue);
    await disk.saveBook(original);
    expect(
      await disk.writeIfCurrent(
        token: token,
        bookId: item.id,
        chapterId: _id('d'),
        title: '丁',
        text: '尚未查更的新正文',
      ),
      isTrue,
    );
    await disk.closeForTesting();
    final saved = (await disk.cachedBook(item.id))!;
    expect(saved.chapters.map((c) => c.itemId), [
      _id('a'),
      _id('b'),
      _id('b2'),
      _id('c'),
      _id('d'),
    ]);
    expect(saved.updateBaseline!.last.itemId, _id('c'));
    expect(await disk.read(bookId: item.id, chapterId: _id('d')), '尚未查更的新正文');
    expect((await check(rows)).added, [_id('d')]);
    expect((await check(rows)).added, isEmpty);
  });

  test('查更后在线阅读新章再重启，旧离线章节和新正文都可达，恢复原址才解除保护', () async {
    final root = await Directory.systemTemp.createTemp(
      'legado-read-after-update-',
    );
    Hive.init(root.path);
    final disk = ChapterCacheStore.instance;
    cache = disk;
    addTearDown(() async {
      await disk.closeForTesting();
      await Hive.close();
      await root.delete(recursive: true);
    });
    await check([('甲', 'a'), ('乙', 'b')]);
    final original = (await disk.savedCatalogue(item.id))!;
    await disk.write(
      bookId: item.id,
      chapterId: _id('b'),
      title: '乙',
      text: '旧址正文',
      pinned: true,
    );
    final revised = [('甲', 'a'), ('乙', 'b2'), ('下卷', ''), ('丙', 'c')];
    expect((await check(revised)).added, [_id('c')]);
    final paused = (await disk.savedCatalogue(item.id))!;
    expect(paused.updateBaseline![1].itemId, _id('b2'));
    expect(paused.chapters, hasLength(2));
    // An already-open reader can still finish writing the original directory.
    await disk.saveBook(original);
    expect((await check(revised)).added, isEmpty);

    // The reader commits its online directory before writing a cache miss.
    final chapters = LegadoReaderBridge.readerChaptersOf(
      await service.toc(_source, _book),
    );
    final token = disk.writeToken(item.id);
    final online = CachedBook(
      id: item.id,
      title: item.title,
      chapters: chapters,
    );
    expect(await disk.saveBookIfCurrent(online, token: token), isTrue);
    await disk.saveBook(original);
    expect(
      await disk.writeIfCurrent(
        token: token,
        bookId: item.id,
        chapterId: chapters.last.itemId,
        title: chapters.last.title,
        text: '新章正文',
      ),
      isTrue,
    );
    await disk.closeForTesting();
    final offline = (await disk.cachedBook(item.id))!;
    final ids = offline.chapters.map((c) => c.itemId);
    expect(ids.take(2), [_id('a'), _id('b')]);
    expect(ids, contains(_id('c')));
    expect(ids.toSet(), hasLength(ids.length));
    expect(
      offline.chapters.singleWhere((c) => c.itemId == _id('c')).volumeName,
      '下卷',
    );
    expect(offline.updateBaseline!.map((c) => c.itemId), [
      _id('a'),
      _id('b2'),
      _id('c'),
    ]);
    expect(await disk.cachedChapterIds(item.id), {_id('b'), _id('c')});
    expect(await disk.read(bookId: item.id, chapterId: _id('b')), '旧址正文');
    expect(await disk.read(bookId: item.id, chapterId: _id('b2')), isNull);
    expect(await disk.read(bookId: item.id, chapterId: _id('c')), '新章正文');
    expect((await check(revised)).added, isEmpty);
    // A later check itself retires the uncached b2 link.
    final movedAgain = [('甲', 'a'), ('乙', 'b3'), ('丙', 'c')];
    expect((await check(movedAgain)).added, isEmpty);
    await disk.closeForTesting();
    expect((await disk.cachedBook(item.id))!.chapters.map((c) => c.itemId), [
      _id('a'),
      _id('b'),
      _id('c'),
    ]);
    // Resume uses a new token, even though the paused task holds an older
    // baseline and a directory without c.
    expect(
      await disk.saveBookIfCurrent(paused, token: disk.writeToken(item.id)),
      isTrue,
    );
    await disk.closeForTesting();
    final resumed = (await disk.cachedBook(item.id))!;
    expect(resumed.chapters.map((c) => c.itemId), [
      _id('a'),
      _id('b'),
      _id('c'),
    ]);
    expect(resumed.updateBaseline!.map((c) => c.itemId), [
      _id('a'),
      _id('b3'),
      _id('c'),
    ]);
    expect(await disk.read(bookId: item.id, chapterId: _id('c')), '新章正文');
    final stale = disk.writeToken(item.id);
    await disk.saveBook(original);
    expect(await disk.saveCheckedBookIfCurrent(online, token: stale), isFalse);
    expect((await disk.savedCatalogue(item.id))!.updateBaseline, isNotNull);
    final restored = await check([
      ('甲', 'a'),
      ('乙', 'b'),
      ('丙', 'c'),
      ('丁', 'd'),
    ]);
    expect(restored.added, [_id('d')]);
    expect(restored.canCacheAdded, isTrue);
    await disk.saveBook(paused);
    await disk.closeForTesting();
    final saved = (await disk.cachedBook(item.id))!;
    expect(saved.updateBaseline, isNull);
    expect(saved.chapters.map((c) => c.itemId), [
      _id('a'),
      _id('b'),
      _id('c'),
      _id('d'),
    ]);
  });
}
