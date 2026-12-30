import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:js_interpreter/js_interpreter.dart' show JSInterpreter;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_login.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:fqapp/services/legado_webview_client.dart';

class _FailLoginHeader extends InMemorySharedPreferencesStore {
  _FailLoginHeader() : super.empty();

  @override
  Future<bool> setValue(String type, String key, Object value) {
    if (key.contains('fq_legado_login_header_')) return Future.value(false);
    return super.setValue(type, key, value);
  }
}

class _LocalHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)..findProxy = (_) => 'DIRECT';
}

Future<LegadoBookSource> _serve(
  FutureOr<void> Function(HttpRequest) handle,
) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  server.listen((request) async {
    await request.drain<void>();
    await handle(request);
    await request.response.close();
  });
  return LegadoBookSource(
    bookSourceUrl: 'http://127.0.0.1:${server.port}',
    bookSourceName: '本地示例',
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final store = LegadoSourceStore.instance;
  late LegadoHttpClient client;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    store.resetForTest();
    client = HttpOverrides.runWithHttpOverrides(
      () => LegadoHttpClient(),
      _LocalHttp(),
    );
  });

  tearDown(() {
    client.close();
    store.resetForTest();
    LegadoWebViewClient.debugHandler = null;
  });

  group('登录变更后重开目录', () {
    const base = 'https://catalogue.example.test';
    const source = LegadoBookSource(
      bookSourceUrl: base,
      bookSourceName: '目录权限',
      loginUrl: '''@js:function login() {
        if (result.mode === "switch") {
          source.putLoginHeader('{"X-Edition":"second"}');
          return true;
        }
        source.putLoginHeader('{"X-Edition":"member"}');
        return result.mode === "accept";
      }''',
      ruleToc: LegadoTocRule(
        chapterList: r'$.rows',
        chapterName: r'$.title',
        chapterUrl: r'$.url',
        isVip: r'$.vip',
        isPay: r'$.paid',
      ),
    );
    const book = LegadoBookItem(
      sourceName: '目录权限',
      sourceUrl: base,
      bookUrl: '$base/book',
      tocUrl: '$base/toc',
      name: '测试',
    );
    late Directory directory;
    late LegadoLogin login;
    final seen = <String>[];
    setUp(() async {
      seen.clear();
      directory = await Directory.systemTemp.createTemp('legado-session-toc-');
      addTearDown(() => directory.delete(recursive: true));
      login = LegadoLogin(source);
      addTearDown(login.close);
    });

    LegadoBookService open({Future<Directory?> Function()? provideDirectory}) {
      final service = LegadoBookService(
        tocCacheDirectoryProvider: provideDirectory ?? () async => directory,
        client: MockClient((request) async {
          expect(request.url.path, '/toc');
          final edition = request.headers['X-Edition'] ?? 'guest';
          seen.add(edition);
          return http.Response(
            jsonEncode({
              'rows': [
                {
                  'title': 'One',
                  'url': '/chapter/$edition',
                  'vip': true,
                  'paid': edition == 'member' || edition == 'second',
                },
              ],
            }),
            200,
          );
        }),
      );
      addTearDown(service.close);
      return service;
    }

    test('提交被拒保留访客目录，成功后普通打开即可更新已购标记和章节地址', () async {
      final service = open();
      final guest = (await service.toc(source, book)).single;
      expect(guest.requiresPurchase, isTrue);
      await expectLater(
        login.submit({'mode': 'decline'}, remember: false),
        throwsStateError,
      );
      expect((await service.cachedToc(source, book))!.single.url, guest.url);
      await login.submit({'mode': 'accept'}, remember: false);
      final member = (await service.toc(source, book)).single;
      expect(member.isPay, isTrue);
      expect(member.requiresPurchase, isFalse);
      expect(member.url, '$base/chapter/member');
      expect(seen, ['guest', 'member']);
    });

    test('同一登录页再次切换账号后，冷启动离线读取新账号的已购目录', () async {
      final service = open();
      await login.submit({'mode': 'accept'}, remember: false);
      final first = (await service.toc(source, book)).single;
      expect(first.url, '$base/chapter/member');
      await login.submit({'mode': 'switch'}, remember: false);
      final second = (await service.toc(source, book)).single;
      expect(second.url, '$base/chapter/second');
      expect(second.isPay, isTrue);
      store.resetForTest();
      final restored = (await open().toc(source, book)).single;
      expect(restored.url, second.url);
      expect(restored.isPay, isTrue);
      expect(seen, ['member', 'second']);
    });

    test('目录写盘期间完成登录，丢弃尚未交付的访客刷新结果', () async {
      final writing = Completer<void>();
      final resume = Completer<Directory?>();
      final service = open(
        provideDirectory: () {
          writing.complete();
          return resume.future;
        },
      );
      final pending = service.refreshToc(source, book);
      await writing.future;
      expect(seen, ['guest']);
      try {
        await login.submit({'mode': 'accept'}, remember: false);
      } finally {
        resume.complete(directory);
      }
      await expectLater(pending, throwsStateError);
      expect(await service.cachedToc(source, book), isNull);
      final current = (await service.toc(source, book)).single;
      expect(current.url, '$base/chapter/member');
      expect(seen, ['guest', 'member']);
    });

    test('目录登录检查脚本主动清除 Cookie 后仍可解析本次响应', () async {
      final rules = source.copyWith(
        loginCheckJs: 'cookie.removeCookie(baseUrl); result',
      );
      await store.mergeCookiesFromHeader(rules.sourceKey, 'mode=old');
      final chapter = (await open().toc(rules, book)).single;
      expect(chapter.url, '$base/chapter/guest');
      expect(await store.getCookieHeader(rules.sourceKey), isEmpty);
      expect(seen, ['guest']);
    });

    test('清除登录已发起但偏好尚未就绪时，不能打开上一身份的已购目录', () async {
      final service = open();
      await login.submit({'mode': 'accept'}, remember: false);
      expect((await service.toc(source, book)).single.isPay, isTrue);
      final prefs = await SharedPreferences.getInstance();
      final waiting = Completer<void>();
      final delayed = Completer<SharedPreferences>();
      store.preferencesProviderForTest = () {
        store.preferencesProviderForTest = null;
        waiting.complete();
        return delayed.future;
      };
      final clearing = store.clearSourceSession(source.sourceKey);
      await waiting.future;
      final reopening = service.cachedToc(source, book);
      // Let an immediate memory hit finish before releasing the pending clear.
      await Future<void>.delayed(Duration.zero);
      delayed.complete(prefs);
      await clearing;
      expect(await reopening, isNull);
      expect(seen, ['member']);
    });

    test('目录标识不可用时跳过缓存，仍可在线读目录', () async {
      final service = open();
      await store.hydrateSourceSession(source.sourceKey);
      store.preferencesProviderForTest = () async => throw StateError('prefs');
      final current = (await service.toc(source, book)).single;
      expect(current.url, '$base/chapter/guest');
      expect(await service.cachedToc(source, book), isNull);
      expect(seen, ['guest']);
    });

    test('发布登录前偏好存储失败，不混用新登录头和旧目录', () async {
      final service = open();
      final guest = (await service.toc(source, book)).single;
      await store.hydrateSourceSession(source.sourceKey);
      store.preferencesProviderForTest = () async => throw StateError('prefs');
      await expectLater(
        login.submit({'mode': 'accept'}, remember: false),
        throwsStateError,
      );
      store.preferencesProviderForTest = null;
      expect(store.getLoginHeaderSync(source.sourceKey), isEmpty);
      expect((await service.cachedToc(source, book))!.single.url, guest.url);
      expect(seen, ['guest']);
    });

    test('发布登录头和失效目录共用一次偏好读取，重启身份匹配', () async {
      final service = open();
      await store.hydrateSourceSession(source.sourceKey);
      final prefs = await SharedPreferences.getInstance();
      var calls = 0;
      store.preferencesProviderForTest = () async {
        if (++calls == 2) throw StateError('write');
        return prefs;
      };
      await login.submit({'mode': 'accept'}, remember: false);
      expect(calls, 1);
      store.preferencesProviderForTest = null;
      final chapter = (await service.toc(source, book)).single;
      expect(chapter.isPay, isTrue);
      store.resetForTest();
      await prefs.reload();
      expect(await store.getLoginHeader(source.sourceKey), contains('member'));
      final restored = await open().cachedToc(source, book);
      expect(restored!.single.url, chapter.url);
    });

    test('偏好写入返回失败时不发布新身份，重启后访客不能读到会员目录', () async {
      SharedPreferencesStorePlatform.instance = _FailLoginHeader();
      final prefs = await SharedPreferences.getInstance();
      final service = open();
      await expectLater(
        login.submit({'mode': 'accept'}, remember: false),
        throwsStateError,
      );
      expect(store.getLoginHeaderSync(source.sourceKey), isEmpty);
      expect((await service.toc(source, book)).single.requiresPurchase, isTrue);
      store.resetForTest();
      await prefs.reload();
      expect(await store.getLoginHeader(source.sourceKey), isEmpty);
      expect(await open().cachedToc(source, book), isNull);
    });

    test('清除后冷启动不复用已购目录，普通书源仍可离线打开', () async {
      const plainBase = 'https://plain.example.test';
      const plainBook = LegadoBookItem(
        sourceName: '普通目录',
        sourceUrl: plainBase,
        bookUrl: '$plainBase/book',
        tocUrl: '$plainBase/toc',
        name: '测试',
      );
      final plain = source.copyWith(
        bookSourceUrl: plainBase,
        bookSourceName: '普通目录',
        loginUrl: '',
        ruleToc: const LegadoTocRule(
          chapterList: r'$.rows',
          chapterName: r'$.title',
          chapterUrl: r'$.url',
        ),
      );
      final service = open();
      await service.toc(plain, plainBook);
      await login.submit({'mode': 'accept'}, remember: false);
      expect((await service.toc(source, book)).single.isPay, isTrue);
      await store.clearSourceSession(source.sourceKey);
      store.resetForTest();
      final fresh = open();
      expect(await fresh.cachedToc(source, book), isNull);
      final guest = (await fresh.toc(source, book)).single;
      expect(guest.requiresPurchase, isTrue);
      expect(guest.url, '$base/chapter/guest');
      expect((await fresh.cachedToc(plain, plainBook))!.single.title, 'One');
      expect(seen, ['guest', 'member', 'guest']);
    });
  });

  test('同源跳转逐项应用过期、续期和删除，重读时保留等号及旧格式记录', () async {
    final received = <String?>[];
    final source = await _serve((request) {
      received.add(request.headers.value('Cookie'));
      if (request.uri.path == '/first') {
        request.response.statusCode = 302;
        request.response.headers
          ..set('Location', './second')
          ..add('Set-Cookie', 'old=gone; Expires=Thu, 01 Jan 1970 00:00:00 GMT')
          ..add(
            'Set-Cookie',
            'mode=long; Max-Age=300; Expires=Thu, 01 Jan 1970 00:00:00 GMT',
          )
          ..add('Set-Cookie', 'small=gone; max-age=0; Path=/')
          ..add('Set-Cookie', 'badDate=ok; Expires=wrong')
          ..add('Set-Cookie', 'page=a=b; Path=/');
      }
    });
    final key = source.sourceKey;
    SharedPreferences.setMockInitialValues({
      'fq_legado_cookies_v1_$key': '{"old":"a","small":"b","lang":"zh"}',
    });
    await client.send(
      LegadoRequestSpec(url: '${source.bookSourceUrl}/first'),
      source: source,
      bookStage: '目录',
    );
    expect(received.first, 'old=a; small=b; lang=zh');
    const kept = 'lang=zh; mode=long; badDate=ok; page=a=b';
    expect(received.last, kept);
    store.resetForTest();
    await store.hydrateSourceSession(key);
    expect(store.getCookieHeaderSync(key), kept);
    await store.applySetCookies(key, ['mode=last; Max-Age=-1']);
    expect(store.getCookieHeaderSync(key, key: 'mode'), isEmpty);
  });

  test('WebView 回传相同值不能延长有效期，重新加载与脚本同步读取均剔除过期项', () async {
    const key = 'demo';
    await store.applySetCookies(key, ['view=wide; Max-Age=1', 'lang=zh']);
    await store.mergeCookiesFromHeader(key, 'view=wide; lang=zh');
    expect(store.getCookieHeaderSync(key, key: 'view'), 'wide');
    await Future<void>.delayed(const Duration(milliseconds: 1050));
    expect(store.getCookieHeaderSync(key), 'lang=zh');
    store.resetForTest();
    expect(await store.getCookieHeader(key), 'lang=zh');
  });

  test('java.connect 跳转沿用同源偏好，跨端口不携带状态并保留最终错误响应', () async {
    final seen = <String?>[];
    final target = await _serve((req) {
      seen.add(req.headers.value('Cookie'));
      req.response.statusCode = 404;
      req.response.headers.add('Set-Cookie', 'lang=en');
      req.response.write('missing');
    });
    final source = await _serve((req) {
      seen.add(req.headers.value('Cookie'));
      final first = req.uri.path == '/one';
      req.response.statusCode = first ? 302 : 307;
      if (first) req.response.headers.add('Set-Cookie', 'lang=zh');
      req.response.headers.set(
        'Location',
        first ? 'two' : '${target.bookSourceUrl}/end',
      );
    });
    final api = HttpOverrides.runWithHttpOverrides(
      () => LegadoBookService(),
      _LocalHttp(),
    );
    addTearDown(api.close);
    final base = source.bookSourceUrl;
    final result = await api.jsEngine.eval(
      'const r = java.connect("$base/one"); return r.code()+"|"+r.body();',
      LegadoJsContext(source: source, baseUrl: base),
    );
    expect(result, '404|missing');
    expect(seen, [null, 'lang=zh', null]);
    expect(await store.getCookieHeader(source.sourceKey), 'lang=zh');
  });

  test('脚本仍可读取无跳转地址的 302、304 和原始 POST 302', () async {
    final source = await _serve((req) {
      req.response.statusCode = int.parse(req.uri.path.substring(1));
      if (req.method == 'POST') req.response.headers.set('Location', '/200');
    });
    for (final (method, code) in [('GET', 302), ('GET', 304), ('POST', 302)]) {
      final response = await client.send(
        LegadoRequestSpec(url: '${source.bookSourceUrl}/$code', method: method),
        source: source,
      );
      expect(response.statusCode, code);
    }
  });

  test('清空后，延迟的 HTTP 和 WebView 响应不再覆盖该源新状态', () async {
    final started = Completer<void>();
    final release = Completer<void>();
    final source = await _serve((req) async {
      started.complete();
      await release.future;
      req.response.headers.add('Set-Cookie', 'mode=old');
    });
    final key = source.sourceKey;
    await store.putLoginHeader(key, '{"X-Mode":"wide"}');
    await store.setSourceVariable(key, 'wide');
    final pending = client.send(
      LegadoRequestSpec(url: source.bookSourceUrl),
      source: source,
    );
    await started.future;
    final webPage = Completer<LegadoWebViewResult>();
    final webStarted = Completer<void>();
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
        }) {
          webStarted.complete();
          return webPage.future;
        };
    final web = LegadoWebViewClient.fetch(
      source: source,
      url: source.bookSourceUrl,
    );
    await webStarted.future;
    await store.clearSourceSession(key);
    await store.mergeCookiesFromHeader(key, 'mode=new');
    release.complete();
    webPage.complete(
      LegadoWebViewResult(
        url: source.bookSourceUrl,
        html: 'ok',
        cookieHeader: 'mode=late',
      ),
    );
    expect((await web).cookieHeader, isEmpty);
    await pending;
    store.resetForTest();
    expect(await store.getCookieHeader(key), 'mode=new');
    expect(await store.getLoginHeader(key), isEmpty);
    expect(await store.getSourceVariable(key), isEmpty);
  });

  test('清空后才返回的搜索结果不会再启动登录检查脚本', () async {
    final received = Completer<void>();
    final release = Completer<void>();
    final local = await _serve((req) async {
      received.complete();
      await release.future;
      req.response.write('{"rows":[]}');
    });
    final source = local.copyWith(
      searchUrl: '/search',
      ruleSearch: const LegadoSearchRule(
        bookList: r'$.rows',
        name: r'$.name',
        bookUrl: r'$.url',
      ),
      loginCheckJs: 'source.setVariable("stale"); result',
    );
    final api = HttpOverrides.runWithHttpOverrides(
      () => LegadoBookService(),
      _LocalHttp(),
    );
    addTearDown(api.close);
    final searching = api.search(source, 'book');
    await received.future;
    await store.clearSourceSession(source.sourceKey);
    release.complete();
    await expectLater(
      searching,
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('登录状态已清除'),
        ),
      ),
    );
    expect(await store.getSourceVariable(source.sourceKey), isEmpty);
  });

  test('偏好初始化延迟时，先发起的登录状态写入不能覆盖清空结果', () async {
    final prefs = await SharedPreferences.getInstance();
    final delayed = Completer<SharedPreferences>();
    store.preferencesProviderForTest = () => delayed.future;
    final writing = Future.wait([
      store.putLoginHeader('demo', '{"X-Mode":"old"}'),
      store.setSourceVariable('demo', 'old'),
    ]);
    store.preferencesProviderForTest = null;
    await store.clearSourceSession('demo');
    await store.setSourceVariable('demo', 'new');
    delayed.complete(prefs);
    await writing;
    store.resetForTest();
    expect(await store.getLoginHeader('demo'), isEmpty);
    expect(await store.getSourceVariable('demo'), 'new');
  });

  test('动态页面的回调、注释及字符串中的 return 保留脚本最终表达式', () {
    for (final (script, value) in [
      ('var a = [1,2]; a.map(function(x){return x+1;}).join(",");', '2,3'),
      ('// return\n"章节"', '章节'),
      ('"return"', 'return'),
      ('var x = 1; return x + 1;', '2'),
    ]) {
      expect(
        JSInterpreter()
            .eval(LegadoWebViewClient.scriptForEvaluation(script))
            .toString(),
        value,
      );
    }
  });
}
