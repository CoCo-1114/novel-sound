import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_reader_bridge.dart';
import 'package:fqapp/services/shelf_cover_store.dart';
import 'package:fqapp/services/shelf_store.dart';

class _MappingStore extends InMemorySharedPreferencesStore {
  _MappingStore() : super.withData({});
  bool fail = false;

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (fail && key.endsWith('fq_legado_saved_books_v1')) return false;
    return super.setValue(valueType, key, value);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const source = LegadoBookSource(
    bookSourceName: '样本',
    bookSourceUrl: 'https://shelf.example.test',
  );
  const book = LegadoBookItem(
    sourceName: '样本',
    sourceUrl: 'https://shelf.example.test',
    bookUrl: 'https://shelf.example.test/book',
    name: '山河',
    tocUrl: 'https://shelf.example.test/toc',
    coverUrl: 'https://shelf.example.test/original.png',
  );
  const custom = ShelfCoverDraft.link('https://shelf.example.test/custom.png');
  final item = LegadoReaderBridge.toShelfMediaItem(source, book);
  final shelf = ShelfStore.instance;
  late _MappingStore backing;
  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('shelf-mapping-');
    final platform = SharedPreferencesStorePlatform.instance;
    addTearDown(() async {
      SharedPreferences.resetStatic();
      SharedPreferencesStorePlatform.instance = platform;
      await Hive.close();
      await dir.delete(recursive: true);
    });
    Hive.init(dir.path);
    SharedPreferences.resetStatic();
    backing = _MappingStore();
    SharedPreferencesStorePlatform.instance = backing;
    await shelf.init();
  });

  Future<LegadoBookItem?> reopen() async {
    // setString optimistically populates the preferences cache even on false.
    SharedPreferences.resetStatic();
    await Hive.box<dynamic>(ShelfStore.boxName).close();
    await shelf.init();
    return LegadoReaderBridge.loadRememberedBook(book.scopedBookId);
  }

  for (final draft in [null, custom]) {
    test('主动加架时关联写入失败不落架，重试后重开保留${draft == null ? "原封面" : "自选封面"}', () async {
      backing.fail = true;
      await expectLater(
        LegadoReaderBridge.toggleShelf(source, book, draft: draft),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('书源'),
          ),
        ),
      );
      expect(shelf.recordOf(item), isNull);
      expect(await reopen(), isNull);
      expect(shelf.recordOf(item), isNull);

      backing.fail = false;
      expect(
        await LegadoReaderBridge.toggleShelf(source, book, draft: draft),
        isTrue,
      );
      final restored = await reopen();
      expect(restored?.bookUrl, book.bookUrl);
      expect(restored?.tocUrl, book.tocUrl);
      expect(restored?.coverUrl, book.coverUrl);
      expect(shelf.recordOf(item)?.item.cover, draft?.link ?? book.coverUrl);

      // Removal only requires a successful identity read.
      backing.fail = true;
      expect(await LegadoReaderBridge.toggleShelf(source, book), isFalse);
      expect(shelf.recordOf(item), isNull);
    });
  }
}
