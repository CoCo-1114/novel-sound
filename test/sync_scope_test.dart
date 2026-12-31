import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/sync/sync_capture_work.dart';
import 'package:fqapp/services/sync/sync_document.dart';
import 'package:fqapp/services/sync/sync_scope.dart';
import 'package:fqapp/services/sync/sync_snapshot.dart';

void main() {
  const keys = {
    SyncItem.shelf: ['s|book|novel'],
    SyncItem.history: ['h|book|novel', 'h|audio|audio'],
    SyncItem.watched: ['w|show|episode'],
    SyncItem.stats: ['rt|novel'],
    SyncItem.groups: ['gp|group', 'ga|book'],
    SyncItem.marks: ['bm|bookmark', 'up|paragraph', 'ur|range'],
    SyncItem.rules: ['tr|rule', 'trm|enabled'],
    SyncItem.themes: ['th|meta', 'thp|custom'],
    SyncItem.settings: ['st|reader_font_size', SyncDocument.creationFilterKey],
  };
  for (final item in SyncItem.values) {
    test('${item.label}关闭后保留基线，忽略待恢复删除，不传播本地记录', () async {
      const actor = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
      final scope = SyncScope.fromStorage(null).toggle(item, false);
      final restored = SyncScope.fromStorage(scope.storage);
      expect(restored.disabled, {item});
      final before = SyncSnapshot({
        for (final key in keys.values.expand((v) => v)) key: {'v': 1},
      });
      final selected = restored.filter(before);
      final document = SyncDocument();
      for (final key in before.values.keys) {
        document.change(key, null, actor: actor, wall: 2);
      }
      final projected = restored.project(document);
      final expected = before.values.keys.toSet().difference(
        keys[item]!.toSet(),
      );
      expect(selected.values.keys.toSet(), expected);
      expect(projected.records.keys.toSet(), expected);
      expect(projected.vector, document.vector);
      final diff = await diffLocalSyncCapture(SyncSnapshot({}), before, {
        for (final key in expected) key: {'v': 1},
      }, skippedPrefixes: restored.skippedPrefixes);
      expect(diff.current.values.keys.toSet(), keys[item]!.toSet());
      expect(diff.changes.keys.toSet(), expected);
      expect(restored.toggle(item, true).filter(before).values, before.values);
    });
  }
}
