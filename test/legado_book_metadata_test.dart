import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:js_interpreter/js_interpreter.dart' show JSString;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_reader_bridge.dart';
import 'package:fqapp/services/legado_source_store.dart';

const _root = 'https://metadata.example.test';
const _source = LegadoBookSource(
  bookSourceUrl: _root,
  bookSourceName: '元数据测试',
  searchUrl: '/search?q={{key}}',
  exploreUrl: '推荐::/hot',
  ruleSearch: LegadoSearchRule(
    bookList: 'ul@li',
    name: 'h2@text',
    author: 'class.info@text',
    bookUrl: 'a@href',
  ),
);

LegadoBookService _service(String Function(http.Request) body) {
  final service = LegadoBookService(
    client: MockClient(
      (request) async => http.Response.bytes(
        utf8.encode(body(request)),
        200,
        headers: {'content-type': 'text/html; charset=utf-8'},
      ),
    ),
    tocCacheDirectoryProvider: () async => null,
  );
  addTearDown(service.close);
  return service;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final store = LegadoSourceStore.instance;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    store.resetForTest();
  });
  tearDown(store.resetForTest);

  for (final explore in [false, true]) {
    test('${explore ? "发现" : "搜索"}列表按 Legado 规则清理书名和作者，保留正常文字', () async {
      // ao-1203 的原始列表选择器。响应为合成 HTML。
      final service = _service(
        (_) => '''
        <ul>
          <li><a href="/1"><h2>山河录 作者：林一</h2></a><span class="info">作 者：林一</span></li>
          <li><a href="/2"><h2>风雪记 林二 著</h2></a><span class="info">作者: 林二 著</span></li>
          <li><a href="/3"><h2>《作者的书》 第二卷</h2></a><span class="info">著作人</span></li>
        </ul>
      ''',
      );
      final rows = explore
          ? await service.explore(_source, '/hot')
          : await service.search(_source, '山河');
      expect(rows.map((b) => (b.name, b.author, b.bookUrl)), [
        ('山河录', '林一', '$_root/1'),
        ('风雪记', '林二', '$_root/2'),
        ('《作者的书》 第二卷', '著作人', '$_root/3'),
      ]);
    });
  }

  test('列表后续脚本和详情链接读取已经清理的书名和作者', () async {
    final source = _source.copyWith(
      ruleSearch: const LegadoSearchRule(
        bookList: 'li',
        name: 'h2@text',
        author: 'span@text',
        intro: '@js:book.name+"|"+book.author',
        bookUrl:
            '@js:"/book/"+encodeURIComponent(book.name)+"/"+encodeURIComponent(book.author)',
      ),
    );
    final service = _service(
      (_) => '<ul><li><h2>山河录 林一 著</h2><span>作者：林一 著</span></li></ul>',
    );
    final row = (await service.search(source, '山河')).single;
    expect(Uri.parse(row.bookUrl).pathSegments, ['book', '山河录', '林一']);
    expect(row.intro, '山河录|林一');
  });

  test('详情的后续规则及目录地址读取清理后的署名', () async {
    final source = _source.copyWith(
      ruleBookInfo: const LegadoBookInfoRule(
        name: 'h1@text',
        author: 'span@text',
        intro: '@js:book.name+"|"+book.author',
        tocUrl:
            '@js:"/toc/"+encodeURIComponent(book.name)+"/"+encodeURIComponent(book.author)',
      ),
    );
    final service = _service((_) => '<h1>山河录 作 者 林一</h1><span>作者 林一 著</span>');
    final info = await service.bookInfo(
      source,
      const LegadoBookItem(
        sourceUrl: _root,
        sourceName: '元数据测试',
        bookUrl: '$_root/book',
        name: '',
      ),
    );
    expect((info.name, info.author, info.intro), ('山河录', '林一', '山河录|林一'));
    expect(Uri.parse(info.tocUrl).pathSegments, ['toc', '山河录', '林一']);
  });

  test('无跳转 POST 直返只有 OG 书名的详情，清理署名后按关键词匹配', () async {
    // xiu-22 的 POST、列表和 OG 提取规则，未访问原站。
    final source = _source.copyWith(
      searchUrl: "/search.html,{'method':'POST','body':'s={{key}}'}",
      ruleSearch: const LegadoSearchRule(
        bookList: 'class.txt-list.0@tag.li',
        name: 'tag.a.0@text',
        author: 'class.s3.0@tag.a.0@text',
        bookUrl: 'tag.a.0@href',
      ),
      ruleBookInfo: const LegadoBookInfoRule(
        name: "//meta[@property='og:novel:book_name']/@content",
        author: "//meta[@property='og:novel:author']/@content",
        lastChapter:
            "//meta[@property='og:novel:latest_chapter_name']/@content",
      ),
    );
    final requests = <http.Request>[];
    final service = _service((request) {
      requests.add(request);
      return '<meta property="og:novel:book_name" content="山河录 作者：林一">';
    });
    final rows = await service.search(source, '山河录');
    expect(requests.single.method, 'POST');
    expect(requests.single.url.path, '/search.html');
    expect(Uri.splitQueryString(requests.single.body), {'s': '山河录'});
    expect(rows.map((b) => b.name), ['山河录']);
    expect((await service.bookInfo(source, rows.single)).name, '山河录');
    expect(requests, hasLength(1));
    final full = await service.search(source, '山河录 作者：林一');
    expect(full.single.name, '山河录');
    expect(await service.search(source, '另一部作品 作者：林一'), isEmpty);
  });

  test('旧链接用原始署名生成，重开按原地址校验后向详情脚本提供净书名', () async {
    final source = _source.copyWith(
      ruleSearch: const LegadoSearchRule(
        bookList: 'li',
        name: '@put:{"tag":"b@text"}h2@text',
        author: 'span@text',
        bookUrl: '@js:"/book/"+encodeURIComponent(book.name)',
      ),
      ruleBookInfo: const LegadoBookInfoRule(
        intro: '@js:book.name+"|"+book.author+"|"+java.get("tag")',
      ),
    );
    await store.upsertAll([source]);
    const title = '山河录 作者：林一';
    const author = '作者：林一';
    final hash = sha256.convert(utf8.encode(jsonEncode([title, author])));
    final old = LegadoBookItem(
      sourceUrl: _root,
      sourceName: source.bookSourceName,
      bookUrl: '$_root/book/${Uri.encodeComponent(title)}',
      name: title,
      author: author,
      listOrigin: Uri(
        queryParameters: {'key': title, 'page': '1', 'row': '$hash'},
      ).query,
    );
    final queries = <String>[];
    final service = _service((r) {
      if (r.url.path == '/search') {
        queries.add(r.url.queryParameters['q']!);
        return queries.length == 1
            ? '<ul></ul>'
            : '<li><h2>$title</h2><span>$author</span><b>fresh</b></li>';
      }
      expect(r.url.toString(), old.bookUrl);
      return '<h1>山河录</h1>';
    });
    final info = await service.bookInfo(source, old);
    expect(queries, [title, '山河录']);
    expect(info.scopedBookId, old.scopedBookId);
    expect(info.intro, '山河录|林一|fresh');
  });

  test('书名是唯一署名线索时，reGetBook 不允许用同址异作者替换', () async {
    final source = _source.copyWith(
      ruleSearch: const LegadoSearchRule(
        bookList: 'li',
        name: '@put:{"tag":"b@text"}h2@text',
        bookUrl: 'a@href',
      ),
      ruleBookInfo: const LegadoBookInfoRule(intro: '@js:java.get("tag")'),
      ruleToc: const LegadoTocRule(
        chapterList: 'li',
        preUpdateJs: 'java.reGetBook()',
      ),
    );
    await store.upsertAll([source]);
    final paths = <String>[];
    final service = _service((r) {
      paths.add(r.url.path);
      final writer = paths.length == 1 ? '林一' : '林二';
      return '<li><a href="/book"><h2>山河录 作者：$writer</h2></a><b>fresh</b></li>';
    });
    final first = (await service.search(source, '山河录')).single;
    expect(await LegadoReaderBridge.rememberBook(source, first), isTrue);
    final old = (await LegadoReaderBridge.loadRememberedBook(
      first.scopedBookId,
    ))!;
    await expectLater(service.bookInfo(source, old), throwsStateError);
    expect(paths, ['/search', '/search']);
  });

  for (final mode in ['列表', '含注释的预处理', '直返详情']) {
    test('$mode 无列表变量时仅保留书名署名摘要，刷新目录不接收同址另一作者', () async {
      final direct = mode == '直返详情';
      final source = _source.copyWith(
        ruleBookInfo: const LegadoBookInfoRule(
          name: 'meta@content',
          tocUrl: 'a@href',
        ),
        ruleToc: LegadoTocRule(
          chapterList: 'li',
          chapterName: 'a@text',
          chapterUrl: 'a@href',
          preUpdateJs: mode == '含注释的预处理'
              ? 'java.reGetBook /* refresh */ ()'
              : 'java.reGetBook()',
        ),
      );
      await store.upsertAll([source]);
      final paths = <String>[];
      final service = _service((request) {
        paths.add(request.url.path);
        if (request.url.path == '/book') return '<a href="/toc">目录</a>';
        if (request.url.path == '/toc') return '<li><a href="/c1">第一章</a></li>';
        final writer = paths.length == 1 ? '林一' : '林二';
        if (direct) return '<meta content="山河录 作者：$writer">';
        return '<ul><li><a href="/book"><h2>山河录 作者：$writer</h2></a></li></ul>';
      });
      final book = (await service.search(
        source,
        direct ? '山河录' : '私人搜索词',
      )).single;
      expect(book.name, '山河录');
      expect(book.author, isEmpty);
      expect(book.needsListingReplay, isFalse);
      expect(Uri.splitQueryString(book.listOrigin).keys, ['row']);
      await expectLater(
        service.probeToc(source, book),
        throwsA(
          isA<JSString>().having(
            (error) => error.toString(),
            'reGetBook failure',
            contains('legado_reload_book": Bad state: 不能唯一确认原书'),
          ),
        ),
      );
      expect(paths, ['/search', '/search']);
    });
  }

  for (final sameAuthor in [true, false]) {
    test('旧版带署名的列表哈希重开时${sameAuthor ? "恢复原书变量" : "拒绝同址异作者"}', () async {
      final source = _source.copyWith(
        ruleSearch: const LegadoSearchRule(
          bookList: 'li',
          name: '@put:{"tag":"b@text"}h2@text',
          author: 'span@text',
          bookUrl: 'a@href',
        ),
        ruleBookInfo: const LegadoBookInfoRule(
          tocUrl: '@js:"/toc/"+java.get("tag")',
        ),
      );
      await store.upsertAll([source]);
      // 模拟旧版已经保存的记录，独立构造旧哈希，不能取自当前搜索结果。
      const title = '山河录 作者：林一';
      const author = '作者：林一 著';
      final hash = sha256.convert(utf8.encode(jsonEncode([title, author])));
      final old = LegadoBookItem(
        sourceUrl: _root,
        sourceName: source.bookSourceName,
        bookUrl: '$_root/book',
        name: title,
        author: author,
        listOrigin: Uri(
          queryParameters: {'key': title, 'page': '1', 'row': '$hash'},
        ).query,
      );
      expect(await LegadoReaderBridge.rememberBook(source, old), isTrue);
      store.resetForTest();
      final saved = (await LegadoReaderBridge.loadRememberedBook(
        old.scopedBookId,
      ))!;
      expect(saved.listOrigin, old.listOrigin);
      expect(saved.ruleVariables, isEmpty);
      final paths = <String>[];
      final service = _service((request) {
        paths.add(request.url.path);
        if (request.url.path == '/book') return '<h1>山河录</h1>';
        return '''
          <ul><li><a href="/book"><h2>$title</h2></a>
            <span>${sameAuthor ? author : "作者：林二 著"}</span>
            <b>fresh</b>
          </li></ul>
        ''';
      });
      if (sameAuthor) {
        final info = await service.bookInfo(source, saved);
        expect(info.scopedBookId, old.scopedBookId);
        expect(info.tocUrl, '$_root/toc/fresh');
        expect(paths, ['/search', '/book']);
      } else {
        await expectLater(service.bookInfo(source, saved), throwsStateError);
        expect(paths, ['/search']);
      }
    });
  }
}
