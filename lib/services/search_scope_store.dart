import 'dart:async';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/search_scope.dart';

class SearchScopePreferences {
  const SearchScopePreferences({
    this.recent = const [],
    this.pinnedIds = const {},
    this.combinations = const [],
  });

  final List<SearchScope> recent;
  final Set<String> pinnedIds;
  final List<SearchScope> combinations;
}

/// Local search UI preferences, separate from active source and login stores.
class SearchScopeStore {
  SearchScopeStore();

  static final instance = SearchScopeStore();
  static const _key = 'search_scope_preferences_v1';
  Future<void> _writes = Future<void>.value();
  Zone _zone = Zone.current;
  int _pendingWrites = 0;

  void _currentZone() {
    if (!identical(_zone, Zone.current) && _pendingWrites == 0) {
      _zone = Zone.current;
      _writes = Future<void>.value();
    }
  }

  Future<Map<String, dynamic>> _read() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.get(_key);
    if (raw == null) return {};
    try {
      final json = raw is String ? jsonDecode(raw) : null;
      if (json is Map<String, dynamic>) {
        _restoreCombinationNames(json);
        return json;
      }
    } on FormatException {
      // Keep a corrupt selection restricted rather than silently searching all.
    }
    return {
      'current': const SearchScope.selection(ids: {}, label: '待重新选择').toJson(),
    };
  }

  // Older records did not distinguish a saved name from a catalog label.
  // Only infer a name when both the source set and the label match.
  void _restoreCombinationNames(Map<String, dynamic> raw) {
    final combinations = raw['combinations'];
    final saved = <String, Map<String, dynamic>>{};
    if (combinations is List) {
      for (final entry in combinations.whereType<Map<String, dynamic>>()) {
        entry['named'] = true;
        if (entry['label'] case final String name) saved[name.trim()] = entry;
      }
    }
    final recent = raw['recent'];
    final candidates = [raw['current'], if (recent is List) ...recent];
    for (final entry in candidates.whereType<Map<String, dynamic>>()) {
      if (entry['kind'] != 'selection' || entry.containsKey('named')) continue;
      final scope = _scope(entry);
      if (scope == null) continue;
      entry['named'] = _scope(saved[scope.label]) == scope;
    }
  }

  SearchScope? _scope(Object? value) {
    if (value is! Map<String, dynamic>) return null;
    try {
      return SearchScope.fromJson(value);
    } on FormatException {
      return const SearchScope.selection(ids: {}, label: '待重新选择');
    }
  }

  List<SearchScope> _scopes(Object? value) => value is List
      ? value.map(_scope).whereType<SearchScope>().toList(growable: false)
      : const [];

  Future<SearchScope?> load() async {
    _currentZone();
    await _writes;
    final raw = await _read();
    if (!raw.containsKey('current')) return null;
    return _scope(raw['current']) ??
        const SearchScope.selection(ids: {}, label: '待重新选择');
  }

  Future<SearchScopePreferences> preferences() async {
    _currentZone();
    await _writes;
    final raw = await _read();
    return SearchScopePreferences(
      recent: _scopes(raw['recent']),
      combinations: _scopes(raw['combinations']),
      pinnedIds: Set.unmodifiable(
        raw['pinned'] is List
            ? (raw['pinned'] as List).whereType<String>().where(
                SearchScope.isSourceId,
              )
            : const <String>[],
      ),
    );
  }

  Future<void> _update(void Function(Map<String, dynamic>) update) {
    _currentZone();
    ++_pendingWrites;
    final next = _writes.then((_) async {
      final raw = await _read();
      update(raw);
      final prefs = await SharedPreferences.getInstance();
      if (!await prefs.setString(_key, jsonEncode(raw))) {
        throw StateError('搜索范围未能保存，请重试');
      }
    });
    final completed = next.whenComplete(() => --_pendingWrites);
    _writes = completed.then<void>((_) {}, onError: (Object _) {});
    return completed;
  }

  Future<void> remember(SearchScope scope) => _update((raw) {
    raw['current'] = scope.toJson();
    raw['recent'] = [
      scope,
      ..._scopes(raw['recent']).where((previous) => previous != scope),
    ].take(12).map((item) => item.toJson()).toList(growable: false);
  });

  Future<void> pin(String id, bool value) => _update((raw) {
    if (!SearchScope.isSourceId(id)) throw const FormatException('来源标识无效');
    final pinned = raw['pinned'] is List
        ? (raw['pinned'] as List).whereType<String>().toSet()
        : <String>{};
    value ? pinned.add(id) : pinned.remove(id);
    raw['pinned'] = pinned.toList()..sort();
  });

  Future<void> saveCombination(SearchScope scope) => _update((raw) {
    if (scope.kind != SearchScopeKind.selection || scope.ids.isEmpty) {
      throw const FormatException('请先选择来源再保存组合');
    }
    raw['combinations'] = [
      scope.toJson()..['named'] = true,
      ..._scopes(
        raw['combinations'],
      ).where((item) => item.label != scope.label).map((item) => item.toJson()),
    ];
  });

  Future<void> removeCombination(String label) => _update((raw) {
    raw['combinations'] = _scopes(raw['combinations'])
        .where((item) => item.label != label)
        .map((item) => item.toJson())
        .toList(growable: false);
  });
}
