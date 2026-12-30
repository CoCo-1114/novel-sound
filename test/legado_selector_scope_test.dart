import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_reader_bridge.dart';
import 'package:fqapp/services/legado_source_store.dart';

const _base = 'https://scope.example.test';
const _source = LegadoBookSource(
  bookSourceUrl: _base,
  bookSourceName: '选择器作用域',
);
const _book = LegadoBookItem(
  sourceUrl: _base,
  sourceName: '选择器作用域',
  bookUrl: '$_base/books/1',
  name: '',
);

LegadoBookService _service([String body = '']) {
  final service = LegadoBookService(
    client: MockClient(
      (request) async => http.Response(
        body,
        200,
        headers: {'content-type': 'text/html; charset=utf-8'},
      ),
    ),
  );
  addTearDown(service.close);
  return service;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late LegadoJsContext ctx;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    ctx = LegadoJsContext(
      source: _source,
      baseUrl: _base,
      book: {'name': 'X', 'author': 'Y'},
      chapter: {'title': '1.2'},
    );
  });
  tearDown(LegadoSourceStore.instance.resetForTest);

  test('章节替换使用 Java 横向空白定义，原样保留 h 和反斜杠', () {
    final rules = _service().ruleEngine;
    String replace(String regex, String value) =>
        rules.evalStringSync('##$regex##', content: value, baseUrl: _base);
    const repeated = r'(?<=(\d{1,5})章\h)\1[、：，]?';
    expect(replace(repeated, '第1章 1、海岛'), '第1章 海岛');
    expect(replace(repeated, '第1章h1、海岛'), '第1章h1、海岛');
    expect(
      replace(r'[\h_]+', 'a_\t\u00a0\u1680\u180e\u2007\u202f\u205f\u3000b\nc'),
      'ab\nc',
    );
    expect(replace(r'(?<=a)\H', 'ah a\nb a\tc'), 'a ab a\tc');
    expect(replace(r'(?<=a)[\H_]', 'ah a b a\u3000c'), 'a a b a\u3000c');
    expect(replace(r'\\h', r'a\hb'), 'ab');
  });

  test('首个详情链接替换为空时保留当前页，不能改用同一行的其他链接', () async {
    const doc =
        '<div class="book"><a href="javascript:;">Book</a>'
        '<a href="/other">Other</a></div>';
    const rule = 'a@href##^javascript:.*##';
    final service = _service(doc);
    final result = await service.search(
      _source.copyWith(
        searchUrl: '/search',
        ruleSearch: const LegadoSearchRule(
          bookList: '.book',
          name: 'a.0@text',
          bookUrl: rule,
        ),
      ),
      'Book',
    );
    expect(result.single.bookUrl, '$_base/search');
    final rules = service.ruleEngine;
    expect(
      rules.evalStringSync(rule, content: doc, baseUrl: _base, isUrl: true),
      isEmpty,
    );
    expect(
      await rules.evalStringList(rule, content: doc, ctx: ctx, isUrl: true),
      ['$_base/other'],
    );
  });

  test('链接单值交给脚本第一项，属性列表在去重前保留非空白值的空格', () async {
    final rules = _service().ruleEngine;
    const doc =
        '<a href="javascript:go(42)" data-id="x">a</a>'
        '<a href="/other" data-id=" x ">b</a><a data-id="  ">c</a>';
    expect(
      await rules.evalString(
        'a@href@js:result.replace("javascript:go(42)", "/42")',
        content: doc,
        ctx: ctx,
        isUrl: true,
      ),
      '$_base/42',
    );
    expect(
      await rules.evalStringList(
        'a@data-id@js:result.map(x=>"["+x+"]")',
        content: doc,
        ctx: ctx,
      ),
      ['[x]', '[ x ]'],
    );
  });

  test('同一选择分支的重复属性仅保留首次，文字与跨分支结果仍保留', () async {
    final rules = _service().ruleEngine;
    const doc =
        '<a href="/b" data-id="1">A</a><a href="/a">A</a>'
        '<a href="/b" data-id="1">A</a>';
    List<String> values(String rule) =>
        rules.evalStringListSync(rule, content: doc, baseUrl: _base);
    expect(values('a@href'), ['/b', '/a']);
    expect(values('a@data-id'), ['1']);
    expect(values('a@href&&a@href'), ['/b', '/a', '/b', '/a']);
    for (final field in ['text', 'ownText', 'textNodes']) {
      expect(values('a@$field'), ['A', 'A', 'A']);
    }
    expect(
      await rules.evalStringList('@js:["A","A"]', content: doc, ctx: ctx),
      ['A', 'A'],
    );
  });

  test('链接模式在正则或脚本改写之后才排除伪链接，单值保持首项语义', () async {
    final rules = _service().ruleEngine;
    const doc = '<a href="javascript:go(42)">A</a><a href="/2">B</a>';
    expect(
      await rules.evalString('a@href', content: doc, ctx: ctx, isUrl: true),
      isEmpty,
    );
    expect(
      rules.evalStringSync('a@href', content: doc, baseUrl: _base, isUrl: true),
      isEmpty,
    );
    expect(
      rules.evalStringListSync(
        'a@href',
        content: doc,
        baseUrl: _base,
        isUrl: true,
      ),
      ['$_base/2'],
    );
    expect(rules.evalStringListSync('a@href', content: doc, baseUrl: _base), [
      'javascript:go(42)',
      '/2',
    ]);
    expect(
      await rules.evalStringList(
        r'a@href##javascript:go\((\d+)\)##/book/$1',
        content: doc,
        ctx: ctx,
        isUrl: true,
      ),
      ['$_base/book/42', '$_base/2'],
    );
    expect(
      await rules.evalStringList(
        'a@href@js:result.map(x=>x.replace("javascript:go(42)", "/42"))',
        content: doc,
        ctx: ctx,
        isUrl: true,
      ),
      ['$_base/42', '$_base/2'],
    );
    expect(
      await rules.evalStringList(
        '@js:["javascript:;","/2","/2"]',
        content: doc,
        ctx: ctx,
        isUrl: true,
      ),
      ['$_base/2'],
    );
  });

  test('JSON 搜索行的相对详情地址重开后仍指向同一本书，读取未加引号的 OG 字段', () async {
    final source = _source.copyWith(
      searchUrl: '/api/search?q={{key}}',
      ruleSearch: const LegadoSearchRule(
        bookList: r'$..search[*]',
        name: r'$.book_name',
        bookUrl: r'{{$.book_list_url}}',
      ),
      ruleBookInfo: const LegadoBookInfoRule(
        author: '[property=og:novel:author]@content',
        intro: '[property=og:description]@content',
        coverUrl: '[property=og:image]@content',
        lastChapter: '[property=og:novel:latest_chapter_name]@content##^Vol ',
      ),
    );
    final paths = <String>[];
    LegadoBookService service() {
      final api = LegadoBookService(
        client: MockClient((request) async {
          final path = request.url.path;
          paths.add(path);
          if (path == '/api/search') {
            return http.Response(
              '{"data":{"search":['
              '{"book_name":"A","book_list_url":"/books/1"},'
              '{"book_name":"B","book_list_url":"../books/2"}]}}',
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          if (path != '/books/2') return http.Response('', 404);
          return http.Response(
            '<html><head>'
            '<meta property="og:novel:author" content="Writer B">'
            '<meta property="og:description" content="Story B">'
            '<meta property="og:image" content="covers/b.jpg">'
            '<meta property="og:novel:latest_chapter_name" content="Vol 12">'
            '</head><body>Details</body></html>',
            200,
          );
        }),
      );
      addTearDown(api.close);
      return api;
    }

    final rows = await service().search(source, 'Book');
    expect(rows.map((row) => row.name), ['A', 'B']);
    expect(rows.map((row) => row.bookUrl), [
      '$_base/books/1',
      '$_base/books/2',
    ]);
    final selected = rows.last;
    expect(await LegadoReaderBridge.rememberBook(source, selected), isTrue);
    final saved = await LegadoReaderBridge.loadRememberedBook(
      selected.scopedBookId,
    );
    final detail = await service().bookInfo(source, saved!);
    expect(paths, ['/api/search', '/books/2']);
    expect(detail.scopedBookId, selected.scopedBookId);
    expect(detail.author, 'Writer B');
    expect(detail.intro, 'Story B');
    expect(detail.coverUrl, '$_base/books/covers/b.jpg');
    expect(detail.lastChapter, '12');
  });

  test('未加引号的冒号属性支持嵌套筛选，保留正则、引号内文本及普通选择器', () async {
    final rules = _service().ruleEngine;
    const page =
        '<head>'
        '<meta property="og:description" data-lang="zh:TW" content="TW">'
        '<meta property="og:description" data-lang="zh:CN" content="CN">'
        '<meta property="og:novel:author" content="Author">'
        '<meta name="plain" data-rule="[property=og:description]" content="Plain">'
        '</head><body><p>[property=og:description]</p></body>';
    String read(String rule) =>
        rules.evalStringSync(rule, content: page, baseUrl: _base);
    expect(read('meta[property~=^og:novel:author\$]@content'), 'Author');
    expect(read('meta[property="og:novel:author"]@content'), 'Author');
    expect(read("meta[property='og:novel:author']@content"), 'Author');
    expect(
      read('meta[data-rule="[property=og:description]"]@content'),
      'Plain',
    );
    expect(read('meta[name=plain]@content'), 'Plain');
    expect(
      read('p:contains([property=og:description])@text'),
      '[property=og:description]',
    );
    expect(
      read('meta[property=og:description]:not([data-lang=zh:TW])@content'),
      'CN',
    );
    final elements = await rules.evalElements(
      '@css:head > meta[property=og:description][data-lang=zh:CN]',
      content: page,
      ctx: ctx,
    );
    expect(elements, hasLength(1));
    expect(
      await rules.evalString('content', content: elements.single, ctx: ctx),
      'CN',
    );
  });

  test('整页的 CSS、简写和元素规则都能读取 head，保留正文节点', () async {
    final rules = _service().ruleEngine;
    for (final body in ['', '<p>One</p>', '<p>One</p><p>Two</p>']) {
      final page =
          '<html><head><title>Book</title>'
          '<meta property="og:novel:author" content="A">'
          '<meta name="intro" content="B"></head><body>$body</body></html>';
      String read(String rule) =>
          rules.evalStringSync(rule, content: page, baseUrl: _base);
      expect(read('[property="og:novel:author"]@content'), 'A');
      expect(read('@css:meta[name=intro]@content'), 'B');
      expect(read('title@text'), 'Book');
      expect(read('tag.head@tag.title@text'), 'Book');
      expect(read('html@head@meta[name=intro]@content'), 'B');
      expect(read('p.0@text'), body.isEmpty ? '' : 'One');
      final rows = await rules.evalElements('meta', content: page, ctx: ctx);
      expect(rows, hasLength(2));
      expect(read('meta@content'), 'A\nB');
    }
  });

  test('搜索行和表格片段的根属性、直接子项与查询范围独立', () async {
    final rules = _service().ruleEngine;
    const html =
        '<head><title>Page</title></head><body><table>'
        '<tr data-id="one"><td>A</td><td>B</td></tr>'
        '<tr data-id="two"><td>C</td></tr></table></body>';
    final rows = await rules.evalElements('tr', content: html, ctx: ctx);
    expect(rows, hasLength(2));
    Future<String> read(String rule) =>
        rules.evalString(rule, content: rows.first, ctx: ctx);
    expect(await read('data-id'), 'one');
    expect(await read('children.1@text'), 'B');
    expect(await read('td@text'), 'A\nB');
    expect(await read('title@text'), isEmpty);
  });

  test('详情 init 将字段范围限制在所选容器并保留相对目录链接', () async {
    const markup =
        '<section class="info"><h1>Other</h1>'
        '<a href="/other">Wrong</a></section>'
        '<section id="bookinfo" class="info"><h1>BookX</h1>'
        '<a href="toc">Index</a></section>';
    for (final init in [
      '#bookinfo',
      'class.info.1',
      '//section[@id="bookinfo"]',
    ]) {
      final source = _source.copyWith(
        ruleBookInfo: LegadoBookInfoRule(
          init: init,
          name: 'h1@text',
          tocUrl: 'a@href',
        ),
      );
      final detail = await _service(markup).bookInfo(source, _book);
      expect(detail.name, 'BookX', reason: init);
      expect(detail.tocUrl, '$_base/books/toc', reason: init);
    }
  });

  test('详情 init 保留全部命中的节点，未命中时不会从整页捡回无关字段', () async {
    const markup =
        '<h1>Other</h1><div class="info"><h1>BookX</h1></div>'
        '<div class="info"><a href="/toc">Index</a></div>';
    Future<LegadoBookItem> read(String init) => _service(markup).bookInfo(
      _source.copyWith(
        ruleBookInfo: LegadoBookInfoRule(
          init: init,
          name: 'h1@text',
          tocUrl: 'a@href',
        ),
      ),
      _book,
    );
    final detail = await read('.info');
    expect(detail.name, 'BookX');
    expect(detail.tocUrl, '$_base/toc');
    expect((await read('#missing')).name, isEmpty);
    expect((await read('')).tocUrl, '$_base/toc');
  });

  test('详情 init 保留 JSON 对象、数组和 JS 对象的字段结构', () async {
    const data = '{"books":[{"name":"A"},{"name":"B","toc":"../toc"}]}';
    for (final (init, name, toc) in [
      (r'$.books[1]', r'$.name', r'$.toc'),
      (r'$.books', r'$[1].name', r'$[1].toc'),
      ('@js:JSON.parse(result).books[1]', '@js:result.name', r'$.toc'),
    ]) {
      final source = _source.copyWith(
        ruleBookInfo: LegadoBookInfoRule(init: init, name: name, tocUrl: toc),
      );
      final detail = await _service(data).bookInfo(source, _book);
      expect(detail.name, 'B', reason: init);
      expect(detail.tocUrl, '$_base/toc', reason: init);
    }
  });

  test('JSONPath 搜索列表允许根数组的点号后接方括号', () async {
    final source = _source.copyWith(
      searchUrl: '/find?q={{key}}',
      ruleSearch: const LegadoSearchRule(
        bookList: r'$.[*]',
        name: r'$.novelName@put:{gid:enid}',
        bookUrl: r'/book/@get:{gid}',
      ),
    );
    final hits = await _service(
      '[{"novelName":"A","enid":1},{"novelName":"B","enid":2}]',
    ).search(source, 'A');
    expect(hits.map((hit) => hit.name), ['A', 'B']);
    expect(hits.map((hit) => hit.bookUrl), ['$_base/book/1', '$_base/book/2']);
  });

  test('JSONPath 详情末项和倒序目录兼容点号后的下标与通配符', () async {
    final source = _source.copyWith(
      ruleBookInfo: const LegadoBookInfoRule(lastChapter: r'$.[-1].title'),
      ruleToc: const LegadoTocRule(
        chapterList: r'-$.data.[*]',
        chapterName: r'$.chapter_name',
        chapterUrl: r'$.link',
      ),
    );
    final detail = await _service(
      '[{"title":"A"},{"title":"B"}]',
    ).bookInfo(source, _book);
    final toc = await _service(
      '{"data":[{"chapter_name":"B","link":"/b"},'
      '{"chapter_name":"A","link":"/a"}]}',
    ).probeToc(source, detail);
    expect(detail.lastChapter, 'B');
    expect(toc.map((ch) => ch.title), ['A', 'B']);
    expect(toc.map((ch) => ch.url), ['$_base/a', '$_base/b']);
  });

  test('JSONPath 裸路径识别点号后的通配符与负下标', () async {
    final rules = _service().ruleEngine;
    const page = '{"categoryNames":[{"className":"A"},{"className":"B"}]}';
    expect(
      await rules.evalStringList(
        'categoryNames.[*].className',
        content: page,
        ctx: ctx,
      ),
      ['A', 'B'],
    );
    expect(
      await rules.evalString(
        'categoryNames.[-1].className',
        content: page,
        ctx: ctx,
      ),
      'B',
    );
  });

  test('JSONPath 允许方括号后的字段省略点号，保留键和过滤值内的括号', () async {
    final rules = _service().ruleEngine;
    const page =
        '{"data":{"page":[{"image":"a.jpg"},{"image":"b.jpg"}],'
        '"fallback":{"image":"alt"}},"x]key":"ok","nested":[{"tag":"x]value"}]}';
    for (final entry in {
      r'$.data.page[*]image': ['a.jpg', 'b.jpg'],
      r'$.data.page[0]image': ['a.jpg'],
      'data.page[0]image': ['a.jpg'],
      r'/images/{$.data.page[0]image}': ['/images/a.jpg'],
      r'$.data.page[-1]image': ['b.jpg'],
      r'$.data.page[0:2]image': ['a.jpg', 'b.jpg'],
      r"$.data['fallback']image": ['alt'],
      r'$.data.page[?(@.image)]image': ['a.jpg', 'b.jpg'],
      r"$['x]key']": ['ok'],
      r"$.nested[?(@.tag=='x]value')]tag": ['x]value'],
    }.entries) {
      expect(
        await rules.evalStringList(entry.key, content: page, ctx: ctx),
        entry.value,
        reason: entry.key,
      );
    }
    expect(
      await rules.evalString(
        r'''@js:java.getStringList("$.data.page[*]image").toArray().map(a=>'<img src="'+a+'">').join("\n")''',
        content: page,
        ctx: ctx,
      ),
      '<img src="a.jpg">\n<img src="b.jpg">',
    );
  });

  test('JSONPath 裸路径对应的模板保留负下标及周围文字', () async {
    final rules = _service().ruleEngine;
    expect(
      await rules.evalString(
        r'/kind/{$.categoryNames.[-1].className}',
        content: '{"categoryNames":[{"className":"A"},{"className":"B"}]}',
        ctx: ctx,
      ),
      '/kind/B',
    );
  });

  test('JSONPath 点号兼容不改写引号内的键或递归选择器', () async {
    final rules = _service().ruleEngine;
    const page = '{"nested":{"a.[*]":[{"title":"A"}]}}';
    expect(
      await rules.evalElement(r"$..['a.[*]'].[*]", content: page, ctx: ctx),
      [
        {'title': 'A'},
      ],
    );
    expect(
      await rules.evalString(
        r'@JSON:$.nested["a.[*]"].[0].title',
        content: page,
        ctx: ctx,
      ),
      'A',
    );
  });

  test('JSONPath 搜索列表首支为对象时回退到嵌套数组，数组首支仍优先', () async {
    final source = _source.copyWith(
      searchUrl: '/find?q={{key}}',
      ruleSearch: const LegadoSearchRule(
        bookList: r'$.data||$.data.data[*]||$.data[*]',
        name: r'$.comic_name@put:{bid:$.comic_id}',
        bookUrl: r'/item/@get:{bid}',
      ),
    );
    const rows =
        '[{"comic_name":"A","comic_id":7},{"comic_name":"B","comic_id":8}]';
    for (final body in ['{"data":{"data":$rows}}', '{"data":$rows}']) {
      final hits = await _service(body).search(source, 'A');
      expect(hits.map((hit) => hit.name), ['A', 'B']);
      expect(hits.map((hit) => hit.bookUrl), [
        '$_base/item/7',
        '$_base/item/8',
      ]);
    }
  });

  test('JSONPath 列表回退不改变单对象、标量、详情初始化或 JS 链', () async {
    const page = '{"data":{"title":"A"},"more":[{"title":"B"}]}';
    final rules = _service().ruleEngine;
    Future<List<Object>> rows(String path) =>
        rules.evalElements(path, content: page, ctx: ctx);
    expect(await rows(r'$.data'), ['{"title":"A"}']);
    expect(await rows(r'$.data||$.data'), ['{"title":"A"}']);
    expect(await rows(r'$.data.title'), ['A']);
    expect(await rows(r'$.data||$.more[*]'), ['{"title":"B"}']);
    expect(await rows(r'$.missing||$.data'), ['{"title":"A"}']);
    expect(await rows(r'$.more[*]||$.data'), ['{"title":"B"}']);
    expect(await rows(r'$.data.title||$.more[*]'), ['A']);
    expect(await rules.evalElement(r'$.data', content: page, ctx: ctx), {
      'title': 'A',
    });
    expect(
      await rules.evalString(
        r'$.data.title||$.more[0].title',
        content: page,
        ctx: ctx,
      ),
      'A',
    );
    expect(await rows(r'$.data@js:JSON.parse(result).title'), ['A']);
  });

  test('Jayway 递归过滤保留根节点，按深度优先顺序返回目录项', () async {
    const page =
        '{"title":"top","nested":{"title":"sub"},'
        '"other":{"list":[{"title":"leaf"}]}}';
    final rules = _service().ruleEngine;
    for (final rule in [r'.[?(@.title)]', r'$..[?(@.title)]']) {
      final rows = await rules.evalElements(rule, content: page, ctx: ctx);
      expect(
        [for (final row in rows) jsonDecode(row as String)['title']],
        ['top', 'sub', 'leaf'],
      );
    }
    expect(
      await rules.evalStringList(
        r'$[?(@.title)].title',
        content: page,
        ctx: ctx,
      ),
      ['top'],
    );
  });

  test('Jayway 递归过滤遍历嵌套列表，后续条件仍能引用原文档', () async {
    final rules = _service().ruleEngine;
    const page =
        '[{"title":"a"},{"title":"b","nested":[{"title":"b1"}]},'
        '[{"title":"c"}],{"other":1}]';
    expect(
      await rules.evalStringList(
        '.[?(@.title)].title',
        content: page,
        ctx: ctx,
      ),
      ['a', 'b', 'b1', 'c'],
    );
    expect(
      await rules.evalStringList(
        r'$.list..[?(@.title)].items[?(@.id==$.wanted)].name',
        content:
            '{"wanted":2,"list":{"title":"a","items":[{"id":2,"name":"x"}]}}',
        ctx: ctx,
      ),
      ['x'],
    );
    expect(
      await rules.evalElement(
        '.[?(@.title)]',
        content: '{"books":[{"id":1},{}]}',
        ctx: ctx,
      ),
      isEmpty,
    );
  });

  test('Jayway 递归按字段存在性判断，保留空值、假值和空字符串', () async {
    expect(
      await _service().ruleEngine.evalElement(
        r'$..[?(@.title)]',
        content: '[{"title":null},{"title":false},{"title":""},{"other":1}]',
        ctx: ctx,
      ),
      [
        {'title': null},
        {'title': false},
        {'title': ''},
      ],
    );
  });

  test('Jayway 递归路径可以插入同一行的链接和封面模板', () async {
    expect(
      await _service().ruleEngine.evalString(
        r'/read/{$..url}?cover={$..cover}&link={$..request_url}',
        content: '{"nested":{"url":"a","cover":"b","request_url":"c"}}',
        ctx: ctx,
      ),
      '/read/a?cover=b&link=c',
    );
  });

  test('Jayway 搜索列表的通配符选中对象后按对象本身过滤', () async {
    final source = _source.copyWith(
      searchUrl: '/find?q={{key}}',
      ruleSearch: const LegadoSearchRule(
        bookList: r'@JSon:$.*[?(@.novelName)]&&$.*[?(@.novelname)]',
        name: r'@JSon:$.novelname||$.novelName',
        bookUrl: r'$.link',
      ),
    );
    final hits = await _service(
      '[{"novelname":"B","link":"/b"},{"novelName":"A","link":"/a"},'
      '{"nested":{"novelName":"Wrong","link":"/wrong"}}]',
    ).search(source, 'A');
    expect(hits.map((hit) => hit.name), ['A', 'B']);
    expect(hits.map((hit) => hit.bookUrl), ['$_base/a', '$_base/b']);
  });

  test('Jayway 混合对象和数组按原序筛选并继续读取后续字段', () async {
    const page =
        '{"single":{"format":3,"title":"A"},'
        '"group":[{"format":2,"title":"B"},{"format":3,"title":"C"}],'
        '"other":{"child":{"format":3,"title":"Wrong"}}}';
    final rules = _service().ruleEngine;
    expect(
      await rules.evalStringList(
        r'@JSon:$.*[?(@.format==3)].title',
        content: page,
        ctx: ctx,
      ),
      ['A', 'C'],
    );
    expect(
      await rules.evalElement(
        r'$.single[?(@.format==3)]',
        content: page,
        ctx: ctx,
      ),
      [
        {'format': 3, 'title': 'A'},
      ],
    );
  });

  test('Jayway 数组过滤保留根引用、复合条件和带方括号的字面值', () async {
    const page =
        '{"min":2,"data":[{"type":"x.[*]","rank":1,"title":"A"},'
        '{"type":"x.[*]","rank":2,"title":"B"},'
        '{"type":"other","rank":3,"title":"C"}]}';
    expect(
      await _service().ruleEngine.evalStringList(
        r'$.data[?(@.type=="x.[*]" && @.rank >= $.min)].title',
        content: page,
        ctx: ctx,
      ),
      ['B'],
    );
  });

  test('Jayway 对象过滤区分根引用、空字段和引号中的路径字面值', () async {
    const page =
        r'{"min":2,"single":{"rank":2,"note":null,"label":"$.[*]","id":7}}';
    final rules = _service().ruleEngine;
    expect(
      await rules.evalString(
        r'$.single[?(@.rank >= $.min && @.note == null && @.label=="$.[*]")].id',
        content: page,
        ctx: ctx,
      ),
      '7',
    );
    expect(
      await rules.evalStringList(
        r'$.single[?(@.rank < $.min)].id',
        content: page,
        ctx: ctx,
      ),
      isEmpty,
    );
  });

  test('连续 Jayway 过滤逐段判断对象与数组，保留原根和引号内的路径', () async {
    const group =
        r'{"ok":true,"book":{"id":1,"title":"A","label":"$[?(@.x)]",'
        r'"nested":{"id":1,"title":"Wrong"}}}';
    final rules = _service().ruleEngine;
    for (final groups in [group, '[$group]']) {
      final page = '{"wanted":1,"groups":$groups}';
      for (final path in [
        r'$.groups[?(@.ok)].book[?(@.id==1)].title',
        r'$.groups[?(@.ok)].book[?(@.id==$.wanted && @.label=="$[?(@.x)]")].title',
      ]) {
        expect(await rules.evalStringList(path, content: page, ctx: ctx), [
          'A',
        ], reason: '$groups using $path');
      }
    }
    const mixed =
        '{"groups":[$group,{"ok":true,"book":[{"id":1,"title":"B"},'
        '{"id":2,"title":"Skip"}]}]}';
    expect(
      await rules.evalStringList(
        r'$.groups[?(@.ok)].book[?(@.id==1)].title',
        content: mixed,
        ctx: ctx,
      ),
      ['A', 'B'],
    );
  });

  test('JSON 初始化不定路径即便只命中一个对象也维持数组语义', () async {
    const page = '{"books":[{"name":"only","toc":"/one"}]}';
    final rules = _service().ruleEngine;
    for (final path in [
      r'$.books[*]',
      r'$.books[?(@.name=="only")]',
      r'$.books[0:1]',
      r'$..name',
    ]) {
      final result = await rules.evalElement(path, content: page, ctx: ctx);
      expect(result, isA<List>(), reason: path);
      expect(result, hasLength(1), reason: path);
    }
    final source = _source.copyWith(
      ruleBookInfo: const LegadoBookInfoRule(
        init: r'$.books[*]',
        name: r'$[0].name',
        tocUrl: r'$[0].toc',
      ),
    );
    final info = await _service(page).bookInfo(source, _book);
    expect(info.name, 'only');
    expect(info.tocUrl, '$_base/one');
    expect(
      await rules.evalElement(r'$.books[0]', content: page, ctx: ctx),
      isA<Map>(),
    );
    expect(
      await rules.evalElement(
        r'$.books[?(@.name=="missing")]',
        content: page,
        ctx: ctx,
      ),
      isEmpty,
    );
    expect(
      await rules.evalElement(r'$.books[0,9]', content: page, ctx: ctx),
      isA<List>(),
    );
    expect(
      await rules.evalElement(
        r"$['a*b..[0:2]']",
        content: '{"a*b..[0:2]":"literal"}',
        ctx: ctx,
      ),
      'literal',
    );
    expect(
      await rules.evalElement(
        r'$.books[*].tags',
        content: '{"books":[{"tags":["A","B"]}]}',
        ctx: ctx,
      ),
      [
        ['A', 'B'],
      ],
    );
  });

  test('模板作主表达式时也执行后缀，脚本或字段里的 ## 仍然是字面值', () async {
    final rules = _service().ruleEngine;
    ctx.book['name'] = 'X##Z';
    for (final template in [
      '{{book.name}}##X##Y',
      '{{"X##Z"}}##X##{{book.author}}',
      '{{"X##Z".replace("X","Y")}}',
    ]) {
      expect(
        await rules.evalString(template, content: '', ctx: ctx),
        'Y##Z',
        reason: template,
      );
    }
  });

  test('CSS 属性中的 @ 不截断，嵌套的同名选择器先返回外层', () async {
    final rules = _service().ruleEngine;
    const page =
        '<div class="row" data-id="outer"><div class="row" data-id="inner">'
        '<a data-from="a@b" href="/one">mail</a></div></div>';
    expect(
      await rules.evalString(
        'a[data-from="a@b"]@href',
        content: page,
        ctx: ctx,
      ),
      '/one',
    );
    expect(
      await rules.evalElements('a[data-from="a@b"]', content: page, ctx: ctx),
      hasLength(1),
    );
    expect(
      await rules.evalStringList('class.row@data-id', content: page, ctx: ctx),
      ['outer', 'inner'],
    );
    const nested = '<article><i></i>$page</article>';
    expect(
      await rules.evalStringList(
        'class.row.0@.row:first-child@data-id',
        content: nested,
        ctx: ctx,
      ),
      ['inner'],
    );
    expect(
      await rules.evalStringList(
        'class.row.0@.row:last-child@data-id',
        content: nested,
        ctx: ctx,
      ),
      ['outer', 'inner'],
    );
    expect(
      await rules.evalString('class.row.1@data-id', content: page, ctx: ctx),
      'inner',
    );
  });

  test('模板只出现在 ## 后时先提取，再对每个结果作替换', () async {
    final rules = _service().ruleEngine;
    const html = '<p>Xa</p><p>Xb</p>';
    for (final rule in [
      'p@text##X##Y',
      'p@text##{{book.name}}##Y',
      'p@text##X##{{book.author}}',
      'p@text##{{"X"}}##{{book.author}}',
    ]) {
      expect(await rules.evalString(rule, content: html, ctx: ctx), 'Ya\nYb');
      expect(await rules.evalStringList(rule, content: html, ctx: ctx), [
        'Ya',
        'Yb',
      ]);
    }
    expect(
      await rules.evalString('p@text##{{book.name}}', content: html, ctx: ctx),
      'a\nb',
    );
    expect(
      await rules.evalString(
        '{{book.name}}-{{book.author}}',
        content: html,
        ctx: ctx,
      ),
      'X-Y',
    );
  });

  test('动态后缀支持标题转义、捕获组和含规则分隔符的插入值', () async {
    final rules = _service().ruleEngine;
    ctx.book['author'] = 'Y##Z&&W||Q%%R';
    expect(
      await rules.evalString(
        r'p@text##^{{title}}({{book.name}})##$1{{book.author}}',
        content: '<p>1.2X</p><p>1a2X</p>',
        ctx: ctx,
      ),
      'XY##Z&&W||Q%%R\n1a2X',
    );
    expect(
      await rules.evalString(
        r'$.body##{{book.name}}\d+##ok',
        content: '{"body":"X123"}',
        ctx: ctx,
      ),
      'ok',
    );
  });

  test('书源 @html 合并匹配元素的外层标签，去掉脚本样式并保持 @all 原样', () async {
    const one = '<div id="k"><i>A</i></div>';
    const two =
        '<div class="other">B<script>run()</script><style>.b{}</style></div>';
    const page = one + two;
    final rules = _service().ruleEngine;
    expect(await rules.evalString('div.0@html', content: page, ctx: ctx), one);
    expect(await rules.evalStringList('div@html', content: page, ctx: ctx), [
      '$one\n<div class="other">B</div>',
    ]);
    expect(await rules.evalStringList('div@all', content: page, ctx: ctx), [
      '$one\n$two',
    ]);
    expect(await rules.evalStringList('div@text', content: page, ctx: ctx), [
      'A',
      'B',
    ]);
  });

  test('正文服务按段落外层属性清理，保留其余段落和显式换行', () async {
    final service = _service(
      '<p class="chapter">甲<br>乙</p><p class="ad">推广</p>'
      '<p>丙<style>.p{}</style><script>run()</script></p>',
    );
    final source = _source.copyWith(
      ruleContent: const LegadoContentRule(
        content: 'p@html##<p class="ad">.*?</p>',
      ),
    );
    final chapter = await service.content(
      source,
      _book,
      const LegadoChapterItem(index: 0, title: '标题', url: '$_base/read'),
    );
    expect(chapter.paragraphs, ['甲', '乙', '丙']);
  });

  test('%% 按第一组轮数交错，字符串忽略空组，Jsoup 元素保留空组', () async {
    final rules = _service().ruleEngine;
    const html = '<i>I</i><b>B</b><b>C</b><u>U</u><u>V</u>';
    for (final (tags, expected) in [
      ('i%%b', ['I', 'B']),
      ('b%%i', ['B', 'I', 'C']),
      ('b%%u', ['B', 'U', 'C', 'V']),
      ('b%%i%%u', ['B', 'I', 'U', 'C', 'V']),
      ('b%%s%%u', ['B', 'U', 'C', 'V']),
      ('s%%b', ['B', 'C']),
      ('s%%a', <String>[]),
    ]) {
      final textRules = tags.split('%%').map((tag) => '$tag@text').join('%%');
      expect(
        await rules.evalStringList(textRules, content: html, ctx: ctx),
        expected,
        reason: textRules,
      );
      final rows = await rules.evalElements(tags, content: html, ctx: ctx);
      final selected = [
        for (final row in rows)
          await rules.evalString('text', content: row, ctx: ctx),
      ];
      expect(selected, tags.startsWith('s') ? isEmpty : expected, reason: tags);
    }
    expect(
      await rules.evalElements(
        r'$.none%%$.books',
        content: '{"books":["A","B"]}',
        ctx: ctx,
      ),
      ['A', 'B'],
    );
    expect(await rules.evalElements('//s%%//b', content: html, ctx: ctx), [
      '<b>B</b>',
      '<b>C</b>',
    ]);
  });
}
