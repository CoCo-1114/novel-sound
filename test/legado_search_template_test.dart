import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_webview_client.dart';

void main() {
  const base = 'https://sample.test';
  test('宽松选项保留表单字符串内的换行和空字段', () {
    for (final quote in ['"', "'"]) {
      final spec = LegadoHttpClient.buildRequestSpec(
        '/submit,{\n"method":"POST",\n"body":$quote'
        'type=title&&\nq={{key}}&submit=$quote\n}',
        baseUrl: base,
        key: 'A B',
      );
      expect(spec.method, 'POST');
      expect(spec.url, '$base/submit');
      expect(spec.body, 'type=title&&%0Aq=A+B&submit=');
    }
  });

  const url =
      '/search,{"method":"POST","body":{"query":{{key}},'
      '"label":"{{key}}","page":{{page}}}}';

  test('搜索选项中裸关键词保留数值，带引号的关键词和普通文本仍是字符串', () async {
    SharedPreferences.setMockInitialValues({});
    final requests = <http.Request>[];
    final service = LegadoBookService(
      client: MockClient((r) async {
        requests.add(r);
        return http.Response('<a href="/book">Book</a>', 200);
      }),
    );
    addTearDown(service.close);
    const source = LegadoBookSource(
      bookSourceName: 'Sample',
      bookSourceUrl: base,
      searchUrl: url,
      ruleSearch: LegadoSearchRule(
        bookList: 'a',
        name: 'text',
        bookUrl: 'href',
      ),
    );
    for (final (key, expected) in <(String, Object)>[
      ('301', 301),
      ('0012', '0012'),
      ('小说 42', '小说 42'),
      ('0,"extra":true', '0,"extra":true'),
      ('{{page}}<1,2>', '{{page}}<1,2>'),
    ]) {
      final rows = await service.search(source, key, page: 7);
      expect(rows.single.name, 'Book');
      final request = requests.single;
      expect(request.method, 'POST');
      expect(request.url.toString(), '$base/search');
      expect(jsonDecode(utf8.decode(request.bodyBytes)), {
        'query': expected,
        'label': key,
        'page': 7,
      });
      requests.clear();
    }
  });

  test('宽松请求选项和数组区分裸关键词、单引号和转义内容', () {
    final spec = LegadoHttpClient.buildRequestSpec(
      r'''/s, {method:'POST',body:[{{ key }},'{{key}}','x\'{{key}}',"\"{{key}}",{{page}}]}''',
      baseUrl: base,
      key: '42',
      page: 3,
    );
    expect(spec.method, 'POST');
    expect(jsonDecode(spec.body!), [42, '42', "x'42", '"42', 3]);
  });

  test('字符串内嵌的 JSON 请求体也区分裸关键词和带引号的关键词', () {
    final options = jsonEncode({
      'method': 'POST',
      'body': '{"id":{{key}},"label":"{{key}}"}',
    });
    final spec = LegadoHttpClient.buildRequestSpec(
      '/s,$options',
      baseUrl: base,
      key: '512',
    );
    expect(jsonDecode(spec.body!), {'id': 512, 'label': '512'});
  });

  test('网页搜索用 UTF-8 查询，普通 HTTP 和网页表单保留指定字符集', () async {
    SharedPreferences.setMockInitialValues({});
    const get = '/search?q={{key}},{"charset":"gbk","webView":true}';
    final seen = <String>[];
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
          seen.add(url!);
          return LegadoWebViewResult(
            url: url,
            html: '<a href="/book">Book</a>',
          );
        };
    addTearDown(() => LegadoWebViewClient.debugHandler = null);
    final service = LegadoBookService(
      client: MockClient((_) async => fail('网页 GET 无需 HTTP 预取')),
    );
    addTearDown(service.close);
    const source = LegadoBookSource(
      bookSourceName: 'Book',
      bookSourceUrl: base,
      searchUrl: get,
      ruleSearch: LegadoSearchRule(
        bookList: 'a',
        name: 'text',
        bookUrl: 'href',
      ),
    );
    final rows = await service.search(source, '书 A&B');
    expect(rows.single.name, 'Book');
    expect(seen, ['$base/search?q=%E4%B9%A6%20A%26B']);
    final httpGet = LegadoHttpClient.buildRequestSpec(
      get.replaceFirst('true', 'false'),
      baseUrl: base,
      key: '书 A&B',
    );
    expect(httpGet.url, '$base/search?q=%CA%E9%20A%26B');
    final post = LegadoHttpClient.buildRequestSpec(
      '/s,{"method":"POST","charset":"gbk","webView":true,"body":"q={{key}}"}',
      baseUrl: base,
      key: '书 A&B',
    );
    expect(post.body, 'q=%CA%E9+A%26B');
    expect(post.charsetName, 'gbk');
  });
}
