import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:integration_test/integration_test.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:fqapp/services/legado_webview_client.dart';

const _timeout = Duration(seconds: 15);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final store = LegadoSourceStore.instance;
  late HttpServer server;
  late String base;
  late LegadoBookSource source;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${server.port}';
    source = LegadoBookSource(
      bookSourceName: '本机网页验收',
      bookSourceUrl: '$base/',
      enabledCookieJar: true,
    );
    await store.init();
  });

  tearDown(() async {
    await server.close(force: true);
    await store.clearSourceSession(source.sourceKey);
  });

  // Run the real platform channel. All page loads and callbacks stay on
  // loopback, with a distinct origin and source key for each test.
  testWidgets('GBK 表单只提交一次，携带自定义头，跳转后渲染最终文档', (tester) async {
    await tester.pumpWidget(const SizedBox());
    final calls = <(String, String, String?, String?, String)>[];
    server.listen((r) async {
      final path = r.uri.path;
      calls.add((
        r.method,
        path,
        r.headers.value('X-Book'),
        r.headers.value('X-Source'),
        await ascii.decoder.bind(r).join(),
      ));
      final response = r.response;
      if (path == '/submit') {
        response.statusCode = HttpStatus.found;
        response.headers.set(HttpHeaders.locationHeader, '/final');
      } else {
        response.headers.contentType = ContentType.html;
        response.write('<body><b>本机书目</b></body>');
      }
      await response.close();
    });
    await store.putLoginHeader(source.sourceKey, '{"X-Source":"local"}');
    final client = LegadoHttpClient();
    addTearDown(client.close);
    final spec = LegadoHttpClient.buildRequestSpec(
      '/submit,{"method":"POST","charset":"GBK","body":"category=科 幻&q={{key}}",'
      '"headers":{"X-Book":"custom"},"webView":true,'
      '"webJs":"document.querySelector(\'b\').textContent"}',
      baseUrl: base,
      key: 'A B',
    );
    final response = await client.send(
      spec,
      source: source,
      bookStage: '搜索',
      timeout: _timeout,
    );
    expect(calls, [
      ('POST', '/submit', 'custom', 'local', 'category=%BF%C6+%BB%C3&q=A+B'),
      ('GET', '/final', 'custom', 'local', ''),
    ]);
    expect(response.redirected, isTrue);
    expect(response.statusCode, 200);
    expect(response.url, '$base/final');
    expect(response.body, '本机书目');
  });

  testWidgets('同站不同书源使用独立网页会话，页面更新只回写原书源', (tester) async {
    await tester.pumpWidget(const SizedBox());
    final sent = <String, String?>{};
    final headers = <String, String?>{};
    server.listen((r) async {
      headers[r.uri.path] = r.headers.value('X-Book');
      sent[r.uri.path] = r.cookies
          .where((c) => c.name == 'stage')
          .firstOrNull
          ?.value;
      final response = r.response;
      if (r.uri.path == '/first') {
        response.cookies.add(
          Cookie('stage', 'second')
            ..path = '/'
            ..httpOnly = false,
        );
      }
      response.headers.contentType = ContentType.html;
      response.write('<body>书源会话</body>');
      await response.close();
    });
    final other = source.copyWith(bookSourceUrl: '$base/other/');
    addTearDown(() => store.clearSourceSession(other.sourceKey));
    await store.mergeCookiesFromHeader(source.sourceKey, 'stage=first');
    Future<String> read(LegadoBookSource s, String path) async {
      final result = await LegadoWebViewClient.fetch(
        source: s,
        url: '$base/$path',
        headers: {'X-Book': path},
        js: 'document.cookie',
        timeout: _timeout,
      );
      return result.jsResult;
    }

    expect(await read(source, 'first'), 'stage=second');
    expect(await read(other, 'other'), isEmpty);
    expect(headers['/first'], 'first');
    expect(headers['/other'], 'other');
    expect(sent['/first'], 'first');
    expect(sent.containsKey('/other'), isTrue);
    expect(sent['/other'], isNull);
    expect(
      await store.getCookieHeader(source.sourceKey, key: 'stage'),
      'second',
    );
    expect(await store.getCookieHeader(other.sourceKey), isEmpty);
  });

  testWidgets('网页跳转到不同端口后不回写目标站点的 Cookie', (tester) async {
    await tester.pumpWidget(const SizedBox());
    final other = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => other.close(force: true));
    final target = 'http://127.0.0.1:${other.port}/landing';
    server.listen((r) async {
      r.response.statusCode = HttpStatus.found;
      r.response.headers.set(HttpHeaders.locationHeader, target);
      await r.response.close();
    });
    other.listen((r) async {
      r.response.cookies.add(Cookie('foreign', 'other')..path = '/');
      r.response.headers.contentType = ContentType.html;
      r.response.write('<title>另一站</title>');
      await r.response.close();
    });
    final page = await LegadoWebViewClient.fetch(
      source: source,
      url: '$base/start',
      js: 'document.title',
      timeout: _timeout,
    );
    expect(page.url, target);
    expect(page.jsResult, '另一站');
    expect(page.cookieHeader, isEmpty);
    expect(await store.getCookieHeader(source.sourceKey), isEmpty);
  });

  for (final navigation in [false, true]) {
    testWidgets(navigation ? '延迟主导航命中前忽略同规则资源' : '延迟资源必须整段匹配', (tester) async {
      await tester.pumpWidget(const SizedBox());
      final paths = <String>[];
      server.listen((r) async {
        paths.add(r.uri.path);
        r.response.headers.contentType = ContentType.html;
        r.response.write('<body>页面</body>');
        await r.response.close();
      });
      final decoy = navigation ? '/decoy' : '/go-extra';
      final trigger = navigation ? 'location.href="/go"' : 'fetch("/go")';
      final result = await LegadoWebViewClient.fetch(
        source: source,
        url: '$base/page',
        js: 'fetch("$decoy").then(() => setTimeout(() => { $trigger; }, 450));',
        sourceRegex: navigation ? '.*/(go|decoy)' : '.*/go',
        matchNavigation: navigation,
        timeout: _timeout,
      );
      expect(result.overrideUrl, '$base/go');
      expect(paths, contains(decoy));
      expect(paths.contains('/go'), !navigation);
    });
  }

  testWidgets('脚本对空值和未定义值重试，数组和对象按 JSON 返回', (tester) async {
    await tester.pumpWidget(const SizedBox());
    final page = await LegadoWebViewClient.fetch(
      source: source,
      url: '$base/title',
      html: '<title>本地书目</title>',
      js: '''
        window.reads = (window.reads || 0) + 1;
        window.reads === 1 ? null : window.reads === 2 ? undefined :
          [{title:document.title, reads:window.reads}]
      ''',
      timeout: _timeout,
    );
    expect(jsonDecode(page.jsResult), [
      {'title': '本地书目', 'reads': 3},
    ]);
  });

  testWidgets('网页取消及超时释放通道，下一次抓取仍可读取文档', (tester) async {
    await tester.pumpWidget(const SizedBox());
    final started = {
      for (final path in ['/automatic', '/interactive'])
        path: Completer<void>(),
    };
    server.listen((r) async {
      r.response.headers.contentType = ContentType.html;
      r.response.cookies.add(Cookie('stale', 'ignored'));
      r.response.write('<body>等待</body>');
      await r.response.close();
      final loaded = started[r.uri.path];
      if (loaded != null && !loaded.isCompleted) loaded.complete();
    });
    for (final entry in started.entries) {
      final cancellation = LegadoHttpCancellation();
      final waiting = LegadoWebViewClient.fetch(
        source: source,
        request: cancellation,
        url: '$base${entry.key}',
        interactive: entry.key == '/interactive',
        js: 'null',
        timeout: _timeout,
      );
      final cancelled = expectLater(
        waiting,
        throwsA(isA<http.RequestAbortedException>()),
      );
      await entry.value.future.timeout(_timeout);
      cancellation.cancel();
      await cancelled;
      expect(await store.getCookieHeader(source.sourceKey), isEmpty);
    }
    await expectLater(
      LegadoWebViewClient.fetch(
        source: source,
        url: '$base/retry',
        html: '<body>等候</body>',
        js: 'null',
        timeout: const Duration(seconds: 2),
      ),
      throwsA(isA<TimeoutException>()),
    );
    final page = await LegadoWebViewClient.fetch(
      source: source,
      url: '$base/ready',
      html: '<title>完成</title>',
      js: 'document.title',
      timeout: _timeout,
    );
    expect(page.jsResult, '完成');
  });
}
