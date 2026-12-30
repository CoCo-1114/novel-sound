import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_reader_bridge.dart';
import 'package:fqapp/services/legado_source_store.dart';

const _base = 'https://count.example.test';
const _source = LegadoBookSource(
  bookSourceUrl: _base,
  bookSourceName: '字数',
  searchUrl: '/search',
  exploreUrl: '推荐::/hot',
  ruleSearch: LegadoSearchRule(
    bookList: 'li',
    name: 'b@text',
    wordCount: 'i@text',
    lastChapter: '@js:book.wordCount || "-"',
    bookUrl:
        '@js:"/book/" + encodeURIComponent(book.wordCount || "-") + "/" + book.name',
  ),
  ruleBookInfo: LegadoBookInfoRule(
    kind: '@js:book.wordCount',
    wordCount: 'i@text',
    lastChapter: '@js:book.wordCount',
    tocUrl: '@js:"/toc/" + encodeURIComponent(book.wordCount)',
  ),
);

LegadoBookService _service(String Function(String) page) {
  final service = LegadoBookService(
    client: MockClient(
      (r) async => http.Response.bytes(
        utf8.encode(page(r.url.path)),
        200,
        headers: {'content-type': 'text/html; charset=utf-8'},
      ),
    ),
    tocCacheDirectoryProvider: () async => null,
  );
  addTearDown(service.close);
  return service;
}

const _book = LegadoBookItem(
  sourceUrl: _base,
  sourceName: '字数',
  name: '山河',
  bookUrl: '$_base/book',
  wordCount: '300',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final store = LegadoSourceStore.instance;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    store.resetForTest();
  });
  tearDown(store.resetForTest);

  for (final explore in [false, true]) {
    test('${explore ? "发现" : "搜索"}脚本按上游字数阈值和舍入读取，原展示值不变', () async {
      const counts = {
        '42': '42字',
        '0007': '7字',
        '10000': '10000字',
        '10001': '1万字',
        '12500': '1.2万字',
        '17500': '1.8万字',
        '12600': '1.3万字',
        '已完结': '已完结',
        '3.5万字': '3.5万字',
        '0': '-',
        '-7': '-',
        '2147483648': '-',
        '': '-',
      };
      final service = _service(
        (_) =>
            '<ul>${[for (final (index, raw) in counts.keys.indexed) '<li><b>B$index</b><i>$raw</i></li>'].join()}</ul>',
      );
      final books = explore
          ? await service.explore(_source, '/hot')
          : await service.search(_source, 'B');
      expect(books.map((b) => b.wordCount), counts.keys);
      expect(books.map((b) => b.lastChapter), counts.values);
      expect(
        books.map((b) => Uri.parse(b.bookUrl).pathSegments[1]),
        counts.values,
      );
    });
  }

  test('详情先读列表字数，再更新后续脚本，缺值或非正数字保留列表值', () async {
    for (final raw in ['98765', '', '0', '-1', '2147483648']) {
      final info = await _service(
        (_) => '<i>$raw</i>',
      ).bookInfo(_source, _book);
      final expected = raw == '98765' ? '9.9万字' : '300字';
      expect(info.kind, '300字');
      expect(info.lastChapter, expected);
      expect(Uri.parse(info.tocUrl).pathSegments.last, expected);
    }
  });

  test('脚本可改写或清除字数，后续字段读取同一书的修改', () async {
    final service = _service((_) => '<li><b>山河</b><i>200</i></li>');
    final source = _source.copyWith(
      ruleSearch: const LegadoSearchRule(
        bookList: 'li',
        name: 'b@text',
        wordCount: 'i@text',
        intro: '@js:book.wordCount += "连载"; book.wordCount',
        bookUrl: '@js:"/book/" + encodeURIComponent(book.wordCount)',
      ),
      ruleBookInfo: const LegadoBookInfoRule(
        intro: '@js:book.wordCount = null; "正文"',
        tocUrl: '@js:"/toc/" + (book.wordCount || "cleared")',
      ),
    );
    final hit = (await service.search(source, '山河')).single;
    expect((hit.wordCount, hit.intro), ('200字连载', '200字连载'));
    expect(Uri.parse(hit.bookUrl).pathSegments.last, '200字连载');
    final info = await service.bookInfo(source, hit);
    expect(info.wordCount, isEmpty);
    expect(info.tocUrl, '$_base/toc/cleared');
  });

  test('脚本写入的数字字面值跨搜索、详情、书架重开和目录保留，重新提取时恢复格式化', () async {
    final service = _service((_) => '<li><b>山河</b><i>0012</i></li>');
    final source = _source.copyWith(
      ruleSearch: const LegadoSearchRule(
        bookList: 'li',
        name: 'b@text',
        wordCount: 'i@text',
        bookUrl: '@js:book.wordCount = "0012"; "/book"',
      ),
      ruleBookInfo: const LegadoBookInfoRule(
        kind: '@js:book.wordCount',
        intro: '@js:book.wordCount = "0"; "简介"',
      ),
      ruleToc: const LegadoTocRule(
        chapterList: 'li',
        chapterName: '@js:"count=" + book.wordCount',
        chapterUrl: '@js:"/chapter"',
      ),
    );
    final hit = (await service.search(source, '山河')).single;
    final info = await service.bookInfo(source, hit.copyWith(author: '作者'));
    expect(info.kind, '0012');
    expect(info.wordCount, '0');
    expect(await LegadoReaderBridge.rememberBook(source, info), isTrue);
    final saved = (await LegadoReaderBridge.loadRememberedBook(
      info.scopedBookId,
    ))!;
    expect((await service.toc(source, saved)).single.title, 'count=0');
    final refreshed = await service.bookInfo(_source, saved);
    expect(refreshed.kind, '0');
    expect(refreshed.lastChapter, '12字');
    expect((await service.toc(source, refreshed)).single.title, 'count=12字');
  });

  test('目录显式赋值即使恰等于原始字数，正文也不应再次格式化', () async {
    final service = _service((_) => '<li><a href="/one">第一章</a></li>');
    final source = _source.copyWith(
      ruleToc: const LegadoTocRule(
        preUpdateJs: 'book.wordCount = "300";',
        chapterList: 'li',
        chapterName: 'text',
        chapterUrl: 'a@href',
      ),
      ruleContent: const LegadoContentRule(
        content: '@js:"实际值" + book.wordCount',
      ),
    );
    final chapter = (await service.toc(source, _book)).single;
    expect((await service.content(source, _book, chapter)).rawText, '实际值300');
  });

  test('同一地址的字数变更使读取字数的目录缓存失效', () async {
    var requests = 0;
    final service = _service((_) {
      requests++;
      return '<li>第一章</li>';
    });
    final source = _source.copyWith(
      ruleToc: const LegadoTocRule(
        chapterList: 'li',
        chapterName: 'text',
        chapterUrl: '@js:"/read/" + encodeURIComponent(book.wordCount)',
      ),
    );
    for (final count in ['300', '300', '400']) {
      final rows = await service.toc(source, _book.copyWith(wordCount: count));
      expect(Uri.parse(rows.single.url).pathSegments.last, '$count字');
    }
    expect(requests, 2);
  });
}
