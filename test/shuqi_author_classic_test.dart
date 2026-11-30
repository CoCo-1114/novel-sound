import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/author_profile.dart';
import 'package:fqapp/models/book_detail.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/pages/author_page.dart';
import 'package:fqapp/pages/detail_page.dart';
import 'package:fqapp/pages/novel_plugins_page.dart';
import 'package:fqapp/pages/reader_page.dart';
import 'package:fqapp/services/api_client.dart';
import 'package:fqapp/services/app_theme.dart';
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/services/chapter_text_formatter.dart';
import 'package:fqapp/services/novel_plugins.dart';
import 'package:fqapp/services/shelf_store.dart';
import 'package:fqapp/widgets/app_ui/app_ui_scope.dart';
import 'package:fqapp/widgets/detail/detail_archive.dart';
import 'package:fqapp/widgets/home/home_back_button.dart';
import 'package:fqapp/widgets/home/home_media_card.dart';
import 'package:fqapp/widgets/wenku/wenku_ui.dart';

import 'support/fakes.dart';

/// Classic plugin detail and author home (PR #292 task D).
///
/// The removed 书旗-only page is expressed through the shared plugin contract:
/// `DetailPage(bookSource:)` owns the source-scoped catalogue and reader, while
/// `AuthorPage` keeps the classic profile/works shell. These tests preserve the
/// original header, retry, lazy-build, source identity, theme and navigation
/// boundaries without restoring deleted product types.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory hiveDirectory;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    hiveDirectory = await Directory.systemTemp.createTemp('fqapp-classic-2-');
    Hive.init(hiveDirectory.path);
    await ShelfStore.instance.init();
  });

  tearDown(() async {
    await Hive.close();
    if (hiveDirectory.existsSync()) {
      await hiveDirectory.delete(recursive: true);
    }
  });

  group('classic 书旗 detail', () {
    testWidgets('uses the old header, intro and 目录 rows', (tester) async {
      final store = await _pumpShuqi(tester);
      addTearDown(store.dispose);

      expect(find.byKey(const Key('detail_classic_page')), findsOneWidget);
      // The archive shell and its glass dock are gone.
      expect(find.byType(WenkuPage), findsNothing);
      expect(find.byType(DetailArchiveDock), findsNothing);
      expect(find.text('书籍详情'), findsNothing);
      // The classic bar names the generic content kind; the book itself stays
      // in the masthead, where long titles wrap instead of truncating.
      expect(
        tester.widget<Text>(find.byKey(const Key('detail_page_title'))).data,
        '小说详情',
      );
      expect(find.byKey(const Key('detail_book_title')), findsOneWidget);
      expect(find.text('凡人修仙传'), findsOneWidget);
      expect(find.text('忘语'), findsOneWidget);
      expect(find.text('一个普通山村小子'), findsOneWidget);
      expect(find.textContaining('共2章'), findsOneWidget);
      expect(find.byKey(const Key('detail_directory_button')), findsOneWidget);
      expect(find.text('第1章 山边小村'), findsOneWidget);
      expect(find.text('第2章 山边小村'), findsOneWidget);
      expect(
        find.byKey(
          const ValueKey('detail_preview_chapter_2180322'),
          skipOffstage: false,
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(
          const ValueKey('detail_preview_chapter_2180323'),
          skipOffstage: false,
        ),
        findsOneWidget,
      );
      // 章名为占位 hint still shows when the toc has no real titles.
      expect(find.text('（章名为占位）'), findsNothing);
    });

    testWidgets('a toc failure keeps the book and retries in place', (
      tester,
    ) async {
      var tocCalls = 0;
      final source = _FakeShuqiSource(
        volumeLoader: () async {
          tocCalls++;
          if (tocCalls == 1) throw StateError('toc down');
          return [_shuqiChapters];
        },
      );
      final store = await _pumpShuqi(tester, source: source);
      addTearDown(store.dispose);

      expect(find.text('忘语'), findsOneWidget);
      expect(find.text('一个普通山村小子'), findsOneWidget);
      expect(find.text('加载失败，请稍后重试'), findsOneWidget);
      expect(find.text('开始阅读'), findsOneWidget);
      final readButton = find.byKey(const Key('detail_read_button'));
      expect(
        tester
            .widget<IgnorePointer>(
              find
                  .ancestor(
                    of: readButton,
                    matching: find.byType(IgnorePointer),
                  )
                  .first,
            )
            .ignoring,
        isTrue,
      );
      await tester.tapAt(tester.getCenter(readButton));
      await tester.pumpAndSettle();
      expect(find.byType(ReaderPage), findsNothing);

      await tester.tap(find.widgetWithText(OutlinedButton, '重试'));
      await tester.pumpAndSettle();
      expect(tocCalls, 2);
      expect(find.text('加载失败，请稍后重试'), findsNothing);
      expect(find.textContaining('共2章'), findsOneWidget);
      expect(
        find.byKey(
          const ValueKey('detail_preview_chapter_2180323'),
          skipOffstage: false,
        ),
        findsOneWidget,
      );
    });

    testWidgets('a 400-chapter catalogue still builds lazily', (tester) async {
      final source = _FakeShuqiSource(chapters: _numberedChapters(400));
      final store = await _pumpShuqi(tester, source: source);
      addTearDown(store.dispose);

      expect(
        find.byKey(
          const ValueKey('detail_preview_chapter_c0'),
          skipOffstage: false,
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(
          const ValueKey('detail_preview_chapter_c399'),
          skipOffstage: false,
        ),
        findsNothing,
      );
    });

    testWidgets('开始阅读 opens the source-scoped shuqi reader', (tester) async {
      final history = MemoryReaderStore();
      final store = await _pumpShuqi(tester, readerStore: history);
      addTearDown(store.dispose);

      await tester.tap(find.byKey(const Key('detail_read_button')));
      await tester.pumpAndSettle();

      final reader = tester.widget<ReaderPage>(find.byType(ReaderPage));
      expect(reader.localOnly, isFalse);
      expect(reader.readOfflineCache, isTrue);
      expect(reader.bookId, 'plugin:shuqi:34078');
      expect(reader.sourceBookId, '34078');
      expect(reader.startIndex, 0);
      expect(
        reader.readerStore,
        same(history),
        reason: 'the reader must not fall back to the global history store',
      );
      expect(reader.shelfItem!.source, 'shuqi');
      expect(reader.shelfItem!.id, '34078');
      final saved = await history.historyEntry('plugin:shuqi:34078');
      expect(saved!['source'], 'shuqi');
      expect(saved['contentId'], '34078');
      expect(saved['chapterId'], '2180322');

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });

    testWidgets('renders on light and dark surfaces', (tester) async {
      for (final brightness in [Brightness.light, Brightness.dark]) {
        final store = await _pumpShuqi(tester, brightness: brightness);
        expect(tester.takeException(), isNull);
        expect(find.byKey(const Key('detail_classic_page')), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
        store.dispose();
      }
    });

    testWidgets('a long title and a 320dp screen do not overflow', (
      tester,
    ) async {
      const longTitle = '凡人修仙传之一个很长很长的书名用来测试窄屏头栏不溢出';
      final source = _FakeShuqiSource(title: longTitle);
      final store = await _pumpShuqi(
        tester,
        source: source,
        size: const Size(320, 560),
      );
      addTearDown(store.dispose);

      expect(tester.takeException(), isNull);
      final title = tester.widget<Text>(
        find.byKey(const Key('detail_page_title')),
      );
      expect(title.overflow, TextOverflow.ellipsis);
      expect(find.byKey(const Key('detail_read_button')), findsOneWidget);
      expect(find.byKey(const Key('detail_book_title')), findsOneWidget);
      expect(find.text(longTitle), findsOneWidget);
    });

    testWidgets('switching to 档案 keeps the loaded book and toc', (
      tester,
    ) async {
      final source = _FakeShuqiSource();
      final store = await _pumpShuqi(tester, source: source);
      addTearDown(store.dispose);
      expect(source.detailCalls, 1);
      expect(source.volumeCalls, 1);

      await store.select(AppThemeStyle.archive);
      await tester.pumpAndSettle();
      // Same State: no reload when the shell changes.
      expect(source.detailCalls, 1);
      expect(source.volumeCalls, 1);
      expect(find.byType(WenkuPage), findsOneWidget);
      expect(find.text('小说详情'), findsOneWidget);
      expect(find.byType(DetailArchiveDock), findsOneWidget);
      expect(
        find.byKey(
          const ValueKey('detail-directory-entry-0'),
          skipOffstage: false,
        ),
        findsOneWidget,
      );

      await store.select(AppThemeStyle.classic);
      await tester.pumpAndSettle();
      expect(source.detailCalls, 1);
      expect(source.volumeCalls, 1);
      expect(find.byKey(const Key('detail_classic_page')), findsOneWidget);
      expect(
        find.byKey(
          const ValueKey('detail_preview_chapter_2180322'),
          skipOffstage: false,
        ),
        findsOneWidget,
      );
    });
  });

  group('classic author home', () {
    testWidgets('uses the old header and the works grid', (tester) async {
      final store = await _pumpAuthor(tester);
      addTearDown(store.dispose);

      expect(find.byKey(const Key('author-classic-page')), findsOneWidget);
      expect(find.byType(ArchiveFeaturePage), findsNothing);
      expect(find.byType(HomeBackButton), findsOneWidget);
      expect(find.text('作者作品'), findsNothing);
      expect(find.text('作者'), findsOneWidget);
      expect(find.byKey(const Key('author_name')), findsOneWidget);
      expect(find.text('作家Lv.5'), findsOneWidget);
      expect(find.text('2.1万粉丝 · 5 部作品'), findsOneWidget);
      expect(find.byKey(const Key('author_description')), findsOneWidget);
      expect(find.text('全部作品'), findsOneWidget);
      // Works are the home cards, not the archive rows.
      expect(find.byType(HomeMediaCard), findsNWidgets(2));
      expect(find.byType(SliverGrid), findsOneWidget);
      expect(
        find.byKey(const ValueKey('author_work_7676082357077543960')),
        findsOneWidget,
      );
      // No decorative archive file codes in classic.
      expect(
        find.text(detailArchiveFileCode('7676082357077543960')),
        findsNothing,
      );
      // word_number still reaches the card subtitle.
      expect(find.textContaining('11.6万字'), findsOneWidget);
    });

    testWidgets('a failure offers a retry that reloads', (tester) async {
      var attempts = 0;
      final store = await _pumpAuthor(
        tester,
        loader: (_) async {
          attempts++;
          if (attempts == 1) throw StateError('offline');
          return _author;
        },
      );
      addTearDown(store.dispose);

      expect(find.byKey(const Key('author_retry')), findsOneWidget);
      expect(find.text('作家Lv.5'), findsNothing);
      await tester.tap(find.byKey(const Key('author_retry')));
      await tester.pumpAndSettle();
      expect(attempts, 2);
      expect(find.text('作家Lv.5'), findsOneWidget);
      expect(find.byType(HomeMediaCard), findsNWidgets(2));
    });

    testWidgets('an empty profile keeps the header and reports no works', (
      tester,
    ) async {
      final store = await _pumpAuthor(
        tester,
        loader: (_) async =>
            const AuthorProfile(id: '1', name: '无作品作者', followerCount: 12),
      );
      addTearDown(store.dispose);

      expect(find.text('无作品作者'), findsOneWidget);
      expect(find.byKey(const Key('author_empty')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a work opens the shared book detail route', (tester) async {
      final observer = _RouteObserver();
      final store = await _pumpAuthor(tester, observer: observer);
      addTearDown(store.dispose);
      final context = tester.element(find.byType(AuthorPage));

      await tester.tap(
        find.byKey(const ValueKey('author_work_7676082357077543960')),
      );
      await tester.idle();
      await tester.pump();
      final route = observer.lastRoute;
      expect(route, isA<MaterialPageRoute>());
      final pushed = (route! as MaterialPageRoute).builder(context);
      // `AuthorPage` has no registry injection. Without an installed source the
      // shared opener correctly asks for the ZIP plugin instead of fabricating
      // a detail page that cannot resolve the work.
      expect(pushed, isA<NovelPluginsPage>());
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('renders on light, dark and a narrow screen', (tester) async {
      for (final brightness in [Brightness.light, Brightness.dark]) {
        final store = await _pumpAuthor(tester, brightness: brightness);
        expect(tester.takeException(), isNull);
        expect(find.byKey(const Key('author-classic-page')), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
        store.dispose();
      }
      final store = await _pumpAuthor(tester, size: const Size(320, 640));
      expect(tester.takeException(), isNull);
      expect(find.byType(HomeMediaCard), findsNWidgets(2));
      await tester.pumpWidget(const SizedBox.shrink());
      store.dispose();
    });
  });
}

Widget _host({
  required AppThemeStyleStore store,
  required Widget home,
  Brightness brightness = Brightness.light,
  List<NavigatorObserver> observers = const [],
}) => ValueListenableBuilder<AppThemeStyle>(
  valueListenable: store,
  builder: (context, style, _) => MaterialApp(
    navigatorObservers: observers,
    theme: AppTheme.createTheme(brightness, style: style),
    builder: (context, child) =>
        AppUiScope(store: store, child: child ?? const SizedBox.shrink()),
    home: home,
  ),
);

Future<void> _size(
  WidgetTester tester, [
  Size size = const Size(393, 852),
]) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
}

Future<AppThemeStyleStore> _pumpShuqi(
  WidgetTester tester, {
  Brightness brightness = Brightness.light,
  _RouteObserver? observer,
  _FakeShuqiSource? source,
  MemoryReaderStore? readerStore,
  Size size = const Size(393, 852),
}) async {
  final store = AppThemeStyleStore();
  await store.select(AppThemeStyle.classic);
  await _size(tester, size);
  await tester.pumpWidget(
    _host(
      store: store,
      brightness: brightness,
      observers: observer == null ? const [] : [observer],
      home: DetailPage(
        item: _shuqiItem,
        bookSource: source ?? _FakeShuqiSource(),
        readerStore: readerStore ?? MemoryReaderStore(),
        chapterCache: MemoryChapterCache(),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return store;
}

Future<AppThemeStyleStore> _pumpAuthor(
  WidgetTester tester, {
  Brightness brightness = Brightness.light,
  Size size = const Size(400, 800),
  _RouteObserver? observer,
  AuthorLoader? loader,
}) async {
  final store = AppThemeStyleStore();
  await store.select(AppThemeStyle.classic);
  await _size(tester, size);
  await tester.pumpWidget(
    _host(
      store: store,
      brightness: brightness,
      observers: observer == null ? const [] : [observer],
      home: AuthorPage(
        authorId: _author.id,
        fallbackName: _author.name,
        loader: loader ?? (_) async => _author,
      ),
    ),
  );
  await tester.pumpAndSettle();
  return store;
}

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

List<Chapter> get _shuqiChapters => [
  Chapter(itemId: '2180322', title: '第1章 山边小村', volumeName: ''),
  Chapter(itemId: '2180323', title: '第2章 山边小村', volumeName: ''),
];

List<Chapter> _numberedChapters(int count) => [
  for (var i = 0; i < count; i++)
    Chapter(itemId: 'c$i', title: '第 ${i + 1} 章', volumeName: ''),
];

class _FakeShuqiSource implements NovelSource {
  _FakeShuqiSource({
    List<Chapter>? chapters,
    this.volumeLoader,
    this.title = '凡人修仙传',
  }) : chapters = chapters ?? _shuqiChapters;

  final List<Chapter> chapters;
  final Future<List<List<Chapter>>> Function()? volumeLoader;
  final String title;
  int detailCalls = 0;
  int volumeCalls = 0;

  @override
  Future<NovelSearchPage> search(String query, {String? cursor}) async =>
      (items: const <MediaItem>[], nextCursor: null);

  @override
  Future<MediaItem> book(String bookId) async => _shuqiItem;

  @override
  Future<List<Chapter>> directory(String bookId) async {
    expect(bookId, '34078');
    return chapters;
  }

  @override
  Future<ChapterContent> chapter(String bookId, Chapter chapter) async =>
      ChapterContent.fromPlainText('${chapter.title}\n书旗正文。');

  @override
  Future<BookDetail> detail(String bookId) async {
    detailCalls++;
    expect(bookId, '34078');
    return BookDetail(
      bookId: '34078',
      title: title,
      author: const BookAuthor(name: '忘语'),
      abstract: '一个普通山村小子',
      creationStatus: 0,
      wordNumber: 24510000,
      tags: const ['玄幻'],
      source: 'shuqi',
    );
  }

  @override
  Future<List<List<Chapter>>> volumes(String bookId) async {
    volumeCalls++;
    expect(bookId, '34078');
    return volumeLoader?.call() ?? [chapters];
  }

  @override
  ApiClient? get fullApi => null;

  @override
  NovelSourceCapabilities get optional => const NovelSourceCapabilities();

  @override
  void close() {}
}

const _author = AuthorProfile(
  id: '1988336383174046',
  name: '七彩虹桥的吕师傅',
  description: '人生是旷野呀朋友！',
  level: '作家Lv.5',
  followerCount: 20905,
  workCount: 5,
  works: [
    AuthorWork(
      id: '7676082357077543960',
      title: '发现青梅真香且喜欢我，我重生了',
      abstract: '【轻松校园】',
      category: '都市脑洞',
      creationStatus: 1,
      wordNumber: 115815,
    ),
    AuthorWork(
      id: '7491705400958405694',
      title: '霸凌？穿书黄毛！学霸也是霸！',
      category: '都市脑洞',
      creationStatus: 0,
      wordNumber: 1328318,
    ),
  ],
);

class _RouteObserver extends NavigatorObserver {
  Route<dynamic>? lastRoute;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    lastRoute = route;
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    if (newRoute != null) lastRoute = newRoute;
  }
}
