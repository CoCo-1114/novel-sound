import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/pages/legado_book_pages.dart';
import 'package:fqapp/services/aggregated_novel_search.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_candidates.dart';
import 'package:fqapp/services/legado_source_store.dart';

LegadoBookSource _source(String id) => LegadoBookSource(
  bookSourceName: '书库$id',
  bookSourceUrl: 'https://$id.test',
  bookSourceGroup: id == 'a' || id == 'b' ? '常用' : '备用',
  searchUrl: '/search?q={{key}}',
  ruleSearch: const LegadoSearchRule(bookList: 'a'),
  ruleToc: const LegadoTocRule(chapterList: 'li'),
  ruleContent: const LegadoContentRule(content: 'p'),
);

LegadoBookItem _book(
  String id, {
  String path = '/book',
  String author = '林一',
  String origin = '',
}) => LegadoBookItem(
  sourceName: '书库$id',
  sourceUrl: 'https://$id.test',
  bookUrl: 'https://$id.test$path',
  name: '山河录',
  author: author,
  listOrigin: origin,
  ruleVariables: const {'tag': 'runtime-only'},
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final store = LegadoSourceStore.instance;
  final a = _book('a');
  final b = _book('b');
  final c = _book('c', origin: 'key=book&page=2');
  final d = _book('d');

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    store.resetForTest();
    await store.upsertAll([
      for (final id in ['a', 'b', 'c', 'd']) _source(id),
    ]);
    await LegadoCandidates.save(a, [a, b, c]);
  });
  tearDown(store.resetForTest);

  test('普通搜索合并旧候选，重启后只恢复列表定位和当前书源名，不保存运行时变量', () async {
    await LegadoCandidates.save(a, [
      a,
      b.copyWith(name: '《山河录》', author: '作者：林一', lastChapter: '新章'),
      _book('c', author: '另一人'),
      _book('d', author: ''),
    ]);
    await store.setDetails(c.sourceUrl, name: '重命名', group: '备用', comment: '');
    store.resetForTest();
    final saved = await LegadoCandidates.load(b);
    expect(saved.map((item) => item.sourceName), ['书库a', '书库b', '重命名']);
    expect(saved[1].lastChapter, '新章');
    expect(saved[2].listOrigin, c.listOrigin);
    expect(saved[2].ruleVariables, isEmpty);
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('legado.switch.candidates.v1')!;
    expect(raw, isNot(contains('runtime-only')));
    final rows = (jsonDecode(raw) as Map).values.single as List;
    expect(rows.where((row) => row.containsKey('listOrigin')), hasLength(1));
  });

  test('重开换源候选保留书籍倒序标志，旧行按正常顺序读取', () async {
    await LegadoCandidates.save(a, [b.copyWith(reverseToc: true)]);
    store.resetForTest();
    final saved = await LegadoCandidates.load(a);
    expect(saved.map((item) => item.reverseToc), [false, true, false]);
  });

  test('重开候选时保留用于生成目录的分类，兼容没有分类的旧行', () async {
    await LegadoCandidates.save(a, [
      b.copyWith(kind: 'resource-42', intro: '简介'),
    ]);
    store.resetForTest();
    final saved = await LegadoCandidates.load(a);
    expect(saved.map((item) => item.kind), ['', 'resource-42', '']);
    expect(saved.map((item) => item.intro), ['', '简介', '']);
  });

  test('重开换源候选仍能用列表字数生成目录，脚本写入的数字保持字面值', () async {
    LegadoBookSource source(String id, String url) => _source(id).copyWith(
      ruleSearch: LegadoSearchRule(
        bookList: 'li',
        name: 'b@text',
        author: 'span@text',
        wordCount: 'i@text',
        bookUrl: url,
      ),
      ruleBookInfo: const LegadoBookInfoRule(
        tocUrl: '@js:"/toc/" + encodeURIComponent(book.wordCount)',
      ),
    );
    final plain = source('b', 'a@href');
    final literal = source('c', '@js:book.wordCount = "0012"; "/book"');
    await store.upsertAll([plain, literal]);
    final service = LegadoBookService(
      client: MockClient(
        (request) async => http.Response.bytes(
          utf8.encode(
            request.url.path == '/search'
                ? '<li><b>山河录</b><span>林一</span><i>12</i><a href="/book">读</a></li>'
                : '<p>详情</p>',
          ),
          200,
          headers: {'content-type': 'text/html; charset=utf-8'},
        ),
      ),
    );
    addTearDown(service.close);
    await LegadoCandidates.save(a, [
      ...await service.search(plain, a.name),
      ...await service.search(literal, a.name),
    ]);
    store.resetForTest();
    final saved = await LegadoCandidates.load(a);
    expect(saved.map((item) => item.wordCount), ['', '12', '0012']);
    final first = await service.bookInfo(plain, saved[1]);
    final second = await service.bookInfo(literal, saved[2]);
    expect(Uri.parse(first.tocUrl).pathSegments.last, '12字');
    expect(Uri.parse(second.tocUrl).pathSegments.last, '0012');
  });

  test('单源命中也能从新版本换回旧候选，同源不同书籍地址独立保留', () async {
    await LegadoCandidates.save(d, [d]);
    final other = _book('a', path: '/another');
    await Future.wait([
      LegadoCandidates.save(a, [other]),
      LegadoCandidates.save(a, [b.copyWith(lastChapter: '新章')]),
    ]);
    final saved = await LegadoCandidates.load(d);
    expect(
      saved.map((item) => item.bookUrl),
      unorderedEquals([
        a.bookUrl,
        b.bookUrl,
        c.bookUrl,
        d.bookUrl,
        other.bookUrl,
      ]),
    );
    expect(
      saved.firstWhere((item) => item.bookUrl == b.bookUrl).lastChapter,
      '新章',
    );
  });

  test('删除、停用、改成非文本和异作者均不能成为可用候选', () async {
    await store.remove(c.sourceUrl);
    await store.setEnabled(b.sourceUrl, false);
    await store.upsertAll([_source('d').copyWith(bookSourceType: 1)]);
    await LegadoCandidates.save(a, [a, b, c, d]);
    store.resetForTest();
    final saved = await LegadoCandidates.load(a);
    expect(saved.single.bookUrl, a.bookUrl);
    expect(await LegadoCandidates.load(_book('a', author: '他人')), isEmpty);
  });

  for (final scenario in ['分组', '超时', '取消']) {
    testWidgets('$scenario搜索结果点击后已保存的第三个来源仍可换回', (tester) async {
      final calls = <String>[];
      final slow = Completer<List<LegadoBookItem>>();
      final search = AggregatedNovelSearchService(
        pluginCatalogLoader: () async => [],
        shuqiSearchLoader: (_) async => {'data': []},
        legadoCatalogLoader: () async => store.sources.take(3).toList(),
        sourceTimeout: const Duration(seconds: 2),
        legadoSearchLoader: (source, _) async {
          calls.add(source.sourceId);
          if (source.sourceId == c.sourceUrl) return slow.future;
          if (source.sourceId == a.sourceUrl) return [a];
          return [b.copyWith(lastChapter: '本轮更新')];
        },
      );
      await tester.pumpWidget(
        MaterialApp(home: LegadoSearchPage(searchService: search)),
      );
      await tester.pumpAndSettle();
      if (scenario == '分组') {
        await tester.tap(find.byTooltip('选择搜索范围'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('分组 · 常用'));
        await tester.pumpAndSettle();
      }
      await tester.enterText(find.byKey(const Key('search-input')), '山河');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pump();
      if (scenario == '取消') {
        await tester.tap(find.text('取消'));
      } else if (scenario == '超时') {
        await tester.pump(const Duration(seconds: 3));
        expect(find.text('查看失败来源'), findsOneWidget);
      }
      slow.complete([c.copyWith(lastChapter: '迟到的结果')]);
      await tester.pumpAndSettle();
      expect(
        calls,
        unorderedEquals([
          a.sourceUrl,
          b.sourceUrl,
          if (scenario != '分组') c.sourceUrl,
        ]),
      );
      expect(find.textContaining('2 个书源'), findsOneWidget);
      await tester.tap(find.text('山河录'));
      // Saving happens on the tap. Dispose before the detail route starts
      // unrelated catalogue and chapter requests.
      expect(
        tester.state<NavigatorState>(find.byType(Navigator)).canPop(),
        isTrue,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      store.resetForTest();
      final saved = await LegadoCandidates.load(a);
      expect(saved.map((item) => item.bookUrl), [
        a.bookUrl,
        b.bookUrl,
        c.bookUrl,
      ]);
      expect(saved[1].lastChapter, '本轮更新');
      expect(saved[2].lastChapter, isEmpty);
      expect(tester.takeException(), isNull);
    });
  }
}
