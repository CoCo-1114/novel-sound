import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:js_interpreter/js_interpreter.dart' show JSError;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/app_log.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:fqapp/services/legado_webview_client.dart';

const _base = 'https://listing.example.test';
const _page = '''
<ul>
  <li><a href="/a">甲</a><i>作者</i><b>未公开</b><em>一</em><em>二</em></li>
  <li><a href="/b">乙</a><i>作者</i><b>n=42</b><em>三</em></li>
</ul>
''';

LegadoBookSource _source(Map<String, String> fields) => LegadoBookSource(
  bookSourceName: '列表测试',
  bookSourceUrl: _base,
  searchUrl: '/search?q={{key}}',
  ruleSearch: LegadoSearchRule.fromJson({
    'bookList': 'li',
    'name': 'a@text',
    'author': 'i@text',
    'bookUrl': 'a@href',
    'kind': 'em@text',
    ...fields,
  }),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late LegadoBookService service;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    service = LegadoBookService(
      client: MockClient(
        (_) async => http.Response(
          _page,
          200,
          headers: {'content-type': 'text/html; charset=utf-8'},
        ),
      ),
    );
  });

  tearDown(() {
    service.close();
    LegadoWebViewClient.debugHandler = null;
    LegadoSourceStore.instance.resetForTest();
  });

  test('搜索字数脚本只在一行缺值时失败，保留该书、其他字段和下一行', () async {
    final source = _source({
      'wordCount': r'b@text@js:result.match(/^n=(\d+)$/)[1]',
      'lastChapter': 'a@text',
      'coverUrl': 'a@href',
    });
    final before = AppLog.instance.entries.length;
    final books = await service.search(source, '私密搜索词');
    expect(books.map((b) => (b.name, b.author, b.bookUrl)), [
      ('甲', '作者', '$_base/a'),
      ('乙', '作者', '$_base/b'),
    ]);
    expect(books.map((b) => b.wordCount), ['', '42']);
    expect(books.first.kind, '一,二');
    expect(books.first.lastChapter, '甲');
    expect(books.first.coverUrl, '$_base/a');
    final warning = AppLog.instance.entries
        .skip(before)
        .singleWhere(
          (entry) => entry.tag == 'legado' && entry.level == LogLevel.warn,
        );
    expect(warning.message, allOf(contains('搜索'), contains('字数')));
    expect(warning.message, isNot(contains('私密搜索词')));
    expect(warning.message, isNot(contains(_base)));
  });

  test('发现规则逐字段容错，错误索引不影响其他字段和后续详情地址', () async {
    const broken = 'span!bad@text';
    final source = _source({}).copyWith(
      ruleExplore: const LegadoExploreRule(
        kind: broken,
        lastChapter: broken,
        intro: broken,
        coverUrl: broken,
        wordCount: 'b@text',
      ),
    );
    final before = AppLog.instance.entries.length;
    final books = await service.explore(source, '/explore');
    expect(books.map((book) => book.bookUrl), ['$_base/a', '$_base/b']);
    expect(books.last.wordCount, 'n=42');
    for (final book in books) {
      expect([
        book.kind,
        book.lastChapter,
        book.intro,
        book.coverUrl,
      ], everyElement(isEmpty));
    }
    final warnings = AppLog.instance.entries
        .skip(before)
        .where(
          (entry) => entry.tag == 'legado' && entry.level == LogLevel.warn,
        );
    expect(warnings, hasLength(4));
    for (final label in ['分类', '最新章节', '简介', '封面']) {
      expect(warnings.map((e) => e.message), contains(contains(label)));
    }
  });

  test('字数规则为详情链接写入变量时，写入失败必须报告原始索引错误', () async {
    LegadoBookSource source(String link) => _source({
      'wordCount': '@put:{"href":"$link"}b@text',
      'bookUrl': '@get:{href}',
    });
    final books = await service.search(source('a@href'), '甲');
    expect(books.map((book) => book.bookUrl), ['$_base/a', '$_base/b']);
    await expectLater(
      service.search(source('span!bad@text'), '甲'),
      throwsFormatException,
    );
  });

  test('分类脚本之前的选择器索引出错时只留空分类', () async {
    final source = _source({
      'kind': 'span!bad@text@js:result',
      'wordCount': 'b@text',
    });
    final books = await service.search(source, '甲');
    expect(books.map((book) => book.bookUrl), ['$_base/a', '$_base/b']);
    expect(books.map((book) => book.kind), everyElement(isEmpty));
    expect(books.map((book) => book.wordCount), ['未公开', 'n=42']);
  });

  for (final writer in [
    'java.put',
    'book.putVariable',
    'chapter.putVariable',
  ]) {
    test('可选字段调用 $writer 写入详情链接前的脚本错误不能忽略', () async {
      final source = _source({
        'intro': 'b@text@js:$writer("href", result.match(/^url=(.+)/)[1])',
        'bookUrl': '@get:{href}',
      });
      await expectLater(
        service.search(source, '甲'),
        throwsA(isA<JSError>().having((e) => e.name, 'name', 'TypeError')),
      );
    });
  }

  test('变量已成功写入时，后续展示字段失败不应撤销写入或破坏链接', () async {
    final source = _source({
      'kind': '@put:{"href":"a@href"}span!bad@text',
      'bookUrl': '@get:{href}',
    });
    final books = await service.search(source, '甲');
    expect(books.map((book) => book.bookUrl), ['$_base/a', '$_base/b']);
    expect(books.map((book) => book.kind), everyElement(isEmpty));
  });

  test('脚本在出错前切换过基址，不能用变更后的域名拼接详情链接', () async {
    final source = _source({
      'intro':
          'b@text@js:java.setContent(result, "https://other.example.test/tmp/");'
          'result.match(/^n=(.+)/)[1]',
    });
    await expectLater(service.search(source, '甲'), throwsA(isA<JSError>()));
  });

  test('详情依赖脚本时，上一行的缓存值不能代替本行失败的赋值', () async {
    final source = _source({
      'intro': r'a@href@js:cache.put("rowHref",result.match(/^[/]a$/)[0])',
      'bookUrl': '@js:cache.get("rowHref")',
    });
    await expectLater(service.search(source, '甲'), throwsA(isA<JSError>()));
  });

  for (final key in ['name', 'author', 'bookUrl']) {
    test('搜索 $key 提取失败仍报告错误', () async {
      final source = _source({key: 'span!bad@text'});
      await expectLater(service.search(source, '甲'), throwsFormatException);
    });
  }

  for (final (type, message) in [('Error', '请先登录'), ('TypeError', '权限不足')]) {
    test('分类脚本主动报告「$message」时保留提示', () async {
      final source = _source({'kind': '@js:throw new $type("$message")'});
      await expectLater(
        service.search(source, '甲'),
        throwsA(
          predicate<Object>((error) => error.toString().contains(message)),
        ),
      );
    });
  }

  test('可选字段不能吞掉网页取消、网络异常或宿主格式错误', () async {
    for (final error in [
      http.RequestAbortedException(),
      http.ClientException('连接中断'),
      const FormatException('宿主响应无效'),
    ]) {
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
          }) async => throw error;
      for (final key in ['kind', 'intro']) {
        final source = _source({key: '@webjs:document.title'});
        await expectLater(service.search(source, '甲'), throwsA(same(error)));
      }
    }
  });
}
