import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:fqapp/services/legado_webview_client.dart';

class _LocalHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)..findProxy = (_) => 'DIRECT';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('test/legado_webview_transport');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final store = LegadoSourceStore.instance;
  const source = LegadoBookSource(
    bookSourceUrl: 'https://book.example.test',
    bookSourceName: '网页书源',
  );
  const post = LegadoRequestSpec(
    url: 'https://book.example.test/submit',
    method: 'POST',
    body: 'q=book',
    useWebView: true,
  );

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    store.resetForTest();
    LegadoWebViewClient.debugNativeChannel = channel;
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    LegadoWebViewClient.debugNativeChannel = null;
    store.resetForTest();
  });

  test('WebView 表单携带登录头和 GBK 参数仅提交一次，按最终地址渲染并同步 Cookie', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final root = 'http://127.0.0.1:${server.port}';
    final local = source.copyWith(bookSourceUrl: root);
    final requests = <(String, String, String?, String?, String?, String)>[];
    server.listen((request) async {
      requests.add((
        request.method,
        request.uri.path,
        request.headers.value('X-Book'),
        request.headers.value('X-Login'),
        request.headers.value('Cookie'),
        await ascii.decoder.bind(request).join(),
      ));
      if (request.uri.path == '/submit') {
        request.response.statusCode = 302;
        request.response.headers
          ..set('Location', '/final')
          ..add('Set-Cookie', 'stage=sent; Path=/');
      } else {
        request.response.write('<p>final</p>');
      }
      await request.response.close();
    });
    final renders = <Map>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'fetch') throw MissingPluginException();
      renders.add(call.arguments as Map);
      return {
        'url': '$root/final',
        'html': 'rendered',
        'cookie': 'stage=read',
        'statusCode': 0,
      };
    });
    await store.putLoginHeader(local.sourceKey, '{"X-Login":"signed"}');
    await store.mergeCookiesFromHeader(local.sourceKey, 'stage=initial');
    final client = HttpOverrides.runWithHttpOverrides(
      LegadoHttpClient.new,
      _LocalHttp(),
    );
    addTearDown(client.close);
    final spec = LegadoHttpClient.buildRequestSpec(
      '/submit,{"method":"POST","body":"category=科 幻&q={{key}}","charset":"GBK",'
      '"headers":{"X-Book":"value","User-Agent":"Test UA"},"webView":true}',
      baseUrl: root,
      key: 'A B',
    );
    final response = await client.send(spec, source: local, bookStage: '搜索');
    expect(requests, [
      (
        'POST',
        '/submit',
        'value',
        'signed',
        'stage=initial',
        'category=%BF%C6+%BB%C3&q=A+B',
      ),
      ('GET', '/final', 'value', 'signed', 'stage=sent', ''),
    ]);
    final args = renders.single;
    expect(args['method'], 'POST');
    expect(args.containsKey('body'), isFalse);
    expect(args['url'], '$root/final');
    expect(args['loadHtml'], isTrue);
    expect(args['html'], '<p>final</p>');
    expect(args['headers'], {'User-Agent': 'Test UA'});
    expect(args['initialCookie'], 'stage=sent');
    expect(response.url, '$root/final');
    expect(response.body, 'rendered');
    expect(response.redirected, isTrue);
    expect(response.statusCode, 200);
    expect(await store.getCookieHeader(local.sourceKey), 'stage=read');
  });

  test('后台和受保护站点在提交前终止，跨端口跳转不跟随也不打开网页', () async {
    var submissions = 0;
    var renders = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      renders++;
      return null;
    });
    final client = LegadoHttpClient(
      client: MockClient((request) async {
        submissions++;
        return http.Response(
          '',
          302,
          headers: {'location': 'https://book.example.test:444/final'},
        );
      }),
    );
    addTearDown(client.close);
    await expectLater(
      LegadoBackgroundProbe(() => true).run(
        const Duration(seconds: 2),
        () => client.send(post, source: source),
      ),
      throwsA(isA<LegadoWebViewUnavailableException>()),
    );
    await expectLater(
      client.send(
        post.copyWith(url: 'https://fanqienovel.com./book'),
        source: source,
      ),
      throwsA(isA<LegadoWebViewUnavailableException>()),
    );
    expect(submissions, 0);
    await expectLater(
      client.send(post, source: source),
      throwsA(
        isA<StateError>().having((e) => e.message, 'message', contains('跨站')),
      ),
    );
    expect(submissions, 1);
    expect(renders, 0);
  });

  test('空 POST 响应仍加载文档，保留 HTTP 403，资源未匹配时不返回网页', () async {
    var submissions = 0;
    final client = LegadoHttpClient(
      client: MockClient((request) async {
        submissions++;
        return http.Response('', 403);
      }),
    );
    addTearDown(client.close);
    final renders = <Map>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      renders.add(call.arguments as Map);
      return {'url': 'about:blank', 'html': '<html></html>', 'statusCode': 0};
    });
    final result = await client.send(
      post.copyWith(sourceRegex: '.*json'),
      source: source,
    );
    expect(renders.single['loadHtml'], isTrue);
    expect(renders.single['html'], '');
    expect(submissions, 1);
    expect(result.url, post.url);
    expect(result.statusCode, 403);
    expect(result.body, isEmpty);
  });

  for (final cancel in [true, false]) {
    test('网页${cancel ? '取消' : '超时'}按请求编号通知原生端，忽略迟到的 Cookie', () async {
      final fetch = Completer<int>();
      final stopped = Completer<int>();
      final page = Completer<Map<String, dynamic>>();
      messenger.setMockMethodCallHandler(channel, (call) async {
        final id = call.arguments['requestId'] as int;
        if (call.method == 'fetch') {
          fetch.complete(id);
          return page.future;
        }
        if (call.method == 'cancel') stopped.complete(id);
        return null;
      });
      final token = LegadoHttpCancellation();
      final client = LegadoHttpClient(
        client: MockClient((request) async => http.Response('page', 200)),
      );
      addTearDown(client.close);
      const limit = Duration(seconds: 3);
      final pending = token.run(
        () => client.send(
          post,
          source: source,
          timeout: cancel ? limit : const Duration(milliseconds: 150),
        ),
      );
      final checked = expectLater(
        pending,
        throwsA(
          cancel
              ? isA<http.RequestAbortedException>()
              : isA<TimeoutException>(),
        ),
      );
      final id = await fetch.future.timeout(limit);
      if (cancel) token.cancel();
      await checked;
      expect(await stopped.future.timeout(limit), id);
      page.complete({'url': post.url, 'html': 'late', 'cookie': 'stage=late'});
      await Future<void>.delayed(Duration.zero);
      expect(await store.getCookieHeader(source.sourceKey), isEmpty);
    });
  }

  test('资源嗅探和导航匹配走不同的原生参数，用户代理来自平台', () async {
    final modes = <(bool, String, String)>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'defaultUserAgent') return 'Native UA';
      modes.add((
        call.arguments['matchNavigation'] as bool,
        call.arguments['js'] as String,
        call.arguments['sourceRegex'] as String,
      ));
      return {'url': post.url, 'overrideUrl': 'matched${modes.length}'};
    });
    final books = LegadoBookService();
    addTearDown(books.close);
    final value = await books.jsEngine.eval('''
      var resource = java.webViewGetSource(null, "/one", "load()", ".*one");
      var link = java.webViewGetOverrideUrl(null, "/two", "go()", ".*two");
      [resource, link].join('|')
    ''', LegadoJsContext(source: source, baseUrl: source.bookSourceUrl));
    expect(modes, [(false, 'load()', '.*one'), (true, 'go()', '.*two')]);
    expect(value, 'matched1|matched2');
    expect(await LegadoWebViewClient.defaultUserAgent(), 'Native UA');
  });
}
