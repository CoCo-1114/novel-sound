import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/services.dart' show MethodChannel, PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xml/xml.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/services/book_epub_export.dart';
import 'package:fqapp/services/book_export_service.dart';
import 'package:fqapp/services/book_txt_export.dart';
import 'package:fqapp/services/chapter_cache_store.dart';
import 'package:fqapp/services/chapter_text_formatter.dart';
import 'package:fqapp/services/export_directory_preferences.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_reader_bridge.dart';
import 'package:fqapp/services/legado_source_store.dart';

class _Sink implements EpubSink, TxtSink {
  final archives = <Archive>[];
  String? savedText;

  @override
  Future<ExportTarget> saveText({
    required String fileName,
    required String text,
  }) async {
    savedText = text;
    return ExportTarget(path: fileName, isPublic: false);
  }

  @override
  Future<ExportTarget> saveEpub({
    required String fileName,
    required Uint8List bytes,
  }) async {
    archives.add(ZipDecoder().decodeBytes(bytes, verify: true));
    return ExportTarget(path: fileName, isPublic: false);
  }
}

XmlDocument _page(Archive file, String name) =>
    XmlDocument.parse(utf8.decode(file.findFile('EPUB/$name')!.content));

final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAAAXNSR0IArs4c6QAAAARnQU1B'
  'AACxjwv8YQUAAAAJcEhZcwAADsMAAA7DAcdvqGQAAAANSURBVBhXYzhRpfAfAAXSAmJvIf/r'
  'AAAAAElFTkSuQmCC',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('社区图章仅在同一章内复用 URL，另章同地址可缺图或保存不同内容', () async {
    final sink = _Sink();
    final exporter = BookEpubExport(sink: sink);
    addTearDown(exporter.dispose);
    final second = img.encodePng(img.Image(width: 2, height: 1));
    final loads = <String>[];
    const image = ChapterImage(url: 'https://images.example.test/current.png');
    await exporter.start(
      bookId: 'legado:export:duplicate',
      title: '图册',
      directoryLoader: (_) async => [
        for (final id in ['a', 'b', 'c'])
          Chapter(itemId: id, title: '卷$id', volumeName: ''),
      ],
      chapterLoader: (_) async =>
          ChapterContent(blocks: const [image, image]).toCacheText(),
      imageLoader: (id, _) async {
        loads.add(id);
        return switch (id) {
          'a' => _png,
          'c' => second,
          _ => null,
        };
      },
      requireCompleteImagePages: true,
    );
    expect(loads, ['a', 'b', 'c']);
    expect(exporter.value.failedChapters.single.chapterId, 'b');
    final archive = sink.archives.single;
    for (final (index, bytes) in [(1, _png), (2, second)]) {
      final page = _page(archive, 'text/chapter_0000$index.xhtml');
      final src = page
          .findAllElements('img')
          .map((e) => e.getAttribute('src')!);
      expect(src, hasLength(2));
      expect(src.first, src.last);
      expect(
        archive.findFile('EPUB/${src.first.substring(3)}')!.content,
        bytes,
      );
    }
  });

  test('大图纯图章分批暂存，取消和成功后都移除临时文件', () async {
    final scratch = await Directory.systemTemp.createTemp('epub-staging-');
    addTearDown(() => scratch.delete(recursive: true));
    final sink = _Sink();
    final exporter = BookEpubExport(sink: sink);
    addTearDown(exporter.dispose);
    final big = img.encodePng(
      img.Image(width: 1024, height: 1024, numChannels: 4),
      level: 0,
    );
    expect(big.length, greaterThan(4 * 1024 * 1024));
    for (final cancel in [true, false]) {
      var staged = false;
      await IOOverrides.runZoned(
        () => exporter.start(
          bookId: 'legado:export:large',
          title: '图册',
          directoryLoader: (_) async => [
            Chapter(itemId: 'c', title: '画卷', volumeName: ''),
          ],
          chapterLoader: (_) async => ChapterContent(
            blocks: const [
              ChapterImage(url: 'https://images.example.test/big.png'),
              ChapterImage(url: 'https://images.example.test/end.png'),
            ],
          ).toCacheText(),
          requireCompleteImagePages: true,
          imageLoader: (_, url) async {
            if (url.endsWith('/big.png')) return big;
            final files = await scratch.list(recursive: true).toList();
            staged =
                await files.whereType<File>().single.length() == big.length;
            if (cancel) exporter.cancel();
            return _png;
          },
        ),
        getSystemTempDirectory: () => scratch,
      );
      expect(staged, isTrue);
      expect(await scratch.list().toList(), isEmpty);
      expect(exporter.value.cancelled, cancel);
      expect(sink.archives, hasLength(cancel ? 0 : 1));
    }
    final images = sink.archives.single.files.where(
      (f) => f.name.endsWith('.png'),
    );
    expect(images.map((e) => e.size), [big.length, _png.length]);
  });

  test('HEIF 纯图章无法转成 PNG 时报告格式限制，Windows 可通过系统解码后嵌入', () async {
    final sink = _Sink();
    final exporter = BookEpubExport(sink: sink);
    addTearDown(exporter.dispose);
    final header = Uint8List.fromList([
      0,
      0,
      0,
      16,
      ...'ftypheic'.codeUnits,
      0,
      0,
      0,
      0,
    ]);
    Future<void> export() => exporter.start(
      bookId: 'legado:export:heif',
      title: '画集',
      directoryLoader: (_) async => [
        Chapter(itemId: 'c', title: '日落', volumeName: ''),
      ],
      chapterLoader: (_) async => ChapterContent(
        blocks: const [
          ChapterImage(url: 'https://images.example.test/sun.jpg'),
        ],
      ).toCacheText(),
      imageLoader: (_, _) async => header,
      requireCompleteImagePages: true,
    );
    const channel = MethodChannel('fqapp/heic_images');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    messenger.setMockMethodCallHandler(channel, (_) async {
      throw PlatformException(code: 'unsupported_image');
    });
    await export();
    expect(sink.archives, isEmpty);
    expect(exporter.value.failedChapters.single.reason, contains('HEIF'));
    expect(exporter.value.message, contains('PNG'));
    expect(exporter.value.message, isNot(contains('同时下载插图')));
    if (!Platform.isWindows) return;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'decode');
      expect(call.arguments['bytes'], header);
      expect(call.arguments['maxWidth'], 2048);
      return {'png': _png};
    });
    await export();
    expect(exporter.value.failedChapters, isEmpty);
    final archive = sink.archives.single;
    final page = _page(archive, 'text/chapter_00001.xhtml');
    final path = page.findAllElements('img').single.getAttribute('src')!;
    expect(path, endsWith('.png'));
    expect(archive.findFile('EPUB/${path.substring(3)}')!.content, _png);
  });

  test('旧版 EPUB 图片加载器仍收到真实网址，不收到来源缓存键', () async {
    const url = 'https://images.example.org/current.png';
    const image = ChapterImage(
      url: url,
      referer: 'https://reader.example.org/',
    );
    final calls = <(String, String)>[];
    final data = await buildEpubArchive(
      title: '插图',
      author: '',
      chapters: [
        EpubExportChapter(
          id: 'page',
          title: '画卷',
          body: ChapterContent(blocks: const [image, image]).toCacheText(),
        ),
      ],
      imageLoader: (id, src) async {
        calls.add((id, src));
        return _png;
      },
    );
    expect(calls, [('page', url)]);
    final archive = ZipDecoder().decodeBytes(data, verify: true);
    final page = _page(archive, 'text/chapter_00001.xhtml');
    expect(page.findAllElements('img'), hasLength(2));
  });

  test('普通 EPUB 的纯图页在资源缺失时仍使用图片说明', () async {
    final bytes = await buildEpubArchive(
      title: '画册',
      author: '',
      chapters: [
        EpubExportChapter(
          id: '1',
          title: '图一',
          body: ChapterContent(
            blocks: const [
              ChapterImage(url: 'https://images.example.test/1.png', alt: '河流'),
            ],
          ).toCacheText(),
        ),
      ],
    );
    final archive = ZipDecoder().decodeBytes(bytes, verify: true);
    final page = _page(archive, 'text/chapter_00001.xhtml');
    expect(page.findAllElements('p').single.innerText, '河流');
  });

  test('社区 EPUB 补章保留图文，缺图不联网，纯图章补全后按当前脚本解码', () async {
    SharedPreferences.setMockInitialValues({});
    final root = await Directory.systemTemp.createTemp('legado-epub-images-');
    Hive.init(root.path);
    final cache = ChapterCacheStore.instance;
    final sources = LegadoSourceStore.instance..resetForTest();
    addTearDown(() async {
      sources.resetForTest();
      await cache.closeForTesting();
      await Hive.close();
      await root.delete(recursive: true);
    });
    const base = 'https://export.example.test';
    const source = LegadoBookSource(
      bookSourceUrl: base,
      bookSourceName: '插图书站',
      ruleToc: LegadoTocRule(
        chapterList: 'a',
        chapterName: '@text',
        chapterUrl: '@href',
      ),
      ruleContent: LegadoContentRule(content: '#content@html'),
    );
    const book = LegadoBookItem(
      sourceUrl: base,
      sourceName: '插图书站',
      bookUrl: '$base/book',
      tocUrl: '$base/toc',
      name: '图文集',
    );
    await sources.upsertAll([source]);
    expect(await LegadoReaderBridge.rememberBook(source, book), isTrue);
    final requests = <String>[];
    final client = MockClient((request) async {
      final path = request.url.path;
      requests.add(path);
      final html = switch (path) {
        '/toc' =>
          '<a href="/mixed">前言</a><a href="/pictures">画卷</a>'
              '<a href="/plain">尾声</a>',
        '/mixed' =>
          '<article id="content"><p>上文</p><img src="/one.png">'
              '<p>下文</p><img src="/absent.png" alt="附图"></article>',
        '/pictures' =>
          '<article id="content"><p>画卷</p><img src="/two.png">'
              '<img src="/three.png" alt="背面"></article>',
        '/plain' => '<article id="content">完整尾声</article>',
        _ => throw StateError('不应自动下载插图'),
      };
      return http.Response.bytes(utf8.encode(html), 200);
    });
    addTearDown(client.close);
    final sink = _Sink();
    final runner = BookExportRunner(
      epubSinkFactory: (_) => sink,
      txtSinkFactory: (_) => sink,
    );
    addTearDown(runner.dispose);
    await http.runWithClient(() async {
      final catalog = await BookExportSourceResolver.loadCatalog(
        item: LegadoReaderBridge.toShelfMediaItem(source, book),
      );
      Future<BookExportResult> export({
        BookExportRange range = const BookExportRange.all(),
        TxtExportBody body = TxtExportBody.original,
      }) => runner.run(
        catalog: catalog,
        format: BookExportFormat.epub,
        range: range,
        directory: ExportDirectorySelection.defaultDirectory,
        txtOptions: TxtExportOptions(body: body),
      );

      final initial = await export();
      expect(initial.succeeded, isTrue, reason: initial.message);
      expect(initial.exportedCount, 2);
      expect(initial.failedChapters.single.chapterNumber, 2);
      expect(initial.failedChapters.single.title, '画卷');
      expect(initial.failedChapters.single.reason, contains('同时下载插图'));
      expect(initial.message, contains('插图'));
      final nav = _page(sink.archives.single, 'nav.xhtml');
      expect(nav.findAllElements('a').map((e) => e.innerText), ['前言', '尾声']);
      final first = _page(sink.archives.single, 'text/chapter_00001.xhtml');
      expect(first.innerText, contains('上文'));
      expect(first.innerText, contains('下文'));
      expect(first.innerText, contains('附图'));
      expect(first.findAllElements('img'), isEmpty);
      final only = await export(
        range: const BookExportRange.custom(start: 2, end: 2),
      );
      expect(only.succeeded, isFalse);
      expect(only.message, contains('同时下载插图'));
      expect(only.failedChapters.single.chapterNumber, 2);
      expect(sink.archives, hasLength(1));
      final text = await runner.run(
        catalog: catalog,
        format: BookExportFormat.txt,
        range: const BookExportRange.custom(start: 1, end: 1),
        directory: ExportDirectorySelection.defaultDirectory,
      );
      expect(text.succeeded, isTrue, reason: text.message);
      expect(sink.savedText, contains('上文\n下文'));
      expect(sink.savedText, isNot(contains('.png')));
      expect(sink.savedText, isNot(contains('附图')));

      final id = catalog.readerId;
      final chapters = catalog.chapters;
      final images = <List<String>>[];
      for (final chapter in chapters.take(2)) {
        final stored = await cache.read(bookId: id, chapterId: chapter.itemId);
        final content = ChapterContent.fromCacheText(stored!);
        images.add(content.images.map((image) => image.url).toList());
        await cache.write(
          bookId: id,
          chapterId: chapter.itemId,
          title: chapter.title,
          text: stored,
          pinned: true,
        );
      }
      expect(images, [
        ['$base/one.png', '$base/absent.png'],
        ['$base/two.png', '$base/three.png'],
      ]);
      final raw = Uint8List.fromList([0, 1, ..._png]);
      Future<void> save(int chapter, int image, Uint8List bytes) async {
        expect(
          await cache.saveOfflineIllustration(
            id,
            chapters[chapter].itemId,
            images[chapter][image],
            bytes,
          ),
          isTrue,
        );
      }

      await sources.upsertAll([
        source.copyWith(
          ruleContent: const LegadoContentRule(
            content: '#content@html',
            extraFields: {'imageDecode': 'result.subarray(2)'},
          ),
        ),
      ]);
      await save(0, 0, raw);
      await save(1, 0, raw);
      await save(1, 1, raw.sublist(0, 10));
      final damaged = await export();
      expect(damaged.exportedCount, 2);
      expect(damaged.failedChapters.single.title, '画卷');
      expect(
        sink.archives.last.files.where(
          (f) => f.name.startsWith('EPUB/images/'),
        ),
        hasLength(1),
      );
      await save(1, 1, raw);
      await cache.closeForTesting();
      final complete = await export(body: TxtExportBody.reading);
      expect(complete.succeeded, isTrue, reason: complete.message);
      expect(complete.failedChapters, isEmpty);
      expect(complete.exportedCount, 3);
      final archive = sink.archives.last;
      for (final (number, count) in [(1, 1), (2, 2)]) {
        final page = _page(archive, 'text/chapter_0000$number.xhtml');
        final tags = page.findAllElements('img').toList();
        expect(tags, hasLength(count));
        for (final tag in tags) {
          final src = tag.getAttribute('src')!;
          expect(src, startsWith('../images/'));
          expect(archive.findFile('EPUB/${src.substring(3)}')!.content, _png);
        }
      }
      expect(
        await cache.offlineIllustration(id, chapters[0].itemId, images[0][0]),
        raw,
      );

      // The same URL can have two independent originals within one chapter.
      // Only identical variants may share an embedded file.
      final chapter = chapters.first;
      const url = '$base/one.png';
      const plain = ChapterImage(url: url);
      const scoped = ChapterImage(url: url, referer: '$base/');
      final variant = img.encodePng(img.Image(width: 2, height: 1));
      await cache.write(
        bookId: id,
        chapterId: chapter.itemId,
        title: chapter.title,
        text: ChapterContent(
          blocks: const [plain, scoped, scoped],
        ).toCacheText(),
        pinned: true,
      );
      for (final (image, bytes) in [(plain, _png), (scoped, variant)]) {
        expect(
          await cache.saveOfflineIllustration(
            id,
            chapter.itemId,
            image.cacheKey,
            Uint8List.fromList([0, 1, ...bytes]),
          ),
          isTrue,
        );
      }
      await sources.upsertAll([
        source.copyWith(
          ruleContent: const LegadoContentRule(
            content: '#content@html',
            extraFields: {
              'imageDecode': 'src === "$url" ? result.subarray(2) : result',
            },
          ),
        ),
      ]);
      final scopedResult = await export(
        range: const BookExportRange.custom(start: 1, end: 1),
        body: TxtExportBody.reading,
      );
      expect(scopedResult.succeeded, isTrue, reason: scopedResult.message);
      final scopedArchive = sink.archives.last;
      final paths = _page(scopedArchive, 'text/chapter_00001.xhtml')
          .findAllElements('img')
          .map((image) => image.getAttribute('src')!)
          .toList();
      expect(paths, hasLength(3));
      expect(paths[0], isNot(paths[1]));
      expect(paths[1], paths[2]);
      for (final (index, bytes) in [(0, _png), (1, variant)]) {
        expect(
          scopedArchive.findFile('EPUB/${paths[index].substring(3)}')!.content,
          bytes,
        );
      }
      expect(
        requests,
        unorderedEquals(['/toc', '/mixed', '/pictures', '/plain']),
      );
    }, () => client);
  });
}
