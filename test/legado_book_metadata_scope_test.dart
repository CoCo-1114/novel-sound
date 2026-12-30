import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_source_store.dart';

const _base = 'https://metadata.example.test';
const _book = LegadoBookItem(
  sourceUrl: _base,
  sourceName: '分页',
  bookUrl: '$_base/detail',
  tocUrl: '$_base/toc',
  name: 'A',
  kind: 'sky',
  intro: 'list',
  wordCount: '42',
);
const _source = LegadoBookSource(
  bookSourceUrl: _base,
  bookSourceName: '分页',
  ruleToc: LegadoTocRule(
    chapterList: 'li',
    chapterName: 'a@text@js:book.kind + "-" + result',
    chapterUrl: 'a@href',
  ),
  ruleContent: LegadoContentRule(
    content: 'p@text@js:book.kind + "|" + book.intro + "|" + result',
  ),
);
const _toc = '<ul><li><a href="/one">一</a></li></ul>';

LegadoBookService _service(
  Map<String, String> pages,
  List<String> paths, {
  Directory? directory,
}) {
  final service = LegadoBookService(
    client: MockClient((request) async {
      final path = request.url.path;
      paths.add(path);
      return http.Response.bytes(
        utf8.encode(pages[path] ?? fail('未预期的路径 $path')),
        200,
        headers: {'content-type': 'text/html; charset=utf-8'},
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

  test('预处理和目录分页修改同一本书，正文使用最终快照且不落盘', () async {
    final dir = await Directory.systemTemp.createTemp('legado-toc-metadata-');
    addTearDown(() => dir.delete(recursive: true));
    final source = _source.copyWith(
      ruleToc: const LegadoTocRule(
        preUpdateJs: 'book.kind = "sea"; book.intro = ""; book.wordCount = "";',
        chapterList: 'li',
        chapterName:
            'a@text@js:var title = book.kind + "-" + result; '
            'book.kind += result; title',
        chapterUrl: 'a@href',
        nextTocUrl: '.next@href',
      ),
    );
    final paths = <String>[];
    final service = _service(
      {
        '/toc': '$_toc<a class="next" href="/more">下一页</a>',
        '/more': '<ul><li><a href="/two">二</a></li></ul>',
        '/one': '<p>正文</p>',
      },
      paths,
      directory: dir,
    );
    final chapters = await service.toc(source, _book);
    expect(chapters.map((c) => c.title), ['sea-一', 'sea一-二']);
    final cached = (await service.cachedToc(source, _book))!;
    expect(cached.first.directoryBook!.wordCount, isEmpty);
    expect(
      (await service.content(source, _book, cached.first)).rawText,
      'sea一二||正文',
    );
    expect(_book.kind, 'sky');
    expect(_book.intro, 'list');
    expect(paths, ['/toc', '/more', '/one']);
    final restarted = _service({}, [], directory: dir);
    expect(await restarted.cachedToc(source, _book), isNull);
  });

  test('只读元数据的目录仍然可以从磁盘离线恢复', () async {
    final dir = await Directory.systemTemp.createTemp('legado-toc-readonly-');
    addTearDown(() => dir.delete(recursive: true));
    final service = _service({'/toc': _toc}, [], directory: dir);
    await service.toc(_source, _book);
    final restarted = _service({}, [], directory: dir);
    final cached = (await restarted.cachedToc(_source, _book))!;
    expect(cached.single.title, 'sky-一');
    expect(cached.single.directoryBook, isNull);
  });

  test('刷新详情替换的分类不会被刷新前的目录快照覆盖', () async {
    final source = _source.copyWith(
      ruleBookInfo: const LegadoBookInfoRule(kind: 'b@text', tocUrl: 'a@href'),
      ruleToc: const LegadoTocRule(
        preUpdateJs: 'book.kind = "before"; java.refreshTocUrl();',
        chapterList: 'li',
        chapterName: 'a@text@js:book.kind + "-" + result',
        chapterUrl: 'a@href',
      ),
    );
    final service = _service({
      '/detail': '<b>fresh</b><a href="/new">目录</a>',
      '/new': _toc,
      '/one': '<p>正文</p>',
    }, []);
    final chapter = (await service.toc(source, _book)).single;
    expect(chapter.title, 'fresh-一');
    expect(
      (await service.content(source, _book, chapter)).rawText,
      'fresh|list|正文',
    );
  });

  test('刷新详情前后脚本修改的字段都影响后续目录与正文', () async {
    final source = _source.copyWith(
      ruleBookInfo: const LegadoBookInfoRule(
        intro: '@js:book.kind + "-detail"',
        tocUrl: 'a@href',
      ),
      ruleToc: const LegadoTocRule(
        preUpdateJs:
            'book.kind = "before"; java.refreshTocUrl(); book.kind = "after";',
        chapterList: 'li',
        chapterName: 'a@text@js:book.kind + "-" + result',
        chapterUrl: 'a@href',
      ),
    );
    final paths = <String>[];
    final service = _service({
      '/detail': '<a href="/new">目录</a>',
      '/new': _toc,
      '/one': '<p>正文</p>',
    }, paths);
    final chapter = (await service.toc(source, _book)).single;
    expect(chapter.title, 'after-一');
    expect(chapter.directoryBook!.wordCount, '42');
    expect(
      (await service.content(source, _book, chapter)).rawText,
      'after|before-detail|正文',
    );
    expect(paths, ['/detail', '/new', '/one']);
  });

  test('正文跨页更新字段，收尾规则看到末页状态，重读时重新初始化', () async {
    final source = _source.copyWith(
      ruleContent: const LegadoContentRule(
        content:
            'p@text@js:var text = book.kind + "-" + result; '
            'book.kind += result; text',
        nextContentUrl: '.next@href',
        title: '@js:book.kind',
      ),
    );
    final paths = <String>[];
    final service = _service({
      '/one': '<p>甲</p><a class="next" href="/two">下一页</a>',
      '/two': '<p>乙</p>',
    }, paths);
    const chapter = LegadoChapterItem(index: 0, title: '一', url: '$_base/one');
    for (var i = 0; i < 2; i++) {
      final content = await service.content(source, _book, chapter);
      expect(content.paragraphs, ['sky-甲', 'sky甲-乙']);
      expect(content.title, 'sky甲乙');
    }
    expect(paths, ['/one', '/two', '/one', '/two']);
  });
}
