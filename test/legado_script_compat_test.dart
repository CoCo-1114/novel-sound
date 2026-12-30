import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:fqapp/services/legado_webview_client.dart';

const _base = 'https://script.example.test';
const _source = LegadoBookSource(
  bookSourceName: '脚本测试',
  bookSourceUrl: _base,
  searchUrl: '/search?q={{key}}',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final store = LegadoSourceStore.instance;
  late LegadoBookService service;
  late LegadoJsContext ctx;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    store.resetForTest();
    ctx = LegadoJsContext(source: _source, baseUrl: _base);
    service = LegadoBookService();
  });

  tearDown(() {
    LegadoWebViewClient.debugHandler = null;
    service.close();
  });

  test('顶层 var 重声明保留宿主变量，严格模式和局部遮蔽不变', () async {
    final input = LegadoJsContext(
      source: _source,
      baseUrl: _base,
      key: '山 河',
      page: 7,
    );
    expect(
      await service.jsEngine.eval(r"""
      "use strict";
      var label = 'x', key = "　" + key, page = page + 1;
      function local(){ var key = typeof key; return key; }
      [label, key, page, local()].join("|")
    """, input),
      'x|　山 河|8|undefined',
    );
    expect(
      await service.jsEngine.eval(
        'var key = key+"!"; await Promise.resolve(key)',
        input,
      ),
      '山 河!',
    );
    expect(
      await service.jsEngine.eval(
        'var label = "var key"; let key = "local"; key',
        input,
      ),
      'local',
    );
    expect(input.key, '山 河');
  });

  test('脚本自定义 globalThis 时仍使用注入的搜索词', () async {
    final input = LegadoJsContext(source: _source, baseUrl: _base, key: '山河');
    for (final type in ['var', 'let', 'const']) {
      expect(
        await service.jsEngine.eval(
          '"use strict"; $type globalThis = {}; var key = "书:" + key; key',
          input,
        ),
        '书:山河',
      );
    }
  });

  test('书籍目录属性和方法读写同一快照', () async {
    ctx.book['totalChapterNum'] = 42;
    expect(
      await service.jsEngine.eval('''
      book.reverseToc = true;
      [book.getReverseToc(), book.reverseToc, book.getTotalChapterNum()].join("|")
    ''', ctx),
      'true|true|42',
    );
    expect(ctx.book['reverseToc'], isTrue);
  });

  test('普通脚本允许 as 变量，不改写字符串、属性名和正则', () async {
    final value = await service.jsEngine.eval(r'''
        var as = "value";
        var obj = {as: "as"};
        // as
        [as, obj.as, obj["as"], /as/.source, `as=${as}`].join("|")
      ''', ctx);
    expect(value, 'value|as|as|as|as=value');
  });

  test('source.key 与 getKey() 一致，切换书源时不沿用上一条地址', () async {
    for (final url in [_base, 'https://next.example.test/books']) {
      final value = await service.jsEngine.eval(
        '[source.key, source.getKey(), source.bookSourceUrl].join("|")',
        LegadoJsContext(
          source: _source.copyWith(bookSourceUrl: url),
          baseUrl: 'https://page.example.test/',
        ),
      );
      expect(value, '$url|$url|$url');
      expect(
        await service.jsEngine.eval(
          '[source.tag, source.getTag()].join("|")',
          LegadoJsContext(
            source: _source.copyWith(bookSourceName: '名称$url'),
            baseUrl: _base,
          ),
        ),
        '名称$url|名称$url',
      );
    }
  });

  test('source.variable 与存取方法共享当前书源的变量，换源后隔离', () async {
    await service.jsEngine.eval('source.variable = "甲";', ctx);
    expect(await service.jsEngine.eval('source.getVariable()', ctx), '甲');
    final other = LegadoJsContext(
      source: _source.copyWith(bookSourceUrl: 'https://second.example.test'),
      baseUrl: _base,
    );
    expect(
      await service.jsEngine.eval(
        'source.setVariable("乙"); source.variable',
        other,
      ),
      '乙',
    );
    expect(await service.jsEngine.eval('source.variable', ctx), '甲');
  });

  test('book.variable 区分未设置与空串，和按键读取的规则变量隔离', () async {
    ctx.variables['row'] = 'local';
    expect(await service.jsEngine.eval('book.variable == null', ctx), isTrue);
    await service.jsEngine.eval('book.variable = "";', ctx);
    expect(
      await service.jsEngine.eval('book.getVariable() === ""', ctx),
      isTrue,
    );
    await service.jsEngine.eval('book.setVariable("甲");', ctx);
    expect(
      await service.jsEngine.eval(
        '[book.variable, book.getVariable("row")].join("|")',
        ctx,
      ),
      '甲|local',
    );
    expect(ctx.variables, {'row': 'local'});
    expect(
      await service.jsEngine.eval('book.variable == null', ctx.row()),
      isTrue,
    );
    await service.jsEngine.eval('book.variable = null;', ctx);
    expect(await service.jsEngine.eval('book.variable == null', ctx), isTrue);
  });

  test('book.variable 的 JSON 初值和 putVariable 双向可读，不包含其他上下文', () async {
    ctx.variables['row'] = 'local';
    await service.jsEngine.eval('book.variable = JSON.stringify({x:"A"})', ctx);
    expect(await service.jsEngine.eval('book.getVariable("x")', ctx), 'A');
    await service.jsEngine.eval('book.putVariable("y", "B")', ctx);
    expect(jsonDecode(await service.jsEngine.eval('book.variable', ctx)), {
      'x': 'A',
      'y': 'B',
    });
    await service.jsEngine.eval('book.putVariable("x", null)', ctx);
    expect(jsonDecode(await service.jsEngine.eval('book.variable', ctx)), {
      'y': 'B',
    });
    await store.clearSourceSession(_source.sourceKey);
    expect(await service.jsEngine.eval('book.variable == null', ctx), isTrue);
  });

  test('目录行脚本通过原节点的五级父节点读取卷名，重名章节不串行', () async {
    const body =
        '<section><h2>First</h2><div><div><div><ul>'
        '<li class="chapter"><a href="/1">A</a></li>'
        '</ul></div></div></div></section>'
        '<section><h2>Second</h2><div><div><div><ul>'
        '<li class="chapter"><a href="/2">A</a><em class="vip"></em></li>'
        '</ul></div></div></div></section>';
    final api = LegadoBookService(
      client: MockClient((_) async => http.Response(body, 200)),
      tocCacheDirectoryProvider: () async => null,
    );
    addTearDown(api.close);
    final source = _source.copyWith(
      ruleToc: const LegadoTocRule(
        chapterList: '.chapter',
        chapterName: '''@js:
          var title = result.parentNode().parentNode().parentNode().parentNode().parentNode();
          result = title.select('h2').text() + '：' + result.text()
        ''',
        chapterUrl: 'a@href',
        isVip: "@js:result.select('em').hasClass('vip')",
        updateTime: "a@text@js:result.replace('A', 'Today')",
      ),
    );
    const book = LegadoBookItem(
      sourceUrl: _base,
      sourceName: '脚本测试',
      bookUrl: '$_base/volumes',
      name: 'Volumes',
    );
    final chapters = await api.toc(source, book);
    expect(chapters.map((c) => c.title), ['First：A', 'Second：A']);
    expect(chapters.map((c) => c.url), ['$_base/1', '$_base/2']);
    expect(chapters.map((c) => c.isVip), [false, true]);
    expect(chapters.map((c) => c.updateTime), ['Today', 'Today']);
  });

  test('搜索脚本使用原行的选择器、属性与父节点，同时保留字符串脚本', () async {
    const html =
        '<section data-author="One"><article><a href="/book">A</a></article></section>'
        '<section data-author="Two"><article><a href="/book">A</a></article></section>';
    final api = LegadoBookService(
      client: MockClient((_) async => http.Response(html, 200)),
    );
    addTearDown(api.close);
    final source = _source.copyWith(
      ruleSearch: const LegadoSearchRule(
        bookList: 'article',
        name: "@js:result.select('a').first().text()",
        author: "@js:result.parent().attr('data-author')",
        bookUrl: "@js:result.select('a').attr('href') + '/' + book.author",
        intro: "@js:result.match(/>(A)</)[1]",
        lastChapter: "@js:result.outerHtml().includes('href') ? 'Yes' : 'No'",
      ),
    );
    final rows = await api.search(source, 'A');
    expect(rows.map((r) => r.name), ['A', 'A']);
    expect(rows.map((r) => r.author), ['One', 'Two']);
    expect(rows.map((r) => r.bookUrl), ['$_base/book/One', '$_base/book/Two']);
    expect(rows.map((r) => r.intro), ['A', 'A']);
    expect(rows.map((r) => r.lastChapter), ['Yes', 'Yes']);
  });

  group('JS 内的字段和捕获', () {
    final ms = DateTime(2024, 2, 29, 13, 4, 28).millisecondsSinceEpoch;

    test('正则目录捕获传入日期脚本及单引号链接，保留 JS 自身的反向引用', () async {
      final rules = service.ruleEngine;
      final rows = await rules.evalElements(
        r':id=(\d+),title=(\w+),date=(\d+),vip=(\d),count=(\d+)',
        content: 'id=8,title=Hello,date=$ms,vip=0,count=456',
        ctx: ctx,
      );
      Future<String> read(String rule) =>
          rules.evalString(rule, content: rows.single, ctx: ctx);
      expect(
        await read(r'<js>java.timeFormat($3)+ "  " + $5 +"字"</js>'),
        '2024/02/29 13:04  456字',
      );
      expect(await read(r"@js:'/read/$1/' + ($5 + 1)"), '/read/8/457');
      expect(await read(r"@js:'/$1$2.html'"), '/8Hello.html');
      expect(await read(r"$2@js:result.replace(/(Hell)(o)/,'$2$1')"), 'oHell');
    });

    test('JS 中的数字、布尔和引号内 JSON 模板从原行读取', () async {
      final rules = service.ruleEngine;
      final raw =
          '{"wordCount":456,"publishTime":$ms,"pay":true,"type":"volume","name":"A"}';
      Future<String> read(String rule) =>
          rules.evalString(rule, content: raw, ctx: ctx);
      expect(
        await read(
          r'<js>{{$.wordCount}}+"字 "+java.timeFormat({{$.publishTime}})</js>',
        ),
        '456字 2024/02/29 13:04',
      );
      expect(
        await read(
          r'''{{$.name}}<js>var tag="{{$.type}}"=='volume'?'V':'';tag+({{$.pay}}?'*':'')+result</js>''',
        ),
        'V*A',
      );
      expect(await read(r'@js:!{{$.pay}}'), 'false');
    });

    test('脚本内的 JSON 数组按行拼接', () async {
      for (final rule in [r"@js:'{{$.tags}}'", r"@js:'{{$.tags[*]}}'"]) {
        expect(
          await service.ruleEngine.evalString(
            rule,
            content: '{"tags":["A","B"]}',
            ctx: ctx,
          ),
          'A\nB',
        );
      }
    });

    test('搜索链接在脚本计算目录后还能读取本行原始编号', () async {
      expect(
        await service.ruleEngine.evalString(
          r"<js>java.put('cid',Math.floor({{$.Id}}/1000)+1)</js>/books/{{result}}/{{$.Id}}/info",
          content: '{"Id":2345}',
          ctx: ctx,
        ),
        '/books/3/2345/info',
      );
    });

    test('多值选择后的 JS 字符串替换不使用行捕获', () async {
      expect(
        await service.ruleEngine.evalString(
          r"a@text&&b@text@js:result[0].replace(/(.)(.)/,'$2$1')",
          content: '<div><a>AB</a><b>CD</b></div>',
          ctx: ctx,
        ),
        'BA',
      );
    });

    test('模板的静态部分保留原值，插值表达式按类型求值', () async {
      expect(
        await service.ruleEngine.evalString(
          r'@js:`{{$.name}}-${{{$.name}} + ({{$.n}} + 1)}`',
          content: '{"name":"Book","n":4}',
          ctx: ctx,
        ),
        'Book-Book5',
      );
    });

    test('单引号、双引号及裸字段均只传递数据，保留换行和反斜杠', () async {
      const name = "A'B\"C\\D\nE";
      for (final rule in [
        r"@js:'{{$.name}}'",
        r'@js:"{{$.name}}"',
        r'@js:{{$.name}}',
      ]) {
        expect(
          await service.ruleEngine.evalString(
            rule,
            content: jsonEncode({'name': name}),
            ctx: ctx,
          ),
          name,
        );
      }
    });
  });

  group('Jsoup.parse 文档脚本', () {
    test('按原始链接的数值排序后映射目录字段', () async {
      final api = LegadoBookService(
        client: MockClient(
          (_) async => http.Response(
            '<ul class="list"><li><a href="10.html">Ten</a></li>'
            '<li><a href="2.html">Two</a></li></ul>',
            200,
          ),
        ),
        tocCacheDirectoryProvider: () async => null,
      );
      addTearDown(api.close);
      final source = _source.copyWith(
        ruleToc: const LegadoTocRule(
          chapterList:
              r'''+@js:org.jsoup.Jsoup.parse(result.replace(/\.html/g,"")).select('.list li a').toArray().sort((a,b)=>a.attr('href')-b.attr('href')).map(x=>({n:x.text(),u:x.attr('href')+".html"}))''',
          chapterName: 'n',
          chapterUrl: 'u',
        ),
      );
      const book = LegadoBookItem(
        sourceUrl: _base,
        sourceName: '脚本测试',
        bookUrl: '$_base/toc/1',
        name: 'Test',
      );
      final chapters = await api.toc(source, book);
      expect(chapters.map((c) => c.title), ['Two', 'Ten']);
      expect(chapters.map((c) => c.url), [
        '$_base/toc/2.html',
        '$_base/toc/10.html',
      ]);
    });

    const page =
        '<section><h2>Volume</h2><p>Text</p>'
        '<span class="ad">Other</span></section>';
    Future<String> run(String js) =>
        service.ruleEngine.evalString('@js:$js', content: page, ctx: ctx);

    test('同一脚本内多个文档、原始行和后续解析相互独立', () async {
      expect(
        await run('''
        var a = org.jsoup.Jsoup.parse(result);
        var b = org.jsoup.Jsoup.parse(result);
        a.select('.ad').remove();
        [a.select('.ad').size(), b.select('.ad').text(),
         a.selectFirst('p').parent().select('h2').text()].join('|')
      '''),
        '0|Other|Volume',
      );
      expect(
        await run("org.jsoup.Jsoup.parse(result).body().select('.ad').text()"),
        'Other',
      );
      expect(
        await service.ruleEngine.evalString(
          '.ad@text',
          content: page,
          ctx: ctx,
        ),
        'Other',
      );
    });

    test('移除文档内的指定元素后返回 HTML，保留正文与段落', () async {
      final output = await run('''
        var doc = org.jsoup.Jsoup.parse(result);
        doc.select('.ad').remove();
        doc
      ''');
      expect(output, contains('<p>Text</p>'));
      expect(output, isNot(contains('Other')));
      expect(await run("org.jsoup.Jsoup.parse(result).body().html()"), page);
    });

    test('String 转换文档及元素时读取移除节点后的最新 HTML', () async {
      final output = await run('''
        var doc = org.jsoup.Jsoup.parse(result);
        var section = doc.selectFirst('section');
        doc.select('.ad').remove();
        [String(doc),String(section),String(section.select('h2,p'))].join('|')
      ''');
      final parts = output.split('|');
      expect(parts.first, contains('<h2>Volume</h2>'));
      expect(parts[1], '<section><h2>Volume</h2><p>Text</p></section>');
      expect(parts.last, '<h2>Volume</h2>\n<p>Text</p>');
      expect(output, isNot(contains('Other')));
    });

    test('文本和属性列表可用 size、get 读取并按 Java 列表格式输出', () async {
      expect(
        await run('''
        var doc = org.jsoup.Jsoup.parse('<section><h1>A</h1><h2></h2><strong>B</strong><a href="p"></a><a href="q"></a></section>');
        var c = doc.select('h1,h2,strong').eachText();
        [c.size(), c.get(1), String(doc.select('a').eachAttr('href'))].join('|')
      '''),
        '2|B|[p, q]',
      );
    });

    test('父节点可按对象识别，移除列表项不会删除原始文档节点', () async {
      expect(
        await run('''
        var doc = org.jsoup.Jsoup.parse('<section><h1>A</h1><h2></h2><strong>B</strong></section>');
        var rows = doc.select('section,h1,h2,strong');
        var same = rows.get(1).parents().contains(rows.get(0));
        rows.remove(1);
        rows.subList(1,2).clear();
        [same,rows.size(),rows.last().text(),doc.select('h1,h2').size()].join('|')
      '''),
        'true|2|B|2',
      );
    });

    test('选区按文档顺序读取多个属性和文本，不暴露 JVM 或网络方法', () async {
      expect(
        await run('''
        var doc = org.jsoup.Jsoup.parse('<a href="1">A</a><a></a><a href="">C</a>');
        var links = doc.select('a');
        [links.eachAttr('href').join(';'),links.eachText().join(';'),
         doc.selectFirst('aside') == null,typeof org.jsoup.Jsoup.connect,
         typeof org.java].join('|')
      '''),
        '1;|A;C|true|undefined|undefined',
      );
    });
  });

  group('行节点脚本兼容', () {
    Future<String> title(String script) async {
      final api = LegadoBookService(
        client: MockClient(
          (_) async => http.Response(
            '<section title="Volume"><div data-id="A"><a href="/1">Title</a></div>'
            '<em class="badge VIP"></em><i class="preview-vip"></i>'
            '<img><img src="v.png"><img src="last.png">'
            '<b data-flag=""></b><b data-flag="later"></b></section>',
            200,
          ),
        ),
      );
      addTearDown(api.close);
      final rows = await api.search(
        _source.copyWith(
          ruleSearch: LegadoSearchRule(
            bookList: 'section',
            name: '@js:$script',
            bookUrl: 'a@href',
          ),
        ),
        'Title',
      );
      return rows.single.name;
    }

    test('注释、字符串及嵌套属性中的伪调用不改变字符串类型', () async {
      for (final prefix in [
        '/* result.text() */',
        'var snippet = "result.html()";',
        'var obj = {result: {text: () => 1}}; obj.result.text();',
      ]) {
        expect(await title("$prefix result.match(/>(Title)</)[1]"), 'Title');
      }
    });

    test('行节点 selectFirst 和新建文档能分别读取首项', () async {
      expect(await title("result.selectFirst('a').text()"), 'Title');
      expect(
        await title('''
          var doc = org.jsoup.Jsoup.parse(result);
          doc.select('a').remove();
          result.selectFirst('a').text() + ':' + doc.select('a').size()
        '''),
        'Title:0',
      );
    });

    test('别名及嵌套 select 保留原父节点', () async {
      expect(await title("const row = result; row.attr('title')"), 'Volume');
      expect(
        await title(
          "result.select('div').select('a').first().parent().attr('data-id')",
        ),
        'A',
      );
    });

    test('连续 select 仍可回到上层容器', () async {
      expect(
        await title(
          "result.select('div').select('a').first().parent().parent().attr('title')",
        ),
        'Volume',
      );
    });

    test('行节点和脚本集合按完整类名识别大小写不同的 VIP 提示', () async {
      for (final select in ['result.select', 'java.getElements']) {
        expect(
          await title('''
            [$select("em").hasClass("vip"),
             $select("i").hasClass("vip"),
             $select("a").hasClass("")].join("|")
          '''),
          'true|false|false',
        );
      }
    });

    test('集合属性读取首个含属性的元素，区分缺失值和显式空值', () async {
      for (final select in ['result.select', 'java.getElements']) {
        expect(
          await title('''
            [$select("img").attr("src"),
             $select("b").attr("data-flag"),
             $select("a").attr("missing")].join("|")
          '''),
          'v.png||',
        );
      }
    });

    test('行脚本重赋 result 和局部同名参数不会提前包装原字符串', () async {
      expect(
        await title('''
          var m = result.match(/>(Title)</)[1];
          result = java.getElement("a");
          m + result.text()
        '''),
        'TitleTitle',
      );
      expect(
        await title('''
          function read(result) { return result.text(); }
          read({ text: () => "Inner" }) + result.match(/>(Title)</)[1]
        '''),
        'InnerTitle',
      );
    });

    test('同一行脚本既能匹配字符串也能读 DOM，赋值右侧仍能读取原行', () async {
      expect(
        await title('''
          const row = result;
          const name = result.match(/>(Title)</)[1];
          result = row.attr("title") + ":" + result.text();
          result + ":" + name
        '''),
        'Volume:Title:Title',
      );
    });
  });

  test('异步脚本返回整段执行结果，单行语句、分号和显式 return 不重复请求', () async {
    final paths = <String>[];
    final client = MockClient((request) async {
      paths.add(request.url.path);
      await Future<void>.delayed(Duration.zero);
      return http.Response('value', 200);
    });
    addTearDown(client.close);
    final books = LegadoBookService(client: client);
    addTearDown(books.close);
    Future<dynamic> eval(String js) => books.jsEngine.eval(js, ctx);
    expect(
      await eval(
        'java.put("key","a;b"); java.ajax(["/one","/unused"]).toUpperCase();',
      ),
      'VALUE',
    );
    expect(
      await eval(
        'const reply = java.connect("/two"); reply.code() + ":" + reply.body(); // ok',
      ),
      '200:value',
    );
    expect(
      await eval(
        'const text = java.ajax("/three"); return text + java.get("key");',
      ),
      'valuea;b',
    );
    expect(
      await eval(
        'const text = java.ajax("/four");\n'
        '[text, "return;"].map(x => x.toUpperCase()).join("|")',
      ),
      'VALUE|RETURN;',
    );
    expect(paths, ['/one', '/two', '/three', '/four']);
  });

  test('动态请求头中的单行 ajax 只执行一次并返回末尾 JSON', () async {
    final paths = <String>[];
    final client = MockClient((request) async {
      paths.add(request.url.path);
      if (request.url.path == '/mode') {
        expect(request.headers['X-Mode'], isNull);
        return http.Response('wide', 200);
      }
      expect(request.headers['X-Mode'], 'wide');
      return http.Response('<a>One</a>', 200);
    });
    addTearDown(client.close);
    final books = LegadoBookService(client: client);
    addTearDown(books.close);
    final source = _source.copyWith(
      header:
          '@js:const mode=java.ajax("/mode"); JSON.stringify({"X-Mode":mode});',
      ruleSearch: const LegadoSearchRule(bookList: 'a', name: 'text'),
    );
    expect((await books.search(source, 'book')).single.name, 'One');
    expect(paths, ['/mode', '/search']);
  });

  test('只改写真实宿主调用，字符串、注释和同步辅助函数保持原样', () async {
    final paths = <String>[];
    final client = MockClient((request) async {
      paths.add(request.url.path);
      return http.Response('book', 200);
    });
    addTearDown(client.close);
    final books = LegadoBookService(client: client);
    addTearDown(books.close);
    const script = '''
      function upper(value) { return value.toUpperCase(); }
      const sample = 'java.ajax("/literal")'; // java.connect("/unused")
      java.put("a,b", "saved");
      upper(java.ajax("/actual")) + "|" + sample + "|" + java.get("a,b");
    ''';
    expect(
      await books.jsEngine.eval(script, ctx),
      'BOOK|java.ajax("/literal")|saved',
    );
    expect(paths, ['/actual']);
  });

  test('嵌套请求先读取参数，正则中的括号不截断请求或改变辅助函数作用域', () async {
    final calls = <String>[];
    final client = MockClient((request) async {
      calls.add(request.url.path);
      return http.Response(
        request.url.path == '/path' ? '/book)' : 'done',
        200,
      );
    });
    addTearDown(client.close);
    final books = LegadoBookService(client: client);
    addTearDown(books.close);
    const script = r'''
      function fetchBook() {
        return java.ajax(java.connect("/path").body().replace(/\)/g, ""));
      }
      fetchBook();
    ''';
    expect(await books.jsEngine.eval(script, ctx), 'done');
    expect(calls, ['/path', '/book']);
  });

  test('提升具名函数与其调用链，保留同名同步方法和显式 await', () async {
    final paths = <String>[];
    final client = MockClient((request) async {
      paths.add(request.url.path);
      return http.Response('book', 200);
    });
    addTearDown(client.close);
    final books = LegadoBookService(client: client);
    addTearDown(books.close);
    const script = '''
      function title() { return fetch().toUpperCase(); }
      function fetch() { return java.ajax('/title'); }
      const local = {fetch:function(){ return "sync"; }};
      title().slice(0, 2) + "|" + local.fetch() + "|" + (await fetch());
    ''';
    final lifted = LegadoJsEngine.liftAsyncHostCalls(script);
    expect(lifted, contains('(await fetch()).toUpperCase()'));
    expect(lifted, contains('(await fetch());'));
    expect(lifted, isNot(contains('await local.fetch')));
    expect(LegadoJsEngine.liftAsyncHostCalls(lifted), lifted);
    expect(await books.jsEngine.eval(script, ctx), 'BO|sync|book');
    expect(paths, ['/title', '/title']);
  });

  test('只提升目标对象的 init 调用，保留字符串、注释和其他对象', () async {
    final paths = <String>[];
    final client = MockClient((request) async {
      paths.add(request.url.path);
      return http.Response('first', 200);
    });
    addTearDown(client.close);
    final books = LegadoBookService(client: client);
    addTearDown(books.close);
    const script = '''
      const section = {content: {init:function(){return java.ajax("/init")}}};
      const local = {init: function(){return "second"}};
      const sample = "section.content.init()"; // section.content.init()
      section.content.init().toUpperCase() + "|" + local.init() + "|" + sample;
    ''';
    final lifted = LegadoJsEngine.liftAsyncHostCalls(script);
    expect(lifted, contains('// section.content.init()'));
    expect(lifted, isNot(contains('await local.init')));
    expect(
      await books.jsEngine.eval(script, ctx),
      'FIRST|second|section.content.init()',
    );
    expect(paths, ['/init']);
  });

  test('raw 请求地址给裸域名补根路径，查询与已有路径原样保留', () async {
    final urls = <String>[];
    final books = LegadoBookService(
      client: MockClient((request) async {
        urls.add(request.url.toString());
        return http.Response('result', 200);
      }),
    );
    addTearDown(books.close);
    const script = r"""
      const root = java.connect(source.getKey()).raw().request().url();
      const query = java.connect(source.getKey()+'?key=1').raw().request().url();
      const path = java.connect('/a//b').raw().request().url();
      java.connect(root+'search');
      [root,query,path].join("|")
    """;
    expect(
      await books.jsEngine.eval(script, ctx),
      '$_base/|$_base/?key=1|$_base/a//b',
    );
    expect(urls.last, '$_base/search');
  });

  test('模板表达式内读取请求地址，模板静态文本和普通插值保持原样', () async {
    final urls = <String>[];
    final client = MockClient((request) async {
      urls.add(request.url.toString());
      return http.Response('result', 200);
    });
    addTearDown(client.close);
    final books = LegadoBookService(client: client);
    addTearDown(books.close);
    const script = r'''
      const term = "novel";
      const skipped = `${false && java.connect('/ignored').raw().request().url()}/path`;
      if (skipped !== "false/path") throw Error(skipped);
      const url = `${java.connect(source.getKey()).raw().request().url()}/search?q=${term}`;
      `java.ajax("literal")|${java.connect(url).body()}`;
    ''';
    expect(
      await books.jsEngine.eval(script, ctx),
      'java.ajax("literal")|result',
    );
    expect(urls, [_base, '$_base/search?q=novel']);
  });

  for (final entry in <String, String>{
    '对象别名':
        "const obj={init:function(){return java.ajax('/title')}}; "
        'const alias=obj; const text=alias.init(); text.trim();',
    '嵌套对象和多级别名':
        "const obj={content:{init:function(){return java.ajax('/title')}}}; "
        'const alias=obj; const nested=alias.content; nested.init().trim();',
    '函数别名':
        "function title(){return java.ajax('/title')} "
        'const alias=title; alias().trim();',
    '表达式箭头': "const title=()=>java.ajax('/title'); title().trim();",
    '块箭头': "const title=()=>{return java.ajax('/title')}; title().trim();",
    '带参数箭头': "const title=url=>java.ajax(url); title('/title').trim();",
    '箭头调用链':
        "const fetch=()=>java.ajax('/title'); "
        'const title=()=>fetch().trim(); title();',
    '对象箭头': "const obj={title:()=>java.ajax('/title')}; obj.title().trim();",
  }.entries) {
    test('异步辅助函数通过${entry.key}读取结果后再调用字符串方法', () async {
      final paths = <String>[];
      final client = MockClient((request) async {
        paths.add(request.url.path);
        await Future<void>.delayed(Duration.zero);
        return http.Response(' Book ', 200);
      });
      addTearDown(client.close);
      final books = LegadoBookService(client: client);
      addTearDown(books.close);
      final lifted = LegadoJsEngine.liftAsyncHostCalls(entry.value);
      expect(LegadoJsEngine.liftAsyncHostCalls(lifted), lifted);
      expect(await books.jsEngine.eval(entry.value, ctx), 'Book');
      expect(paths, ['/title']);
    });
  }

  test('无网络插值保留原文，字符串和正则中的花括号不截断模板', () async {
    final paths = <String>[];
    final client = MockClient((request) async {
      paths.add(request.url.path);
      return http.Response('body', 200);
    });
    addTearDown(client.close);
    final books = LegadoBookService(client: client);
    addTearDown(books.close);
    ctx.variables['title'] = 'Bo}ok';
    const template = r"`${java.get('title').replace(/}/g,'')}|${'}'}`";
    final script = "const body=java.ajax('/x');\n$template";
    expect(LegadoJsEngine.liftAsyncHostCalls(script), contains(template));
    expect(await books.jsEngine.eval(script, ctx), 'Book|}');
    expect(paths, ['/x']);
  });

  test('同步模板插值的注释保持原文，不触发网络改写', () {
    const template = r"`${/* } */ java.get('title')}`";
    final script = "const body=java.ajax('/x');\n$template";
    expect(LegadoJsEngine.liftAsyncHostCalls(script), contains(template));
  });

  test('网络模板正确跨过正则、字符串和注释中的花括号', () async {
    final paths = <String>[];
    final client = MockClient((request) async {
      paths.add(request.url.path);
      return http.Response('Bo}ok', 200);
    });
    addTearDown(client.close);
    final books = LegadoBookService(client: client);
    addTearDown(books.close);
    const script =
        r"`书名：${java.ajax('/title').replace(/}/g, '') /* } */ + '}'}|${'ok'}`";
    expect(await books.jsEngine.eval(script, ctx), '书名：Book}|ok');
    expect(paths, ['/title']);
  });

  for (final helper in [
    "function title(){return java.ajax('/title')}",
    "const title=()=>java.ajax('/title');",
    "const title=()=>{return java.ajax('/title')};",
    "const obj={title:function(){return java.ajax('/title')}}; const alias=obj; "
        'const title=()=>alias.title();',
  ]) {
    test('模板间接读取异步函数并保留其他同步插值：$helper', () async {
      final paths = <String>[];
      final client = MockClient((request) async {
        paths.add(request.url.path);
        return http.Response(' Book ', 200);
      });
      addTearDown(client.close);
      final books = LegadoBookService(client: client);
      addTearDown(books.close);
      final script = helper + r" `书名：${title().trim()}|${'}'}`";
      expect(await books.jsEngine.eval(script, ctx), '书名：Book|}');
      expect(paths, ['/title']);
    });
  }

  for (final method in ['ajax', 'connect', 'get', 'head', 'post']) {
    test('java.$method 的毫秒超时会中断仍在等待的请求', () async {
      final aborted = Completer<void>();
      final client = MockClient.streaming((request, stream) async {
        await stream.drain<void>();
        await (request as http.Abortable).abortTrigger!;
        aborted.complete();
        throw http.RequestAbortedException(request.url);
      });
      addTearDown(client.close);
      final books = LegadoBookService(client: client);
      addTearDown(books.close);
      final args = switch (method) {
        'ajax' => '"/slow", 50',
        'post' => '"/slow", "q=test", null, 50',
        _ => '"/slow", null, 50',
      };
      await expectLater(
        books.jsEngine
            .eval('java.$method($args)', ctx)
            .timeout(const Duration(seconds: 3)),
        throwsA(predicate((e) => e.toString().contains('TimeoutException'))),
      );
      expect(aborted.isCompleted, isTrue);
    });
  }

  test('CSS 的 nth-child(n) 按元素在兄弟节点中的位置匹配书名', () async {
    const html =
        '<div class="main-list-container"><div class="h-36">'
        '<div class="grow"><h2><i>序</i>空白<a href="/a">甲</a>'
        '<a href="/b">乙</a></h2></div></div></div>';
    final rules = service.ruleEngine;
    final row = (await rules.evalElements(
      '@css:.main-list-container>div.h-36',
      content: html,
      ctx: ctx,
    )).single;
    Future<List<String>> select(String index) => rules.evalStringList(
      '@css:.grow h2>a:nth-child($index)@text',
      content: row,
      ctx: ctx,
    );
    expect(await select('n'), ['甲', '乙']);
    expect(await select('2n'), ['甲']);
    expect(await select('odd'), ['乙']);
    expect(await select('-n+2'), ['甲']);
    expect(await select('n+3'), ['乙']);
    expect(await select('3'), ['乙']);
    expect(await select('0n+1'), isEmpty);
  });

  test('搜索列表 nth-of-type(n+4) 统计同标签兄弟，忽略穿插元素并在新容器重新计数', () async {
    final books = LegadoBookService(
      client: MockClient(
        (_) async => http.Response(
          '<section><div>Heading</div><i>Ad</i>'
          '<div class="section3"><a href="/b">B</a></div>'
          '<span>Banner</span><div class="section3"><a href="/c">C</a></div>'
          'gap<!-- spacer --><div class="section3"><a href="/d">D</a></div>'
          '<hr><div class="section3"><a href="/e">E</a></div></section>'
          '<section><div class="section3"><a href="/f">F</a></div></section>',
          200,
        ),
      ),
    );
    addTearDown(books.close);
    final source = _source.copyWith(
      ruleSearch: const LegadoSearchRule(
        bookList: 'div.section3:nth-of-type(n+4)',
        name: 'a@text',
        bookUrl: 'a@href',
      ),
    );
    final result = await books.search(source, 'Book');
    expect(result.map((b) => b.name), ['D', 'E']);
    expect(result.map((b) => b.bookUrl), ['$_base/d', '$_base/e']);
  });

  test('nth 系列按标签或全体兄弟双向计数，结果始终保持文档顺序', () async {
    const page =
        '<article><p class="row">A</p><i class="row">I</i>gap<p>B</p>'
        '<!-- gap --><i class="row">J</i><p class="row">C</p><em>Z</em></article>'
        '<article><i class="row">K</i><p class="row">D</p></article>';
    Future<List<String>> select(String suffix) =>
        service.ruleEngine.evalStringList(
          '@css:article > .row:$suffix@text',
          content: page,
          ctx: ctx,
        );
    expect(await select('nth-of-type(2)'), ['J']);
    expect(await select('nth-of-type(odd)'), ['A', 'I', 'C', 'K', 'D']);
    expect(await select('nth-of-type(0n+1)'), ['A', 'I', 'K', 'D']);
    expect(await select('nth-last-of-type(2)'), ['I']);
    expect(await select('nth-last-of-type(-n + 2)'), ['I', 'J', 'C', 'K', 'D']);
    expect(await select('nth-last-child(2n)'), ['A', 'C', 'K']);
    expect(await select('nth-child(2n)'), ['I', 'J', 'D']);
  });

  test('单一容器的完整网页保留 nth 之前的祖先约束与隐式通配符', () async {
    const page = '<html><body><ul><li>A</li><li>B</li></ul></body></html>';
    Future<List<String>> read(String selector) => service.ruleEngine
        .evalStringList('@css:$selector@text', content: page, ctx: ctx);
    expect(await read('body > ul > li:nth-child(2)'), ['B']);
    expect(await read('body > ul > :nth-of-type(1)'), ['A']);
    expect(await read('body ul :nth-child(2)'), ['B']);
    expect(await read('article > ul > li:nth-child(2)'), isEmpty);
  });

  test('中间 nth 选择器支持列表后代、直接子代和表格链接，嵌套命中只返回一次', () async {
    final page =
        '<main><div class="searchTopic"><a>Skip</a></div><i>Ad</i>'
        '<div class="searchTopic"><a>A</a><div>Inner heading</div>'
        '<div class="searchTopic"><a>B</a></div></div>'
        '<div class="searchTopic"><a>C</a></div>'
        '<dl>${List.filled(12, '<dd><a>Old</a></dd>').join()}'
        '<dt>New</dt><dd><a>Latest</a></dd></dl>'
        '<table><tr><th>Title</th><td><a href="/one">One</a></td>'
        '<td><a href="/two">Two</a></td></tr></table></main>';
    final rules = service.ruleEngine;
    final rows = await rules.evalElements(
      'div.searchTopic:nth-of-type(n+2) a',
      content: page,
      ctx: ctx,
    );
    expect(rows, ['<a>A</a>', '<a>B</a>', '<a>C</a>']);
    Future<List<String>> read(String selector) =>
        rules.evalStringList(selector, content: page, ctx: ctx);
    expect(await read('main > div:nth-of-type(n+2) > a@text'), ['A', 'C']);
    expect(await read('dd:nth-of-type(n+13) a@text'), ['Latest']);
    expect(await read('@css:td:nth-of-type(1) a@href'), ['/one']);
  });

  test('中间 nth 支持兄弟组合、同一元素继续过滤和反向计数，按文档顺序去重', () async {
    const page =
        '<ul><li><a>A</a></li>gap<li class="pick"><a>B</a></li>'
        '<!-- gap --><li><a>C</a></li><li><a>D</a></li></ul>';
    Future<List<String>> read(String selector) => service.ruleEngine
        .evalStringList('@css:$selector@text', content: page, ctx: ctx);
    expect(await read('li:nth-child(2) + li > a'), ['C']);
    expect(await read('li:nth-of-type(-n+2)~li a'), ['B', 'C', 'D']);
    expect(await read('li:nth-of-type(2n).pick>a:nth-last-child(1)'), ['B']);
    expect(await read('li:nth-last-of-type(1) a, li:nth-child(2n) a'), [
      'B',
      'D',
    ]);
    expect(await read('li:not(:nth-of-type(2n)) a'), ['A', 'C']);
  });

  test('nth 字样在引号中按字面匹配，解析失败也不污染缓存节点', () async {
    const page =
        '<ul><li data-rule=":nth-of-type(n+2) > a"><a>A</a></li>'
        '<li data-rule="B + C, D ~ E"><a>B</a></li></ul>';
    final rules = service.ruleEngine;
    Future<List<String>> read(String selector) =>
        rules.evalStringList('@css:$selector@text', content: page, ctx: ctx);
    expect(await read('li[data-rule=":nth-of-type(n+2) > a"] a'), ['A']);
    expect(
      await read(
        'li:nth-of-type(n+1):not([data-rule=":nth-of-type(n+2) > a"]) a',
      ),
      ['B'],
    );
    expect(await read('li:nth-of-type(2)[data-rule="B + C, D ~ E"] a'), ['B']);
    expect(await read('li:nth-of-type(2) > a:invalid-selector'), isEmpty);
    expect(await rules.evalElements('ul', content: page, ctx: ctx), [page]);
  });

  test('正文模板内嵌 CSS 规则先提取指定段落，未命中时回退到父容器', () async {
    Future<String> content(String body) => service.ruleEngine.evalString(
      '{{@css:.text-content1 .c-en@text||.text-content1@text}}',
      content: '<div class="text-content1">$body</div>',
      ctx: ctx,
    );
    expect(
      await content(
        '<p class="c-en">First</p><p>第一</p><p class="c-en">Next</p>',
      ),
      'First\nNext',
    );
    expect(await content('<p>全文</p>'), '全文');
  });

  test('字段脚本和模板中的 java.getString 仅查询当前搜索行', () async {
    final client = MockClient(
      (request) async => http.Response.bytes(
        utf8.encode(
          '<ul><li><a href="/a">甲</a><i>张</i></li>'
          '<li><a href="/b">乙</a><i>李</i></li></ul>',
        ),
        200,
      ),
    );
    addTearDown(client.close);
    final books = LegadoBookService(client: client);
    addTearDown(books.close);
    final source = _source.copyWith(
      ruleSearch: const LegadoSearchRule(
        bookList: 'li',
        name: 'a@text@js:result + java.getString("i@text")',
        author: '{{java.getString("i@text")}}',
        bookUrl: 'a@href',
      ),
    );
    final results = await books.search(source, '测试');
    expect(results.map((item) => item.name), ['甲张', '乙李']);
    expect(results.map((item) => item.author), ['张', '李']);
  });

  test('显式传入的片段和对象只对单次嵌套查询生效，URL 列表去重', () async {
    const markup = '<a href="/1">甲</a><a href="/1">乙</a><a href="/3">丙</a>';
    ctx.content = '<i>原文</i>';
    final value = await service.jsEngine.eval('''
      var html = '$markup';
      [
        java.getString('a@text', html),
        java.getString('name', {name: '书名'}),
        java.getStringList('a@href', html, true).join('|'),
        java.getString('i@text')
      ].join(';')
    ''', ctx);
    expect(value, '甲\n乙\n丙;书名;$_base/1|$_base/3;原文');
  });

  group('java.getStringList 兼容 Java 列表', () {
    test('卷名和插图可转成独立数组排序，保留原列表及 JS 索引', () async {
      final value = await service.jsEngine.eval(r'''
        java.setContent({data:{images:[{path:"b"},{path:"a"}]}});
        var paths = java.getStringList("$.data.images[*].path");
        var copy = paths.toArray().sort();
        [copy.map(x => '<img src="'+x+'">').join(''),
         paths[0], paths.length, paths.join(','), paths.contains('a'),
         paths.contains('c')].join('|')
      ''', ctx);
      expect(value, '<img src="a"><img src="b">|b|2|b,a|true|false');
    });

    test('封面和下页可用 size 与 get，绝对链接去重并保留顺序', () async {
      ctx.content =
          '<img src="c.jpg"><a href="/1">甲</a>'
          '<a href="/1">乙</a><a href="/2">丙</a>';
      final value = await service.jsEngine.eval('''
        var cover = java.getStringList("img@src");
        var links = java.getStringList("a@href", true);
        var empty = java.getStringList("b@text");
        [cover.size() ? cover.get(0) : "", links.size(),
         links.get(links.size()-1), empty.size(), empty.toArray().length].join('|')
      ''', ctx);
      expect(value, 'c.jpg|2|$_base/2|0|0');
    });

    test('分类脚本的 Object.values、JSON 与直接返回只包含原值', () async {
      ctx.content = '{"genres":["F","S","F"]}';
      final value = await service.jsEngine.eval(r'''
        var labels = {F:"奇幻", S:"科幻"};
        var genres = java.getStringList('$.genres');
        [Object.values(genres).map(v => labels[v]).join(),
         JSON.stringify(genres), String(genres), genres.toString()].join('|')
      ''', ctx);
      expect(value, '奇幻,科幻,奇幻|["F","S","F"]|[F, S, F]|[F, S, F]');
      expect(
        await service.jsEngine.eval(r"java.getStringList('$.genres')", ctx),
        ['F', 'S', 'F'],
      );
    });
  });

  test('脚本可选取当前元素下的链接并读取属性、文字和内部 HTML', () async {
    const markup =
        '<div class="g"><a data-href="ignore" href="/a"><b>甲</b></a></div>'
        '<div class="g"><a href="/b">乙</a></div>';
    final value = await service.ruleEngine.evalString(
      '''
      @js:
      var list = java.getElements('.g');
      var a = list[0].select('a');
      var b = java.getElement('@@class.g.1').select('a');
      [a.text(), a.attr('href'), a.first().html(), b.text(), b.size()].join('|')
    ''',
      content: markup,
      ctx: ctx,
    );
    expect(value, '甲|/a|<b>甲</b>|乙|1');
  });

  test('String 转换目录页数节点与分页脚本集合时保留外层 HTML', () async {
    const markup =
        '<div class="pagination"><a><b>Page</b><b>10</b></a></div>'
        '<script>var next = "/2"</script><script>go()</script>';
    final value = await service.ruleEngine.evalString(
      r'''
      @js:
      var pages = java.getElement('@@class.pagination@a.0@b.1');
      var scripts = java.getElements('script');
      [String(pages).match(/\d+/), String(pages[0]), String(scripts),
       String(scripts.select('script')), String(java.getElements('missing'))].join('|')
      ''',
      content: markup,
      ctx: ctx,
    );
    const tags = '<script>var next = "/2"</script>\n<script>go()</script>';
    expect(value, '10|<b>10</b>|$tags|$tags|');
  });

  test('从脚本返回的元素列表可继续用书源规则解析属性', () async {
    final rules = service.ruleEngine;
    final rows = await rules.evalElements(
      "<js>java.getElements('tbody tr td a')</js>",
      content: '<table><tr><td><a href="/a">甲</a></td></tr></table>',
      ctx: ctx,
    );
    expect(rows, hasLength(1));
    expect(
      await rules.evalString('href', content: rows.single, ctx: ctx),
      '/a',
    );
  });

  test('脚本章号及日期格式与 Legado 的数字、毫秒偏移规则一致', () async {
    final value = await service.jsEngine.eval('''
      [
        java.toNumChapter('卷一 第三十二章 正文'),
        java.toNumChapter('第１２３章'),
        java.toNumChapter('番外'),
        java.timeFormatUTC(0, 'yyyy-MM-dd HH:mm:ss', 28800000),
        java.timeFormatUTC(0, 'yyyy-MM-dd', -3600000)
      ].join('|')
    ''', ctx);
    expect(value, '第32章|第123章|番外|1970-01-01 08:00:00|1969-12-31');
  });

  test('脚本末尾的换行替换规则作用于脚本结果，不切断 JS 内部的井号', () async {
    final rules = service.ruleEngine;
    final title = await rules.evalString(
      r'''$.chapter_name@js:result
        .replace(/第([零一二三四五六七八九十百千]+)章/g,java.toNumChapter(result))
        ##(章)([^\s]+)(\s·)##$1 $2$3''',
      content: '{"chapter_name":"第二十章启程 · 小节"}',
      ctx: ctx,
    );
    expect(title, '第20章 启程 · 小节');
    expect(
      await rules.evalString(
        r'a@href@js:##/book/(\d+)##/detail/$1',
        content: '<a href="/book/123">书名</a>',
        ctx: ctx,
        isUrl: true,
      ),
      '$_base/detail/123',
    );
    expect(
      await rules.evalStringList(
        "@js:['甲##1','乙##2']\n##[0-9]",
        content: '',
        ctx: ctx,
      ),
      ['甲##', '乙##'],
    );
  });

  test('登录表单只提供非按钮默认值，与当前书源登录头隔离', () async {
    final source = _source.copyWith(
      loginUi:
          '[{"name":"排序","default":"最近"},{"name":"备注"},'
          '{"name":"保存","type":"button"}]',
    );
    await store.putLoginHeader(source.sourceKey, '{"X-Mode":"demo"}');
    final prefs = await SharedPreferences.getInstance();
    final initialKeys = prefs.getKeys();
    final value = await service.jsEngine.eval('''
      var form = source.getLoginInfoMap();
      [form['排序'], form['备注'], '保存' in form, 'X-Mode' in form,
       source.getLoginHeaderMap()['X-Mode']].join('|')
    ''', LegadoJsContext(source: source, baseUrl: _base));
    expect(value, '最近||false|false|demo');
    expect(
      await service.jsEngine.eval('source.getLoginInfoMap()', ctx),
      isEmpty,
    );
    final dynamicForm = LegadoJsContext(
      source: source.copyWith(loginUi: '@js:java.put("executed", "yes")'),
      baseUrl: _base,
    );
    expect(
      await service.jsEngine.eval('source.getLoginInfoMap()', dynamicForm),
      isEmpty,
    );
    expect(dynamicForm.variables, isEmpty);
    expect(prefs.getKeys(), initialKeys);
    expect(await store.getLoginHeader(source.sourceKey), '{"X-Mode":"demo"}');
  });

  test('WebView 四参数调用传递脚本和匹配条件，旧三参数保留 HTML 和地址回退', () async {
    final calls = <(String?, String?, String?)>[];
    LegadoWebViewClient.debugHandler =
        ({
          required source,
          url,
          html,
          method,
          body,
          js,
          sourceRegex,
          title,
          headers = const {},
          initialCookie = '',
          interactive = false,
        }) async {
          calls.add((url, js, sourceRegex));
          return LegadoWebViewResult(
            url: url!,
            html: '<p>网页</p>',
            overrideUrl: sourceRegex == 'missing' ? '' : '$_base/$sourceRegex',
          );
        };
    final value = await service.jsEngine.eval('''
      var src = java.webViewGetSource(null, "/one", "load()", "page");
      var link = java.webViewGetOverrideUrl(null, "/two", "go()", "book");
      var miss = java.webViewGetSource(null, "/three", null, "missing");
      [src, link, miss].join('|')
    ''', ctx);
    expect(calls, [
      ('$_base/one', 'load()', 'page'),
      ('$_base/two', 'go()', 'book'),
      ('$_base/three', null, 'missing'),
    ]);
    expect(value, '$_base/page|$_base/book|');
    calls.clear();
    final legacy = await service.jsEngine.eval('''
      var page = java.webViewGetSource(null, "/legacy", "load()");
      var link = java.webViewGetOverrideUrl(null, "/legacy", "missing");
      [page, link].join('|')
    ''', ctx);
    expect(calls, [
      ('$_base/legacy', 'load()', null),
      ('$_base/legacy', null, 'missing'),
    ]);
    expect(legacy, '<p>网页</p>|$_base/legacy');
  });

  test('JSON 节点保留对象属性、标量与数组维度，脚本修改不污染下一次读取', () async {
    const json = '{"book":{"authors":[{"name":"林遥"}],"count":2,"done":false}}';
    final value = await service.ruleEngine.evalString(
      r'''
      @js:
      var first = java.getElement('$.book');
      first.authors.get(0).name = 'changed';
      var names = Array.from(java.getElement('book.authors')).map(v => v.name);
      var rows = java.getElements('$.missing||$.book.authors');
      [first.authors.size(), names.join(), java.getElement('$.book.authors[*]').length,
       java.getElement('$.book.count') + 1, java.getElement('$.book.done') === false,
       java.getElement('$.missing') === null, rows.size(), rows.get(0).name,
       java.getElements('$.book.authors[*]').map(v => v.name).join()].join('|')
      ''',
      content: json,
      ctx: ctx,
    );
    expect(value, '1|林遥|1|3|true|true|1|林遥|林遥');
  });

  test('JSON 列表保留空位，按数组长度选择备选路径，交错时跳过 null', () async {
    final value = await service.ruleEngine.evalString(
      r'''
      @js:
      var joined = java.getElements('left&&right');
      var mixed = java.getElements('left%%right');
      var blank = java.getElements('$.blank||$.right');
      [joined.size(), joined[0] === null, joined[1].name, joined[2].name,
       mixed.map(v=>v.name).join(','), blank.size(), blank[0] === '',
       java.getElements('$.right[0]').size(), java.getElements('$.right[0].name').size()].join('|')
      ''',
      content:
          '{"left":[null,{"name":"乙"}],"right":[{"name":"甲"}],"blank":[""]}',
      ctx: ctx,
    );
    expect(value, '3|true|乙|甲|甲,乙|1|true|0|0');
  });

  test('正则节点返回首行捕获组或全部行，缺失与 HTML 空集合区分', () async {
    final value = await service.ruleEngine.evalString(
      r'''
      @js:
      var first = java.getElement(':id=(\\d+)');
      var all = java.getElements(':id=(\\d+)');
      [first[0], first.get(1), all.size(), all[1][1],
       java.getElement(':absent') === null, java.getElements(':absent').size()].join('|')
      ''',
      content: 'id=12 id=37',
      ctx: ctx,
    );
    expect(value, 'id=12|12|2|37|true|0');
  });

  test('脚本获取元素时保留双 @，避免将 HTML 简写误读为 JSON 键', () async {
    Future<String> parse(String content) => service.ruleEngine.evalString(
      '''
      @js:
      [java.getElements("tag.tab").size(),
       java.getElements("@@tag.tab").size(),
       String(java.getElement("@@tag.tab"))].join("|")
      ''',
      content: content,
      ctx: ctx,
    );
    expect(await parse('{"tag":{"tab":["同名键"]}}'), '1|0|');
    expect(await parse('{"tag":{"tab":"同名键"}}'), '0|0|');
    expect(await parse('<tab>正文</tab>'), '1|1|<tab>正文</tab>');
  });
}
