import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_reader_bridge.dart';
import 'package:fqapp/services/legado_source_store.dart';

const base = 'https://order.example.test';
const book = LegadoBookItem(
  sourceName: '顺序',
  sourceUrl: base,
  bookUrl: '$base/detail',
  name: '山河',
);
const listing =
    '<li><a href="/2">recent</a></li><li><a href="/1">A</a></li><li><a href="/2">B</a></li>';
LegadoBookSource source({
  bool descending = false,
  bool flip = true,
  String pre = '',
}) => LegadoBookSource(
  bookSourceUrl: base,
  bookSourceName: '顺序',
  ruleBookInfo: LegadoBookInfoRule(
    name: '@js:book.setReverseToc($flip); book.name',
    kind: '@js:String(book.getReverseToc())',
    tocUrl: '@js:"/toc"',
  ),
  ruleToc: LegadoTocRule(
    preUpdateJs: pre,
    chapterList: descending ? '-li' : 'li',
    chapterName: 'a@text',
    chapterUrl: 'a@href',
  ),
  ruleContent: const LegadoContentRule(
    content: 'p@text@js:String(book.getReverseToc())+"-"+result',
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late LegadoBookService api;
  late Directory dir;
  late List<String> calls;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    dir = await Directory.systemTemp.createTemp('reverse-toc-');
    calls = [];
    api = LegadoBookService(
      client: MockClient((req) async {
        calls.add(req.url.path);
        return http.Response.bytes(
          utf8.encode(req.url.path == '/toc' ? listing : '<p>body</p>'),
          200,
          headers: {'content-type': 'text/html; charset=utf-8'},
        );
      }),
      tocCacheDirectoryProvider: () async => dir,
    );
  });
  tearDown(() async {
    api.close();
    await dir.delete(recursive: true);
    LegadoSourceStore.instance.resetForTest();
  });
  test('详情的倒序配置先去重再翻转，重开书架仍读同一顺序，显式关闭隔离旧目录缓存', () async {
    final src = source();
    final info = await api.bookInfo(src, book);
    expect(info.kind, 'true');
    expect(await LegadoReaderBridge.rememberBook(src, info), isTrue);
    final saved = (await LegadoReaderBridge.loadRememberedBook(
      info.scopedBookId,
    ))!;
    final reversed = await api.toc(src, saved);
    expect(reversed.map((e) => e.title), ['B', 'A']);
    expect(
      (await api.content(src, saved, reversed.first)).rawText,
      'true-body',
    );
    final reset = await api.bookInfo(source(flip: false), saved);
    expect(reset.kind, 'false');
    expect((await api.toc(src, reset)).map((e) => e.title), ['A', 'B']);
    expect(calls.where((p) => p == '/toc'), hasLength(2));
    expect((await api.cachedToc(src, saved))!.map((e) => e.title), ['B', 'A']);
  });
  test('负号目录按原去重策略保留首条，然后按书籍开关排序', () async {
    final src = source(descending: true);
    final info = await api.bookInfo(src, book);
    expect((await api.toc(src, info)).map((e) => e.title), ['recent', 'A']);
  });
  test('预处理修改只在本次目录和对应正文生效', () async {
    final src = source(
      pre: 'book.setReverseToc(!book.getReverseToc())',
      flip: false,
    );
    final info = book.copyWith(tocUrl: '$base/toc');
    final items = await api.toc(src, info);
    expect(items.map((e) => e.title), ['B', 'A']);
    expect((await api.content(src, info, items.last)).rawText, 'true-body');
    expect((await api.toc(source(), info)).map((e) => e.title), ['A', 'B']);
  });
}
