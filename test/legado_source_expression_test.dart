import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _base = 'https://books.example.test';
const _source = LegadoBookSource(
  bookSourceName: '示例',
  bookSourceUrl: _base,
  searchUrl: '{{cookie.removeCookie(source.getKey())}}/search?key={{key}}',
  ruleSearch: LegadoSearchRule(
    bookList: '.book',
    name: 'a@text',
    bookUrl: 'a@href',
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final store = LegadoSourceStore.instance;
  late LegadoBookService service;
  late List<Uri> requests;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    store.resetForTest();
    requests = [];
    service = LegadoBookService(
      client: MockClient((request) async {
        requests.add(request.url);
        return http.Response(
          '<div class="book"><a href="/book">Sample</a></div>',
          200,
          headers: {'content-type': 'text/html; charset=utf-8'},
        );
      }),
      tocCacheDirectoryProvider: () async => null,
    );
  });
  tearDown(() {
    service.close();
    store.resetForTest();
  });

  test('Cookie 清除操作返回 undefined，仍会使原会话失效', () async {
    final before = store.sessionVersion(_source.sourceKey);
    final value = await service.jsEngine.eval(
      'typeof cookie.removeCookie(source.key)',
      LegadoJsContext(source: _source, baseUrl: _base),
    );
    expect(value, 'undefined');
    expect(store.sessionVersion(_source.sourceKey), greaterThan(before));
    expect(requests, isEmpty);
  });

  test('搜索模板开头的清除操作不向相对路径或绝对网址添加字符', () async {
    final relative = await service.search(_source, 'test');
    final absolute = await service.search(
      _source.copyWith(
        searchUrl:
            '{{url=source.getKey();cookie.removeCookie(url)}}\n'
            '$_base/query?q={{key}}',
      ),
      'other',
    );
    expect(relative.single.name, 'Sample');
    expect(absolute.single.name, 'Sample');
    expect(requests, [
      Uri.parse('$_base/search?key=test'),
      Uri.parse('$_base/query?q=other'),
    ]);
  });

  test('书源备注属性和 getter 原样返回当前源的文本，缺省为空', () async {
    for (final comment in ['第一行\n第二行 "引用" + 2', '']) {
      final source = _source.copyWith(bookSourceComment: comment);
      final result = await service.jsEngine.eval(
        '[source.bookSourceComment, source.getBookSourceComment()].join("|")',
        LegadoJsContext(source: source, baseUrl: _base),
      );
      expect(result, '$comment|$comment');
    }
    expect(requests, isEmpty);
  });

  test('搜索模板可按源备注选择分类并使用指定页码', () async {
    final result = await service.search(
      _source.copyWith(
        bookSourceComment: '17',
        searchUrl: '/search?type={{source.bookSourceComment}}&page={{page}}',
      ),
      'test',
      page: 7,
    );
    expect(result.single.name, 'Sample');
    expect(requests.single, Uri.parse('$_base/search?type=17&page=7'));
  });

  const book = LegadoBookItem(
    sourceName: '示例',
    sourceUrl: _base,
    name: 'Sample',
    bookUrl: '$_base/toc',
  );
  test('目录脚本经别名读取备注、名称和分组，逐项编辑后重新解析链接', () async {
    final original = _source.copyWith(
      bookSourceName: 'one',
      bookSourceGroup: 'group',
      bookSourceComment: 'A',
      ruleToc: const LegadoTocRule(
        chapterList: '.book',
        chapterName: 'a@text',
        chapterUrl:
            '@js:var s = source; "/" + [s.bookSourceName, '
            's.bookSourceGroup, s.getBookSourceComment()].join("/")',
      ),
    );
    final updated = original.copyWith(bookSourceComment: 'B');
    final renamed = updated.copyWith(bookSourceName: 'two');
    for (final (source, path) in [
      (original, 'one/group/A'),
      (updated, 'one/group/B'),
      (renamed, 'two/group/B'),
      (renamed.copyWith(bookSourceGroup: 'next'), 'two/next/B'),
    ]) {
      expect(source.sourceKey, original.sourceKey);
      expect(await service.cachedToc(source, book), isNull);
      expect((await service.toc(source, book)).single.url, '$_base/$path');
    }
    expect(
      (await service.toc(original, book)).single.url,
      '$_base/one/group/A',
    );
    expect(requests, hasLength(4));
  });

  test('静态目录不因无关的书源说明变化失去离线缓存', () async {
    final source = _source.copyWith(
      ruleToc: const LegadoTocRule(
        chapterList: '.book',
        chapterName: 'a@text',
        chapterUrl: 'a@href',
      ),
    );
    await service.toc(source, book);
    final updated = source.copyWith(bookSourceComment: '新备注');
    final cached = await service.cachedToc(updated, book);
    expect(cached!.single.url, '$_base/book');
    expect(requests, hasLength(1));
  });
}
