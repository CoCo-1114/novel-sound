import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/book_comment.dart';
import 'package:fqapp/models/book_detail.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/pages/detail_page.dart';
import 'package:fqapp/services/api_client.dart';
import 'package:fqapp/services/catalogue_order_preferences.dart';
import 'package:fqapp/services/chapter_text_formatter.dart';
import 'package:fqapp/services/novel_plugins.dart';
import 'package:fqapp/widgets/wenku/wenku_ui.dart';

import 'support/fakes.dart';

/// Focused cover for the upstream DetailPage port (Wenku8_Flutter ebcd7f1):
/// archive header + sections, inline volume catalogue, cache marks, dock, and
/// plugin-source identity through the shared detail page.
void main() {
  testWidgets('detail uses the archive header, sections and glass dock', (
    tester,
  ) async {
    await _pumpDetail(tester);
    expect(find.text('小说详情'), findsOneWidget);
    expect(find.text('图书详情'), findsNothing);
    expect(find.text('简介'), findsOneWidget);
    expect(find.text('01 / SYNOPSIS'), findsOneWidget);
    expect(find.text('02 / CONTENTS'), findsOneWidget);
    await _dragUntil(
      tester,
      find.byKey(const ValueKey('detail-directory-entry-0')),
    );
    expect(
      find.byKey(const ValueKey('detail-directory-entry-0')),
      findsOneWidget,
    );
    expect(
      tester
          .widget<GlassPillButton>(find.byKey(const Key('detail_read_button')))
          .onPressed,
      isNotNull,
    );
    expect(find.byKey(const Key('detail_shelf_button')), findsOneWidget);
  });

  testWidgets('the catalogue groups chapters under expandable volumes', (
    tester,
  ) async {
    await _pumpDetail(tester);
    final volume = find.byKey(const ValueKey('detail-volume-第一卷 · 初见#0'));
    await _dragUntil(tester, volume);
    expect(volume, findsOneWidget);
    await _dragUntil(
      tester,
      find.byKey(const ValueKey('detail-directory-entry-0')),
    );
    expect(
      find.byKey(const ValueKey('detail-directory-entry-0')),
      findsOneWidget,
    );

    await tester.tap(volume);
    await tester.pumpAndSettle();
    expect(
      find.byKey(
        const ValueKey('detail-directory-entry-0'),
        skipOffstage: false,
      ),
      findsNothing,
    );
    await tester.tap(volume);
    await tester.pumpAndSettle();
    expect(
      find.byKey(
        const ValueKey('detail-directory-entry-0'),
        skipOffstage: false,
      ),
      findsOneWidget,
    );
  });

  testWidgets('the order toggle flips the inline catalogue', (tester) async {
    await _pumpDetail(tester);
    final toggle = find.byKey(const Key('detail-catalogue-order'));
    await _dragUntil(tester, toggle);
    expect(find.text('正序'), findsOneWidget);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.text('倒序'), findsOneWidget);
    expect(find.text('正序'), findsNothing);
  });

  testWidgets('chapter cache marks come from the injected cache', (
    tester,
  ) async {
    final cache = MemoryChapterCache();
    await cache.write(
      bookId: 'book',
      chapterId: 'first',
      title: '第一章',
      text: '离线正文',
    );
    await _pumpDetail(tester, cache: cache);
    final volume = find.byKey(const ValueKey('detail-volume-第一卷 · 初见#0'));
    await _dragUntil(tester, volume);
    expect(find.textContaining('已缓存 1 / 2'), findsOneWidget);
    await _dragUntil(
      tester,
      find.byKey(const ValueKey('detail-directory-entry-0')),
    );
    expect(
      find.byKey(
        const ValueKey('detail-chapter-cached-0'),
        skipOffstage: false,
      ),
      findsOneWidget,
    );
  });

  testWidgets('书旗 detail adopts the archive layout and keeps 书旗 source', (
    tester,
  ) async {
    final source = _FakeShuqiSource(
      bookDetail: const BookDetail(
        bookId: '34078',
        title: '凡人修仙传',
        author: BookAuthor(name: '忘语'),
        abstract: '一个普通山村小子',
        category: '玄幻',
        creationStatus: 0,
        wordNumber: 24510000,
        serialCount: 1,
        source: 'shuqi',
      ),
      chapterVolumes: [
        [Chapter(itemId: '2180322', title: '第1章 山边小村', volumeName: '')],
      ],
    );
    await _pumpDetail(tester, item: _shuqiItem, bookSource: source);

    expect(find.text('小说详情'), findsOneWidget);
    expect(find.text('02 / CONTENTS'), findsOneWidget);
    expect(find.text('凡人修仙传'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('detail-directory-entry-0')),
      findsOneWidget,
    );
    expect(find.text('第1章 山边小村'), findsOneWidget);
    expect(find.text('开始阅读'), findsOneWidget);
    expect(source.detailIds, ['34078']);
    expect(source.volumeIds, ['34078']);
  });

  testWidgets('the header and meta source follow the content kind', (
    tester,
  ) async {
    await _pumpDetail(tester, item: _drama);
    expect(find.text('短剧详情'), findsOneWidget);
    expect(find.text('小说详情'), findsNothing);
    expect(find.text('图书详情'), findsNothing);
    // Without installed plugin metadata, the source label follows the kind.
    expect(find.textContaining('连载中 · 短剧'), findsOneWidget);
    expect(find.textContaining('番茄小说'), findsNothing);
  });

  testWidgets('the ID row and reviews stay above the inline catalogue', (
    tester,
  ) async {
    await _pumpDetail(
      tester,
      extras: const DetailExtras(
        comments: BookCommentPage(
          comments: [BookComment(id: 'c1', text: '很好看', userName: '读者')],
          totalCount: 1,
        ),
      ),
    );
    // Built with the intro sliver, so a long catalogue cannot push it out of
    // reach.
    final idRow = find.byKey(const Key('detail_id_row'));
    expect(idRow, findsOneWidget);
    final contents = find.text('02 / CONTENTS');
    expect(contents, findsOneWidget);
    expect(
      tester.getTopLeft(idRow).dy,
      lessThan(tester.getTopLeft(contents).dy),
    );
    // Reviews stay above the catalogue heading as they did after the preview
    // block in the old layout.
    final reviews = find.text('03 / REVIEWS');
    expect(reviews, findsOneWidget);
    expect(
      tester.getTopLeft(reviews).dy,
      lessThan(tester.getTopLeft(contents).dy),
    );
  });

  testWidgets('the catalogue order is persisted across visits', (tester) async {
    SharedPreferences.setMockInitialValues({
      CatalogueOrderPreferences.key: true,
    });
    CatalogueOrderPreferences.instance.resetForTest();
    addTearDown(CatalogueOrderPreferences.instance.resetForTest);
    await _pumpDetail(tester);
    final toggle = find.byKey(const Key('detail-catalogue-order'));
    await _dragUntil(tester, toggle);
    // Restored from SharedPreferences, not the default 正序.
    expect(find.text('倒序'), findsOneWidget);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.text('正序'), findsOneWidget);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(CatalogueOrderPreferences.key), isFalse);

    // A fresh page instance reads the written order.
    CatalogueOrderPreferences.instance.resetForTest();
    await _pumpDetail(tester);
    await _dragUntil(tester, toggle);
    expect(find.text('正序'), findsOneWidget);
    expect(find.text('倒序'), findsNothing);
  });

  testWidgets('书旗目录 only builds chapter rows near the viewport', (
    tester,
  ) async {
    final chapters = List.generate(
      400,
      (i) => Chapter(itemId: 'c$i', title: '第 ${i + 1} 章', volumeName: ''),
    );
    final source = _FakeShuqiSource(
      bookDetail: const BookDetail(
        bookId: '34078',
        title: '凡人修仙传',
        author: BookAuthor(name: '忘语'),
        abstract: '一个普通山村小子',
        source: 'shuqi',
      ),
      chapterVolumes: [chapters],
    );
    await _pumpDetail(tester, item: _shuqiItem, bookSource: source);
    expect(
      find.byKey(
        const ValueKey('detail-directory-entry-0'),
        skipOffstage: false,
      ),
      findsOneWidget,
    );
    // A 400-chapter catalogue must not build every row on the first frame.
    expect(
      find.byKey(
        const ValueKey('detail-directory-entry-399'),
        skipOffstage: false,
      ),
      findsNothing,
    );
  });
}

Future<void> _pumpDetail(
  WidgetTester tester, {
  MemoryChapterCache? cache,
  MediaItem? item,
  DetailExtras? extras,
  NovelSource? bookSource,
}) async {
  await tester.binding.setSurfaceSize(const Size(393, 852));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
  await tester.pumpWidget(
    MaterialApp(
      home: DetailPage(
        item: item ?? _book,
        bookSource: bookSource,
        readerStore: MemoryReaderStore(),
        chapterCache: cache ?? MemoryChapterCache(),
        extrasLoader: extras == null ? null : (_) async => extras,
        detailLoader: (id, {String tab = '小说'}) async => {
          'data': {'abstract': '一段关于宗门成长的故事。', 'creation_status': '1'},
        },
        directoryLoader: (id, {String tab = '小说'}) async => [
          [
            Chapter(itemId: 'first', title: '第一章', volumeName: '第一卷 · 初见'),
            Chapter(itemId: 'second', title: '第二章', volumeName: '第一卷 · 初见'),
          ],
          [Chapter(itemId: 'third', title: '第三章', volumeName: '终卷 · 星河')],
        ],
      ),
    ),
  );
  await tester.pumpAndSettle();
}

/// Drags the ported page until [target] has been built (the catalogue is a
/// lazy sliver below the intro).
Future<void> _dragUntil(WidgetTester tester, Finder target) async {
  for (var i = 0; i < 20 && target.evaluate().isEmpty; i++) {
    await tester.drag(
      find.byKey(const Key('detail_scroll')),
      const Offset(0, -300),
    );
    await tester.pump();
  }
  expect(target, findsWidgets);
}

final _book = MediaItem(
  id: 'book',
  title: '开局废弃宗门，我召唤了大帝长老',
  cover: '',
  author: '香瓜贼甜',
  badge: '玄幻脑洞',
  ep: '',
  kind: 'book',
);

final _shuqiItem = MediaItem(
  id: '34078',
  title: '凡人修仙传',
  cover: '',
  author: '忘语',
  badge: '',
  ep: '',
  kind: 'book',
  source: 'shuqi',
);

final _drama = MediaItem(
  id: 'drama',
  title: '短剧标题',
  cover: '',
  author: '',
  badge: '',
  ep: '',
  kind: 'video',
);

class _FakeShuqiSource implements NovelSource {
  _FakeShuqiSource({required this.bookDetail, required this.chapterVolumes});

  final BookDetail bookDetail;
  final List<List<Chapter>> chapterVolumes;
  final detailIds = <String>[];
  final volumeIds = <String>[];

  @override
  Future<NovelSearchPage> search(String query, {String? cursor}) async =>
      (items: const <MediaItem>[], nextCursor: null);

  @override
  Future<MediaItem> book(String bookId) async => _shuqiItem;

  @override
  Future<List<Chapter>> directory(String bookId) async => [
    for (final volume in chapterVolumes) ...volume,
  ];

  @override
  Future<ChapterContent> chapter(String bookId, Chapter chapter) async =>
      ChapterContent.fromPlainText('${chapter.title}\n书旗正文');

  @override
  Future<BookDetail> detail(String bookId) async {
    detailIds.add(bookId);
    return bookDetail;
  }

  @override
  Future<List<List<Chapter>>> volumes(String bookId) async {
    volumeIds.add(bookId);
    return chapterVolumes;
  }

  @override
  ApiClient? get fullApi => null;

  @override
  NovelSourceCapabilities get optional => const NovelSourceCapabilities();

  @override
  void close() {}
}
