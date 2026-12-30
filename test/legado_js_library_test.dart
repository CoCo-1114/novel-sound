import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:js_interpreter/js_interpreter.dart' show JSInterpreter;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_js_library.dart';
import 'package:fqapp/services/legado_rule_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:fqapp/services/legado_webview_client.dart';

const _base = 'https://books.example.test';
const _source = LegadoBookSource(bookSourceUrl: _base, bookSourceName: '本地测试');
const _remote = '{"a":"https://8.8.8.8/first","b":"https://8.8.8.8/second"}';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final store = LegadoSourceStore.instance;
  late LegadoHttpClient httpClient;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    store.resetForTest();
    httpClient = LegadoHttpClient();
  });
  tearDown(() {
    httpClient.close();
    LegadoWebViewClient.debugHandler = null;
    store.resetForTest();
  });

  test('@webjs 在原始文档执行，接收前一段 JSON 字符串并按查询类型返回', () async {
    const html = '<b>原始页面</b>';
    final ctx = LegadoJsContext(source: _source, baseUrl: '$_base/page');
    final rules = LegadoRuleEngine(
      jsEngine: LegadoJsEngine(httpClient: httpClient),
    );
    final documents = <String?>[];
    var origin = _base;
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
          documents.add(html);
          expect(url, '$_base/page');
          final browser = JSInterpreter();
          browser.eval(
            'var window = {location: {origin: ${jsonEncode(origin)}}}; '
            'var document = {title: "网页"};',
          );
          if (origin != _base) {
            expect(() => browser.evalToDart(js!), throwsA(anything));
            expect(browser.evalToDart('typeof window.result'), 'undefined');
            return LegadoWebViewResult(url: origin, html: 'other');
          }
          final output = browser.evalToDart(js!);
          return LegadoWebViewResult(
            url: url!,
            html: 'fallback',
            jsResult: output.toString(),
          );
        };
    final text = await rules.evalString(
      '''b@text<js>result + '"\\\\'</js>@WEBJS:JSON.parse(window.result) + document.title''',
      content: html,
      ctx: ctx,
    );
    expect(text, '原始页面"\\网页');
    final links = await rules.evalStringList(
      '@webjs:JSON.stringify(["/a", "/b", "/a"])',
      content: html,
      ctx: ctx,
      isUrl: true,
    );
    expect(links, ['$_base/a', '$_base/b']);
    final row = await rules.evalElement(
      '@webjs:JSON.stringify({name: document.title})',
      content: html,
      ctx: ctx,
    );
    expect(row, {'name': '网页'});
    final rows = await rules.evalElements(
      '@webjs:JSON.stringify([{name: "甲"}, {name: "乙"}])',
      content: html,
      ctx: ctx,
    );
    expect(rows.map((e) => jsonDecode(e as String)['name']), ['甲', '乙']);
    expect(documents, List.filled(4, html));
    ctx.baseUrl = 'https://other.example.test/';
    await expectLater(
      rules.evalString('@webjs:document.title', content: html, ctx: ctx),
      throwsStateError,
    );
    expect(documents, hasLength(4));
    origin = ctx.baseUrl;
    ctx.baseUrl = '$_base/page';
    await expectLater(
      rules.evalString('@webjs:document.title', content: html, ctx: ctx),
      throwsStateError,
    );
    expect(documents, hasLength(5));
  });

  test('jsLib 字典按顺序载入，来源、配置和会话独立，过期后重新下载', () async {
    var time = DateTime.utc(2026);
    final paths = <String>[];
    final library = LegadoJsLibrary(
      now: () => time,
      clientFactory: (address) => MockClient((request) async {
        expect(address.address, '8.8.8.8');
        expect(request.method, 'GET');
        expect(request.followRedirects, isFalse);
        expect(request.headers.containsKey('cookie'), isFalse);
        expect(request.headers.containsKey('X-Login'), isFalse);
        paths.add(request.url.path);
        return http.Response(switch (request.url.path) {
          '/first' => 'var value = 3;',
          '/second' =>
            'var count = 0; var seed = value + 1; function sum(x) {return seed + x + count++;}',
          _ => 'function sum(x) { return x; }',
        }, 200);
      }),
    );
    final source = _source.copyWith(jsLib: _remote);
    await store.putLoginHeader(source.sourceKey, '{"X-Login":"local"}');
    await store.mergeCookiesFromHeader(source.sourceKey, 'stage=initial');
    final engine = LegadoJsEngine(httpClient: httpClient, library: library);
    Future<dynamic> run(
      LegadoBookSource source, [
      String script = 'sum(result)',
    ]) => engine.eval(
      script,
      LegadoJsContext(source: source, baseUrl: _base, result: 1),
    );
    expect(await run(source), 5);
    expect(await run(source), 5);
    expect(paths, ['/first', '/second']);
    expect(
      await run(
        source,
        '[typeof java,typeof cookie,typeof source,typeof cache].join(",")',
      ),
      'undefined,undefined,undefined,undefined',
    );
    await expectLater(run(source, 'java.get("x")'), throwsStateError);
    expect(await run(source.copyWith(variantName: '另一个')), 5);
    expect(paths, ['/first', '/second', '/first', '/second']);
    await store.clearSourceSession(source.sourceKey);
    expect(await run(source), 5);
    expect(paths, hasLength(6));
    time = time.add(const Duration(hours: 1));
    expect(await run(source), 5);
    expect(paths, hasLength(8));
    expect(
      await run(source.copyWith(jsLib: '{"c":"https://8.8.8.8/third"}')),
      1,
    );
    expect(paths.last, '/third');
    expect(await run(source.copyWith(jsLib: 'function sum(x) {return 9;}')), 9);
    expect(await run(source), 5);
    expect(paths, hasLength(11));
  });

  test('jsLib 拒绝本地地址和跳转，超限或失败的响应不会写入缓存', () async {
    final replies = [
      http.Response('', 302, headers: {'location': 'https://example.test'}),
      http.Response('x' * (256 * 1024 + 1), 200),
      http.Response('var x = 1;', 200),
    ];
    final library = LegadoJsLibrary(
      clientFactory: (_) => MockClient((_) async => replies.removeAt(0)),
    );
    Future<List<String>?> read(String url) =>
        library.load(_source.copyWith(jsLib: jsonEncode({'lib': url})), 0);
    for (final url in [
      'https://127.0.0.1/lib',
      'https://[::1]/lib',
      'https://192.168.1.5/lib',
      'https://fanqienovel.com/lib',
      'http://8.8.8.8/lib',
      'https://8.8.8.8/lib?q={{key}}',
    ]) {
      await expectLater(read(url), throwsFormatException);
    }
    expect(replies, hasLength(3));
    const url = 'https://8.8.8.8/lib';
    await expectLater(read(url), throwsStateError);
    await expectLater(read(url), throwsFormatException);
    expect(await read(url), ['var x = 1;']);
    expect(await read(url), ['var x = 1;']);
    expect(replies, isEmpty);
  });

  test('取消下载不缓存迟到的脚本', () async {
    final pending = Completer<http.Response>();
    final started = Completer<void>();
    final library = LegadoJsLibrary(
      clientFactory: (_) => MockClient((_) async {
        if (started.isCompleted) return http.Response('var fresh = 1;', 200);
        started.complete();
        return pending.future;
      }),
    );
    final source = _source.copyWith(jsLib: '{"a":"https://8.8.8.8/lib"}');
    final token = LegadoHttpCancellation();
    final task = token.run(() => library.load(source, 0));
    await started.future.timeout(const Duration(seconds: 3));
    token.cancel();
    await expectLater(task, throwsA(isA<http.RequestAbortedException>()));
    pending.complete(http.Response('var late = 1;', 200));
    await Future<void>.delayed(Duration.zero);
    expect(await library.load(source, 0), ['var fresh = 1;']);
  });
}
