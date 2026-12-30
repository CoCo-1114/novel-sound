import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_reader_catalogue.dart';
import 'package:fqapp/services/legado_source_store.dart';

const _base = 'https://count.example.test';
const _book = LegadoBookItem(
  sourceUrl: _base,
  sourceName: '章节总数',
  bookUrl: '$_base/book',
  name: '示例',
);

LegadoBookService _service(
  Map<String, Object> pages,
  List<String> paths, {
  Directory? directory,
}) {
  final service = LegadoBookService(
    client: MockClient((request) async {
      final path = request.url.path;
      paths.add(path);
      final data = pages[path] ?? fail('未预期的请求 $path');
      return http.Response.bytes(
        utf8.encode(jsonEncode(data)),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    }),
    tocCacheDirectoryProvider: () async => directory,
  );
  addTearDown(service.close);
  return service;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final store = LegadoSourceStore.instance;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    store.resetForTest();
  });
  tearDown(store.resetForTest);

  test('倒序接口按目录总数与章节下标定位正文，首尾章不串章', () async {
    const source = LegadoBookSource(
      bookSourceName: '章节总数',
      bookSourceUrl: _base,
      ruleToc: LegadoTocRule(
        chapterList: r'-$.data.comic_chapter.*',
        chapterName: r'$.chapter_name',
        chapterUrl: r'$.url',
      ),
      ruleContent: LegadoContentRule(
        content:
            '@js:var index = parseInt(book.totalChapterNum) - '
            '(parseInt(chapter.index) + 1); '
            'JSON.parse(result).data.comic_chapter[index].text',
      ),
    );
    final payload = {
      'data': {
        'comic_chapter': [
          for (var i = 3; i >= 1; i--)
            {'chapter_name': '第$i章', 'url': '/$i', 'text': '正文$i'},
        ],
      },
    };
    final paths = <String>[];
    final service = _service({
      '/book': payload,
      '/1': payload,
      '/2': payload,
      '/3': payload,
    }, paths);
    final toc = await service.toc(source, _book);
    expect(toc.map((c) => c.title), ['第1章', '第2章', '第3章']);
    for (var i = 1; i <= 3; i++) {
      final content = await service.content(source, _book, toc[i - 1]);
      expect(content.rawText, '正文$i');
    }
    expect(paths, ['/book', '/1', '/2', '/3']);
  });

  test('跨页去重后按含卷头的完整目录计数，磁盘恢复后正文与收尾规则一致', () async {
    const source = LegadoBookSource(
      bookSourceName: '章节总数',
      bookSourceUrl: _base,
      ruleToc: LegadoTocRule(
        chapterList: r'$.rows',
        chapterName: r'$.title',
        chapterUrl: r'$.url',
        isVolume: r'$.volume',
        nextTocUrl: r'$.next',
      ),
      ruleContent: LegadoContentRule(
        content: r'$.body@js:(book.totalChapterNum + 1) + ":" + result',
        nextContentUrl: r'$.next',
        title: '@js:chapter.index + "/" + book.totalChapterNum',
      ),
    );
    final dir = await Directory.systemTemp.createTemp('legado-count-');
    addTearDown(() => dir.delete(recursive: true));
    final paths = <String>[];
    final service = _service(
      {
        '/book': {
          'rows': [
            {'title': '卷一', 'volume': true},
            {'title': '第一章', 'url': '/one'},
          ],
          'next': '/more',
        },
        '/more': {
          'rows': [
            {'title': '第一章', 'url': '/one'},
            {'title': '第二章', 'url': '/two'},
          ],
        },
      },
      paths,
      directory: dir,
    );
    final toc = await service.toc(source, _book);
    expect(toc.map((c) => c.title), ['卷一', '第一章', '第二章']);
    final cold = _service(
      {
        '/two': {'body': '上', 'next': '/end'},
        '/end': {'body': '下'},
      },
      paths,
      directory: dir,
    );
    final restored = (await cold.cachedToc(source, _book))!;
    expect(LegadoReaderCatalogue(restored).chapters, hasLength(2));
    final content = await cold.content(source, _book, restored.last);
    expect(content.title, '2/3');
    expect(content.paragraphs, ['4:上', '4:下']);
    expect(paths, ['/book', '/more', '/two', '/end']);
  });
}
