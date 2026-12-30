import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/pages/legado_book_pages.dart';
import 'package:fqapp/pages/reader_page.dart';
import 'package:fqapp/pages/windows_immersive_page.dart';
import 'package:fqapp/services/book_open_preferences.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:fqapp/services/library_store.dart';
import 'package:fqapp/services/shelf_store.dart';

import 'support/fakes.dart';

const _host = 'https://windows.example.test';
const _source = LegadoBookSource(
  bookSourceUrl: _host,
  bookSourceName: '沉浸书库',
  exploreUrl: '推荐::/featured',
  ruleSearch: LegadoSearchRule(
    bookList: r'$.books',
    name: r'$.name',
    bookUrl: r'$.url',
  ),
  ruleToc: LegadoTocRule(
    chapterList: r'$.rows',
    chapterName: r'$.name',
    chapterUrl: r'$.url',
  ),
  ruleContent: LegadoContentRule(content: r'$.body'),
);
const _book = LegadoBookItem(
  sourceUrl: _host,
  sourceName: '沉浸书库',
  bookUrl: '$_host/book',
  name: '江上明月',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDownAll(disposeReaderPortTestConfiguration);
  late Directory root;
  late LegadoBookService service;
  final requests = <String>[];

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    BookOpenPreferences.instance.resetForTest();
    LegadoSourceStore.instance.resetForTest();
    await LegadoSourceStore.instance.upsertAll([_source]);
    await LegadoSourceStore.instance.setActiveSource(_host);
    root = await Directory.systemTemp.createTemp('windows-discovery-');
    Hive.init(root.path);
    await LibraryStore.instance.init();
    await ShelfStore.instance.init();
    requests.clear();
    service = LegadoBookService(
      tocCacheDirectoryProvider: () async => null,
      client: MockClient((request) async {
        requests.add(request.url.path);
        final body = switch (request.url.path) {
          '/featured' => {
            'books': [
              {'url': '/book', 'name': _book.name},
            ],
          },
          '/book' => {
            'rows': [
              {'url': '/1', 'name': '初见'},
              {'url': '/2', 'name': '再会'},
            ],
          },
          '/1' || '/2' => {'body': '山川静默，江上升起一轮明月。'},
          _ => throw StateError('意外请求 ${request.url.path}'),
        };
        return http.Response.bytes(
          utf8.encode(jsonEncode(body)),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );
  });
  tearDown(() async {
    service.close();
    await Hive.close();
    await root.delete(recursive: true);
  });

  for (final mode in ['继续', '手动详情', '偏好关闭', '无进度']) {
    testWidgets('Windows 沉浸首页书源推荐 • $mode', (tester) async {
      await tester.binding.setSurfaceSize(
        mode == '手动详情' ? const Size(640, 480) : const Size(1280, 720),
      );
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await BookOpenPreferences.instance.setDiscoverDirectReader(
        mode != '偏好关闭',
      );
      await prepareReaderPortTestConfiguration(tester, localBookUpdates: true);
      if (mode != '无进度') {
        const chapter = LegadoChapterItem(
          index: 1,
          title: '再会',
          url: '$_host/2',
        );
        await completeReaderIo(
          tester,
          () => LibraryStore.instance.addHistory({
            'id': _book.scopedBookId,
            'bookId': _book.scopedBookId,
            'kind': 'book',
            'title': _book.name,
            'chapterId': chapter.chapterId,
            'episode': 1,
            'progress': .5,
            'time': DateTime.now().millisecondsSinceEpoch,
          }),
        );
      }
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: WindowsImmersivePage(legadoService: service),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(requests, ['/featured']);
      expect(find.byTooltip('查看详情'), findsOneWidget);
      await tester.tap(
        mode == '手动详情' ? find.byTooltip('查看详情') : find.text(_book.name),
      );
      await pumpReaderAndSettle(tester);
      expect(requests.take(2), ['/featured', '/book']);
      if (mode == '继续') {
        final reader = tester.widget<ReaderPage>(find.byType(ReaderPage));
        expect(reader.bookId, _book.scopedBookId);
        expect(reader.startIndex, 1);
        expect(requests, contains('/2'));
      } else {
        expect(find.byType(ReaderPage), findsNothing);
        expect(find.byType(LegadoBookDetailPage), findsOneWidget);
        expect(
          find.text(mode == '无进度' ? '开始阅读' : '继续阅读 · 第2章'),
          findsOneWidget,
        );
        expect(requests, ['/featured', '/book']);
      }
      expect(tester.takeException(), isNull);
    });
  }
}
