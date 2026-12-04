import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/pages/detail_page.dart';
import 'package:fqapp/pages/reader_page.dart';
import 'package:fqapp/services/app_style_tokens.dart';
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/services/novel_plugins.dart';
import 'package:material_ui/material_ui.dart';

import 'novel_plugins_test.dart' show frame, metadata, package;
import 'support/fakes.dart';

void main() {
  setUp(() => setSingleChapterPrefs({'reader_page_mode': 'scroll'}));

  testWidgets('a Shuqi ZIP directory failure leaves details and retries', (
    tester,
  ) async {
    var directoryCalls = 0;
    await _showDetail(tester, beforeDirectory: () => ++directoryCalls == 1);
    expect(find.text('忘语'), findsWidgets);
    expect(find.text('一个普通山村小子'), findsWidgets);
    final retry = find.text('重试').first;
    await tester.ensureVisible(retry);
    await tester.tap(retry);
    await tester.pumpAndSettle();

    expect(directoryCalls, 2);
    expect(find.text('第1章 山边小村'), findsOneWidget);
    expect(find.text('第2章 山中修行'), findsOneWidget);
  });

  testWidgets('a Shuqi ZIP resumes by chapter ID in the shared detail', (
    tester,
  ) async {
    final history = MemoryReaderStore(
      entry: {
        'id': 'plugin:shuqi:34078',
        'bookId': 'plugin:shuqi:34078',
        'contentId': '34078',
        'source': 'shuqi',
        'novelPlugin': true,
        'kind': 'book',
        'chapterId': '2180323',
        'episode': 0,
        'positionVersion': 2,
        'textOffset': 300,
      },
    );
    await _showDetail(tester, history: history);
    await tester.tap(find.byKey(const Key('detail_read_button')));
    await tester.pumpAndSettle();

    final reader = tester.widget<ReaderPage>(find.byType(ReaderPage));
    expect(reader.bookId, 'plugin:shuqi:34078');
    expect(reader.startIndex, 1);
    expect(reader.readerStore, same(history));
    expect(history.entry!['source'], 'shuqi');
    expect(history.entry!['contentId'], '34078');

    Navigator.of(tester.element(find.byType(ReaderPage))).pop();
    await tester.pumpAndSettle();
    final first = find.byKey(const Key('detail_preview_chapter_2180322'));
    await tester.ensureVisible(first);
    await tester.tap(first);
    await tester.pumpAndSettle();
    expect(tester.widget<ReaderPage>(find.byType(ReaderPage)).startIndex, 0);
    expect(history.entry!['chapterId'], '2180322');
  });
}

Future<void> _showDetail(
  WidgetTester tester, {
  bool Function()? beforeDirectory,
  MemoryReaderStore? history,
}) async {
  final registry = NovelPluginRegistry(
    supportsZipPackages: true,
    bridge: (action, args, _) async {
      if (action == 'list') return metadata([package('shuqi', '1.0.0')]);
      expect(args['sourceId'], 'shuqi');
      return switch (args['path']) {
        '/api/v1/shuqi/book' => frame({
          'data': {
            'bookId': '34078',
            'name': '凡人修仙传',
            'author': '忘语',
            'intro': '一个普通山村小子',
          },
        }),
        '/api/v1/shuqi/toc' when beforeDirectory?.call() == true => frame({
          'error': '目录暂不可用',
        }, status: 502),
        '/api/v1/shuqi/toc' => frame({
          'data': {
            'path': 'h5',
            'total': 2,
            'chapters': [
              {'chapterId': '2180322', 'title': '第1章 山边小村', 'isVip': false},
              {'chapterId': '2180323', 'title': '第2章 山中修行', 'isVip': false},
            ],
          },
        }),
        '/api/v1/shuqi/chapter' => frame({
          'data': {'content': List.filled(80, '这里有足够的正文用来验证阅读位置。').join('\n')},
        }),
        _ => throw StateError(args['path']!),
      };
    },
  );
  addTearDown(registry.dispose);
  await registry.load();
  final source = registry.source('shuqi');
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(
        extensions: [AppStyleTokens.forStyle(AppThemeStyle.classic)],
      ),
      home: DetailPage(
        item: MediaItem(
          id: '34078',
          title: '搜索结果',
          cover: '',
          author: '',
          badge: '',
          ep: '',
          kind: 'book',
          source: 'shuqi',
        ),
        bookSource: source,
        chapterCache: MemoryChapterCache(),
        readerStore: history ?? MemoryReaderStore(),
      ),
    ),
  );
  await tester.pumpAndSettle();
}
