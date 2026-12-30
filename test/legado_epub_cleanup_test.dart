import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xml/xml.dart';

import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/models/text_replacement_rule.dart';
import 'package:fqapp/services/book_epub_export.dart';
import 'package:fqapp/services/book_export_service.dart';
import 'package:fqapp/services/book_txt_export.dart';
import 'package:fqapp/services/chapter_cache_store.dart';
import 'package:fqapp/services/export_directory_preferences.dart';
import 'package:fqapp/services/imported_book_store.dart';
import 'package:fqapp/services/text_replacement_store.dart';
import 'package:fqapp/widgets/book_export_dialog.dart';

class _DiskSink implements EpubSink {
  _DiskSink(this.file);
  final File file;

  @override
  Future<ExportTarget> saveEpub({
    required String fileName,
    required Uint8List bytes,
  }) async {
    await file.writeAsBytes(bytes, flush: true);
    return ExportTarget(path: file.path, isPublic: false);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final item = MediaItem(
    id: 'legado:export:book',
    title: '山河录',
    author: '远山',
    kind: 'book',
    source: 'legado_export',
    cover: '',
    badge: '',
    ep: '',
  );
  final chapters = [
    Chapter(itemId: '1', title: '序章', volumeName: ''),
    Chapter(itemId: '2', title: '初见', volumeName: '上卷 & 春'),
    Chapter(itemId: '3', title: '归途', volumeName: '上卷 & 春'),
    Chapter(itemId: '4', title: '尾声', volumeName: '下卷'),
  ];
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ExportDirectoryPreferences.instance.resetForTest();
  });

  test('从社区书籍缓存导出原文与阅读版 EPUB，校验两套目录、分卷和正文，重开缓存仍为原文', () async {
    final root = await Directory.systemTemp.createTemp('epub-cleanup-');
    Hive.init(root.path);
    final disk = ChapterCacheStore.instance;
    addTearDown(() async {
      await disk.closeForTesting();
      await Hive.close();
      await root.delete(recursive: true);
    });
    await TextReplacementStore.instance.save(
      enabled: true,
      rules: const [
        TextReplacementRule(
          id: 'clean',
          pattern: '旧词',
          replacement: '新词',
          scope: '山河录',
        ),
        TextReplacementRule(
          id: 'other',
          pattern: '风起',
          replacement: '误替换',
          scope: '另一本书',
        ),
      ],
    );
    await disk.saveBook(
      CachedBook(id: item.id, title: item.title, chapters: chapters),
    );
    for (final c in chapters) {
      await disk.write(
        bookId: item.id,
        chapterId: c.itemId,
        title: c.title,
        text: '旧词，风起${c.itemId}。',
        pinned: true,
      );
    }
    final catalog = await BookExportSourceResolver.loadCatalog(item: item);
    expect(catalog.offlineFallback, isTrue);
    for (final body in TxtExportBody.values) {
      final file = File('${root.path}/${body.name}.epub');
      final runner = BookExportRunner(epubSinkFactory: (_) => _DiskSink(file));
      addTearDown(runner.dispose);
      final result = await runner.run(
        catalog: catalog,
        format: BookExportFormat.epub,
        range: const BookExportRange.all(),
        directory: ExportDirectorySelection.defaultDirectory,
        txtOptions: TxtExportOptions(body: body),
      );
      expect(result.succeeded, isTrue, reason: result.message);
      expect(result.exportedCount, chapters.length);
      final bytes = await file.readAsBytes();
      final archive = ZipDecoder().decodeBytes(bytes, verify: true);
      XmlDocument read(String path) => XmlDocument.parse(
        utf8.decode(archive.findFile('EPUB/$path')!.content),
      );
      final nav = read('nav.xhtml');
      expect(nav.findAllElements('span').map((e) => e.innerText), [
        '上卷 & 春',
        '下卷',
      ]);
      expect(
        nav.findAllElements('a').map((e) => e.innerText),
        chapters.map((c) => c.title),
      );
      final ncx = read('toc.ncx');
      final top = ncx
          .findAllElements('navMap')
          .single
          .findElements('navPoint')
          .toList();
      expect(top, hasLength(3));
      expect(top[1].findElements('navLabel').single.innerText, '上卷 & 春');
      expect(top[1].findElements('navPoint'), hasLength(2));
      expect(top[2].findElements('navPoint'), hasLength(1));
      final parsed = parseImportedBookBytes(
        fileName: result.fileName!,
        bytes: bytes,
      );
      expect(parsed.title, item.title);
      expect(parsed.author, item.author);
      expect(parsed.chapters.map((c) => c.title), chapters.map((c) => c.title));
      expect(parsed.epub!.navigation[1].children.map((n) => n.label), [
        '初见',
        '归途',
      ]);
      final word = body == TxtExportBody.original ? '旧词' : '新词';
      for (final (i, chapter) in chapters.indexed) {
        final page = read('text/chapter_0000${i + 1}.xhtml');
        expect(page.findAllElements('h1').single.innerText, chapter.title);
        expect(
          page.findAllElements('p').single.innerText,
          '$word，风起${chapter.itemId}。',
        );
        expect(parsed.chapters[i].text, contains('$word，风起${chapter.itemId}。'));
      }
    }
    await disk.closeForTesting();
    for (final c in chapters) {
      expect(
        await disk.read(bookId: item.id, chapterId: c.itemId),
        '旧词，风起${c.itemId}。',
      );
    }
  });

  testWidgets('EPUB 可单独选阅读正文，隐藏 TXT 编码设置', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showBookExportFlow(
                context,
                item: item,
                hooks: BookExportFlowHooks(
                  defaultDirectoryLoader: () async => 'Downloads',
                  catalogLoader: () async => BookExportCatalog(
                    readerId: item.id,
                    title: item.title,
                    author: item.author,
                    cover: '',
                    chapters: chapters,
                    cachedChapterIds: const {},
                    isLocal: false,
                    offlineFallback: false,
                    chapterLoader: (_, _) async => '正文',
                  ),
                ),
              ),
              child: const Text('导出'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('导出'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('export_format_epub')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('export_epub_advanced_toggle')));
    await tester.pumpAndSettle();
    expect(find.text('编码格式'), findsNothing);
    expect(find.text('原文'), findsOneWidget);
    final reading = find.text('阅读正文（应用净化规则）');
    await tester.ensureVisible(reading);
    await tester.tap(reading);
    await tester.pumpAndSettle();
    expect(find.text('EPUB 正文：阅读正文'), findsOneWidget);
    Navigator.of(tester.element(reading)).pop();
    await tester.pumpAndSettle();
  });
}
