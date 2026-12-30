import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/chapter_cache_store.dart';
import 'package:fqapp/services/chapter_download.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_cache_queue.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_reader_bridge.dart';
import 'package:fqapp/services/legado_reader_catalogue.dart';
import 'package:fqapp/services/legado_source_store.dart';

const root = 'https://listing.example.test';
const book = LegadoBookItem(
  sourceUrl: root,
  sourceName: '站点',
  bookUrl: '$root/b',
  name: '江湖',
  author: '乙',
  tocUrl: '$root/old',
);
const source = LegadoBookSource(
  bookSourceUrl: root,
  bookSourceName: '站点',
  searchUrl: '/search?q={{key}}&p={{page}}',
  exploreUrl: '推荐::/hot,{"headers":{"X-Channel":"private"}}',
  ruleSearch: LegadoSearchRule(
    bookList: r'$.rows',
    name: r'@put:{"tag":"$.tag"}$.name',
    author: r'$.author',
    bookUrl: r'$.url',
  ),
  ruleBookInfo: LegadoBookInfoRule(name: r'$.name', tocUrl: r'$.toc'),
  ruleToc: LegadoTocRule(
    chapterList: r'$.rows',
    chapterName: r'$.title',
    chapterUrl: r'/read/{{@get:{tag}}}/{{$.id}}',
  ),
  ruleContent: LegadoContentRule(content: r'$.text'),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final sources = LegadoSourceStore.instance;
  final calls = <Uri>[];
  var tag = 'code7';
  var path = '/b';
  var rowAuthor = '乙';
  var supplement = false;
  var other = false;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    sources.resetForTest();
    await sources.upsertAll([source]);
    calls.clear();
    tag = 'code7';
    path = '/b';
    rowAuthor = '乙';
    supplement = false;
    other = false;
  });
  tearDown(sources.resetForTest);
  LegadoBookService service({List<String?>? detailTags}) {
    final client = MockClient((r) async {
      calls.add(r.url);
      if (r.url.path == '/b') detailTags?.add(r.headers['X-Tag']);
      final data = switch (r.url.path) {
        '/search' || '/hot' => {
          'rows': [
            if (other)
              {'name': '江湖', 'author': '甲', 'url': '/other', 'tag': 'wrong'},
            if (supplement)
              {'name': '江湖', 'author': '', 'url': path, 'tag': tag},
            {'name': '江湖', 'author': rowAuthor, 'url': path, 'tag': tag},
          ],
        },
        '/b' || '/moved' => {'name': '江湖', 'toc': '/new', 'token': 'S1'},
        '/new' => {
          'rows': [
            {'title': '第一章', 'id': '01', 'url': '/chapter'},
          ],
        },
        '/chapter' => {'text': '可续传的正文'},
        _ => {'rows': []},
      };
      return http.Response.bytes(
        utf8.encode(jsonEncode(data)),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    final api = LegadoBookService(
      client: client,
      tocCacheDirectoryProvider: () async => null,
    );
    addTearDown(api.close);
    return api;
  }

  Future<LegadoBookItem> restored(LegadoBookItem row) async {
    final info = await service().bookInfo(source, row);
    expect(await LegadoReaderBridge.rememberBook(source, info), isTrue);
    final snapshot = jsonEncode(await LegadoReaderBridge.savedBooksForBackup());
    expect(snapshot, isNot(contains('code7')));
    expect(snapshot, isNot(contains('private')));
    final saved = (await LegadoReaderBridge.loadRememberedBook(
      info.scopedBookId,
    ))!;
    expect(saved.ruleVariables, isEmpty);
    calls.clear();
    return saved;
  }

  group('重开时更新目录地址', () {
    const toc = LegadoTocRule(
      chapterList: r'$.rows',
      chapterName: r'$.title',
      chapterUrl: r'$.url',
    );
    final rules = source.copyWith(loginUrl: '/login', ruleToc: toc);

    LegadoBookService open({bool redirect = false, String? link}) {
      final api = LegadoBookService(
        tocCacheDirectoryProvider: () async => null,
        client: MockClient((request) async {
          calls.add(request.url);
          final path = request.url.path;
          if (redirect && path == '/b') {
            return http.Response('', 302, headers: {'Location': '/now/book'});
          }
          return http.Response(
            jsonEncode({
              'name': 'Book',
              'toc': ?link,
              'rows': [
                {'title': 'One', 'url': path == '/old' ? 'old-read' : 'read'},
              ],
            }),
            200,
          );
        }),
      );
      addTearDown(api.close);
      return api;
    }

    for (final redirect in [false, true]) {
      test('清除登录后目录字段缺失，复用${redirect ? '跳转后的' : ''}详情响应，不再请求旧目录', () async {
        await sources.upsertAll([rules]);
        expect(await LegadoReaderBridge.rememberBook(rules, book), isTrue);
        await sources.clearSourceSession(rules.sourceKey);
        sources.resetForTest();
        final saved = (await LegadoReaderBridge.loadRememberedBook(
          book.scopedBookId,
        ))!;
        expect(saved.tocUrl, '$root/old');
        final api = open(redirect: redirect);
        final info = await api.bookInfo(rules, saved);
        final rows = await api.toc(rules, info);
        expect(calls.map((u) => u.path), ['/b', if (redirect) '/now/book']);
        expect(info.scopedBookId, book.scopedBookId);
        expect(info.tocUrl, book.requestUrl);
        expect(rows.single.url, redirect ? '$root/now/read' : '$root/read');
      });
    }

    test('跳转后的相对目录仍按最终详情地址解析', () async {
      final api = open(redirect: true, link: 'chapters');
      final info = await api.bookInfo(rules, book);
      expect(info.tocUrl, '$root/now/chapters');
      expect((await api.toc(rules, info)).single.url, '$root/now/read');
      expect(calls.map((u) => u.path), ['/b', '/now/book', '/now/chapters']);
    });

    test('登录源重开旧书时，脚本不能以旧账号的目录作为缺失值', () async {
      final scripted = rules.copyWith(
        ruleBookInfo: const LegadoBookInfoRule(
          tocUrl: '@js:JSON.parse(result).toc || book.tocUrl',
        ),
      );
      final api = open();
      final info = await api.bookInfo(scripted, book);
      final rows = await api.toc(scripted, info);
      expect(calls.map((u) => u.path), ['/b']);
      expect(rows.single.url, '$root/read');
      expect(info.tocUrl, book.requestUrl);
    });

    test('未配置目录地址规则时保留已有的独立目录入口', () async {
      final plain = rules.copyWith(
        ruleBookInfo: const LegadoBookInfoRule(name: r'$.name'),
      );
      final api = open();
      final info = await api.bookInfo(plain, book);
      expect(info.tocUrl, book.tocUrl);
      expect((await api.toc(plain, info)).single.url, '$root/old-read');
      expect(calls.map((u) => u.path), ['/b', '/old']);
    });
  });

  test('仅供列表使用的变量不会保存搜索词或导致重开书籍时重复搜书', () async {
    final plain = source.copyWith(
      ruleToc: const LegadoTocRule(
        chapterList: r'$.rows',
        chapterName: r'$.title',
        chapterUrl: r'$.url',
      ),
    );
    await sources.upsertAll([plain]);
    final api = service();
    final hit = (await api.search(plain, '仅列表')).single;
    expect(hit.ruleVariables['tag'], 'code7');
    expect(hit.listOrigin, isEmpty);
    expect(await LegadoReaderBridge.rememberBook(plain, hit), isTrue);
    final reopened = (await LegadoReaderBridge.loadRememberedBook(
      hit.scopedBookId,
    ))!;
    calls.clear();
    final info = await api.bookInfo(plain, reopened);
    final toc = await api.toc(plain, info);
    expect(toc.single.url, '$root/chapter');
    expect(calls.map((u) => u.path), ['/b', '/new']);
  });

  test('搜索结果返回的详情地址自带变量请求头，重开时仍能补齐最新值', () async {
    final plain = source.copyWith(
      ruleToc: const LegadoTocRule(
        chapterList: r'$.rows',
        chapterName: r'$.title',
        chapterUrl: r'$.url',
      ),
    );
    path = '/b,{"headers":{"X-Tag":"{{@get:{tag}}}"}}';
    await sources.upsertAll([plain]);
    final tags = <String?>[];
    final api = service(detailTags: tags);
    final hit = (await api.search(plain, '动态请求头')).single;
    final detail = await api.bookInfo(plain, hit);
    expect(tags, ['code7']);
    expect(await LegadoReaderBridge.rememberBook(plain, detail), isTrue);
    final saved = (await LegadoReaderBridge.loadRememberedBook(
      hit.scopedBookId,
    ))!;
    expect(saved.ruleVariables, isEmpty);
    tag = 'code9';
    calls.clear();
    await service(detailTags: tags).bookInfo(plain, saved);
    expect(tags, ['code7', 'code9']);
    expect(calls.map((u) => u.path), ['/search', '/b']);
  });

  test('书架重开使用原搜索页重新获取变量，按书籍地址匹配并采用更新值', () async {
    final api = service();
    final original = (await api.search(source, '江 +', page: 3)).single;
    final detail = await api.bookInfo(source, original);
    expect(
      (await api.probeToc(source, detail)).single.url,
      '$root/read/code7/01',
    );
    expect(calls.map((e) => e.path), ['/search', '/b', '/new']);
    final saved = await restored(original);
    other = true;
    tag = 'code9';
    final cold = service();
    final info = await cold.bookInfo(source, saved);
    expect((await cold.toc(source, info)).single.url, '$root/read/code9/01');
    expect(calls.map((e) => e.path), ['/search', '/b', '/new']);
    expect(calls.first.queryParameters, {'q': '江 +', 'p': '3'});
  });
  test('原发现频道重载时从当前规则解析频道，无需存储请求头', () async {
    final api = service();
    final channel = (await api.parseExploreChannels(source)).single;
    final saved = await restored(
      (await api.explore(source, channel.url)).single,
    );
    final chapters = await service().probeToc(source, saved);
    expect(chapters.single.url, '$root/read/code7/01');
    expect(calls.map((e) => e.path), ['/hot', '/new']);
  });
  test('搜索结果只剩其他地址，不带着错书变量请求目录', () async {
    final saved = await restored((await service().search(source, '江湖')).single);
    path = '/moved';
    await expectLater(service().bookInfo(source, saved), throwsStateError);
    expect(calls.map((e) => e.path), ['/search']);
  });
  test('重复搜索行补全作者后按合并结果匹配原书', () async {
    supplement = true;
    final hit = (await service().search(source, '江湖')).single;
    expect(hit.author, '乙');
    final saved = await restored(hit);
    tag = 'updated';
    final chapters = await service().probeToc(source, saved);
    expect(chapters.single.url, '$root/read/updated/01');
  });

  test('同一地址被换成其他作者的同名书时不复用其变量', () async {
    final saved = await restored((await service().search(source, '江湖')).single);
    rowAuthor = '甲';
    tag = 'wrong';
    await expectLater(service().bookInfo(source, saved), throwsStateError);
    expect(calls.map((e) => e.path), ['/search']);
  });

  test('发现恢复已选分组和开关，不保存自由输入、脚本字段或频道地址', () async {
    final src = source.copyWith(
      exploreUrl: jsonEncode([
        {
          'type': 'select',
          'title': 'group',
          'chars': ['old', 'new'],
        },
        {
          'type': 'toggle',
          'title': 'done',
          'chars': ['0', '1'],
        },
        {'type': 'text', 'title': 'query'},
        {
          'title': '分类',
          'url':
              '/hot?kind={{infoMap.get("group")}}&done={{infoMap.get("done")}}&p={{page}}',
        },
      ]),
    );
    await sources.upsertAll([src]);
    final api = service();
    final channel = (await api.parseExploreChannels(src)).single;
    final hit = (await api.explore(
      src,
      channel.url,
      page: 2,
      controls: channel.controls,
      infoMap: const {
        'group': 'new',
        'done': '1',
        'query': 'private',
        'token': 'private',
      },
    )).single;
    final params = {'kind': 'new', 'done': '1', 'p': '2'};
    expect(calls.single.queryParameters, params);
    final origin = Uri.splitQueryString(hit.listOrigin);
    expect(origin.keys, unorderedEquals(['channel', 'choices', 'page', 'row']));
    expect(origin['choices']!.split(','), hasLength(2));
    expect(hit.listOrigin, isNot(contains('private')));
    expect(hit.listOrigin, isNot(contains('new')));
    final saved = await restored(hit);
    tag = 'fresh';
    final chapters = await service().probeToc(src, saved);
    expect(calls.first.queryParameters, params);
    expect(chapters.single.url, '$root/read/fresh/01');
    calls.clear();
    final changed = src.copyWith(
      exploreUrl: src.exploreUrl.replaceFirst('["old","new"]', '["old"]'),
    );
    await sources.upsertAll([changed]);
    await expectLater(service().probeToc(changed, saved), throwsStateError);
    expect(calls, isEmpty);
  });
  LegadoBookSource script(String code) => source.copyWith(
    ruleBookInfo: const LegadoBookInfoRule(
      name: r'@put:{"t":"$.token"}$.name',
      tocUrl: r'$.toc',
    ),
    ruleToc: LegadoTocRule(
      preUpdateJs: code,
      chapterList: r'$.rows',
      chapterName: r'$.title',
      chapterUrl: r'$.url',
    ),
  );
  test('目录预处理刷新地址，详情已取则跳过重复请求，显式刷新再次取新地址', () async {
    final api = service();
    final src = script(
      'java.refreshTocUrl();java.put("link", book.tocUrl);java.put("from",String(fromBookInfo));',
    );
    final first = await api.probeToc(src, book);
    expect(first.single.url, '$root/chapter');
    expect(first.single.bookVariables['link'], '$root/new');
    expect(first.single.bookVariables['from'], 'false');
    expect(calls.map((e) => e.path), ['/b', '/new']);
    calls.clear();
    final info = await api.bookInfo(src, book);
    expect((await api.toc(src, info)).single.bookVariables['from'], 'true');
    expect(calls.map((e) => e.path), ['/b', '/new']);
    calls.clear();
    await api.refreshToc(src, info);
    expect(calls.map((e) => e.path), ['/b', '/new']);
  });
  test('目录 reGetBook 重新精确搜索作者和书名，读取新详情并保留书架标识', () async {
    final api = service();
    final src = script('java.reGetBook();java.put("url",book.bookUrl);');
    other = true;
    path = '/moved';
    final chapters = await LegadoBookService.withSession(
      src,
      () => api.probeToc(src, book),
    );
    expect(chapters.single.bookVariables['url'], '$root/moved');
    expect(calls.map((e) => e.path), ['/search', '/moved', '/new']);
    expect(book.bookUrl, '$root/b');
  });
  test('reGetBook 按键合并精确命中的新书籍变量并保留其余字段', () async {
    final api = service();
    final src =
        script(
          'book.variable = JSON.stringify({id:"old",keep:"K"});'
          'java.reGetBook();java.put("merged",book.variable);',
        ).copyWith(
          ruleSearch: const LegadoSearchRule(
            bookList: r'$.rows',
            name: r'$.name',
            author: r'$.author',
            bookUrl: r'$.url@js:book.putVariable("id",result); result',
          ),
        );
    other = true;
    path = '/moved';
    final rows = await api.probeToc(src, book);
    expect(jsonDecode(rows.single.bookVariables['merged']!), {
      'id': '/moved',
      'keep': 'K',
    });
    expect(calls.map((e) => e.path), ['/search', '/moved', '/new']);
  });
  test('重开后同作者作品迁址，正文继承刷新地址且旧版书架标识不变', () async {
    final api = service();
    final src = script('java.reGetBook()').copyWith(
      ruleContent: const LegadoContentRule(
        content: '@js:book.bookUrl + "|" + book.tocUrl',
      ),
    );
    final initial = (await api.search(src, '江湖')).single;
    final saved = await restored(initial);
    path = '/moved';
    other = true;
    final cold = service();
    final detail = await cold.bookInfo(src, saved);
    expect(detail.scopedBookId, saved.scopedBookId);
    final chapters = await cold.toc(src, detail);
    final content = await cold.content(src, saved, chapters.single);
    expect(content.rawText, contains('$root/moved|$root/new'));
    expect(calls.map((e) => e.path), isNot(contains('/b')));
    expect(calls.last.path, '/chapter');
    expect(await LegadoReaderBridge.rememberBook(src, detail), isTrue);
    final again = await LegadoReaderBridge.loadRememberedBook(
      saved.scopedBookId,
    );
    expect(again!.scopedBookId, initial.scopedBookId);
  });
  test('重新获取详情后命中缓存目录，显式刷新的脚本仍应获取最新地址', () async {
    final api = service();
    final src = script('java.refreshTocUrl()');
    final first = await api.bookInfo(src, book);
    await api.toc(src, first);
    final next = await api.bookInfo(src, book);
    calls.clear();
    expect(await api.toc(src, next), hasLength(1));
    expect(calls, isEmpty);
    expect(await api.refreshToc(src, next), hasLength(1));
    expect(calls.map((e) => e.path), ['/b', '/new']);
  });
  test('普通规则不能调用仅供目录预处理的书籍更新', () async {
    final api = service();
    for (final name in ['refreshTocUrl', 'reGetBook']) {
      await expectLater(
        api.jsEngine.eval(
          'java.$name()',
          LegadoJsContext(source: source, baseUrl: root),
        ),
        throwsA(anything),
      );
    }
    expect(calls, isEmpty);
  });
  test('恢复旧下载任务时使用新详情的目录和正文，原请求范围不变', () async {
    final dir = await Directory.systemTemp.createTemp('legado-restore-');
    Hive.init(dir.path);
    final queue = LegadoCacheQueue.instance, cache = ChapterCacheStore.instance;
    final api = service();
    addTearDown(() async {
      await WholeBookDownload.cancelAndClearAll();
      await queue.closeForTesting();
      await cache.closeForTesting();
      await Hive.close();
      await dir.delete(recursive: true);
    });
    final src = script('');
    await sources.upsertAll([src]);
    final id = book.scopedBookId;
    await queue.restore(service: api);
    expect(await LegadoReaderBridge.rememberBook(src, book), isTrue);
    final saved = LegadoReaderCatalogue([
      const LegadoChapterItem(index: 0, title: '第一章', url: '$root/chapter'),
    ]).cachedBook(book);
    await cache.saveBook(saved);
    final task = WholeBookDownload.start(
      cache: cache,
      book: saved,
      loader: (_) async => fail('不应在恢复之前请求'),
      readingOrder: saved.chapters,
      startIndex: 0,
      count: 1,
    );
    queue.track(task, saved.chapters);
    WholeBookDownload.pause(id);
    await cache.drainWritesForTesting();
    await queue.closeForTesting();
    WholeBookDownload.resetForTest();
    await cache.closeForTesting();
    await queue.restore(service: api);
    final resumed = WholeBookDownload.taskForBook(id)!;
    expect(calls, isEmpty);
    await resumed.resume();
    expect(calls.map((e) => e.path), ['/b', '/new', '/chapter']);
    expect(resumed.value.isCompleted, isTrue);
    expect(await cache.cachedChapterIds(id), {saved.chapters.single.itemId});
  });
}
