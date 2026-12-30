import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:fqapp/services/legado_webview_client.dart';

const _source = LegadoBookSource(
  bookSourceUrl: 'https://host-api.example.test',
  bookSourceName: '脚本宿主',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late LegadoBookService api;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    api = LegadoBookService();
  });
  tearDown(() {
    LegadoSourceStore.instance.resetForTest();
    api.close();
  });
  Future<dynamic> run(String code, [LegadoBookSource source = _source]) =>
      api.jsEngine.eval(
        code,
        LegadoJsContext(source: source, baseUrl: source.bookSourceUrl),
      );
  test('toNumChapter 在目录行中区分省略单位和显式零，保留章名', () async {
    const rule = r'''text@js:result
      .replace(/第([零一二两三四五六七八九十百千]+)章/g,java.toNumChapter(result))
      ##(章)([^\s]+)(\s·)##$1 $2$3''';
    for (final entry in {
      '第一百二章': '第120章',
      '第一百零二章': '第102章',
      '第一千二章': '第1200章',
      '第两千三百四章': '第2340章',
      '第零章': '第0章',
    }.entries) {
      final title = await api.ruleEngine.evalString(
        rule,
        content: '<a>${entry.key}启程 · 小节</a>',
        ctx: LegadoJsContext(source: _source, baseUrl: _source.bookSourceUrl),
      );
      expect(title, '${entry.value} 启程 · 小节');
    }
  });
  test('toNumChapter 对齐 Legado 全角、财务数字及首个章号的范围', () async {
    final value = await run('''
      [
        java.toNumChapter('卷一 第壹仟贰佰叁拾肆章 第五章'),
        java.toNumChapter('第　＋００９ 章'),
        java.toNumChapter('第二〇二五章'),
        java.toNumChapter('第一万二章'),
        java.toNumChapter('第一亿零三章'),
        java.toNumChapter('第十章后记'),
        java.toNumChapter('无章号的番外'),
        java.toNumChapter(null) === null
      ].join('|')
    ''');
    expect(value, '第1234章|第9章|第2025章|第12000章|第100000003章|第10章|无章号的番外|true');
  });
  test('toNumChapter 以 Java Int 处理范围、无效章号和溢出', () async {
    final value = await run('''
      [
        java.toNumChapter('第番外章'),
        java.toNumChapter('第2147483647章'),
        java.toNumChapter('第2147483648章'),
        java.toNumChapter('第三十亿章')
      ].join('|')
    ''');
    expect(value, '第-1章|第2147483647章|第-1章|第-1294967296章');
  });
  test('繁简转换复用阅读器字典，内联函数可同步返回', () async {
    expect(await run("java.t2s('繁體書')"), '繁体书');
    expect(
      await run(
        "toT('简体书')",
        _source.copyWith(jsLib: 'function toT(text){return java.s2t(text);}'),
      ),
      '簡體書',
    );
  });
  test('字节数组使用 Java 有符号表示，显式字符集按传入名称解码', () async {
    expect(await run('java.base64Decode("ytU=", "GBK")'), '收');
    expect(
      await run('java.base64DecodeToByteArray("AP9/").join(",")'),
      '0,-1,127',
    );
    expect(await run('java.base64DecodeToByteArray("  ") == null'), isTrue);
    expect(
      await run('java.hexDecodeToByteArray("007F80FF").join(",")'),
      '0,127,-128,-1',
    );
    expect(await run('java.base64Encode("a", 3)'), 'YQ');
    expect(await run('java.base64Encode("a", 4)'), 'YQ==\r\n');
    expect(await run('java.base64Encode("a")'), 'YQ==');
    expect(await run('java.base64Decode("w6k=",2)'), 'é');
  });
  test('脚本按 Big5 和 GB18030 处理繁体与扩展区字符', () async {
    expect(await run('java.base64Decode("pHC7oQ==", "Big5")'), '小說');
    expect(await run('java.base64Decode("lTSyNQ==", "GB18030")'), '𠮷');
    expect(await run('java.encodeURI(java.s2t("书"), "Big5")'), '%AE%D1');
    expect(await run('java.encodeURI("😀", "GB18030")'), '%94%39%FC%36');
  });
  test('Big5 搜索先转繁体再提交表单并读取繁体书名', () async {
    final requests = <String>[];
    final books = LegadoBookService(
      client: MockClient((request) async {
        requests.add('${request.method} ${ascii.decode(request.bodyBytes)}');
        return http.Response.bytes([
          ...ascii.encode('{"books":[{"name":"'),
          0xa4,
          0x70,
          0xbb,
          0xa1,
          ...ascii.encode('","url":"/book"}]}'),
        ], 200);
      }),
    );
    addTearDown(books.close);
    final source = _source.copyWith(
      searchUrl:
          '/search,{"method":"POST","body":"searchkey={{java.s2t(key)}}","charset":"big5"}',
      ruleSearch: const LegadoSearchRule(
        bookList: r'$.books',
        name: r'$.name',
        bookUrl: r'$.url',
      ),
    );
    final result = await books.search(source, '小说');
    expect(result.single.name, '小說');
    expect(result.single.bookUrl, '${source.bookSourceUrl}/book');
    await books.search(source, '书&小说');
    await books.search(source, '书"小说&x={{page}}');
    expect(requests, [
      'POST searchkey=%A4%70%BB%A1',
      'POST searchkey=%AE%D1%26%A4%70%BB%A1',
      'POST searchkey=%AE%D1%22%A4%70%BB%A1%26x%3D%7B%7Bpage%7D%7D',
    ]);
  });
  test('请求头和嵌套 JSON 中的脚本结果按原值插入一次', () async {
    const keyword = '书"&={{page}}';
    final books = LegadoBookService(
      client: MockClient((request) async {
        expect(jsonDecode(utf8.decode(request.bodyBytes)), {
          'items': [
            {'key': '書"&={{page}}', 'raw': keyword, 'page': 2},
          ],
        });
        expect(request.headers['X-Search'], '"&={{page}}');
        return http.Response('{"books":[{"name":"ok","url":"/book"}]}', 200);
      }),
    );
    addTearDown(books.close);
    final source = _source.copyWith(
      searchUrl:
          '/search,{"method":"POST","headers":{"X-Search":"{{key.slice(1)}}"},'
          '"body":{"items":[{"key":"{{java.s2t(key)}}","raw":"{{key}}","page":{{page}}}]}}',
      ruleSearch: const LegadoSearchRule(
        bookList: r'$.books',
        name: r'$.name',
        bookUrl: r'$.url',
      ),
    );
    expect((await books.search(source, keyword, page: 2)).single.name, 'ok');
  });
  test('WebView UA 只在脚本使用时读取，读取来自平台通道', () async {
    const channel = MethodChannel('test/legado-ua');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    LegadoWebViewClient.debugNativeChannel = channel;
    addTearDown(() {
      LegadoWebViewClient.debugNativeChannel = null;
      messenger.setMockMethodCallHandler(channel, null);
    });
    var calls = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'defaultUserAgent');
      calls++;
      return 'Mock WebView 123';
    });
    expect(await run("java.get('x')"), '');
    expect(calls, 0);
    expect(await run('java.getWebViewUA()'), 'Mock WebView 123');
    expect(calls, 1);
  });
}
