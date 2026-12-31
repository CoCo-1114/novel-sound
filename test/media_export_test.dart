import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/services/audio_download_store.dart';
import 'package:fqapp/services/cached_library.dart';
import 'package:fqapp/services/cenc_media_decryptor.dart';
import 'package:fqapp/services/chapter_cache_store.dart';
import 'package:fqapp/services/comic_download_store.dart';
import 'package:fqapp/services/comic_downloads.dart';
import 'package:fqapp/services/desktop_media.dart';
import 'package:fqapp/services/drama_download_store.dart';
import 'package:fqapp/services/export_directory_preferences.dart';
import 'package:fqapp/services/media_export.dart';
import 'package:fqapp/services/media_file_check.dart';
import 'package:fqapp/widgets/book_export_dialog.dart';
import 'package:hive_ce/hive.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path/path.dart' as p;

class _FakeCencDecryptor implements CencMediaDecryptor {
  _FakeCencDecryptor(this.plainBytes, {this.failure});

  final List<int> plainBytes;
  final FormatException? failure;
  final List<String> keys = [];
  final List<File> sources = [];
  int calls = 0;
  bool cleaned = true;
  Directory? lastStage;

  @override
  Future<DecryptedMedia?> decrypt(
    File source, {
    required String keyHex,
    required bool Function() stopped,
  }) async {
    calls++;
    keys.add(keyHex);
    sources.add(source);
    if (failure != null) throw failure!;
    if (stopped()) return null;
    final stage = Directory.systemTemp.createTempSync('media-export-test-');
    final plain = File(p.join(stage.path, p.basename(source.path)))
      ..writeAsBytesSync(plainBytes);
    lastStage = stage;
    cleaned = false;
    return DecryptedMedia(
      file: plain,
      bytes: plainBytes.length,
      cleanup: () async {
        if (stage.existsSync()) stage.deleteSync(recursive: true);
        cleaned = true;
      },
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late CachedLibrary library;
  late ExportDirectorySelection destination;
  final png = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
  );
  // Short solid-colour and sine-wave samples generated with FFmpeg.
  final videoBytes = File('test/fixtures/export-video.mp4').readAsBytesSync();
  final cencVideoBytes = File(
    'test/fixtures/export-video-cenc.mp4',
  ).readAsBytesSync();
  final audioBytes = File('test/fixtures/export-audio.m4a').readAsBytesSync();
  const cencKey = '00112233445566778899aabbccddeeff';
  MediaItem item(String kind) => MediaItem(
    id: kind,
    title: '测试/$kind',
    kind: kind,
    author: '',
    cover: '',
    badge: '',
    ep: '',
  );
  Chapter chapter(String id) => Chapter(itemId: id, title: id, volumeName: '');

  setUp(() async {
    root = await Directory.systemTemp.createTemp('media-export-test');
    Hive.init(root.path);
    library = CachedLibrary(
      novels: ChapterCacheStore(),
      videos: HiveDramaDownloadStore(directoryResolver: () async => root),
      audio: HiveAudioDownloadStore(directoryResolver: () async => root),
      comics: ComicDownloads(
        store: ComicDownloadStore(directoryResolver: () async => root),
      ),
      videoKinds: () => {},
    );
    destination = ExportDirectorySelection(uri: p.join(root.path, 'out'));
  });
  tearDown(() async {
    await Hive.close();
    await root.delete(recursive: true);
  });
  Future<MediaExportResult> run(
    MediaItem source, {
    CachedContent? cached,
    ComicExportFormat format = ComicExportFormat.cbz,
    bool Function()? stop,
    CencMediaDecryptor? decryptor,
  }) =>
      MediaExporter(library, destination, format, decryptor: decryptor).export(
        (item: source, cached: cached),
        stopped: stop ?? () => false,
        progress: (_) {},
      );

  Future<void> addVideo(
    String kind, {
    bool encryptedFirst = false,
    String? firstKeyHex,
  }) async {
    final first = chapter('${kind}1');
    final second = chapter('${kind}2');
    await library.videos.ensureCatalogue(
      CachedDrama(
        id: kind,
        kind: kind,
        title: kind,
        cover: '',
        episodes: [first, second],
      ),
    );
    for (final (index, ch) in [first, second].indexed) {
      final file = File(
        p.join((await library.videos.directory()).path, '${ch.itemId}.mp4'),
      );
      final encrypted = encryptedFirst && index == 0;
      final payload = encrypted ? cencVideoBytes : videoBytes;
      await file.writeAsBytes(payload);
      final keyHex = encrypted ? (firstKeyHex ?? cencKey) : '';
      await library.videos.saveEpisode(
        CachedEpisode(
          seriesId: kind,
          itemId: ch.itemId,
          title: ch.title,
          index: index,
          keyHex: keyHex,
          height: 720,
          variantName: '',
          bytes: payload.length,
          filePath: file.path,
          cachedAt: 1,
        ),
      );
    }
  }

  for (final kind in ['video', 'manju']) {
    test('$kind 书架按剧集 ID 找到缓存，加密集解密导出，重名不覆盖', () async {
      final fake = _FakeCencDecryptor(videoBytes);
      await addVideo(kind, encryptedFirst: true);
      final source = item(kind).copyWith(id: 'episode', seriesId: kind);
      final result = await run(source, decryptor: fake);
      expect(result.failures, isEmpty);
      expect(result.paths, hasLength(2));
      expect(result.paths.first, endsWith('第0001集_${kind}1.mp4'));
      expect(result.paths.last, endsWith('第0002集_${kind}2.mp4'));
      expect(await File(result.paths.first).readAsBytes(), videoBytes);
      expect(await File(result.paths.last).readAsBytes(), videoBytes);
      expect(fake.calls, 1);
      expect(fake.keys.single, cencKey);
      expect(fake.cleaned, isTrue);
      final encrypted = await library.videos.episode('${kind}1');
      expect(await File(encrypted!.filePath).readAsBytes(), cencVideoBytes);
      final duplicate = await run(source, decryptor: fake);
      expect(duplicate.paths.first, endsWith(' (2).mp4'));
      final entry = (await library.load()).entries.single;
      final next = await run(entry.item, cached: entry, decryptor: fake);
      expect(next.paths.first, isNot(result.paths.first));
      expect(await File(next.paths.first).readAsBytes(), videoBytes);
      expect(fake.calls, 3);
    });
  }

  test('旧书架用 video 保存的漫剧按剧集 ID 匹配，其他来源同名 ID 不混用', () async {
    final fake = _FakeCencDecryptor(videoBytes);
    await addVideo('manju', encryptedFirst: true);
    final legacy = item('video').copyWith(seriesId: 'manju');
    final result = await run(legacy, decryptor: fake);
    expect(result.paths, hasLength(2));
    expect(result.paths.last, endsWith('第0002集_manju2.mp4'));
    expect((await run(legacy.copyWith(source: 'other'))).saved, isFalse);
  });

  test('听书书架导出全部音色，下载管理只导出所选音色', () async {
    for (final tone in ['a', 'b']) {
      final file = File(
        p.join((await library.audio.directory()).path, 'voice__$tone.m4a'),
      );
      await file.writeAsBytes(audioBytes);
      await library.audio.ensureBook(
        CachedAudioBook(
          bookId: 'audio',
          title: '音频',
          cover: '',
          toneId: tone,
          chapters: [chapter('one'), chapter('voice')],
        ),
      );
      await library.audio.saveChapter(
        CachedAudioChapter(
          bookId: 'audio',
          itemId: 'voice',
          toneId: tone,
          title: 'voice',
          index: 1,
          keyHex: '',
          bytes: audioBytes.length,
          filePath: file.path,
          cachedAt: 1,
        ),
      );
    }
    final result = await run(item('audio'));
    expect(result.paths, hasLength(2));
    final entry = (await library.load()).entries.firstWhere(
      (e) => e.toneId == 'b',
    );
    final one = await run(entry.item, cached: entry);
    expect(one.paths.single, contains('音色b_第0002章'));
    expect(await File(one.paths.single).readAsBytes(), audioBytes);
  });

  test('漫画打包按完整话和页码排序，可另存原图，不串书源', () async {
    final source = item('manga');
    final store = library.comics.store;
    await store.saveCatalogue(source, [chapter('x'), chapter('y')]);
    for (final id in ['x', 'y']) {
      final pages = await store.chapter(source, id);
      await pages.prepare(2, 'v');
      await pages.put(0, png);
      if (id == 'y') await pages.put(1, png);
    }
    for (final format in [ComicExportFormat.cbz, ComicExportFormat.zip]) {
      final result = await run(source, format: format);
      expect(result.failures, isEmpty);
      expect(result.paths.single, endsWith('.${format.name}'));
      final archive = ZipDecoder().decodeBytes(
        await File(result.paths.single).readAsBytes(),
        verify: true,
      );
      expect(archive.files.map((f) => f.name), [
        '第0002话/0001.png',
        '第0002话/0002.png',
      ]);
      expect(archive.files.first.content, png);
    }
    final images = await run(source, format: ComicExportFormat.images);
    expect(images.paths, hasLength(2));
    expect(p.basename(p.dirname(images.paths.first)), '测试_manga');
    expect(await File(images.paths.last).readAsBytes(), png);
    expect((await run(source.copyWith(source: 'other'))).saved, isFalse);
    expect((await run(source, stop: () => true)).saved, isFalse);
  });

  test('图片文件夹区分同名漫画，分享只传作品目录', () async {
    final store = library.comics.store;
    final names = <String>[];
    for (final id in ['one', 'two']) {
      final comic = item('manga').copyWith(id: id, title: '同名');
      await store.saveCatalogue(comic, [chapter('x')]);
      final pages = await store.chapter(comic, 'x');
      await pages.prepare(2, 'v');
      await pages.put(0, png);
      await pages.put(1, png);
      final images = await run(comic, format: ComicExportFormat.images);
      expect(images.paths, hasLength(2));
      final folder = MediaExporter.sharePaths(
        images.paths,
        folder: true,
      ).single;
      expect(images.paths.map(p.dirname).toSet(), {folder});
      expect(Directory(folder).listSync(), hasLength(2));
      names.add(p.basename(folder));
    }
    expect(names, ['同名', '同名 (2)']);
  });

  test('听书缺少目录时仍按原缓存序号命名', () async {
    final file = File(
      p.join((await library.audio.directory()).path, 'voice__a.m4a'),
    );
    await file.writeAsBytes(audioBytes);
    await library.audio.saveChapter(
      CachedAudioChapter(
        bookId: 'audio',
        itemId: 'voice',
        toneId: 'a',
        title: '第五十章',
        index: 49,
        keyHex: '',
        bytes: audioBytes.length,
        filePath: file.path,
        cachedAt: 1,
      ),
    );
    final result = await run(item('audio'));
    expect(result.paths.single, endsWith('第0050章_第五十章.m4a'));
  });

  test('拒绝空容器、截断文件和错误轨道', () async {
    final file = File(p.join(root.path, 'broken.mp4'));
    for (final bytes in [
      [0, 0, 0, 16, ...ascii.encode('ftypisom0000')],
      videoBytes.sublist(0, videoBytes.length - 1),
      audioBytes,
    ]) {
      await file.writeAsBytes(bytes);
      await expectLater(
        checkedMediaExtension(file, audio: false),
        throwsFormatException,
      );
    }
    await file.writeAsBytes([0, 0, 0, 16, ...ascii.encode('ftypM4A 0000')]);
    await expectLater(
      checkedMediaExtension(file, audio: true),
      throwsFormatException,
    );
  });

  test('加密短剧预检可导出且不写文件，导出时解密并保留加密缓存', () async {
    final fake = _FakeCencDecryptor(videoBytes);
    await addVideo('video', encryptedFirst: true);
    final both = (await library.load()).entries.single;
    final exporter = MediaExporter(
      library,
      destination,
      ComicExportFormat.cbz,
      decryptor: fake,
    );
    final onlyEncrypted = CachedContent(
      item: both.item,
      chapters: both.chapters,
      cachedIds: {'video1'},
      bytes: cencVideoBytes.length,
    );
    final blocked = await exporter.inspect((
      item: both.item,
      cached: onlyEncrypted,
    ), stopped: () => false);
    expect(blocked.canExport, isTrue);
    expect(blocked.available, 1);
    expect(blocked.encrypted, 1);
    expect(blocked.problem, isNull);
    expect(fake.calls, 0);
    final check = await exporter.inspect((
      item: both.item,
      cached: null,
    ), stopped: () => false);
    expect(check.available, 2);
    expect(check.encrypted, 1);
    expect(check.summary, '可导出 2 集 · 含加密 1 集');
    expect(Directory(destination.uri!).existsSync(), isFalse);
    final result = await run(both.item, cached: both, decryptor: fake);
    expect(result.failures, isEmpty);
    expect(result.paths, hasLength(2));
    expect(fake.calls, 1);
    final encrypted = await library.videos.episode('video1');
    expect(await File(encrypted!.filePath).readAsBytes(), cencVideoBytes);
    expect(Directory(destination.uri!).existsSync(), isTrue);
  });

  test('密钥无效、解密失败、加密缓存损坏和停止导出时不留下明文', () async {
    await addVideo('video', encryptedFirst: true, firstKeyHex: 'invalid-key');
    final both = (await library.load()).entries.single;
    final onlyEncrypted = CachedContent(
      item: both.item,
      chapters: both.chapters,
      cachedIds: {'video1'},
      bytes: cencVideoBytes.length,
    );
    final fake = _FakeCencDecryptor(videoBytes);
    final exporter = MediaExporter(
      library,
      destination,
      ComicExportFormat.cbz,
      decryptor: fake,
    );
    final invalid = await exporter.inspect((
      item: both.item,
      cached: onlyEncrypted,
    ), stopped: () => false);
    expect(invalid.canExport, isFalse);
    expect(invalid.problem, contains('加密密钥无效'));
    final invalidResult = await run(
      both.item,
      cached: onlyEncrypted,
      decryptor: fake,
    );
    expect(invalidResult.saved, isFalse);
    expect(invalidResult.failures.single, contains('加密密钥无效'));
    expect(fake.calls, 0);

    await addVideo('manju', encryptedFirst: true);
    final manju = (await library.load()).entries.firstWhere(
      (entry) => entry.item.kind == 'manju',
    );
    final manjuOnly = CachedContent(
      item: manju.item,
      chapters: manju.chapters,
      cachedIds: {'manju1'},
      bytes: cencVideoBytes.length,
    );
    final failed = await run(
      manju.item,
      cached: manjuOnly,
      decryptor: _FakeCencDecryptor(
        videoBytes,
        failure: const FormatException('无法解密该加密内容'),
      ),
    );
    expect(failed.saved, isFalse);
    expect(failed.failures.single, contains('无法解密该加密内容'));
    expect(Directory(destination.uri!).existsSync(), isFalse);

    final file = File((await library.videos.episode('manju1'))!.filePath);
    await file.writeAsBytes([
      ...cencVideoBytes.take(16),
      ...List.filled(cencVideoBytes.length - 16, 0),
    ]);
    final corrupt = await run(manju.item, cached: manjuOnly, decryptor: fake);
    expect(corrupt.saved, isFalse);
    expect(corrupt.failures.single, isNotEmpty);
    expect(fake.calls, 0);

    final stopped = await run(
      both.item,
      cached: onlyEncrypted,
      decryptor: fake,
      stop: () => true,
    );
    expect(stopped.saved, isFalse);
    expect(fake.calls, 0);
    expect(Directory(destination.uri!).existsSync(), isFalse);
  });

  test(
    '真实 CENC 核心解密测试样例后输出可播放的明文 MP4',
    () async {
      await addVideo('video', encryptedFirst: true);
      final result = await run(
        item('video').copyWith(id: 'episode', seriesId: 'video'),
      );
      expect(result.failures, isEmpty);
      final output = File(result.paths.first).readAsBytesSync();
      expect(output.length, cencVideoBytes.length);
      expect(output, isNot(cencVideoBytes));
      expect(
        sha256.convert(output).toString(),
        '22f19462034703433f905baa0f396f9c535a17189bd16e4b6de768a51ec0cf78',
      );
      final encrypted = await library.videos.episode('video1');
      expect(await File(encrypted!.filePath).readAsBytes(), cencVideoBytes);
    },
    skip: () {
      if (!Platform.isWindows) return 'Prebuilt Windows media core is required';
      try {
        final path = desktopMediaLibraryPath();
        return path != null && File(path).existsSync()
            ? false
            : 'Prebuilt Windows media core is unavailable';
      } catch (_) {
        return 'Prebuilt Windows media core is unavailable';
      }
    }(),
  );

  testWidgets('macOS 媒体批次需要用户选择目录，取消选取不能开始保存', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    try {
      SharedPreferences.setMockInitialValues({});
      final prefs = ExportDirectoryPreferences.instance;
      prefs.resetForTest();
      addTearDown(prefs.resetForTest);
      await prefs.setCustomDirectory(uri: '/old', displayPath: '/old');
      late CachedContent entry;
      await tester.runAsync(() async {
        await addVideo('video');
        entry = (await library.load()).entries.single;
      });
      var calls = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showBatchBookExportFlow(
                  context,
                  books: const [],
                  library: library,
                  media: [(item: entry.item, cached: entry)],
                  hooks: BookExportFlowHooks(
                    directoryPicker: () async =>
                        ++calls == 1 ? null : destination,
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
      for (
        var i = 0;
        i < 150 && find.text('正在检测…').evaluate().isNotEmpty;
        i++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 30));
      }
      final start = find.byKey(const Key('export_start_button'));
      expect(find.text('请为本次导出选择一个可写文件夹'), findsOneWidget);
      expect(tester.widget<FilledButton>(start).onPressed, isNull);
      for (var n = 0; n < 2; n++) {
        await tester.tap(find.byKey(const Key('export_pick_directory')));
        await tester.pumpAndSettle();
        expect(
          tester.widget<FilledButton>(start).onPressed,
          n == 0 ? isNull : isNotNull,
        );
      }
      expect(prefs.value.uri, '/old');
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('跨类型导出队列在无缓存和部分失败后继续，并显示各项结果', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = ExportDirectoryPreferences.instance;
    prefs.resetForTest();
    addTearDown(prefs.resetForTest);
    await prefs.setCustomDirectory(
      uri: destination.uri!,
      displayPath: destination.uri!,
    );
    final fake = _FakeCencDecryptor(videoBytes);
    late List<CachedContent> entries;
    await tester.runAsync(() async {
      await addVideo('video', encryptedFirst: true);
      await addVideo('manju', encryptedFirst: true);
      final comic = item('manga');
      await library.comics.store.saveCatalogue(comic, [chapter('x')]);
      final pages = await library.comics.store.chapter(comic, 'x');
      await pages.prepare(1, 'v');
      await pages.put(0, png);
      entries = (await library.load()).entries;
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showBatchBookExportFlow(
                context,
                books: const [],
                library: library,
                media: [
                  (
                    item: item('audio'),
                    cached: CachedContent(
                      item: item('audio'),
                      chapters: const [],
                      cachedIds: const {},
                      bytes: 0,
                    ),
                  ),
                  for (final entry in entries)
                    (item: entry.item, cached: entry),
                ],
                hooks: BookExportFlowHooks(mediaDecryptor: fake),
              ),
              child: const Text('导出'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('导出'));
    await tester.pumpAndSettle();
    for (var i = 0; i < 300 && find.text('正在检测…').evaluate().isNotEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 15)),
      );
      await tester.pump(const Duration(milliseconds: 30));
    }
    expect(find.text('可导出 3 项 · 将跳过 1 项'), findsOneWidget);
    expect(find.text('2 集为加密内容，导出时将自动解密'), findsOneWidget);
    await tester.tap(find.text('明细'));
    await tester.pumpAndSettle();
    expect(find.textContaining('暂无完整缓存'), findsOneWidget);
    expect(find.textContaining('可导出 2 集 · 含加密 1 集'), findsNWidgets(2));
    await tester.tap(find.byKey(const Key('export_start_button')));
    for (var i = 0; i < 900 && find.text('批量导出完成').evaluate().isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(find.text('成功 3 项 · 失败 0 项 · 已跳过 1 项'), findsOneWidget);
    expect(fake.calls, 2);
    expect(fake.cleaned, isTrue);
    final names = Directory(
      destination.uri!,
    ).listSync().map((f) => p.extension(f.path));
    expect(names, unorderedEquals(['.mp4', '.mp4', '.mp4', '.mp4', '.cbz']));
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
  });
}
