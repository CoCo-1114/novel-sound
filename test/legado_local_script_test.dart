import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/api_client.dart' show EmptyChapterException;
import 'package:fqapp/services/book_cover_preferences.dart';
import 'package:fqapp/services/chapter_cache_store.dart';
import 'package:fqapp/services/chapter_download.dart';
import 'package:fqapp/services/chapter_text_formatter.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_cache_batch.dart';
import 'package:fqapp/services/legado_cache_queue.dart';
import 'package:fqapp/services/legado_local_script.dart';
import 'package:fqapp/services/legado_reader_bridge.dart';
import 'package:fqapp/services/legado_reader_catalogue.dart';
import 'package:fqapp/services/legado_source_editor.dart';
import 'package:fqapp/services/legado_source_probe.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:fqapp/services/legado_switch.dart';
import 'package:fqapp/services/poster_cache.dart';
import 'package:fqapp/services/reader_preferences.dart';
import 'package:fqapp/services/reader_source_anchor.dart';
import 'package:fqapp/services/resume_settings.dart';
import 'package:fqapp/services/shelf_store.dart';
import 'package:fqapp/widgets/home/home_media_card.dart';
import 'package:fqapp/widgets/home/home_reading_row.dart';
import 'package:fqapp/widgets/home/resume_card.dart';
import 'package:fqapp/widgets/legado_cache_sheet.dart';
import 'package:fqapp/widgets/reader/legado_image_provider.dart';
import 'package:fqapp/widgets/reader/reader_chapter_layout.dart';
import 'package:fqapp/widgets/reader/reader_classic_more_sheet.dart';
import 'package:fqapp/widgets/reader/reader_downloaded_illustration.dart';
import 'package:fqapp/widgets/reader/reader_illustration.dart';
import 'package:fqapp/widgets/shelf/shelf_cover_image.dart';

const _origin = 'https://source.example.test';
const _url = 'https://images.example.test/1.png';
const _book = LegadoBookItem(
  sourceUrl: _origin,
  sourceName: '插图书站',
  name: '山河',
  author: '林一',
  bookUrl: '$_origin/book',
  coverUrl: _url,
);
const _callback = '''
  if (typeof cookie !== 'undefined' || typeof java.ajax !== 'undefined' ||
      typeof java.getLoginInfo !== 'undefined' || result !== null ||
      typeof book.content !== 'undefined') throw new Error("unexpected");
  java.toast(event + "/" + book.name + "/" + (chapter ? chapter.title : "无章节"));
''';
LegadoBookSource _source({
  bool listen = true,
  bool button = true,
  String style = 'SINGLE',
  String callback = _callback,
  String decode = 'result.subarray(2)',
}) => LegadoSourceDraft.parse(
  jsonEncode({
    'bookSourceName': '插图书站',
    'bookSourceUrl': _origin,
    'eventListener': listen,
    'customButton': button,
    'coverDecodeJs': 'src === "$_url" ? result.subarray(1) : null',
    'ruleContent': {
      'content': '#content@html',
      'nextContentUrl': '.next@href',
      'replaceRegex': '##去掉此段##',
      'imageStyle': style,
      'imageDecode': decode,
      'callBackJs': callback,
    },
  }),
).source();

final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAAAXNSR0IArs4c6QAAAARnQU1B'
  'AACxjwv8YQUAAAAJcEhZcwAADsMAAA7DAcdvqGQAAAANSURBVBhXYzhRpfAfAAXSAmJvIf/r'
  'AAAAAElFTkSuQmCC',
);

const _chapter = LegadoChapterItem(
  index: 0,
  title: '第一章',
  url: '$_origin/pages/one',
);

LegadoBookService _service(
  List<String> requests, {
  String first = '/picture',
}) => LegadoBookService(
  tocCacheDirectoryProvider: () async => null,
  client: MockClient((request) async {
    requests.add(request.url.path);
    final html = switch (request.url.path) {
      '/search' => '<a href="/book">山河</a>',
      '/book' => '<h1>山河</h1><span>林一</span><a class="toc" href="/toc">目录</a>',
      '/toc' => '<a class="chapter" href="$first">第一章</a>',
      '/renamed-picture' =>
        '<h1>画卷</h1><div id="content"><p>画卷</p><img src="/missing.png"></div>',
      '/title-picture' =>
        '<div id="content"><p>第一章</p><img src="/missing.png"></div>',
      '/pages/one' =>
        '<article id="content"><p>去掉此段</p><p>开头 &amp; 引言</p>'
            '<img data-src="$_url" src="/placeholder" alt="插图" width="240" height="180">'
            '<p>上文<img src="/nested.png">下文</p>'
            '<img src="file:///private.png"><img src="epub-resource:/untrusted">'
            '<img src="https://name@example.test/private.png">'
            '<img src="javascript:void(0)"><img src="data:image/png;base64,0">'
            '<script>var s = \'<img src="/script.png">\'</script></article>'
            '<a class="next" href="/second/page">下一页</a>',
      '/second/page' =>
        '<article id="content"><img src="picture.png" width="NaN">'
            '<p>结尾</p></article>',
      '/notice' => '<div id="content"><img src="$_url">请先登录后再阅读。</div>',
      '/plain' => '<div id="content"><p>普通段落</p><p>第二段落</p></div>',
      '/picture' => '<div id="content"><img src="$_url"></div>',
      _ => throw StateError('Unexpected request'),
    };
    return http.Response.bytes(
      utf8.encode(html),
      200,
      headers: {'content-type': 'text/html; charset=utf-8'},
    );
  }),
);

class _OfflineCache extends ChapterCacheStore {
  final bytes = Uint8List.fromList([0, 1, ..._png]);
  @override
  Future<Set<String>> cachedChapterIds(String bookId) async => {};

  @override
  Future<Uint8List?> offlineIllustration(
    String bookId,
    String chapterId,
    String url,
  ) async => bytes;
}

class _RetryCache extends ChapterCacheStore {
  _RetryCache(this.bytes);
  Uint8List? bytes;
  int reads = 0;

  @override
  Future<Uint8List?> offlineIllustration(
    String bookId,
    String chapterId,
    String url,
  ) async {
    reads++;
    return bytes;
  }

  @override
  Future<bool> removeOfflineIllustration(
    String bookId,
    String chapterId,
    String url,
  ) async {
    bytes = null;
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final store = LegadoSourceStore.instance;
  final id = _book.scopedBookId;
  LegadoLocalScript local() => LegadoLocalScript.forBook(id)!;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    store.resetForTest();
    await store.upsertAll([_source()]);
  });

  test('书源各字段导入、编辑、导出和重载后不丢失', () async {
    final draft = LegadoSourceDraft(store.sources.single.toJson());
    draft.set('请求', 'customButton', false);
    draft.set('正文', 'imageStyle', 'TEXT');
    draft.set('正文', 'imageDecode', 'result');
    final source = LegadoSourceDraft.parse(draft.pretty()).source();
    await store.upsertAll([source]);
    store.resetForTest();
    await store.init();
    final reread = store.sources.single;
    expect(reread.extraFields['eventListener'], isTrue);
    expect(reread.extraFields['customButton'], isFalse);
    expect(reread.extraFields['coverDecodeJs'], contains('src'));
    expect(reread.ruleContent?.extraFields['imageDecode'], 'result');
    expect(reread.ruleContent?.extraFields['callBackJs'], _callback);
    expect(local().style, LegadoImageStyle.text);
    expect(local().hasButton, isFalse);
  });

  test('回调只接收本书元数据，监听开关和按钮开关独立，禁用后旧回调不执行', () async {
    final listener = local();
    expect(listener.hasButton, isTrue);
    expect(LegadoLocalScript.forBook('local:book'), isNull);
    expect(LegadoLocalScript.forBook('legado:invalid:1234'), isNull);
    for (final event in LegadoBookEvent.values) {
      final message = await listener.dispatch(
        event,
        title: _book.name,
        chapterTitle: '第一章',
        chapterIndex: 0,
      );
      expect(message, '${event.name}/山河/第一章');
    }
    await store.upsertAll([_source(button: false)]);
    expect(local().hasButton, isFalse);
    expect(
      await local().dispatch(LegadoBookEvent.addBookShelf, title: '山河'),
      'addBookShelf/山河/无章节',
    );
    expect(
      await local().dispatch(LegadoBookEvent.clickCustomButton, title: '山河'),
      isNull,
    );
    await store.upsertAll([_source(listen: false)]);
    expect(local().hasButton, isFalse);
    expect(
      await local().dispatch(LegadoBookEvent.startRead, title: '山河'),
      isNull,
    );
    await store.setEnabled(_origin, false);
    expect(LegadoLocalScript.forBook(id), isNull);
    expect(
      await listener.dispatch(LegadoBookEvent.clickCustomButton, title: '山河'),
      isNull,
    );
  });

  test('本地回调不能访问网络，失败不打断阅读，不泄露脚本异常', () async {
    await store.upsertAll([
      _source(callback: 'java.ajax("https://example.test/private")'),
    ]);
    expect(
      await local().dispatch(LegadoBookEvent.saveRead, title: '本书'),
      isNull,
    );
    expect(
      await local().dispatch(LegadoBookEvent.clickCustomButton, title: '本书'),
      '书源操作失败，仅支持本地回调脚本',
    );
  });

  test('封面和正文按不同脚本处理字节，非法地址与返回值拒绝，原始缓存不变', () async {
    final scripts = local();
    final cover = scripts.image(_url, cover: true)!;
    final image = scripts.image(_url, cover: false)!;
    expect(cover.cacheKey, isNot(image.cacheKey));
    for (final script in [cover, image]) {
      final provider = legadoImageProvider(script, width: 100, height: 200);
      expect(provider.allowHeifBridge, Platform.isWindows);
    }
    for (final url in [
      'file:///book.png',
      'https://user@example.test/a',
      'data:image/png;base64,0',
      '/local',
    ]) {
      expect(scripts.image(url, cover: true), isNull);
    }
    final bytes = Uint8List.fromList([0, 1, 128, 255]);
    expect(await cover.apply(bytes), [1, 128, 255]);
    expect(await image.apply(bytes), [128, 255]);
    expect(bytes, [0, 1, 128, 255]);
    await store.upsertAll([_source(decode: '[-1, -128, 0, 255]')]);
    expect(await local().image(_url, cover: false)!.apply(bytes), [
      255,
      128,
      0,
      255,
    ]);
    expect(await image.apply(bytes), same(bytes));
    for (final code in [
      '[256]',
      '[-129]',
      '[0.5]',
      '"file:///image.png"',
      '[]',
    ]) {
      await store.upsertAll([_source(decode: code)]);
      await expectLater(
        local().image(_url, cover: false)!.apply(bytes),
        throwsFormatException,
      );
    }
  });

  test('分页图文按响应地址解析，正文替换与图文缓存、换源试读互不污染', () async {
    final requests = <String>[];
    final service = _service(requests);
    addTearDown(service.close);
    final source = store.sources.single;
    final result = await service.content(source, _book, _chapter);
    expect(requests, ['/pages/one', '/second/page']);
    expect(result.paragraphs, ['开头 & 引言', '上文下文', '结尾']);
    expect(result.rawText, '开头 & 引言\n\n上文下文\n\n结尾');
    final catalogue = LegadoReaderCatalogue([_chapter]);
    for (final forCache in [false, true]) {
      final text = await catalogue.load(
        source,
        _book,
        catalogue.chapters.single,
        service,
        forCache: forCache,
      );
      final content = ChapterContent.fromCacheText(text);
      expect(content.legacyText, '开头 & 引言\n上文下文\n结尾');
      expect(content.blocks.map((b) => b.readerText), [
        '开头 & 引言',
        '\uFFFC',
        '上文下文',
        '\uFFFC',
        '\uFFFC',
        '结尾',
      ]);
      expect(content.images.map((i) => i.url), [
        _url,
        '$_origin/nested.png',
        '$_origin/second/picture.png',
      ]);
      expect(content.images.first.alt, '插图');
      expect(content.images.first.aspectRatio, closeTo(4 / 3, 0.001));
      expect(content.images.last.width, isNull);
      final preview = ReaderSourcePreview('第一章', text);
      expect(preview.paragraphs[1], '［插图］');
      expect(
        preview.sourceTextLength,
        ReaderSourceText('第一章', content).sourceTextLength,
      );
    }
    expect(requests, [
      for (var i = 0; i < 3; i++) ...['/pages/one', '/second/page'],
    ]);
  });

  test('合法图片可以独立成章，权限提示仍拦截，纯文本读取格式不变', () async {
    final service = _service([]);
    addTearDown(service.close);
    final source = store.sources.single;
    Future<String> load(String path) async {
      final catalogue = LegadoReaderCatalogue([
        LegadoChapterItem(index: 0, title: '测试', url: '$_origin/$path'),
      ]);
      return catalogue.load(source, _book, catalogue.chapters.single, service);
    }

    expect(await load('plain'), '普通段落\n\n第二段落');
    await expectLater(load('notice'), throwsStateError);
    final picture = ChapterContent.fromCacheText(await load('picture'));
    expect(picture.images.single.url, _url);
    expect(picture.legacyText, isEmpty);
  });

  test('正文规则另取的标题不能让纯图章在重开后变成文字章', () async {
    final api = _service([]);
    addTearDown(api.close);
    final source = _source().copyWith(
      ruleContent: const LegadoContentRule(
        title: 'h1@text',
        content: '#content@html',
      ),
    );
    const chapter = LegadoChapterItem(
      index: 0,
      title: '插画',
      url: '$_origin/renamed-picture',
    );
    final page = await api.content(source, _book, chapter);
    expect(page.title, '画卷');
    expect(page.onlyPictureLinks(chapter.title), isTrue);
    final reopened = ChapterContent.fromCacheText(
      page.readerText(forCache: true),
    );
    expect(reopened.images, hasLength(1));
    expect(reopened.blocks.whereType<ChapterParagraph>(), isEmpty);
  });

  test('纯图与章名加占位图可以打开阅读，不能据链接判定全链通过或确认换源', () async {
    final target = _source().copyWith(
      searchUrl: '/search?q={{key}}',
      ruleSearch: const LegadoSearchRule(
        bookList: 'a',
        name: 'text',
        bookUrl: 'href',
      ),
      ruleBookInfo: const LegadoBookInfoRule(
        name: 'h1@text',
        author: 'span@text',
        tocUrl: '.toc@href',
      ),
      ruleToc: const LegadoTocRule(
        chapterList: 'a.chapter',
        chapterName: 'text',
        chapterUrl: 'href',
      ),
    );
    await store.upsertAll([target]);
    final source = store.sources.single;
    const current = LegadoBookItem(
      sourceUrl: 'https://other.example.test',
      sourceName: '其他书站',
      bookUrl: 'https://other.example.test/book',
      name: '山河',
      author: '林一',
    );
    for (final path in ['/picture', '/title-picture', '/pages/one']) {
      final requests = <String>[];
      final service = _service(requests, first: path);
      addTearDown(service.close);
      final direct = await service.validateSource(source);
      final probe = await LegadoSourceProbe(
        service: _service(requests, first: path),
      ).run(source, const LegadoCheckOptions());
      final preview = LegadoSwitch(service: service).prepare(
        current: current,
        candidate: _book,
        choose: (_, _, index) async => index,
      );
      if (path == '/pages/one') {
        expect(direct.ok, isTrue, reason: direct.message);
        expect(probe.ok, isTrue, reason: probe.message);
        expect((await preview)!.preview.paragraphs, contains('结尾'));
      } else {
        await expectLater(
          preview,
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('插图地址'),
            ),
          ),
        );
        for (final result in [direct, probe]) {
          expect(result.ok, isFalse);
          expect(
            result.issue,
            LegadoCheckIssue.unsupported,
            reason: result.message,
          );
          expect(result.message, contains('尚未验证'));
          expect(result.failedGroups, isEmpty);
        }
        final entry = LegadoChapterItem(
          index: 0,
          title: '第一章',
          url: '$_origin$path',
        );
        final catalogue = LegadoReaderCatalogue([entry]);
        final raw = await catalogue.load(
          source,
          _book,
          catalogue.chapters.single,
          service,
        );
        expect(ChapterContent.fromCacheText(raw).hasImages, isTrue);
        await expectLater(
          LegadoReaderCatalogue.cacheVerifiedChapter(
            _book,
            [entry],
            0,
            raw,
            ChapterCacheStore.instance.writeToken(id),
          ),
          throwsA(isA<EmptyChapterException>()),
        );
      }
      expect(requests.where((url) => url.endsWith('.png')), isEmpty);
    }
  });

  test('旧纯文字缓存仅在选择插图时升级，失败可重试，无图章重启后不再请求', () async {
    final root = await Directory.systemTemp.createTemp('legado-image-upgrade-');
    Hive.init(root.path);
    final cache = ChapterCacheStore.instance;
    final requests = <String>[];
    final images = <String>[];
    final service = _service(requests);
    addTearDown(() async {
      service.close();
      await cache.closeForTesting();
      await Hive.close();
      await root.delete(recursive: true);
    });
    final source = store.sources.single;
    final catalogue = LegadoReaderCatalogue(const [
      _chapter,
      LegadoChapterItem(index: 1, title: '第二章', url: '$_origin/plain'),
    ]);
    final book = catalogue.cachedBook(_book);
    await cache.saveBook(book);
    for (final chapter in book.chapters) {
      await cache.write(
        bookId: id,
        chapterId: chapter.itemId,
        title: chapter.title,
        text: ChapterContent.fromPlainText(
          '旧版正文',
          illustrationsChecked: true,
        ).toCacheText(),
        pinned: true,
      );
    }
    final original = Uint8List.fromList([0, 1, ..._png]);
    MockClient transport() => MockClient((request) async {
      images.add(request.url.path);
      return http.Response.bytes(original, 200);
    });
    var offline = true;
    var placeholder = true;
    var loads = 0;
    final task = ChapterDownload(
      cache: cache,
      book: book,
      canSkipFetchError: canSkipLegadoFetchError,
      loader: (chapter) async {
        loads++;
        if (offline) throw const SocketException('offline');
        if (placeholder) {
          return ChapterContent(
            blocks: [
              ChapterParagraph(chapter.title),
              const ChapterImage(url: _url),
            ],
            imageMarkupChecked: true,
          ).toCacheText();
        }
        return catalogue.load(source, _book, chapter, service, forCache: true);
      },
    );
    addTearDown(task.dispose);
    Future<void> download(bool pictures) => http.runWithClient(
      () => task.start(
        startIndex: 0,
        count: book.chapters.length,
        pin: true,
        includeIllustrations: pictures,
      ),
      transport,
    );
    await download(false);
    expect(loads, 0);
    await download(true);
    expect(loads, 2);
    expect(task.value.incompleteImages, 2);
    final old = await cache.read(bookId: id, chapterId: _chapter.chapterId);
    expect(ChapterContent.fromCacheText(old!).legacyText, '旧版正文');
    offline = false;
    await http.runWithClient(task.retryMissingIllustrations, transport);
    expect(task.value.incompleteImages, 2);
    expect(loads, 4);
    expect(images, isEmpty);
    final kept = await cache.read(bookId: id, chapterId: _chapter.chapterId);
    expect(kept, old);
    placeholder = false;
    await http.runWithClient(task.retryMissingIllustrations, transport);
    expect(task.value.incompleteImages, 0);
    expect(loads, 6);
    expect(requests, unorderedEquals(['/pages/one', '/second/page', '/plain']));
    expect(images, ['/1.png', '/nested.png', '/second/picture.png']);
    await cache.closeForTesting();
    await download(true);
    expect(task.value.isCompleted, isTrue);
    expect(task.value.incompleteImages, 0);
    expect(loads, 6);
    expect(images, hasLength(3));
  });

  test('含图任务重启后继续，验证解码后的图片并持久化原始字节，损坏插图可单独补齐', () async {
    final root = await Directory.systemTemp.createTemp('legado-image-cache-');
    Hive.init(root.path);
    final cache = ChapterCacheStore.instance;
    final queue = LegadoCacheQueue.instance;
    final pages = <String>[];
    final service = _service(pages);
    addTearDown(() async {
      await WholeBookDownload.cancelAndClearAll();
      await queue.closeForTesting();
      service.close();
      await cache.closeForTesting();
      await Hive.close();
      await root.delete(recursive: true);
    });
    const toc = [
      _chapter,
      LegadoChapterItem(index: 1, title: '第二章', url: '$_origin/plain'),
    ];
    final result = await service.content(store.sources.single, _book, _chapter);
    final chapter = _chapter.chapterId;
    expect(
      await LegadoReaderCatalogue.cacheVerifiedChapter(
        _book,
        toc,
        0,
        result.readerText(),
        cache.writeToken(id),
      ),
      isTrue,
    );
    expect(
      await LegadoReaderCatalogue.cacheVerifiedChapter(
        _book,
        toc,
        1,
        '普通段落',
        cache.writeToken(id),
      ),
      isTrue,
    );
    pages.clear();
    final original = Uint8List.fromList([0, 1, ..._png]);
    await queue.restore(service: service);
    final batch = LegadoCacheBatch(
      source: store.sources.single,
      book: _book,
      chapters: toc,
      service: service,
    );
    final requests = <String>[];
    var bad = true;
    MockClient imageClient() => MockClient((request) async {
      final url = request.url.toString();
      requests.add(url);
      return http.Response.bytes(
        bad && url == _url ? [0, 1, 2] : original,
        200,
        headers: {'content-type': 'image/png'},
      );
    });
    Future<void> restart() async {
      await queue.closeForTesting();
      WholeBookDownload.resetForTest();
      await cache.closeForTesting();
      await http.runWithClient(
        () => queue.restore(service: service),
        imageClient,
      );
    }

    final first = http.runWithClient(
      () => batch.startSelection(
        batch.saved.chapters,
        includeIllustrations: true,
      ),
      imageClient,
    );
    first.pause();
    await cache.drainWritesForTesting();
    await restart();
    final task = WholeBookDownload.taskForBook(id)!;
    expect(task.value.paused, isTrue);
    expect(task.includeIllustrations, isTrue);
    expect(requests, isEmpty);
    await http.runWithClient(task.resume, imageClient);
    expect(task.value.isCompleted, isTrue);
    expect(task.value.incompleteImages, 1);
    expect(await cache.offlineIllustration(id, chapter, _url), isNull);
    expect(requests, [
      _url,
      '$_origin/nested.png',
      '$_origin/second/picture.png',
    ]);
    requests.clear();
    await restart();
    final retry = WholeBookDownload.taskForBook(id)!;
    expect(retry.includeIllustrations, isTrue);
    expect(retry.value.isCompleted, isTrue);
    expect(retry.value.completed, 2);
    expect(retry.value.total, 2);
    expect(retry.value.incompleteImages, 1);
    expect(retry.value.missingIllustrationChapters.single.itemId, chapter);
    expect(requests, isEmpty);
    expect(pages, isEmpty);
    await http.runWithClient(retry.retry, imageClient);
    expect(requests, [_url]);
    expect(retry.value.incompleteImages, 1);
    requests.clear();
    await restart();
    final pending = WholeBookDownload.taskForBook(id)!;
    expect(pending.value.missingIllustrationChapters.single.itemId, chapter);
    expect(requests, isEmpty);
    bad = false;
    await http.runWithClient(pending.retry, imageClient);
    expect(pending.value.incompleteImages, 0);
    expect(requests, [_url]);
    expect(pages, isEmpty);
    await restart();
    expect(WholeBookDownload.taskForBook(id), isNull);
    final text = await cache.read(bookId: id, chapterId: chapter);
    final restored = ChapterContent.fromCacheText(text!);
    expect(restored.images, hasLength(3));
    expect(restored.legacyText, result.paragraphs.join('\n'));
    final url = restored.images.first.url;
    final bytes = await cache.offlineIllustration(id, chapter, url);
    expect(await local().image(url, cover: false)!.apply(bytes!), _png);
    expect(await cache.offlineIllustration(id, chapter, url), original);
  });

  testWidgets('离线插图需要显式选择，窄屏大字号下可关闭且不自动发请求', (tester) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(320, 640);
    addTearDown(tester.view.reset);
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final cache = _OfflineCache();
    final requests = <String>[];
    final service = _service(requests);
    addTearDown(service.close);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showLegadoCacheSheet(
                context,
                source: store.sources.single,
                book: _book,
                chapters: [_chapter],
                currentIndex: 0,
                service: service,
                cache: cache,
              ),
              child: const Text('离线'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('离线'));
    await tester.pumpAndSettle();
    final option = find.byKey(const Key('legado-cache-include-illustrations'));
    expect(option, findsNothing);
    final options = find.byKey(const ValueKey('legado-cache-options-toggle'));
    await tester.ensureVisible(options);
    await tester.tap(options);
    await tester.pumpAndSettle();
    await tester.ensureVisible(option);
    expect(tester.widget<SwitchListTile>(option).value, isFalse);
    await tester.tap(option);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(option).value, isTrue);
    await tester.tap(option);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(option).value, isFalse);
    expect(requests, isEmpty);
    expect(tester.takeException(), isNull);
  });

  test('单页、行高及默认图片样式不影响其他书源和图片的文字偏移', () async {
    final spec = ReaderLayoutSpec(
      viewport: const Size(360, 800),
      textScaler: TextScaler.noScaling,
      preferences: const ReaderPreferences(),
      fontFamily: null,
    );
    ReaderContentBlock layout(String bookId) => ReaderChapterLayout(
      title: '标题',
      spec: spec,
      content: ChapterContent(
        blocks: const [
          ChapterParagraph('上文'),
          ChapterImage(url: _url, width: 1200, height: 500),
          ChapterParagraph('下文'),
        ],
      ),
      illustrationScope: (
        cache: ChapterCacheStore.instance,
        bookId: bookId,
        chapterId: '1',
      ),
    ).blocks.singleWhere((block) => block.isImage);
    final ordinary = layout('other');
    expect(layout(id).height, spec.pageHeight);
    await store.upsertAll([_source(style: 'text')]);
    final text = layout(id);
    expect(text.height, lessThan(ordinary.height));
    expect(text.start, ordinary.start);
    await store.upsertAll([_source(style: 'FULL')]);
    expect(layout(id).height, ordinary.height);
    expect(layout('other').height, ordinary.height);
  });

  testWidgets('恢复 Wi-Fi 后同一封面重新解析，取色不复用离线未命中的键', (tester) async {
    late ValueChanged<bool> wifi;
    final settings = BookCoverPreferences(
      observeWifi: (callback) {
        wifi = callback;
        return () {};
      },
      lookupCached: (_) async => null,
    );
    addTearDown(settings.dispose);
    await settings.save(const BookCoverOptions(wifiOnly: true));
    final item = LegadoReaderBridge.toShelfMediaItem(
      store.sources.single,
      _book,
    );
    final providers = <ImageProvider>[];
    final keys = <String>[];
    await tester.pumpWidget(
      BookCoverScope(
        notifier: settings,
        child: MaterialApp(
          home: Builder(
            builder: (context) {
              final art = ShelfCoverImage.tintArtwork(context, item, 36);
              providers.add(art.decoded!);
              keys.add(art.decoded!.url);
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );
    final offline = providers.last;
    wifi(true);
    await tester.pump();
    expect(providers.last, isNot(offline));
    expect(keys.last, isNot(keys.first));
    wifi(false);
    await tester.pump();
    expect(providers.last, offline);
    expect(keys.last, keys.first);
  });

  testWidgets('离线续读卡从书源解码后的封面取色，取色与显示共用一次读取', (tester) async {
    final dir = Directory.systemTemp.createTempSync('legado-tint-');
    final original = File('${dir.path}/raw.bin')
      ..writeAsBytesSync([9, ..._png]);
    addTearDown(() => dir.delete(recursive: true));
    var reads = 0;
    final settings = BookCoverPreferences(
      observeWifi: (_) => () {},
      lookupCached: (url) async {
        reads++;
        expect(url, _url);
        return original.path;
      },
    );
    addTearDown(settings.dispose);
    await settings.save(const BookCoverOptions(wifiOnly: true));
    final item = LegadoReaderBridge.toShelfMediaItem(
      store.sources.single,
      _book,
    );
    await tester.runAsync(
      () => tester.pumpWidget(
        BookCoverScope(
          notifier: settings,
          child: MaterialApp(
            home: Scaffold(
              body: ResumeCard(
                now: ReadingNow(
                  item: item,
                  verb: '继续阅读',
                  detail: '第一章',
                  progress: .5,
                ),
                style: ResumeStyle.tinted,
                onOpen: () {},
                onDismiss: () {},
              ),
            ),
          ),
        ),
      ),
    );
    final expected = resumeTintColors(
      const Color(0xffc87a20),
      dark: false,
    ).background;
    final card = find
        .descendant(
          of: find.byType(ResumeCard),
          matching: find.byType(Material),
        )
        .first;
    final clock = Stopwatch()..start();
    while (tester.widget<Material>(card).color != expected &&
        clock.elapsed < const Duration(seconds: 5)) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 15)),
      );
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(tester.widget<Material>(card).color, expected);
    expect(reads, 1);
    expect(original.readAsBytesSync(), [9, ..._png]);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });

  testWidgets('编辑草稿和用户指定的同址封面不执行书源的原图解码脚本', (tester) async {
    final item = LegadoReaderBridge.toShelfMediaItem(
      store.sources.single,
      _book,
    );
    final dir = Directory.systemTemp.createTempSync('legado-cover-origin-');
    final image = File('${dir.path}/edited.png')..writeAsBytesSync(_png);
    final shelf = ShelfStore.instance;
    Hive.init(dir.path);
    addTearDown(() async {
      await Hive.close();
      await dir.delete(recursive: true);
    });
    await tester.runAsync(() => shelf.init());
    final settings = BookCoverPreferences(
      observeWifi: (_) => () {},
      lookupCached: (url) async {
        expect(url, _url);
        return image.path;
      },
    );
    addTearDown(settings.dispose);
    await settings.save(const BookCoverOptions(wifiOnly: true));
    for (final draft in [true, false]) {
      if (!draft) {
        await tester.runAsync(
          () => shelf.updateRecord(
            ShelfRecord(
              item: item,
              addedAt: DateTime.now(),
              editedFields: const {'cover'},
            ),
          ),
        );
        expect(shelf.editedCoverOf(item), _url);
      }
      await tester.pumpWidget(
        BookCoverScope(
          notifier: settings,
          child: MaterialApp(
            home: ShelfCoverImage(
              item: item,
              width: 70,
              height: 100,
              editingCover: draft,
              useHeifBridge: false,
            ),
          ),
        ),
      );
      final context = tester.element(find.byType(ShelfCoverImage));
      expect(ShelfCoverImage.tintSource(context, item), _url);
      // The source would strip the first byte and corrupt this plain PNG.
      final painted = find.byWidgetPredicate(
        (w) => w is RawImage && w.image != null,
      );
      final clock = Stopwatch()..start();
      while (painted.evaluate().isEmpty &&
          clock.elapsed < const Duration(seconds: 5)) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)),
        );
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(painted, findsOneWidget, reason: 'editingCover=$draft');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('离线原始封面文件和章节图片应用本书脚本后实际解码显示', (tester) async {
    final source = store.sources.single;
    final service = _service([]);
    addTearDown(service.close);
    final catalogue = LegadoReaderCatalogue([_chapter]);
    final text = await tester.runAsync(
      () => catalogue.load(source, _book, catalogue.chapters.single, service),
    );
    final image = ChapterContent.fromCacheText(text!).images.first;
    expect(image.url, _url);
    final temp = Directory.systemTemp.createTempSync('local-script-test-');
    final original = File('${temp.path}/raw.bin')
      ..writeAsBytesSync([9, ..._png]);
    addTearDown(() => temp.delete(recursive: true));
    final settings = BookCoverPreferences(
      observeWifi: (_) => () {},
      lookupCached: (url) async {
        expect(url, _url);
        return original.path;
      },
    );
    addTearDown(settings.dispose);
    await settings.save(const BookCoverOptions(wifiOnly: true));
    final cache = _OfflineCache();
    await tester.runAsync(
      () => tester.pumpWidget(
        BookCoverScope(
          notifier: settings,
          child: MaterialApp(
            home: Scaffold(
              body: Column(
                children: [
                  SizedBox(
                    width: 70,
                    height: 100,
                    child: StoryCover(
                      item: LegadoReaderBridge.toShelfMediaItem(source, _book),
                      cacheWidth: 70,
                    ),
                  ),
                  SizedBox(
                    width: 100,
                    height: 150,
                    child: ReaderDownloadedIllustration(
                      image: image,
                      scope: (
                        cache: cache,
                        bookId: id,
                        chapterId: _chapter.chapterId,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    final clock = Stopwatch()..start();
    int painted() => tester
        .widgetList<RawImage>(find.byType(RawImage))
        .where((image) => image.image != null)
        .length;
    while (painted() < 2 && clock.elapsed < const Duration(seconds: 10)) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 15)),
      );
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(painted(), 2);
    expect(find.byType(ShelfCoverImage), findsOneWidget);
    expect(cache.bytes, [0, 1, ..._png]);
    expect(original.readAsBytesSync(), [9, ..._png]);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });

  testWidgets('离线或已禁用的书源缺图时不联网，同章其他插图写入不会触发重读', (tester) async {
    final cache = _RetryCache(null);
    final chapter = _chapter.chapterId;
    Future<void> open(bool offlineOnly) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ReaderIllustrationBookScope(
            bookId: id,
            offlineOnly: offlineOnly,
            child: ReaderDownloadedIllustration(
              image: const ChapterImage(url: '$_url?x-signature=old'),
              scope: (cache: cache, bookId: id, chapterId: chapter),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('插图未下载'), findsOneWidget);
      expect(find.byType(ReaderIllustration), findsNothing);
    }

    await open(true);
    expect(cache.reads, 1);
    cache.offlineImageChanges.value = (
      bookId: id,
      chapterId: chapter,
      url: '$_url?page=2',
    );
    await tester.pumpAndSettle();
    expect(cache.reads, 1);
    cache.offlineImageChanges.value = (
      bookId: id,
      chapterId: chapter,
      url: '$_url?x-signature=new',
    );
    await tester.pumpAndSettle();
    expect(cache.reads, 2);
    await store.setEnabled(_origin, false);
    await open(false);
    expect(tester.takeException(), isNull);
  });

  for (final (description, fullscreen, disable) in [
    ('在线重试清理损坏原图并重新应用解码脚本', false, false),
    ('全屏重试离线坏图后仍使用本书解码脚本', true, false),
    ('全屏显示失败后停用书源，重试不再请求原图地址', true, true),
  ]) {
    testWidgets(description, (tester) async {
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final root = Directory.systemTemp.createTempSync('legado-image-retry-');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (_) async => root.path);
      addTearDown(() async {
        messenger.setMockMethodCallHandler(channel, null);
        await root.delete(recursive: true);
      });
      final url = '$_url?fullscreen=$fullscreen&disable=$disable';
      final bad = Uint8List.fromList([0, 1, 2]);
      final raw = Uint8List.fromList([0, 1, ..._png]);
      final offline = _RetryCache(fullscreen && !disable ? bad : null);
      var requests = 0;
      final client = MockClient((request) async {
        expect(request.url.toString(), url);
        requests++;
        return http.Response.bytes(
          raw,
          200,
          headers: {'content-type': 'image/png'},
        );
      });
      addTearDown(client.close);
      final cache = await tester.runAsync(() async {
        final manager = PosterCache.withConfig(
          Config(
            'legado_retry',
            repo: JsonCacheInfoRepository(path: '${root.path}/index.json'),
            fileService: HttpFileService(httpClient: client),
          ),
        );
        if (offline.bytes == null) await manager.putFile(url, bad);
        return manager;
      });
      expect(cache, isNotNull);

      Future<void> waitUntil(bool Function() ready) async {
        final timer = Stopwatch()..start();
        while (!ready() && timer.elapsed < const Duration(seconds: 8)) {
          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 15));
            await tester.pump(const Duration(milliseconds: 16));
          });
        }
        expect(ready(), isTrue);
      }

      try {
        await tester.runAsync(
          () => tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: SizedBox(
                  width: 320,
                  height: 260,
                  child: ReaderDownloadedIllustration(
                    image: ChapterImage(url: url),
                    scope: (
                      cache: offline,
                      bookId: id,
                      chapterId: _chapter.chapterId,
                    ),
                    cacheManager: cache,
                  ),
                ),
              ),
            ),
          ),
        );
        final retry = find.text('重试插图');
        await waitUntil(() => retry.evaluate().isNotEmpty);
        final viewer = find.byKey(const ValueKey('reader-illustration-viewer'));
        if (fullscreen) {
          await tester.runAsync(() => tester.tap(find.text('插图加载失败')));
          await waitUntil(
            () => find
                .descendant(of: viewer, matching: retry)
                .evaluate()
                .isNotEmpty,
          );
          await tester.pumpAndSettle();
        }
        expect(requests, 0);
        if (disable) {
          final picture = find.descendant(
            of: viewer,
            matching: find.byType(Image),
          );
          final attempt = tester.widget<Image>(picture).key;
          final saved = legadoImageProvider(
            local().image(url, cover: false)!,
            width: 100,
            height: 200,
            offline: Uint8List.fromList(_png),
          );
          await store.setEnabled(_origin, false);
          expect(await saved.loader!(url), _png);
          await tester.runAsync(() => tester.tap(retry.last));
          // Wait for the next attempt to finish, not the previous error UI.
          await waitUntil(
            () =>
                requests > 0 ||
                (tester.widget<Image>(picture).key != attempt &&
                    find
                        .descendant(of: viewer, matching: retry)
                        .evaluate()
                        .isNotEmpty),
          );
          expect(requests, 0);
          expect(tester.takeException(), isNull);
          return;
        }
        await tester.runAsync(() => tester.tap(retry.last));
        final image = fullscreen
            ? find.descendant(of: viewer, matching: find.byType(RawImage))
            : find.byType(RawImage);
        await waitUntil(
          () => tester.widgetList<RawImage>(image).any((i) => i.image != null),
        );
        expect(requests, 1);
        expect(offline.bytes, isNull);
        await tester.runAsync(() async {
          final saved = await cache!.getFileFromCache(url);
          expect(await saved!.file.readAsBytes(), raw);
        });
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() => cache!.dispose());
      }
    });
  }

  testWidgets('阅读菜单仅为已启用的回调显示按钮，点击与长按区分事件', (tester) async {
    String? action;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              action = await showModalBottomSheet<String>(
                context: context,
                isScrollControlled: true,
                builder: (_) => ReaderClassicMoreSheet(
                  title: '山河',
                  author: '林一',
                  cover: '',
                  preset: const ReaderPreferences().themePreset,
                  canBookmark: true,
                  canSearch: true,
                  canFind: true,
                  hasSourceButton: local().hasButton,
                ),
              );
            },
            child: const Text('更多'),
          ),
        ),
      ),
    );
    final button = find.byKey(const ValueKey('classic-reader-source-button'));
    for (final long in [false, true]) {
      await tester.tap(find.text('更多'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(button);
      if (long) {
        await tester.longPress(button);
      } else {
        await tester.tap(button);
      }
      await tester.pumpAndSettle();
      expect(action, long ? 'long-source-button' : 'source-button');
    }
    await store.upsertAll([_source(listen: false)]);
    await tester.tap(find.text('更多'));
    await tester.pumpAndSettle();
    expect(button, findsNothing);
  });
}
