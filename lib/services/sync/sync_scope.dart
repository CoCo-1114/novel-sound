import 'sync_document.dart';
import 'sync_snapshot.dart';

/// Stable device-local IDs. The prefixes are the existing sync wire format.
enum SyncItem {
  shelf('书架与收藏', ['s|']),
  history('阅读进度', ['h|'], '阅读、听书与观看历史'),
  watched('已看剧集', ['w|']),
  stats('阅读统计', ['rt|']),
  groups('书架分组', ['gp|', 'ga|']),
  marks('书签与划线', ['bm|', 'up|', 'ur|']),
  rules('替换规则', ['tr|', 'trm|']),
  themes('主题与外观', ['th|', 'thp|'], '应用主题、主题包、深浅色、墨水屏与 OLED 模式'),
  settings('便携设置', ['st|'], '阅读器样式、书架布局和音频等设置');

  const SyncItem(this.label, this.prefixes, [this.description]);
  final String label;
  final List<String> prefixes;
  final String? description;
}

class SyncScope {
  static const all = SyncScope._({});
  const SyncScope._(this.disabled);
  final Set<SyncItem> disabled;

  factory SyncScope.fromStorage(Object? raw) {
    if (raw == null) return all;
    if (raw is! List || raw.any((id) => id is! String)) {
      throw const FormatException('同步范围读取失败');
    }
    return SyncScope._(
      Set.unmodifiable(
        SyncItem.values.where((item) => raw.contains(item.name)),
      ),
    );
  }

  List<String> get storage => [for (final item in disabled) item.name];
  bool includes(SyncItem item) => !disabled.contains(item);
  bool get isEmpty => disabled.length == SyncItem.values.length;
  SyncScope toggle(SyncItem item, bool value) {
    final next = {...disabled};
    if (value) {
      next.remove(item);
    } else {
      next.add(item);
    }
    return SyncScope._(Set.unmodifiable(next));
  }

  Set<String> get skippedPrefixes => {
    for (final item in disabled) ...item.prefixes,
  };
  bool _allows(String key) =>
      !disabled.any((item) => item.prefixes.any(key.startsWith));

  SyncSnapshot filter(SyncSnapshot source) => disabled.isEmpty
      ? source
      : SyncSnapshot({
          for (final e in source.values.entries)
            if (_allows(e.key)) e.key: e.value,
        });

  /// Keep the version vector intact, including counters used by omitted rows.
  /// When replacing our cloud slot, carry forward its previous disabled rows
  /// verbatim. Neither local edits nor tombstones may replace those rows.
  SyncDocument project(SyncDocument source, {SyncDocument? previousSlot}) {
    if (disabled.isEmpty) return source;
    return SyncDocument(
      vector: Map.of(source.vector),
      records: {
        for (final e in source.records.entries)
          if (_allows(e.key)) e.key: e.value,
        if (previousSlot != null)
          for (final e in previousSlot.records.entries)
            if (!_allows(e.key)) e.key: e.value,
      },
    );
  }
}
