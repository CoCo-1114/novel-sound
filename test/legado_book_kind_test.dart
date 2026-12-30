import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_source_store.dart';

const _base = 'https://kind.example.test';
const _source = LegadoBookSource(
  bookSourceUrl: _base,
  bookSourceName: '分类',
  searchUrl: '/search',
  exploreUrl: '推荐::/hot',
  ruleSearch: LegadoSearchRule(
    bookList: 'li',
    name: 'b@text',
    kind: 'i@text##^分类：',
    wordCount: '@js:java.put("atCount", book.kind || "-"); "100"',
    lastChapter: '@js:java.get("atCount") + "|" + (book.kind || "-")',
    intro: '@js:book.name + "|" + (book.kind || "-")',
    bookUrl: '@js:"/book/" + book.name + "/" + (book.kind || "none")',
  ),
);

LegadoBookService _service(Map<String, String> pages, List<String> paths) {
  final service = LegadoBookService(
    client: MockClient((request) async {
      final path = request.url.path;
      paths.add(path);
      final body = pages[path] ?? fail('未预期的路径 $path');
      return http.Response.bytes(
        utf8.encode(body),
        200,
        headers: {'content-type': 'text/html; charset=utf-8'},
      );
    }),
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
    test('${explore ? "发现" : "搜索"}按行清理并拼接分类，后续脚本不继承上一本的分类', () async {
      final path = explore ? '/hot' : '/search';
      final paths = <String>[];
      final service = _service({
        path: '''
          <ul>
            <li><b>A 作者：林一</b><i>分类：sky</i><i>分类：sea</i></li>
            <li><b>B</b></li>
          </ul>
        ''',
      }, paths);
      final books = explore
          ? await service.explore(_source, path)
          : await service.search(_source, 'A');
      expect(books.map((b) => (b.kind, b.lastChapter, b.intro, b.bookUrl)), [
        ('sky,sea', 'sky,sea|sky,sea', 'A|sky,sea', '$_base/book/A/sky,sea'),
        ('', '-|-', 'B|-', '$_base/book/B/none'),
      ]);
      expect(paths, [path]);
    });
  }

  for (final override in [true, false]) {
    test('详情${override ? "更新" : "缺少"}分类时，按上游顺序读取旧值、字数、最新章和简介', () async {
      // BookInfo reads name before kind, then wordCount, lastChapter and intro.
      final source = _source.copyWith(
        ruleBookInfo: const LegadoBookInfoRule(
          name: '@js:java.put("before", book.kind); book.name',
          kind: 'i@text##^分类：',
          wordCount: '@js:java.put("atCount", book.kind); "123"',
          lastChapter: '@js:java.put("latest", java.get("atCount")); book.kind',
          intro:
              '@js:java.get("before") + "|" + java.get("latest") + "|" + book.kind',
          tocUrl: '@js:"/toc/" + book.kind',
        ),
      );
      final paths = <String>[];
      final service = _service({
        '/book': override ? '<i>分类：river</i><i>分类：hill</i>' : '<h1>A</h1>',
      }, paths);
      const previous = LegadoBookItem(
        sourceUrl: _base,
        sourceName: '分类',
        bookUrl: '$_base/book',
        name: 'A',
        kind: 'sky',
      );
      final detail = await service.bookInfo(source, previous);
      final expected = override ? 'river,hill' : 'sky';
      expect(detail.kind, expected);
      expect(detail.lastChapter, expected);
      expect(detail.intro, 'sky|$expected|$expected');
      expect(detail.tocUrl, '$_base/toc/$expected');
      expect(paths, ['/book']);
    });
  }

  test('同址书籍的分类改变后，目录脚本重新计算章节地址', () async {
    final source = _source.copyWith(
      ruleToc: const LegadoTocRule(
        chapterList: 'li',
        chapterName: 'text',
        chapterUrl: '@js:"/read/" + book.kind',
      ),
    );
    const first = LegadoBookItem(
      sourceUrl: _base,
      sourceName: '分类',
      bookUrl: '$_base/book',
      name: 'A',
      kind: 'sky',
    );
    final updated = first.copyWith(kind: 'sea');
    final paths = <String>[];
    final service = _service({'/book': '<ul><li>开篇</li></ul>'}, paths);
    expect((await service.toc(source, first)).single.url, '$_base/read/sky');
    expect(await service.cachedToc(source, updated), isNull);
    expect((await service.toc(source, updated)).single.url, '$_base/read/sea');
    expect((await service.toc(source, first)).single.url, '$_base/read/sky');
    expect(paths, ['/book', '/book']);
  });

  test('目录脚本用别名读取书籍时，同址不同分类不复用缓存', () async {
    final source = _source.copyWith(
      ruleToc: const LegadoTocRule(
        chapterList: 'li',
        chapterName: 'text',
        chapterUrl: '@js:var b = book; "/read/" + b.kind',
      ),
    );
    const first = LegadoBookItem(
      sourceUrl: _base,
      sourceName: '分类',
      bookUrl: '$_base/book',
      name: 'A',
      kind: 'sky',
    );
    final updated = first.copyWith(kind: 'sea');
    final paths = <String>[];
    final service = _service({'/book': '<ul><li>开篇</li></ul>'}, paths);
    expect((await service.toc(source, first)).single.url, '$_base/read/sky');
    expect(await service.cachedToc(source, updated), isNull);
    expect((await service.toc(source, updated)).single.url, '$_base/read/sea');
    expect(paths, ['/book', '/book']);
  });

  for (final samePage in [true, false]) {
    test(
      '直达详情后${samePage ? "同页目录不重复请求" : "独立目录重新建立上下文"}，章节标题及正文读到分类',
      () async {
        final source = LegadoBookSource(
          bookSourceUrl: _base,
          bookSourceName: '目录分类',
          searchUrl: '/detail',
          ruleBookInfo: LegadoBookInfoRule(
            name: 'h1@text',
            kind: 'i@text',
            tocUrl: samePage ? '@js:book.bookUrl' : '@js:"/toc/" + book.kind',
          ),
          ruleToc: const LegadoTocRule(
            chapterList: 'li',
            chapterName: 'a@text@js:book.kind + ":" + result',
            chapterUrl: 'a@href',
          ),
          ruleContent: const LegadoContentRule(
            content: 'p@text@js:book.kind + ":" + result',
          ),
        );
        const list = '<ul><li><a href="/one">开篇</a></li></ul>';
        final paths = <String>[];
        final service = _service({
          '/detail': '<h1>A</h1><i>sky</i>${samePage ? list : ""}',
          if (!samePage) '/toc/sky': list,
          '/one': '<p>雨过天晴。</p>',
        }, paths);
        final book = (await service.search(source, 'A')).single;
        expect(book.kind, 'sky');
        final chapter = (await service.toc(source, book)).single;
        expect(chapter.title, 'sky:开篇');
        final content = await service.content(source, book, chapter);
        expect(content.rawText, 'sky:雨过天晴。');
        expect(paths, ['/detail', if (!samePage) '/toc/sky', '/one']);
      },
    );
  }
  test('列表和详情的简介、末章和封面按字段顺序向后续脚本传递', () async {
    final source = _source.copyWith(
      ruleSearch: const LegadoSearchRule(
        bookList: 'li',
        name: 'b@text',
        lastChapter: 'i@text',
        intro: '@js:book.latestChapterTitle + "-list"',
        coverUrl: '@js:"/img/" + book.intro',
        bookUrl: '@js:book.coverUrl.replace("/img/", "/detail/")',
      ),
      ruleBookInfo: const LegadoBookInfoRule(
        lastChapter: 'h1@text',
        intro: '@js:book.intro + "-" + book.latestChapterTitle',
        coverUrl: '@js:book.coverUrl + "-new"',
        tocUrl: '@js:"/toc/" + book.intro',
      ),
      ruleToc: const LegadoTocRule(
        chapterList: 'li',
        chapterName: '@js:book.latestChapterTitle',
        chapterUrl: '@js:book.coverUrl.replace("/img/", "/chapter/")',
      ),
      ruleContent: const LegadoContentRule(
        content: 'p@text@js:book.intro + "|" + result',
      ),
    );
    final paths = <String>[];
    final service = _service({
      '/search': '<ul><li><b>A</b><i>one</i></li></ul>',
      '/detail/one-list': '<h1>two</h1>',
      '/toc/one-list-two': '<ul><li>item</li></ul>',
      '/chapter/one-list-new': '<p>正文</p>',
    }, paths);
    final row = (await service.search(source, 'A')).single;
    expect(row.bookUrl, '$_base/detail/one-list');
    final book = await service.bookInfo(source, row);
    expect(book.tocUrl, '$_base/toc/one-list-two');
    final chapter = (await service.toc(source, book)).single;
    expect(chapter.title, 'two');
    expect(chapter.url, '$_base/chapter/one-list-new');
    expect(
      (await service.content(source, book, chapter)).rawText,
      'one-list-two|正文',
    );
    expect(paths, [
      '/search',
      '/detail/one-list',
      '/toc/one-list-two',
      '/chapter/one-list-new',
    ]);
  });
  test('脚本临时修改分类仅影响本行，不能写入下一本书', () async {
    final source = _source.copyWith(
      ruleSearch: const LegadoSearchRule(
        bookList: 'li',
        name: 'b@text',
        intro:
            '@js:if (book.name == "A") book.kind = "sky"; book.kind || "none"',
        bookUrl: '@js:"/book/" + (book.kind || "none")',
      ),
    );
    final service = _service({
      '/search': '<ul><li><b>A</b></li><li><b>B</b></li></ul>',
    }, []);
    final rows = await service.search(source, 'A');
    expect(rows.map((b) => b.intro), ['sky', 'none']);
    expect(rows.map((b) => b.bookUrl), ['$_base/book/sky', '$_base/book/none']);
    expect(rows.map((b) => b.kind), ['sky', '']);
  });

  test('列表和详情后续规则写入的字段传到目录与正文', () async {
    final source = _source.copyWith(
      ruleSearch: const LegadoSearchRule(
        bookList: 'li',
        name: 'b@text',
        bookUrl: '@js:book.intro = "list"; "/detail"',
      ),
      ruleBookInfo: const LegadoBookInfoRule(
        kind: 'i@text',
        intro: '@js:book.kind = "sea"; book.intro + "-detail"',
        tocUrl:
            '@js:book.latestChapterTitle = "end"; '
            'book.coverUrl = "$_base/img/one"; "/toc/" + book.kind',
      ),
      ruleToc: const LegadoTocRule(
        chapterList: 'li',
        chapterName: '@js:book.latestChapterTitle',
        chapterUrl: '@js:"/read/" + book.kind',
      ),
      ruleContent: const LegadoContentRule(
        content: 'p@text@js:[book.intro, book.coverUrl, result].join("|")',
      ),
    );
    final paths = <String>[];
    final service = _service({
      '/search': '<ul><li><b>A</b></li></ul>',
      '/detail': '<i>sky</i>',
      '/toc/sea': '<ul><li>item</li></ul>',
      '/read/sea': '<p>正文</p>',
    }, paths);
    final row = (await service.search(source, 'A')).single;
    final book = await service.bookInfo(source, row);
    expect(book.tocUrl, '$_base/toc/sea');
    expect(book.kind, 'sea');
    expect(row.intro, 'list');
    expect(book.intro, 'list-detail');
    final chapter = (await service.toc(source, book)).single;
    expect(chapter.title, 'end');
    expect(chapter.url, '$_base/read/sea');
    expect(
      (await service.content(source, book, chapter)).rawText,
      'list-detail|$_base/img/one|正文',
    );
    expect(paths, ['/search', '/detail', '/toc/sea', '/read/sea']);
  });

  test('空详情保留旧字段，但脚本可显式清空字段', () async {
    const previous = LegadoBookItem(
      sourceUrl: _base,
      sourceName: '分类',
      bookUrl: '$_base/book',
      name: 'A',
      kind: 'sky',
      intro: 'old',
      lastChapter: 'end',
      coverUrl: '$_base/img/one',
    );
    final service = _service({'/book': '<h1>A</h1>'}, []);
    for (final clear in [false, true]) {
      final source = _source.copyWith(
        ruleBookInfo: LegadoBookInfoRule(
          kind: 'i@text',
          intro: 'p@text',
          lastChapter: 'b@text',
          coverUrl: 'img@src',
          tocUrl: clear
              ? '@js:book.kind = ""; book.intro = ""; '
                    'book.latestChapterTitle = ""; book.coverUrl = ""; "/toc"'
              : '@js:"/toc"',
        ),
      );
      final detail = await service.bookInfo(source, previous);
      expect(detail.kind, clear ? '' : previous.kind);
      expect(detail.intro, clear ? '' : previous.intro);
      expect(detail.lastChapter, clear ? '' : previous.lastChapter);
      expect(detail.coverUrl, clear ? '' : previous.coverUrl);
    }
  });
}
