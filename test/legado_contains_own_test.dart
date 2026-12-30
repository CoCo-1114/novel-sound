import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_source_store.dart';

const _base = 'https://catalogue.example.test';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
  });
  tearDown(() => LegadoSourceStore.instance.resetForTest());

  test('目录下一页只取含自身文字的链接，忽略子节点内同名链接', () async {
    const source = LegadoBookSource(
      bookSourceName: 'Local',
      bookSourceUrl: _base,
      ruleToc: LegadoTocRule(
        chapterList: 'a[rel=chapter]',
        chapterName: 'a@title||a@text',
        chapterUrl: 'a@href',
        nextTocUrl: 'a.index-container-btn:containsOwn(下一页)@href',
      ),
    );
    const book = LegadoBookItem(
      sourceName: 'Local',
      sourceUrl: _base,
      name: 'Sample',
      bookUrl: '$_base/book',
      tocUrl: '$_base/toc/1',
    );
    final paths = <String>[];
    final api = LegadoBookService(
      tocCacheDirectoryProvider: () async => null,
      client: MockClient((request) async {
        paths.add(request.url.path);
        final html = switch (request.url.path) {
          '/toc/1' =>
            '<a rel="chapter" href="/c1">甲</a>'
                '<a class="index-container-btn" href="/other"><b>下一页</b></a>'
                '<a class="index-container-btn" href="/toc/2">下一页<i>›</i></a>',
          '/toc/2' => '<a rel="chapter" href="/c2" title="乙">正文</a>',
          _ => fail('目录链接错误'),
        };
        return http.Response.bytes(
          utf8.encode(html),
          200,
          headers: {'content-type': 'text/html; charset=utf-8'},
        );
      }),
    );
    addTearDown(api.close);
    final chapters = await api.toc(source, book);
    expect(paths, ['/toc/1', '/toc/2']);
    expect(chapters.map((c) => c.title), ['甲', '乙']);
    expect(chapters.first.nextChapterUrl, '$_base/c2');
  });

  test('containsOwn 使用 Jsoup 自身文字、字面量与嵌套选择器语义', () {
    final api = LegadoBookService(
      client: MockClient((_) async => fail('选择器不应发起请求')),
    );
    addTearDown(api.close);
    const html =
        '<p id="a">NE&nbsp;   XT <span id="s">page</span> [2].</p>'
        '<p id="b"><span>NE XT [2].</span></p>'
        '<p id="c">NE<br>XT 2x</p>';
    List<String> ids(String selector) => api.ruleEngine.evalStringListSync(
      '@css:$selector@id',
      content: html,
      baseUrl: _base,
    );
    expect(ids('p:containsOwn(ne xt)'), ['a', 'c']);
    expect(ids('p:containsOwn(NE     XT)'), ['a', 'c']);
    expect(ids(r'p:containsOwn(NE\ XT)'), ['a', 'c']);
    expect(ids('p:containsOwn( ne xt )'), isEmpty);
    expect(ids('p:containsOwn([2].)'), ['a']);
    expect(ids('p:not(:containsOwn(ne xt))'), ['b']);
    expect(ids('p:has(span:containsOwn(page))'), ['a']);
    expect(ids('p:containsOwn(ne xt) > span:containsOwn(page)'), ['s']);
    expect(ids('p:contains(page)'), ['a']);
  });

  test('contains 在当前节点过滤后继续取子节点，支持嵌套且保留引号字面量', () {
    final api = LegadoBookService(
      client: MockClient((_) async => fail('选择器不应发起请求')),
    );
    addTearDown(api.close);
    const html =
        '<dl id="a"><dd>最新章节：<a>Last1</a></dd></dl>'
        '<dl id="b"><dd><span>最新章节：</span><a>Last2</a></dd></dl>'
        '<dl id="c"><dd data-query=":contains(最新章节：)">作者：<a>Other</a></dd></dl>'
        '<dl id="d"><dd>Read&nbsp;  "NEWS" [2].<a>Last3</a></dd></dl>';
    List<String> values(String rule) =>
        api.ruleEngine.evalStringListSync(rule, content: html, baseUrl: _base);
    expect(values('dd:contains(最新章节：) > a@text'), ['Last1', 'Last2']);
    expect(values('dd:containsOwn(最新章节：) > a@text'), ['Last1']);
    expect(values('dl:has(dd:contains(最新章节：))@id'), ['a', 'b']);
    expect(values('dl:not(:has(dd:contains(最新章节：)))@id'), ['c', 'd']);
    expect(values('dd[data-query=":contains(最新章节：)"] > a@text'), ['Other']);
    expect(values('dd:contains(read "news" [2].) > a@text'), ['Last3']);
  });
}
