import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/models/book_detail.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/pages/detail_page.dart';
import 'package:fqapp/pages/reader_page.dart';
import 'package:fqapp/services/api_client.dart';
import 'package:fqapp/services/app_theme.dart';
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/services/chapter_text_formatter.dart';
import 'package:fqapp/services/novel_plugins.dart';
import 'package:fqapp/widgets/app_ui/app_ui_scope.dart';

import 'support/fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => setSingleChapterPrefs({'reader_page_mode': 'scroll'}));
  testWidgets('a toc failure keeps the book detail and offers a retry', (
    tester,
  ) async {
    var tocCalls = 0;
    final source = _FakeShuqiSource(
      volumeLoader: () async {
        tocCalls++;
        if (tocCalls == 1) throw StateError('toc down');
        return [
          [Chapter(itemId: '2180322', title: '第1章 山边小村', volumeName: '')],
        ];
      },
    );
    await _pumpDetail(tester, source: source);

    // 详情已经拿到，不能因为目录失败而整页报错。
    expect(find.text('忘语'), findsOneWidget);
    expect(find.text('一个普通山村小子'), findsOneWidget);
    expect(find.text('加载失败，请稍后重试'), findsOneWidget);
    // 「开始阅读」在目录为空时显示但不可点；通用详情不再伪造旧专用页文案。
    expect(find.text('开始阅读'), findsOneWidget);
    expect(find.text('目录未加载'), findsNothing);
    final readButton = find.byKey(const Key('detail_read_button'));
    expect(
      tester
          .widget<IgnorePointer>(
            find
                .ancestor(of: readButton, matching: find.byType(IgnorePointer))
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
    expect(find.text('第1章 山边小村'), findsOneWidget);
    expect(find.text('共1章'), findsOneWidget);
  });

  testWidgets('Shuqi resumes saved progress and respects catalogue choices', (
    tester,
  ) async {
    final history = MemoryReaderStore(
      entry: {
        'id': 'plugin:shuqi:34078',
        'bookId': 'plugin:shuqi:34078',
        'contentId': '34078',
        'source': 'shuqi',
        'kind': 'book',
        'chapterId': '2180323',
        'episode': 1,
        'positionVersion': 2,
        'textOffset': 300,
      },
    );
    final source = _FakeShuqiSource(
      volumes: [
        [
          Chapter(itemId: '2180322', title: '第1章 山边小村', volumeName: ''),
          Chapter(itemId: '2180323', title: '第2章 山中修行', volumeName: ''),
        ],
      ],
    );
    await _pumpDetail(tester, source: source, history: history);

    expect(find.text('继续阅读 · 第2章'), findsOneWidget);
    await tester.tap(find.byKey(const Key('detail_read_button')));
    await tester.pumpAndSettle();

    final reader = tester.widget<ReaderPage>(find.byType(ReaderPage));
    expect(reader.bookId, 'plugin:shuqi:34078');
    expect(reader.sourceBookId, '34078');
    expect(reader.localOnly, isFalse);
    expect(reader.readOfflineCache, isTrue);
    expect(
      reader.startIndex,
      1,
      reason: 'the chapter ID survives index changes',
    );
    expect(reader.readerStore, same(history));
    final position = tester
        .widget<ListView>(find.byKey(const ValueKey('reader-paragraph-list')))
        .controller!;
    expect(position.offset, greaterThan(0));
    expect(history.entry!['textOffset'], 300);
    expect(history.entry!['source'], 'shuqi');
    expect(history.entry!['contentId'], '34078');
    position.jumpTo(700);
    await tester.pump(const Duration(seconds: 2));
    expect(history.entry!['position'], 700);
    expect(history.seconds, 0);

    Navigator.of(tester.element(find.byType(ReaderPage))).pop();
    await tester.pumpAndSettle();
    expect(find.text('继续阅读 · 第2章'), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey('detail_preview_chapter_2180322')),
    );
    await tester.pumpAndSettle();
    final selected = tester.widget<ReaderPage>(find.byType(ReaderPage));
    expect(selected.startIndex, 0);
    expect(history.entry!['chapterId'], '2180322');
    expect(selected.localOnly, isFalse);
    expect(selected.readOfflineCache, isTrue);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    expect(history.seconds, 0);
  });
}

Future<void> _pumpDetail(
  WidgetTester tester, {
  required _FakeShuqiSource source,
  MemoryReaderStore? history,
}) async {
  final style = AppThemeStyleStore();
  addTearDown(style.dispose);
  await style.select(AppThemeStyle.classic);
  tester.view.physicalSize = const Size(393, 852);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
  await tester.pumpWidget(
    ValueListenableBuilder<AppThemeStyle>(
      valueListenable: style,
      builder: (context, value, _) => MaterialApp(
        theme: AppTheme.createTheme(Brightness.light, style: value),
        builder: (context, child) =>
            AppUiScope(store: style, child: child ?? const SizedBox.shrink()),
        home: DetailPage(
          item: _item,
          bookSource: source,
          readerStore: history ?? MemoryReaderStore(),
          chapterCache: MemoryChapterCache(),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

final _item = MediaItem(
  id: '34078',
  title: '凡人修仙传',
  cover: '',
  author: '忘语',
  badge: '',
  ep: '',
  kind: 'book',
  source: 'shuqi',
);

class _FakeShuqiSource implements NovelSource {
  _FakeShuqiSource({this.volumeLoader, List<List<Chapter>>? volumes})
    : _volumes = volumes ?? const [];

  final Future<List<List<Chapter>>> Function()? volumeLoader;
  final List<List<Chapter>> _volumes;
  int detailCalls = 0;

  @override
  Future<NovelSearchPage> search(String query, {String? cursor}) async =>
      (items: const <MediaItem>[], nextCursor: null);

  @override
  Future<MediaItem> book(String bookId) async => _item;

  @override
  Future<List<Chapter>> directory(String bookId) async => [
    for (final volume in _volumes) ...volume,
  ];

  @override
  Future<ChapterContent> chapter(String bookId, Chapter chapter) async =>
      ChapterContent.fromPlainText(
        List.generate(
          80,
          (i) => '${chapter.title} 第 $i 段用于验证阅读进度恢复的正文。',
        ).join('\n'),
      );

  @override
  Future<BookDetail> detail(String bookId) async {
    detailCalls++;
    expect(bookId, '34078');
    return const BookDetail(
      bookId: '34078',
      title: '凡人修仙传',
      author: BookAuthor(name: '忘语'),
      abstract: '一个普通山村小子',
      source: 'shuqi',
    );
  }

  @override
  Future<List<List<Chapter>>> volumes(String bookId) async {
    expect(bookId, '34078');
    return volumeLoader?.call() ?? _volumes;
  }

  @override
  ApiClient? get fullApi => null;

  @override
  NovelSourceCapabilities get optional => const NovelSourceCapabilities();

  @override
  void close() {}
}
