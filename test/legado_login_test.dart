import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:js_interpreter/js_interpreter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/pages/legado_login_page.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_login.dart';
import 'package:fqapp/services/legado_login_store.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:fqapp/services/legado_webview_client.dart';
import 'package:fqapp/services/secure_key_storage.dart';

class _Loopback extends HttpOverrides {}

const _site = 'https://login.example.test';
const _source = LegadoBookSource(
  bookSourceName: '测试表单',
  bookSourceUrl: _site,
  loginUrl: r'''@js:
function login() {
  cookie.setCookie(baseUrl,'draft=1');
  if (source.getLoginInfoMap().name !== result.name) throw "mismatch";
  source.putLoginHeader('{"X-Test":"ok"}');
  return result.name !== "decline";
}''',
  loginUi:
      '''[{"name":"name","default":"reader"},{"name":"pass","type":"password"},
{"name":"mode","type":"select","chars":["a","b"],"default":"a"},
{"name":"keep","type":"toggle","chars":["no","yes"],"default":"no"},
{"name":"check","type":"button","action":"source.setVariable('checked')"}]''',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final store = LegadoSourceStore.instance;
  late LegadoLogin login;
  late LegadoBookService service;
  late InMemorySecureKeyStorage secure;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    store.resetForTest();
    secure = InMemorySecureKeyStorage();
    store.testLoginForms = LegadoLoginStore(storage: secure);
    login = LegadoLogin(_source);
    service = LegadoBookService();
  });

  tearDown(() {
    login.close();
    service.close();
    LegadoWebViewClient.debugHandler = null;
    store.resetForTest();
  });

  Future<dynamic> read(LegadoBookSource source, [String? base]) =>
      service.jsEngine.eval(
        'source.getLoginInfoMap().pass',
        LegadoJsContext(source: source, baseUrl: base ?? source.bookSourceUrl),
      );

  test('提交传入 result、登录信息和登录头，记住后重开可恢复，改规则或跨站不复用', () async {
    final form = await login.load();
    expect(form.values, {
      'name': 'reader',
      'pass': '',
      'mode': 'a',
      'keep': 'no',
    });
    expect(form.fields.last.button, isTrue);
    form.values['pass'] = 'only-in-secure-store';
    await login.submit(form.values, remember: true);
    expect(await store.getLoginHeader(_source.sourceKey), '{"X-Test":"ok"}');
    expect(await read(_source), 'only-in-secure-store');
    expect(await read(_source, 'https://other.example.test'), isEmpty);
    expect(await read(_source.copyWith(loginCheckJs: 'result')), isEmpty);
    expect(
      await read(_source.copyWith(bookSourceUrl: 'https://site2.example.test')),
      isEmpty,
    );
    final prefs = await SharedPreferences.getInstance();
    for (final key in prefs.getKeys()) {
      expect(
        prefs.get(key).toString(),
        isNot(contains('only-in-secure-store')),
      );
    }
    expect(
      jsonEncode(_source.toJson()),
      isNot(contains('only-in-secure-store')),
    );
    store.testLoginForms = LegadoLoginStore(storage: secure);
    expect((await login.load()).values, form.values);
    expect(login.remembered, isTrue);
    await store.clearSourceSession(_source.sourceKey);
    expect(await read(_source), isEmpty);
    expect(await store.getLoginHeader(_source.sourceKey), isEmpty);
    expect(await secure.read('fq_login_v1_${_source.sourceKey}'), isNull);
    await expectLater(
      login.submit(form.values, remember: true),
      throwsStateError,
    );
  });

  test('拒绝登录不写入草稿或登录头，取消记住后冷启动不恢复', () async {
    final callbacks = JSInterpreter.channelFunctionsRegistered.length;
    await store.mergeCookiesFromHeader(_source.sourceKey, 'old=active');
    final form = await login.load();
    form.values['name'] = 'decline';
    await expectLater(
      login.submit(form.values, remember: true),
      throwsStateError,
    );
    expect(await store.getLoginHeader(_source.sourceKey), isEmpty);
    expect(await store.getCookieHeader(_source.sourceKey), 'old=active');
    expect(JSInterpreter.channelFunctionsRegistered.length, callbacks);
    expect(await store.loginForms.read(_source), isNull);
    form.values['name'] = 'other';
    form.values['pass'] = 'memory-only';
    await login.submit(form.values, remember: true);
    await login.submit(form.values, remember: false);
    expect(await read(_source), 'memory-only');
    expect(await store.getCookieHeader(_source.sourceKey), contains('draft=1'));
    store.loginForms.forgetMemory();
    expect(await read(_source), isEmpty);
  });

  test('无法收取登录状态时在打开网页前提示，脚本抛错不会保留宿主回调', () async {
    for (final site in [
      _source.copyWith(
        loginUrl: 'https://other.example.test/sign-in',
        loginUi: '',
      ),
      _source.copyWith(
        loginUrl: '/sign-in',
        loginUi: '',
        enabledCookieJar: false,
      ),
    ]) {
      final web = LegadoLogin(site);
      addTearDown(web.close);
      await expectLater(web.load(), throwsFormatException);
    }
    final length = JSInterpreter.channelFunctionsRegistered.length;
    final broken = LegadoLogin(
      _source.copyWith(loginUrl: '@js:function login(){ throw "fail"; }'),
    );
    addTearDown(broken.close);
    await expectLater(
      broken.submit({'pass': 'tmp'}, remember: false),
      throwsA(anything),
    );
    expect(JSInterpreter.channelFunctionsRegistered.length, length);
  });

  test('动态表单可使用 loginUrl 函数，按钮不被当成保存字段', () async {
    final source = _source.copyWith(
      loginUrl:
          '<js>function fields(){return [{name:"code",default:"start"},{name:"otp",type:"button",action:"source.setVariable(result.code)"}]}</js>',
      loginUi: '@js: JSON.stringify(fields())',
    );
    final action = LegadoLogin(source);
    addTearDown(action.close);
    final form = await action.load();
    expect(form.values, {'code': 'start'});
    await action.submit(
      form.values,
      remember: true,
      action: form.fields.last.action,
    );
    expect(await store.getSourceVariable(source.sourceKey), 'start');
    expect(await store.loginForms.read(source), isNull);
  });

  test('网页模式解决相对和 JSON URL，用户取消、清除后的迟到 Cookie 均不写入', () async {
    final site = _source.copyWith(loginUrl: '{"url":"/signin"}', loginUi: '');
    final web = LegadoLogin(site);
    addTearDown(web.close);
    final pending = Completer<LegadoWebViewResult>();
    final opened = Completer<void>();
    var cancel = true;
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
          expect(url, '$_site/signin');
          expect(interactive, isTrue);
          if (cancel) {
            throw const LegadoWebViewUnavailableException(
              '取消',
              cancelled: true,
            );
          }
          opened.complete();
          return pending.future;
        };
    await expectLater(
      web.submit({}, remember: false),
      throwsA(isA<LegadoWebViewUnavailableException>()),
    );
    cancel = false;
    final future = web.submit({}, remember: false);
    await opened.future;
    await store.clearSourceSession(site.sourceKey);
    pending.complete(
      const LegadoWebViewResult(url: _site, html: '', cookieHeader: 'a=b'),
    );
    await expectLater(future, throwsStateError);
    expect(await store.getCookieHeader(site.sourceKey), isEmpty);
  });

  test('登录脚本通过本机 HTTP 服务提交，拒绝响应不覆盖已有会话', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final seen = <String>[];
    server.listen((request) async {
      final name = request.uri.queryParameters['name'] ?? '';
      seen.add(name);
      request.response.headers.set('set-cookie', 'account=$name; Path=/');
      request.response.write(name == 'alpha' ? 'ok' : 'denied');
      await request.response.close();
    });
    final local = _source.copyWith(
      bookSourceUrl: 'http://127.0.0.1:${server.port}',
      loginUrl: r'''@js:
function login(){
  var answer = java.ajax(baseUrl + '/login?name=' + source.getLoginInfoMap().name);
  return answer === 'ok';
}''',
    );
    final attempt = LegadoLogin(local);
    addTearDown(attempt.close);
    await HttpOverrides.runWithHttpOverrides(() async {
      await attempt.submit({'name': 'alpha'}, remember: false);
      await expectLater(
        attempt.submit({'name': 'beta'}, remember: false),
        throwsStateError,
      );
    }, _Loopback());
    expect(seen, ['alpha', 'beta']);
    expect(await store.getCookieHeader(local.sourceKey), 'account=alpha');
    expect((await store.loginForms.read(local))?['name'], 'alpha');
  });

  testWidgets('书源登录可取消和重开，密码遮挡，开关值与表单一起提交', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.push<bool>(
                context,
                MaterialPageRoute(
                  builder: (_) => const LegadoLoginPage(source: _source),
                ),
              ),
              child: const Text('进入'),
            ),
          ),
        ),
      ),
    );
    Future<void> open() async {
      await tester.tap(find.text('进入'));
      await tester.pumpAndSettle();
    }

    await open();
    expect(
      tester.widget<TextField>(find.byType(TextField).at(1)).obscureText,
      isTrue,
    );
    await tester.enterText(find.byType(TextFormField).first, 'discard');
    Future<void> scrollTo(Finder target) async {
      await tester.scrollUntilVisible(
        target,
        160,
        scrollable: find
            .descendant(
              of: find.byType(ListView),
              matching: find.byType(Scrollable),
            )
            .first,
      );
    }

    await scrollTo(find.text('取消'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(await store.loginForms.read(_source), isNull);
    await open();
    expect(find.text('reader'), findsOneWidget);
    await scrollTo(find.byType(SwitchListTile));
    await tester.tap(find.byType(SwitchListTile));
    await scrollTo(find.text('提交登录'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('提交登录'));
    await tester.pumpAndSettle();
    expect(find.text('进入'), findsOneWidget);
    expect((await store.loginForms.read(_source))?['keep'], 'yes');
  });
}
