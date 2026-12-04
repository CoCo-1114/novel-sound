import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fqapp/models/book_comment.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/models/novel_plugin_book_id.dart';
import 'package:fqapp/models/series_detail.dart';
import 'package:fqapp/pages/detail_page.dart';
import 'package:fqapp/pages/reader_page.dart';
import 'package:fqapp/services/api_client.dart';
import 'package:fqapp/services/app_style_tokens.dart';
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/services/chapter_cache_store.dart';
import 'package:fqapp/services/chapter_text_formatter.dart';
import 'package:fqapp/services/novel_plugins.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fakes.dart';
import 'novel_plugins_test.dart' show frame, metadata;

final sampleChapter = Chapter(itemId: '7', title: '插件章节', volumeName: '第一卷');

class FixtureSource extends NovelSource {
  FixtureSource(this.id);
  final String id;

  @override
  Future<MediaItem> book(String bookId) async => MediaItem(
    id: bookId,
    title: '$id 详情',
    author: '$id 作者',
    cover: '',
    badge: '',
    ep: '',
    kind: 'book',
    source: id,
  );
  @override
  Future<List<Chapter>> directory(String bookId) async => [sampleChapter];
  @override
  Future<ChapterContent> chapter(String bookId, Chapter chapter) async =>
      ChapterContent.fromPlainText('这里是插件提供的正文', illustrationsChecked: true);
  @override
  Future<NovelSearchPage> search(String query, {String? cursor}) async =>
      (items: <MediaItem>[], nextCursor: null);
  @override
  void close() {}
}

class _MediaReviewApi extends ApiClient {
  final reviewRequests = <(String, int)>[];

  @override
  Future<Map<String, dynamic>> detail(
    String bookId, {
    String tab = '小说',
  }) async => {
    'data': {'book_id': bookId, 'book_name': '测试作品'},
  };

  @override
  Future<List<List<Chapter>>> directoryChapters(
    String bookId, {
    String tab = '小说',
  }) async => [
    [sampleChapter],
  ];

  @override
  Future<SeriesDetail> seriesDetail(
    String seriesId, {
    bool strict = false,
  }) async => SeriesDetail.empty;

  @override
  Future<BookCommentPage> bookComments(
    String bookId, {
    int count = 10,
    int offset = 0,
  }) async {
    reviewRequests.add((bookId, offset));
    return const BookCommentPage(
      comments: [BookComment(id: '8', text: '测试书评', userName: '读者')],
      totalCount: 1,
    );
  }
}

void main() {
  for (final kind in ['video', 'manju', 'audio', 'manga']) {
    testWidgets('$kind detail only loads supported reviews from its source', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      const connectivity = MethodChannel(
        'dev.fluttercommunity.plus/connectivity',
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(connectivity, (_) async => ['wifi']);
      addTearDown(() => messenger.setMockMethodCallHandler(connectivity, null));
      final api = _MediaReviewApi();
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(
            extensions: [AppStyleTokens.forStyle(AppThemeStyle.classic)],
          ),
          home: DetailPage(
            item: MediaItem(
              id: '42',
              seriesId: isVideoKind(kind) ? '43' : null,
              title: '测试作品',
              cover: '',
              author: '',
              badge: '',
              ep: '',
              kind: kind,
              source: 'fanqie_category',
            ),
            novelApi: api,
            chapterCache: MemoryChapterCache(),
            readerStore: MemoryReaderStore(),
            connectivity: () async => (online: true, metered: false),
          ),
        ),
      );
      await tester.pumpAndSettle();

      if (kind == 'manga') {
        expect(api.reviewRequests, isEmpty);
        expect(find.text('书评'), findsNothing);
      } else {
        expect(api.reviewRequests, [(isVideoKind(kind) ? '43' : '42', 0)]);
        expect(find.text('测试书评'), findsOneWidget);
      }
    });
  }

  for (final id in ['fanqie', 'shuqi']) {
    testWidgets(
      '$id reader stays with its plugin and keeps cache after uninstall',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        final item = await FixtureSource(id).book('42');
        final second = Chapter(itemId: '8', title: '未缓存的章节', volumeName: '');
        final chapters = [sampleChapter, second];
        final cacheId = novelBookCacheId(id, item.id);
        final cache = MemoryChapterCache();
        await cache.saveBook(
          CachedBook(id: cacheId, title: item.title, chapters: chapters),
        );
        await cache.write(
          bookId: cacheId,
          chapterId: sampleChapter.itemId,
          title: sampleChapter.title,
          text: '现有缓存正文',
        );
        var installed = true;
        final requests = <String>[];
        final registry = NovelPluginRegistry(
          supportsZipPackages: true,
          bridge: (action, args, _) async {
            if (action == 'list') {
              return metadata([
                if (installed)
                  {
                    'sourceId': id,
                    'name': id,
                    'protocol': 'json-v1',
                    'version': '1.0.0',
                    'publisher': 'sample',
                  },
              ]);
            }
            if (action == 'uninstall') {
              installed = false;
              return metadata(true);
            }
            expect(args['sourceId'], id);
            requests.add(args['path']!);
            return switch (args['path']) {
              '/v1/books/42' => frame({'bookId': '42', 'title': item.title}),
              '/v1/books/42/chapters' => frame({
                'items': [
                  for (final chapter in chapters)
                    {'chapterId': chapter.itemId, 'title': chapter.title},
                ],
              }),
              _ => frame({'error': '书源暂不可用'}, status: 502),
            };
          },
        );
        addTearDown(registry.dispose);
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(
              extensions: [AppStyleTokens.forStyle(AppThemeStyle.classic)],
            ),
            home: Builder(
              builder: (context) => Scaffold(
                body: ElevatedButton(
                  onPressed: () => openBookDetail(
                    context,
                    item,
                    novelRegistry: registry,
                    cache: cache,
                    readerStore: MemoryReaderStore(),
                    connectivity: () async => (online: true, metered: false),
                  ),
                  child: const Text('打开测试书'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('打开测试书'));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('detail_read_button')));
        await tester.pumpAndSettle();
        final reader = tester.widget<ReaderPage>(find.byType(ReaderPage));
        expect(reader.bookId, cacheId);

        requests.clear();
        await expectLater(reader.chapterLoader!(second), throwsException);
        expect(requests, ['/v1/books/42/chapters/8']);
        await registry.uninstall(id);
        requests.clear();
        await expectLater(reader.chapterLoader!(second), throwsStateError);
        expect(requests, isEmpty);

        Navigator.of(tester.element(find.byType(ReaderPage))).pop();
        await tester.pumpAndSettle();
        Navigator.of(tester.element(find.byType(DetailPage))).pop();
        await tester.pumpAndSettle();
        await tester.tap(find.text('打开测试书'));
        await tester.pumpAndSettle();
        expect(
          tester.widget<ReaderPage>(find.byType(ReaderPage)).readOfflineCache,
          isTrue,
        );
        expect(
          await cache.read(bookId: cacheId, chapterId: sampleChapter.itemId),
          contains('现有缓存正文'),
        );
        expect(requests, isEmpty);
      },
    );
  }

  for (final style in AppThemeStyle.values) {
    for (final id in ['fanqie', 'shuqi', 'example']) {
      testWidgets('${style.name} uses the host layout for $id content', (
        tester,
      ) async {
        SharedPreferences.setMockInitialValues({});
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        final source = FixtureSource(id);
        final initial = await source.book('42');
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(extensions: [AppStyleTokens.forStyle(style)]),
            home: DetailPage(
              item: initial.copyWith(title: '检索标题'),
              bookSource: source,
              chapterCache: MemoryChapterCache(),
              readerStore: MemoryReaderStore(),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('$id 详情'), findsWidgets);
        expect(find.text('检索标题'), findsNothing);
        expect(find.byKey(const Key('detail_read_button')), findsOneWidget);
        expect(find.byKey(const Key('detail_action_听书')), findsNothing);
        await tester.tap(find.byKey(const Key('detail_read_button')));
        await tester.pumpAndSettle();
        final reader = tester.widget<ReaderPage>(find.byType(ReaderPage));
        expect(reader.bookId, novelBookCacheId(id, initial.id));
        expect(await reader.chapterLoader!(sampleChapter), contains('插件提供的正文'));
      });
    }
  }
}
