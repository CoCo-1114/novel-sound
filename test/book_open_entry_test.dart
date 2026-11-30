import 'dart:convert';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/pages/detail_page.dart';
import 'package:fqapp/services/book_open_preferences.dart';
import 'package:fqapp/services/novel_plugins.dart';

import 'support/fakes.dart';

/// `openBookDetail` 的入口分流（issue #103）：书架入口读书架那条偏好，发现入口
/// 读发现那条。DetailPage 自身「进不进阅读器」的行为由 detail_page_test 覆盖，
/// 这里只断言统一入口把哪条偏好交给了它。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    BookOpenPreferences.instance.resetForTest();
  });

  testWidgets('书架入口与发现入口各读各自的开关', (tester) async {
    await BookOpenPreferences.instance.setShelfDirectReader(true);
    await BookOpenPreferences.instance.setDiscoverDirectReader(false);

    expect(await _autoOpenReaderOf(tester, BookOpenEntry.shelf), isTrue);
    expect(await _autoOpenReaderOf(tester, BookOpenEntry.discover), isFalse);
  });

  testWidgets('反过来设置时同样按来源取', (tester) async {
    await BookOpenPreferences.instance.setShelfDirectReader(false);
    await BookOpenPreferences.instance.setDiscoverDirectReader(true);

    expect(await _autoOpenReaderOf(tester, BookOpenEntry.shelf), isFalse);
    expect(await _autoOpenReaderOf(tester, BookOpenEntry.discover), isTrue);
  });
}

Future<bool> _autoOpenReaderOf(WidgetTester tester, BookOpenEntry entry) async {
  final registry = NovelPluginRegistry(
    supportsZipPackages: true,
    bridge: (action, arguments, archive) async {
      final value = action == 'list'
          ? {
              'value': [
                {
                  'sourceId': 'catalog',
                  'name': '测试书源',
                  'version': '1.0.0',
                  'publisher': 'fixture-publisher',
                  'protocol': 'json-v1',
                },
              ],
            }
          : {'value': <String, Object?>{}};
      final body = utf8.encode(jsonEncode(value));
      if (action != 'request') return Uint8List.fromList(body);
      final response = Uint8List(4 + body.length);
      ByteData.sublistView(response).setInt32(0, 200);
      response.setRange(4, response.length, body);
      return response;
    },
  );
  addTearDown(registry.dispose);
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () => openBookDetail(
                context,
                _book,
                entry: entry,
                novelRegistry: registry,
                connectivity: () async => (online: true, metered: false),
                cache: MemoryChapterCache(),
                readerStore: MemoryReaderStore(),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  // openBookDetail 先等偏好加载完再 push，两个 pump 才保证路由已建好。
  await tester.pump();
  await tester.pump();
  final detail = tester.widget<DetailPage>(find.byType(DetailPage));
  final autoOpenReader = detail.autoOpenReader;
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
  return autoOpenReader;
}

final _book = MediaItem(
  id: 'book',
  title: '测试书',
  cover: '',
  author: '',
  badge: '',
  ep: '',
  kind: 'book',
);
