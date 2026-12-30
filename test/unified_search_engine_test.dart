import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/services/aggregated_novel_search.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/plugin_manager.dart';
import 'package:fqapp/services/reader_content_config.dart';
import 'package:fqapp/services/search_source_health.dart';

class _LoopbackHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)..findProxy = (_) => 'DIRECT';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ReaderChineseConverter.loadTableForTest(1, '雲=云\n風=风\n書=书\n羅=罗');
    ReaderChineseConverter.loadTableForTest(2, '云=雲\n风=風\n书=書\n罗=羅');
  });
  tearDown(ReaderChineseConverter.resetForTest);

  test('指定来源通过本地 HTTP 解析真实规则，只在未命中时简繁补搜', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final seen = <String>[];
    server.listen((request) async {
      await request.drain<void>();
      final query = request.uri.queryParameters['q'] ?? '';
      seen.add(query);
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode({
          'rows': [
            if (query == '雲') {'title': '雲海', 'url': '/book/1', 'author': '林一'},
          ],
        }),
      );
      await request.response.close();
    });
    final source = LegadoBookSource(
      bookSourceUrl: 'http://127.0.0.1:${server.port}',
      bookSourceName: '本地规则',
      enabled: true,
      searchUrl: '/search?q={{key}}',
      ruleSearch: const LegadoSearchRule(
        bookList: r'$.rows',
        name: r'$.title',
        bookUrl: r'$.url',
        author: r'$.author',
      ),
    );
    final books = HttpOverrides.runWithHttpOverrides(
      LegadoBookService.new,
      _LoopbackHttp(),
    );
    addTearDown(books.close);
    final health = SearchSourceHealthStore();
    final service = AggregatedNovelSearchService(
      legadoCatalogLoader: () async => [source],
      legadoSearchLoader: (source, query) => books.search(source, query),
      healthStore: health,
    );
    final id = 'legado:${source.sourceId}';
    final response = await service.searchInScope(
      '云',
      sourceIds: {id},
      searchVariants: true,
    );
    expect(response.failures, isEmpty);
    expect(seen, ['云', '雲']);
    expect(response.entries.single.title, '雲海');
    expect(response.entries.single.author, '林一');
    expect(response.entries.single.scopeId, id);
    final restored = SearchSourceHealthStore();
    await restored.load();
    expect(restored[id]?.preferredScript, 'traditional');
  });

  test('empty or stale scope never queries unrelated providers', () async {
    var catalogs = 0;
    var requests = 0;
    final service = AggregatedNovelSearchService(
      pluginCatalogLoader: () async {
        catalogs++;
        return [_plugin('p')];
      },
      legadoCatalogLoader: () async {
        catalogs++;
        return [_source('a')];
      },
      shuqiSearchLoader: (_) async {
        requests++;
        return {'data': []};
      },
      pluginSearchLoader: (_, _) async {
        requests++;
        return [];
      },
      legadoSearchLoader: (_, _) async {
        requests++;
        return [];
      },
      healthStore: SearchSourceHealthStore(),
    );
    expect((await service.searchInScope('云', sourceIds: {})).entries, isEmpty);
    expect(catalogs, 0);
    await service.searchInScope('云', sourceIds: {'plugin:missing'});
    expect(catalogs, 1);
    expect(requests, 0);
  });

  test(
    'source IDs are namespaced, official plugins remain independent of Fanqie',
    () async {
      final source = _source('a');
      final calls = <String>[];
      final service = AggregatedNovelSearchService(
        pluginCatalogLoader: () async => [
          _plugin(source.sourceId, official: true),
        ],
        legadoCatalogLoader: () async => [source],
        pluginSearchLoader: (_, _) async {
          calls.add('plugin');
          return [_pluginBook('book')];
        },
        legadoSearchLoader: (s, _) async {
          calls.add('legado');
          return [_book(s, '云')];
        },
        shuqiSearchLoader: (_) async {
          calls.add('shuqi');
          return {'data': []};
        },
        fanqieSearchLoader: (_, _) async {
          calls.add('fanqie');
          return [_media('book')];
        },
        healthStore: SearchSourceHealthStore(),
      );
      final plugin = await service.searchInScope(
        '云',
        sourceIds: {'plugin:${source.sourceId}'},
        searchVariants: false,
      );
      expect(calls, ['plugin']);
      expect(plugin.entries.single.scopeId, 'plugin:${source.sourceId}');
      expect(
        plugin.entries.single.kind,
        AggregatedNovelSourceKind.officialPlugin,
      );
      calls.clear();
      final native = await service.searchInScope(
        '云',
        sourceIds: {'fanqie'},
        searchVariants: false,
      );
      expect(calls, ['fanqie']);
      expect(native.entries.single.scopeId, 'fanqie');
      expect(native.entries.single.identityKey, 'fanqie:book:shared');
      calls.clear();
      await service.searchInScope(
        '云',
        sourceIds: {'legado:${source.sourceId}'},
        searchVariants: false,
      );
      expect(calls, ['legado']);
    },
  );

  test(
    'injected legacy service and search retain their offline provider contract',
    () async {
      final service = AggregatedNovelSearchService(
        pluginCatalogLoader: () async => [],
        legadoCatalogLoader: () async => [],
        shuqiSearchLoader: (_) async => {'data': []},
        healthStore: SearchSourceHealthStore(),
      );
      final scoped = await service.searchInScope('Island');
      expect(scoped.statuses.single.scopeId, 'shuqi');
      expect(scoped.statuses.single.state, NovelSourceSearchState.empty);
      final native = await service.searchInScope(
        'Island',
        sourceIds: {'fanqie'},
      );
      expect(native.entries, isEmpty);
      expect(native.statuses, isEmpty);
      final legacy = await service.search('Island');
      expect(legacy.entries, isEmpty);
    },
  );

  test(
    'all includes native Fanqie, Shuqi, official plugin and selected text sources',
    () async {
      final service = AggregatedNovelSearchService(
        pluginCatalogLoader: () async => [
          _plugin('official', official: true),
          _plugin('third'),
        ],
        legadoCatalogLoader: () async => [_source('a')],
        fanqieSearchLoader: (_, _) async => [_media('audio')],
        shuqiSearchLoader: (_) async => {'data': []},
        pluginSearchLoader: (_, _) async => [_pluginBook('book')],
        legadoSearchLoader: (s, q) async => [_book(s, q)],
        healthStore: SearchSourceHealthStore(),
      );
      final result = await service.searchInScope('Island');
      expect(result.statuses.map((s) => s.scopeId).toSet(), {
        'fanqie',
        'shuqi',
        'plugin:official',
        'plugin:third',
        'legado:${_source('a').sourceId}',
      });
      expect(result.entries, hasLength(4));
      expect(
        result.entries.firstWhere((e) => e.scopeId == 'fanqie').contentKind,
        'audio',
      );
      expect(result.entries.map((e) => e.identityKey).toSet(), hasLength(4));
    },
  );

  test(
    'alternate script runs after first scan and only for empty or unrelated results',
    () async {
      final a = _source('a');
      final b = _source('b');
      final bad = _source('bad');
      final calls = <String>[];
      final service = AggregatedNovelSearchService(
        maxConcurrentSources: 1,
        legadoCatalogLoader: () async => [a, b, bad],
        legadoSearchLoader: (s, q) async {
          calls.add('${s.bookSourceName}:$q');
          if (s == bad) throw StateError('需要登录');
          return s == a || q == '雲羅' ? [_book(s, q)] : [];
        },
        healthStore: SearchSourceHealthStore(),
      );
      final batches = <String>[];
      final result = await service.searchInScope(
        '云罗',
        sourceIds: {
          'legado:${a.sourceId}',
          'legado:${b.sourceId}',
          'legado:${bad.sourceId}',
        },
        onProgress: (_, _, added, _) =>
            batches.addAll(added.map((e) => e.identityKey)),
      );
      expect(calls, ['a:云罗', 'b:云罗', 'bad:云罗', 'b:雲羅']);
      expect(result.entries, hasLength(2));
      expect(result.failures.single.sourceLabel, 'bad');
      expect(
        result.statuses.singleWhere((s) => s.sourceLabel == 'b').alternateQuery,
        isTrue,
      );
      expect(batches.toSet(), hasLength(batches.length));
      expect(groupNovelSearchCandidates(result.entries), hasLength(1));
      expect(
        result.entries.map((e) => e.exactMatchRank('雲羅')),
        everyElement(0),
      );
    },
  );

  test(
    'alternate spelling preference survives store reload without retaining keywords',
    () async {
      final source = _source('a');
      final first = SearchSourceHealthStore();
      final calls = <String>[];
      AggregatedNovelSearchService create(SearchSourceHealthStore health) =>
          AggregatedNovelSearchService(
            legadoCatalogLoader: () async => [source],
            legadoSearchLoader: (s, q) async {
              calls.add(q);
              return q == '雲羅' ? [_book(s, q)] : [];
            },
            healthStore: health,
          );
      await create(
        first,
      ).searchInScope('云罗', sourceIds: {'legado:${source.sourceId}'});
      expect(calls, ['云罗', '雲羅']);
      final next = SearchSourceHealthStore();
      calls.clear();
      await create(
        next,
      ).searchInScope('云罗', sourceIds: {'legado:${source.sourceId}'});
      expect(calls, ['雲羅']);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('search.sourceHealth.v1'), isNot(contains('云罗')));
      expect(prefs.getString('search.sourceHealth.v1'), isNot(contains('雲羅')));
    },
  );

  for (final match in <String?>['云羅', '云罗', '雲羅', null]) {
    test('混排简繁保留原词并按需补搜到 $match，不重复来源统计', () async {
      final source = _source('mixed');
      final id = 'legado:${source.sourceId}';
      final health = SearchSourceHealthStore();
      final calls = <String>[];
      final progress = <(int, int, int)>[];
      final elapsed = <Duration>[];
      final service = AggregatedNovelSearchService(
        legadoCatalogLoader: () async => [source],
        legadoSearchLoader: (source, query) async {
          calls.add(query);
          return query == match ? [_book(source, query)] : [];
        },
        healthStore: health,
      );
      final result = await service.searchInScope(
        '云羅',
        sourceIds: {id},
        onSourceStatus: (status) {
          if (status.state == NovelSourceSearchState.success ||
              status.state == NovelSourceSearchState.empty) {
            elapsed.add(status.elapsed);
          }
        },
        onProgress: (done, total, _, failed) =>
            progress.add((done, total, failed)),
      );
      expect(calls, switch (match) {
        '云羅' => ['云羅'],
        '云罗' => ['云羅', '云罗'],
        _ => ['云羅', '云罗', '雲羅'],
      });
      expect(calls.toSet(), hasLength(calls.length));
      expect(result.failures, isEmpty);
      expect(result.entries, hasLength(match == null ? 0 : 1));
      expect(result.statuses, hasLength(1));
      final status = result.statuses.single;
      expect(status.scopeId, id);
      expect(status.resultCount, result.entries.length);
      expect(
        status.state,
        match == null
            ? NovelSourceSearchState.empty
            : NovelSourceSearchState.success,
      );
      expect(status.alternateQuery, match != '云羅');
      expect(elapsed, hasLength(calls.length));
      for (var i = 1; i < elapsed.length; i++) {
        expect(elapsed[i], greaterThanOrEqualTo(elapsed[i - 1]));
      }
      expect(
        progress.every((p) => p.$2 == 1 && p.$1 <= 1 && p.$3 == 0),
        isTrue,
      );
      expect(progress.last, (1, 1, 0));
      expect(health[id]!.preferredScript, switch (match) {
        '云罗' => 'simplified',
        '雲羅' => 'traditional',
        _ => null,
      });
    });
  }

  test('混排查询沿用来源字形偏好，未命中时仍能查找精确原词', () async {
    final source = _source('preferred');
    final id = 'legado:${source.sourceId}';
    final health = SearchSourceHealthStore();
    await health.load();
    health.observe(
      id,
      elapsed: const Duration(milliseconds: 1),
      failed: false,
      preferredScript: 'traditional',
    );
    final calls = <String>[];
    final service = AggregatedNovelSearchService(
      legadoCatalogLoader: () async => [source],
      legadoSearchLoader: (source, query) async {
        calls.add(query);
        return query == '云羅' ? [_book(source, query)] : [];
      },
      healthStore: health,
    );
    final result = await service.searchInScope('云羅', sourceIds: {id});
    expect(calls, ['雲羅', '云羅']);
    expect(result.entries.single.title, '云羅');
    expect(health[id]!.preferredScript, 'traditional');
  });

  test('混排查询补搜时取消，不启动第三次请求或接收迟到结果', () async {
    final source = _source('cancel-mixed');
    final pending = Completer<List<LegadoBookItem>>();
    final started = Completer<void>();
    final calls = <String>[];
    final cancellation = AggregatedNovelSearchCancellation();
    final service = AggregatedNovelSearchService(
      legadoCatalogLoader: () async => [source],
      legadoSearchLoader: (_, query) {
        calls.add(query);
        if (query == '云罗') {
          started.complete();
          return pending.future;
        }
        return Future.value([]);
      },
      healthStore: SearchSourceHealthStore(),
    );
    final task = service.searchInScope(
      '云羅',
      sourceIds: {'legado:${source.sourceId}'},
      cancellation: cancellation,
    );
    await started.future;
    cancellation.cancel();
    final result = await task;
    expect(calls, ['云羅', '云罗']);
    expect(result.entries, isEmpty);
    expect(result.statuses.single.state, NovelSourceSearchState.cancelled);
    expect(service.activeProviderRequests, 1);
    pending.complete([_book(source, '迟到结果')]);
    await Future<void>.delayed(Duration.zero);
    expect(calls, ['云羅', '云罗']);
    expect(result.entries, isEmpty);
    expect(service.activeProviderRequests, 0);
  });

  test('混排多轮补搜按来源结果身份去重，失败源不再补搜', () async {
    final source = _source('dedup-mixed');
    final failed = _source('failed-mixed');
    final calls = <String>[];
    final rows = <String>[];
    final progress = <(int, int, int)>[];
    final service = AggregatedNovelSearchService(
      maxConcurrentSources: 1,
      legadoCatalogLoader: () async => [source, failed],
      legadoSearchLoader: (source, query) async {
        calls.add('${source.bookSourceName}:$query');
        if (source == failed) throw StateError('不可用');
        return [
          _book(source, '无关作品'),
          if (query == '雲羅')
            LegadoBookItem(
              sourceUrl: source.bookSourceUrl,
              sourceName: source.bookSourceName,
              bookUrl: '${source.bookSourceUrl}/match',
              name: query,
              author: 'Author',
            ),
        ];
      },
      healthStore: SearchSourceHealthStore(),
    );
    final result = await service.searchInScope(
      '云羅',
      legadoOnly: true,
      onProgress: (done, total, added, failed) {
        rows.addAll(added.map((entry) => entry.identityKey));
        progress.add((done, total, failed));
      },
    );
    expect(calls, [
      'dedup-mixed:云羅',
      'failed-mixed:云羅',
      'dedup-mixed:云罗',
      'dedup-mixed:雲羅',
    ]);
    expect(result.entries, hasLength(2));
    expect(rows, hasLength(2));
    expect(rows.toSet(), hasLength(2));
    expect(result.failures.single.sourceLabel, 'failed-mixed');
    expect(progress.last, (2, 2, 1));
    expect(result.statuses.map((s) => s.scopeId).toSet(), hasLength(2));
    expect(
      result.statuses
          .singleWhere((s) => s.sourceLabel == 'dedup-mixed')
          .resultCount,
      2,
    );
  });

  test('公共搜索比较统一简繁和全角，同时保留书名标点', () {
    expect(novelSearchText('  雲羅Ａ！ '), novelSearchText('云罗a!'));
    expect(novelSearchText('云罗：外传'), isNot(novelSearchText('云罗外传')));
  });

  test(
    'disabled variants never issue a second request, source health changes order only',
    () async {
      final slow = _source('slow');
      final fast = _source('fast');
      final health = SearchSourceHealthStore();
      await health.load();
      health.observe(
        'legado:${slow.sourceId}',
        elapsed: const Duration(seconds: 10),
        failed: true,
      );
      health.observe(
        'legado:${fast.sourceId}',
        elapsed: const Duration(milliseconds: 2),
        failed: false,
      );
      final calls = <String>[];
      final service = AggregatedNovelSearchService(
        maxConcurrentSources: 1,
        legadoCatalogLoader: () async => [slow, fast],
        legadoSearchLoader: (s, q) async {
          calls.add('${s.bookSourceName}:$q');
          return [];
        },
        healthStore: health,
      );
      await service.searchInScope(
        '云罗',
        searchVariants: false,
        legadoOnly: true,
      );
      expect(calls, ['fast:云罗', 'slow:云罗']);
      expect(health['legado:${slow.sourceId}']!.failures, 0);
    },
  );

  test(
    'per-source states measure execution and failures retry within original selection',
    () async {
      final a = _source('a');
      final b = _source('b');
      var failed = true;
      final calls = <String>[];
      final states = <NovelSourceSearchStatus>[];
      final service = AggregatedNovelSearchService(
        legadoCatalogLoader: () async => [a, b],
        legadoSearchLoader: (s, q) async {
          calls.add(s.bookSourceName);
          await Future<void>.delayed(const Duration(milliseconds: 4));
          if (s == b && failed) throw StateError('需要登录');
          return s == a ? [_book(s, q)] : [];
        },
        healthStore: SearchSourceHealthStore(),
      );
      final result = await service.searchInScope(
        'Island',
        legadoOnly: true,
        onSourceStatus: states.add,
      );
      expect(
        states
            .where((s) => s.scopeId == 'legado:${a.sourceId}')
            .map((s) => s.state),
        [
          NovelSourceSearchState.queued,
          NovelSourceSearchState.searching,
          NovelSourceSearchState.success,
        ],
      );
      expect(
        result.statuses.every(
          (s) => s.elapsed >= const Duration(milliseconds: 4),
        ),
        isTrue,
      );
      failed = false;
      calls.clear();
      final retry = await service.searchInScope(
        'Island',
        sourceIds: {'legado:${b.sourceId}'},
        onlyFailures: result.failures,
      );
      expect(calls, ['b']);
      expect(retry.failures, isEmpty);
      expect(retry.statuses.single.state, NovelSourceSearchState.empty);
    },
  );

  test(
    'cancel marks queued and active sources without freeing unabortable capacity early',
    () async {
      final pending = Completer<List<LegadoBookItem>>();
      final started = Completer<void>();
      final cancellation = AggregatedNovelSearchCancellation();
      final states = <NovelSourceSearchStatus>[];
      final service = AggregatedNovelSearchService(
        maxConcurrentSources: 1,
        legadoCatalogLoader: () async => [_source('a'), _source('b')],
        legadoSearchLoader: (_, _) {
          started.complete();
          return pending.future;
        },
        healthStore: SearchSourceHealthStore(),
      );
      final task = service.searchInScope(
        'Island',
        legadoOnly: true,
        cancellation: cancellation,
        onSourceStatus: states.add,
      );
      await started.future;
      cancellation.cancel();
      final result = await task;
      expect(result.entries, isEmpty);
      expect(
        result.statuses.map((s) => s.state),
        everyElement(NovelSourceSearchState.cancelled),
      );
      expect(cancellation.fanqieRequest.isCancelled, isTrue);
      expect(cancellation.shuqiRequest.isCancelled, isTrue);
      expect(service.activeProviderRequests, 1);
      pending.complete([]);
      await Future<void>.delayed(Duration.zero);
      expect(service.activeProviderRequests, 0);
    },
  );

  test(
    'media types and unknown authors keep distinct candidate groups',
    () async {
      final service = AggregatedNovelSearchService(
        pluginCatalogLoader: () async => [_plugin('p')],
        legadoCatalogLoader: () async => [],
        fanqieSearchLoader: (_, _) async => [_media('audio'), _media('book')],
        shuqiSearchLoader: (_) async => {'data': []},
        pluginSearchLoader: (_, _) async => [
          _pluginBook('manju', category: '漫剧'),
          _pluginBook('comic', category: '漫画'),
          _pluginBook('unknown1', author: ''),
          _pluginBook('unknown2', author: ''),
        ],
        healthStore: SearchSourceHealthStore(),
      );
      final result = await service.searchInScope('Island');
      expect(groupNovelSearchCandidates(result.entries), hasLength(6));
      expect(result.entries.map((e) => e.contentKind).toSet(), {
        'audio',
        'book',
        'manju',
        'manga',
      });
    },
  );
}

LegadoBookSource _source(String name) => LegadoBookSource(
  bookSourceUrl: 'https://$name.example.test',
  bookSourceName: name,
  searchUrl: '/search?q={{key}}',
  ruleSearch: const LegadoSearchRule(bookList: 'a'),
);
LegadoBookItem _book(LegadoBookSource source, String title) => LegadoBookItem(
  sourceUrl: source.bookSourceUrl,
  sourceName: source.bookSourceName,
  bookUrl: '${source.bookSourceUrl}/book',
  name: title,
  author: 'Author',
);
InstalledPlugin _plugin(String id, {bool official = false}) => InstalledPlugin(
  id: id,
  name: id,
  version: '1',
  author: 'Test',
  description: '',
  zipPath: '/test.zip',
  capabilities: const ['search', 'detail', 'chapters', 'content'],
  httpHosts: const [],
  signedRequestHosts: const [],
  trustLevel: official ? 'official' : 'unsigned_third_party',
  enabled: true,
);
PluginDiscoverItem _pluginBook(
  String id, {
  String category = 'Fantasy',
  String author = 'Author',
}) => PluginDiscoverItem(
  bookId: id,
  title: 'Island',
  author: author,
  category: category,
  intro: '',
  latestChapter: '',
  status: '',
  tags: const [],
);
MediaItem _media(String kind) => MediaItem(
  id: 'shared',
  title: 'Island',
  cover: '',
  author: 'Author',
  badge: '',
  ep: '',
  kind: kind,
  source: 'fanqie',
);
