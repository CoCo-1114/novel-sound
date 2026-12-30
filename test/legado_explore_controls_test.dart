import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/pages/legado_book_pages.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_source_store.dart';

class _LoopbackHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)..findProxy = (_) => 'DIRECT';
}

final _source = LegadoBookSource(
  bookSourceUrl: 'https://books.example.test',
  bookSourceName: '发现',
  exploreUrl: jsonEncode([
    {'type': 'text', 'title': '词', 'viewName': "'关键词'"},
    {
      'type': 'select',
      'title': '分类',
      'chars': ['新书', '热读'],
      'default': '热读',
    },
    {
      'type': 'toggle',
      'title': '完结',
      'chars': ['0', '1'],
    },
    {'type': 'button', 'title': '查找', 'action': 'infoMap.put("动作", "ok")'},
    {
      'title': '首页',
      'url':
          '/books?q={{java.encodeURI(infoMap.get("词"))}}&cat={{infoMap["分类"]}}'
          '&done={{infoMap.get("完结")}}&action={{infoMap.get("动作") || ""}}&p={{page}}',
    },
    {'title': '精选', 'url': '/choice'},
  ]),
  ruleSearch: const LegadoSearchRule(
    bookList: r'$.rows',
    name: r'$.title',
    bookUrl: r'$.url',
  ),
);

String _books(List<int> ids) => jsonEncode({
  'rows': [
    for (final id in ids) {'title': '作品$id', 'url': '/book/$id'},
  ],
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
  });

  test('本地频道按选择和页码请求，按钮可改写 infoMap，动态频道共享当前输入', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final source = _source.copyWith(
      bookSourceUrl: 'http://127.0.0.1:${server.port}',
    );
    final seen = <Map<String, String>>[];
    server.listen((request) async {
      await request.drain<void>();
      final args = request.uri.queryParameters;
      seen.add(args);
      request.response.headers.contentType = ContentType.json;
      request.response.write(_books([int.parse(args['p']!)]));
      await request.response.close();
    });
    final service = HttpOverrides.runWithHttpOverrides(
      LegadoBookService.new,
      _LoopbackHttp(),
    );
    addTearDown(service.close);
    final values = <String, String>{};
    final channels = await service.parseExploreChannels(
      source,
      infoMap: values,
    );
    expect(channels.map((e) => e.title), ['首页', '精选']);
    expect(channels.first.controls.first.label, '关键词');
    expect(channels.first.canPage, isTrue);
    expect(channels.last.canPage, isFalse);
    expect(values, {'词': '', '分类': '热读', '完结': '0'});
    values.addAll({'词': '海&"浪', '分类': '新书', '完结': '1'});
    await service.parseExploreChannels(
      source,
      infoMap: values,
      actions: [channels.first.controls.last.action],
    );
    expect(values['动作'], 'ok');
    for (final page in [1, 2]) {
      final rows = await service.explore(
        source,
        channels.first.url,
        page: page,
        infoMap: values,
      );
      expect(rows.single.name, '作品$page');
      expect(seen.last, {
        'q': '海&"浪',
        'cat': '新书',
        'done': '1',
        'action': 'ok',
        'p': '$page',
      });
    }
    final dynamicSource = source.copyWith(
      exploreUrl: '''@js:(infoMap.get("分类") || "默认") + "::/dynamic"''',
    );
    expect(
      (await service.parseExploreChannels(
        dynamicSource,
        infoMap: values,
      )).single.title,
      '新书',
    );
    expect(
      (await service.parseExploreChannels(dynamicSource)).single.title,
      '默认',
    );
    expect(seen, hasLength(2));
  });

  testWidgets('筛选失败保留旧值，切换频道后迟到的第二页不覆盖新频道', (tester) async {
    final second = Completer<http.Response>();
    final seen = <Uri>[];
    final service = LegadoBookService(
      client: MockClient((request) async {
        seen.add(request.url);
        final params = request.url.queryParameters;
        if (params['q'] == '失败') return http.Response('offline', 503);
        if (params['p'] == '2') return second.future;
        return http.Response.bytes(
          utf8.encode(_books([request.url.path == '/choice' ? 99 : 1])),
          200,
        );
      }),
    );
    addTearDown(service.close);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LegadoSourceHomeBody(source: _source, exploreService: service),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('筛选发现频道'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), '失败');
    await tester.tap(find.text('应用筛选'));
    await tester.pumpAndSettle();
    expect(find.text('筛选失败，保留原频道和列表'), findsOneWidget);
    expect(find.text('作品1'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await tester.tap(find.text('加载下一页'));
    await tester.pump();
    expect(seen.last.queryParameters['p'], '2');
    expect(seen.last.queryParameters['q'], '');
    await tester.tap(find.text('精选'));
    await tester.pumpAndSettle();
    expect(find.text('作品99'), findsOneWidget);
    second.complete(http.Response.bytes(utf8.encode(_books([2])), 200));
    await tester.pumpAndSettle();
    expect(find.text('作品99'), findsOneWidget);
    expect(find.text('作品2'), findsNothing);
  });

  for (final dark in [false, true]) {
    testWidgets('筛选与续页失败保留原列表，重试去重，重复页停止，切换频道重置 dark=$dark', (tester) async {
      tester.view
        ..physicalSize = const Size(350, 760)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      tester.platformDispatcher.textScaleFactorTestValue = 1.25;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final seen = <Uri>[];
      var fail = true;
      final service = LegadoBookService(
        client: MockClient((request) async {
          seen.add(request.url);
          final params = request.url.queryParameters;
          if (params['p'] == '2' && fail) {
            fail = false;
            return http.Response('temporary', 503);
          }
          final ids = request.url.path == '/choice'
              ? [99]
              : params['p'] == '1'
              ? [params['done'] == '1' ? 3 : 1]
              : [3, 4];
          return http.Response.bytes(utf8.encode(_books(ids)), 200);
        }),
      );
      addTearDown(service.close);
      await tester.pumpWidget(
        MaterialApp(
          theme: dark ? ThemeData.dark() : ThemeData.light(),
          home: Scaffold(
            body: LegadoSourceHomeBody(
              source: _source,
              exploreService: service,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('作品1'), findsOneWidget);
      Future<void> tap(Finder finder) async {
        await tester.ensureVisible(finder);
        await tester.pumpAndSettle();
        await tester.tap(finder);
        await tester.pumpAndSettle();
      }

      await tap(find.byTooltip('筛选发现频道'));
      await tester.enterText(find.byType(TextFormField), '月光');
      await tap(find.byKey(const ValueKey('legado-filter-完结')));
      await tap(find.text('查找'));
      expect(seen.last.queryParameters['action'], 'ok');
      expect(seen.last.queryParameters['q'], '月光');
      expect(find.text('作品3'), findsOneWidget);
      await tap(find.text('加载下一页'));
      expect(find.text('作品3'), findsOneWidget);
      await tap(find.text('加载失败，重试下一页'));
      expect(find.text('作品3'), findsOneWidget);
      expect(find.text('作品4'), findsOneWidget);
      await tap(find.text('加载下一页'));
      expect(find.text('已到最后一页'), findsOneWidget);
      expect(seen.map((uri) => uri.queryParameters['p']), [
        '1',
        '1',
        '2',
        '2',
        '3',
      ]);
      await tap(find.text('精选'));
      expect(find.text('作品99'), findsOneWidget);
      expect(find.text('加载下一页'), findsNothing);
      await tap(find.text('首页'));
      expect(seen.last.queryParameters['p'], '1');
      expect(seen.last.queryParameters['q'], '月光');
      expect(tester.takeException(), isNull);
    });
  }
}
