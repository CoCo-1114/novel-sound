import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_source_store.dart';

const _base = 'https://binary.example.test';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
  });
  tearDown(LegadoSourceStore.instance.resetForTest);

  test('搜索按 type 读取内嵌数据，脚本可以还原中文关键词和页码', () async {
    var requests = 0;
    final service = LegadoBookService(
      client: MockClient((r) async {
        requests++;
        return http.Response('unexpected', 500);
      }),
      tocCacheDirectoryProvider: () async => null,
    );
    addTearDown(service.close);
    const source = LegadoBookSource(
      bookSourceUrl: _base,
      bookSourceName: '内嵌数据',
      searchUrl:
          'data:;base64,{{java.base64Encode("/search?keyword="+key+"&page="+page)}},{"type":"binary"}',
      ruleSearch: LegadoSearchRule(
        bookList:
            '@js:[JSON.stringify({title:java.hexDecodeToString(result),url:"https://binary.example.test/book"})]',
        name: r'$.title',
        bookUrl: r'$.url',
      ),
    );
    final book = (await service.search(source, '长夜', page: 3)).single;
    expect(book.name, '/search?keyword=长夜&page=3');
    expect(book.bookUrl, '$_base/book');
    expect(requests, 0);
  });

  test('二进制响应在跳转后仍使用原始字节，普通文本保持原样', () async {
    final client = LegadoHttpClient(
      client: MockClient((r) async {
        if (r.url.path == '/start') {
          return http.Response('', 302, headers: {'location': '/end'});
        }
        if (r.url.path == '/text') return http.Response('ok', 200);
        return http.Response.bytes([0, 10, 128, 255], 200);
      }),
    );
    addTearDown(client.close);
    final spec = LegadoHttpClient.buildRequestSpec(
      '/start,{"type":"bytes","webView":true}',
      baseUrl: _base,
    );
    final response = await client.send(
      spec.copyWith(url: '$_base/start'),
      bookStage: '正文',
    );
    expect(response.body, '000a80ff');
    expect(response.bodyBytes, [0, 10, 128, 255]);
    expect(response.redirected, isTrue);
    final text = await client.send(
      LegadoHttpClient.buildRequestSpec('/text,{"type":null}', baseUrl: _base),
    );
    expect(text.body, 'ok');
  });

  test('二进制请求走 HTTP 查询编码，逗号后的关键词不截断选项', () {
    final spec = LegadoHttpClient.buildRequestSpec(
      '/s?q=first,{{key}},{"type":"bytes","webView":true,"charset":"gbk"}',
      baseUrl: _base,
      key: '书',
    );
    expect(spec.useWebView, isFalse);
    expect(spec.binaryResponse, isTrue);
    expect(spec.url, '$_base/s?q=first,%CA%E9');
  });

  test('带 MIME 的内嵌数据保留字节，损坏的数据本地报错', () async {
    final client = LegadoHttpClient(
      client: MockClient((_) async => fail('不应联网')),
    );
    addTearDown(client.close);
    Future<LegadoHttpResponse> load(String payload) => client.send(
      LegadoHttpClient.buildRequestSpec(
        'data:application/octet-stream;base64,$payload,{"type":"image"}',
        baseUrl: _base,
      ),
    );
    final result = await load('AP8');
    expect(result.body, '00ff');
    expect(result.bodyBytes, base64Decode('AP8='));
    await expectLater(load('!'), throwsFormatException);
  });
}
