import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/models/library_backup.dart';
import 'package:fqapp/models/legado_source_backup.dart';
import 'package:fqapp/pages/legado_import_link.dart';
import 'package:fqapp/services/backup_snapshot_store.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_reader_bridge.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:fqapp/services/library_backup_service.dart';
import 'package:fqapp/services/library_store.dart';
import 'package:fqapp/services/shelf_group_store.dart';
import 'package:fqapp/services/shelf_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final store = LegadoSourceStore.instance;
  const site = LegadoBookSource(
    bookSourceUrl: 'https://example.org/path#1',
    bookSourceName: '示例',
    bookSourceGroup: 'A',
    searchUrl: '/s?q={{key}}',
  );

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    store.resetForTest();
  });
  tearDown(store.resetForTest);

  test('仅接受指向网络书源的外部导入地址，保留内嵌查询参数', () {
    for (final prefix in [
      'legado://import/booksource',
      'yuedu://booksource/importonline',
    ]) {
      expect(
        LegadoImportLinks.targetOf(
          '$prefix?src=https%3A%2F%2Fexample.org%2Fsrc%3Fa%3D1%26b%3D2',
        ).toString(),
        'https://example.org/src?a=1&b=2',
      );
      expect(
        LegadoImportLinks.targetOf(
          '$prefix?src=https://example.org/a?x=1&y=2',
        ).toString(),
        'https://example.org/a?x=1&y=2',
      );
      for (final url in [
        'file:///a',
        'http://name@example.org/',
        'javascript:alert(1)',
        '%XX',
      ]) {
        expect(LegadoImportLinks.targetOf('$prefix?src=$url'), isNull);
      }
    }
    expect(
      LegadoImportLinks.targetOf(
        'legado://import/rsssource?src=https://example.org',
      ),
      isNull,
    );
  });

  test('可移植备份保留旧同址书源和关联书籍，默认不含书源或运行时会话', () async {
    final dir = await Directory.systemTemp.createTemp('fqapp-legado-backup-');
    Hive.init(dir.path);
    addTearDown(() async {
      await ShelfGroupStore.instance.whenIdle();
      await Hive.close();
      await dir.delete(recursive: true);
    });
    await LibraryStore.instance.init();
    await ShelfStore.instance.init();
    await ShelfGroupStore.instance.init();
    final other = site.copyWith(
      bookSourceName: '旧分支',
      variantName: '乙',
      importedName: '乙',
      enabled: false,
    );
    await store.upsertAll([site, other]);
    await store.setSourceVariable(other.sourceKey, 'do-not-export-session');
    final book = LegadoBookItem(
      sourceUrl: other.sourceId,
      sourceName: other.bookSourceName,
      bookUrl: 'https://example.org/books/4',
      name: '测试',
      tocUrl: 'https://example.org/4/toc',
    );
    expect(await LegadoReaderBridge.rememberBook(other, book), isTrue);
    await ShelfStore.instance.add(
      LegadoReaderBridge.toShelfMediaItem(other, book),
    );
    final service = LibraryBackupService();
    expect((await service.capture(includeAi: false)).legado, isNull);
    final bytes = (await service.capture(
      includeAi: false,
      includeLegado: true,
    )).encode();
    expect(utf8.decode(bytes), isNot(contains('do-not-export-session')));
    final backup = LibraryBackup.decode(bytes);
    expect(backup.legado!.sources, hasLength(2));
    expect(backup.legado!.books.keys, [book.scopedBookId]);
    await store.restoreBackup([], replace: true);
    await LegadoReaderBridge.restoreSavedBooks({}, replace: true);
    await service.restore(backup, captureSnapshot: false);
    store.resetForTest();
    await store.init();
    expect(store.findByKey(other.sourceKey)!.enabled, isFalse);
    expect(store.findByKey(other.sourceKey)!.bookSourceName, '旧分支');
    expect(
      (await LegadoReaderBridge.loadRememberedBook(book.scopedBookId))!.tocUrl,
      book.tocUrl,
    );
    expect(await store.getSourceVariable(other.sourceKey), isEmpty);
    expect(await backup.legado!.restore(), (added: 0, updated: 2));
    final snapshots = BackupSnapshotStore(
      supportDirectoryProvider: () async => dir,
    );
    final snapshot = await snapshots.capture(reason: '测试书源回滚');
    await store.restoreBackup([], replace: true);
    await LegadoReaderBridge.restoreSavedBooks({}, replace: true);
    await snapshots.rollback(snapshot.id);
    expect(store.findByKey(other.sourceKey)!.bookSourceName, '旧分支');
    expect(
      (await LegadoReaderBridge.loadRememberedBook(book.scopedBookId))!.bookUrl,
      book.bookUrl,
    );
    final broken = backup.legado!.toJson()
      ..['books'] = {'invalid': backup.legado!.books.values.first};
    expect(() => LegadoSourceBackup.fromJson(broken), throwsFormatException);
    expect(
      () => LegadoSourceBackup.fromJson({
        'sources': [site.toJson(), site.toJson()],
        'books': {},
      }),
      throwsFormatException,
    );
  });
}
