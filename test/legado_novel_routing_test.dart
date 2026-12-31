import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/pages/legado_book_pages.dart';
import 'package:fqapp/pages/legado_source_manager_page.dart';
import 'package:fqapp/services/aggregated_novel_search.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_candidates.dart';
import 'package:fqapp/services/legado_reader_catalogue.dart';
import 'package:fqapp/services/legado_source_io.dart';
import 'package:fqapp/services/legado_source_probe.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:fqapp/services/plugin_manager.dart';
import 'package:fqapp/widgets/book_source_switcher.dart';
import 'package:fqapp/widgets/legado_import_preview.dart';

const _text = LegadoBookSource(
  bookSourceName: '小说书库',
  bookSourceUrl: 'https://text.test',
  bookSourceGroup: '常用',
  searchUrl: '/search?q={{key}}',
  exploreUrl: '排行::/top',
  ruleSearch: LegadoSearchRule(bookList: 'a', name: 'text', bookUrl: 'href'),
  ruleToc: LegadoTocRule(chapterList: 'a'),
  ruleContent: LegadoContentRule(content: 'p'),
);

final _audio = _text.copyWith(
  bookSourceName: '听书站',
  bookSourceUrl: 'https://audio.test',
  bookSourceGroup: '听书',
  bookSourceType: 1,
);

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final store = LegadoSourceStore.instance;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    store.resetForTest();
  });
  tearDown(store.resetForTest);

  test('同一套完整规则仅文本能搜索、发现、换源，未识别类型也不能冒充文本', () async {
    for (final type in [0, 1, 2, 3, 4, 99]) {
      final source = _text.copyWith(bookSourceType: type);
      expect(source.typeLabel == '文本', type == 0);
      expect(source.supportsSearch, type == 0);
      expect(source.supportsExplore, type == 0);
      expect(LegadoCandidates.readable(source), type == 0);
      var calls = 0;
      final result = await AggregatedNovelSearchService(
        legadoCatalogLoader: () async => [source],
        legadoSearchLoader: (src, query) async {
          calls++;
          return [
            LegadoBookItem(
              sourceUrl: src.sourceId,
              sourceName: src.bookSourceName,
              bookUrl: '${src.sourceId}/book',
              name: query,
            ),
          ];
        },
      ).search('山河', legadoOnly: true);
      expect(calls, type == 0 ? 1 : 0);
      expect(result.entries, hasLength(calls));
    }
  });

  test('重启清除旧版选中的非文本源，保留规则，当前源被修改为非文本也立即回退', () async {
    await store.upsertAll([_audio, _text]);
    await store.setActiveSource(_text.sourceId);
    final prefs = await SharedPreferences.getInstance();
    final key = prefs.getKeys().singleWhere(
      (k) => prefs.get(k) == _text.sourceId,
    );
    await prefs.setString(key, _audio.sourceId);
    store.resetForTest();
    await store.init();
    expect(store.activeSource, isNull);
    expect(store.activeSourceUrl, isNull);
    expect(prefs.containsKey(key), isFalse);
    expect(store.findByUrl(_audio.sourceId)!.enabled, isTrue);
    await store.setActiveSource(_text.sourceId);
    await expectLater(store.setActiveSource(_audio.sourceId), throwsStateError);
    expect(store.activeSourceUrl, _text.sourceId);
    await store.upsertAll([_text.copyWith(bookSourceType: 2)]);
    expect(store.activeSource, isNull);
    expect(prefs.containsKey(key), isFalse);
    expect(store.sources, hasLength(2));
  });

  testWidgets('同址书源替换为非文本后，旧搜索结果和已打开的阅读器不能再联网', (tester) async {
    final comic = _text.copyWith(bookSourceType: 2);
    await store.upsertAll([_text]);
    expect(LegadoReaderCatalogue.isEnabled(_text), isTrue);
    expect(LegadoReaderCatalogue.isEnabled(comic), isFalse);
    await store.upsertAll([comic]);
    expect(LegadoReaderCatalogue.isEnabled(_text), isFalse);
    final requests = <Uri>[];
    final service = LegadoBookService(
      client: MockClient((request) async {
        requests.add(request.url);
        return http.Response('unexpected', 500);
      }),
      tocCacheDirectoryProvider: () async => null,
    );
    addTearDown(service.close);
    final book = LegadoBookItem(
      sourceUrl: _text.sourceId,
      sourceName: _text.bookSourceName,
      bookUrl: '${_text.sourceId}/book',
      name: '山河录',
    );
    await tester.pumpWidget(
      MaterialApp(
        home: LegadoBookDetailPage(source: _text, book: book, service: service),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('漫画书源暂不支持小说阅读'), findsOneWidget);
    final catalogue = LegadoReaderCatalogue([
      const LegadoChapterItem(index: 0, title: '一', url: 'https://text.test/1'),
    ]);
    await expectLater(
      catalogue.load(_text, book, catalogue.chapters.single, service),
      throwsA(
        isA<StateError>().having((e) => e.message, 'message', contains('漫画书源')),
      ),
    );
    await store.remove(_text.sourceId);
    await _tap(tester, find.byTooltip('刷新目录'));
    expect(find.textContaining('原书源已禁用或删除'), findsOneWidget);
    expect(requests, isEmpty);
  });

  for (final entry in ['聚合搜索', '发现', '详情切页中']) {
    testWidgets('$entry删除书源后旧结果不能再发起详情或目录请求', (tester) async {
      await store.upsertAll([_text]);
      final book = LegadoBookItem(
        sourceUrl: _text.sourceId,
        sourceName: _text.bookSourceName,
        bookUrl: '${_text.sourceId}/book',
        name: '山河录',
      );
      final requests = <Uri>[];
      final service = LegadoBookService(
        client: MockClient((request) async {
          requests.add(request.url);
          return http.Response('unexpected', 500);
        }),
        tocCacheDirectoryProvider: () async => null,
      );
      addTearDown(service.close);
      await tester.pumpWidget(
        MaterialApp(
          home: entry == '发现'
              ? Scaffold(
                  body: LegadoSourceHomeBody(
                    source: _text,
                    exploreLoader: (_, _) async => [book],
                    detailService: service,
                  ),
                )
              : LegadoSearchPage(
                  initialQuery: '山河',
                  searchService: AggregatedNovelSearchService(
                    pluginCatalogLoader: () async => [],
                    shuqiSearchLoader: (_) async => {'data': []},
                    legadoCatalogLoader: () async => store.sources,
                    legadoSearchLoader: (_, _) async => [book],
                  ),
                  detailService: service,
                ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(book.name), findsOneWidget);
      if (entry == '详情切页中') {
        await tester.tap(find.byTooltip('查看详情'));
        await store.remove(_text.sourceId);
        await tester.pumpAndSettle();
        expect(find.textContaining('原书源已禁用或删除'), findsOneWidget);
      } else {
        await store.remove(_text.sourceId);
        await _tap(tester, find.text(book.name));
        expect(find.textContaining('书源已删除'), findsOneWidget);
        expect(find.byType(LegadoBookDetailPage), findsNothing);
      }
      expect(requests, isEmpty);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('混合包预览标出只供管理的类型，默认仍可一并导入并原样导出', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final selection = showLegadoImportPreview(
      tester.element(find.byType(Scaffold)),
      read: () async => jsonEncode([_audio.toJson(), _text.toJson()]),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('音频 · 仅管理和导出'), findsOneWidget);
    await _tap(tester, find.text('导入 (2)'));
    final selected = (await selection)!;
    await store.importSelected(selected.rows, selected.options);
    store.resetForTest();
    await store.init();
    final exported = LegadoBookSource.parseJsonText(
      LegadoSourceIo.exportToJsonString(store.sources),
    );
    expect(exported.map((source) => source.bookSourceType), [1, 0]);
    expect(exported.first.searchUrl, _audio.searchUrl);
    expect(exported.first.ruleSearch!.bookList, _audio.ruleSearch!.bookList);
    expect(exported.first.enabledExplore, isTrue);
  });

  testWidgets('首页切换只列出启用的文本源，仍能进入社区书源管理', (tester) async {
    await store.upsertAll([_audio, _text]);
    await PluginManager.instance.setActiveSource(null);
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: Center(child: BookSourceSwitcherChip())),
      ),
    );
    await _tap(tester, find.text('默认书源'));
    expect(find.text(_audio.bookSourceName), findsNothing);
    expect(find.textContaining('1 个非文本书源'), findsOneWidget);
    await _tap(tester, find.byTooltip('社区书源管理'));
    expect(find.byType(LegadoSourceManagerPage), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await _tap(tester, find.text('默认书源'));
    await _tap(tester, find.text(_text.bookSourceName));
    expect(store.activeSource!.sourceId, _text.sourceId);
  });

  testWidgets('旧搜索入口提示类型，切换范围保留查询，隐藏不可搜索的源和空分组', (tester) async {
    await store.upsertAll([
      _audio,
      _text,
      _text.copyWith(
        bookSourceName: '已停用',
        bookSourceUrl: 'https://disabled.test',
        bookSourceGroup: '停用',
        enabled: false,
      ),
      _text.copyWith(
        bookSourceName: '仅发现',
        bookSourceUrl: 'https://explore.test',
        bookSourceGroup: '发现',
        searchUrl: '',
      ),
    ]);
    final requests = <String>[];
    final engine = AggregatedNovelSearchService(
      legadoSearchLoader: (source, query) async {
        requests.add('${source.bookSourceName}-$query');
        return [];
      },
    );
    await tester.pumpWidget(
      MaterialApp(
        home: LegadoSearchPage(
          initialSource: _audio,
          initialQuery: '山河',
          searchService: engine,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(requests, isEmpty);
    expect(find.textContaining('音频书源暂不支持小说搜索'), findsOneWidget);
    await _tap(tester, find.byTooltip('选择搜索范围'));
    expect(find.text('分组 · 听书'), findsNothing);
    expect(find.text('分组 · 停用'), findsNothing);
    expect(find.text('分组 · 发现'), findsNothing);
    expect(find.text('分组 · 常用'), findsOneWidget);
    await _tap(tester, find.text(_text.bookSourceName));
    expect(requests, ['小说书库-山河']);
    expect(find.textContaining('音频书源暂不支持小说搜索'), findsNothing);
    await store.upsertAll([_text.copyWith(bookSourceType: 2)]);
    await tester.pumpAndSettle();
    expect(find.textContaining('漫画书源暂不支持小说搜索'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('search-input')), '新书');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(requests, ['小说书库-山河']);
  });

  testWidgets('混合选择快速校验只请求文本源，非文本源不记失效也不标记为未命中', (tester) async {
    await store.upsertAll([_text, _audio]);
    final requests = <String>[];
    await http.runWithClient(
      () async {
        await tester.pumpWidget(
          const MaterialApp(home: LegadoSourceManagerPage()),
        );
        await tester.pumpAndSettle();
        await _tap(tester, find.text('多选'));
        await _tap(tester, find.text('全选'));
        await _tap(tester, find.byTooltip('选择校验方式'));
        await _tap(tester, find.text('快速校验搜索'));
        expect(store.checkResultOf(_text.sourceId)?.searchHitCount, 1);
        expect(store.checkResultOf(_audio.sourceId), isNull);
        final result = await LegadoSourceProbe().run(
          _audio,
          LegadoCheckOptions.quick,
        );
        expect(result.failed, isFalse);
        expect(result.canRetry, isFalse);
        expect(result.searchHitCount, isNull);
        expect(result.message, contains('音频'));
      },
      () => MockClient((request) async {
        requests.add(request.url.host);
        return http.Response('<a href="/book">Book</a>', 200);
      }),
    );
    expect(requests, ['text.test']);
    expect(tester.takeException(), isNull);
  });
}
