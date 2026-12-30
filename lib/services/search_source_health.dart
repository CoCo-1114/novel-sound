import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// Local observations used only to order later searches. A slow or failing
/// source remains enabled and can always be explicitly selected or retried.
class SearchSourceHealth {
  const SearchSourceHealth({
    this.elapsedMs = 0,
    this.failures = 0,
    this.preferredScript,
  });

  final int elapsedMs;
  final int failures;
  final String? preferredScript;

  int get priority => failures * 30000 + elapsedMs;
}

class SearchSourceHealthStore {
  SearchSourceHealthStore();

  static final instance = SearchSourceHealthStore();
  static const _key = 'search.sourceHealth.v1';
  static const _limit = 4000;
  final _values = <String, SearchSourceHealth>{};
  Future<void>? _loading;
  bool _loaded = false;
  Future<void>? _writes;

  SearchSourceHealth? operator [](String id) => _values[id];

  Future<void> load() {
    if (_loaded) return Future.value();
    return _loading ??= _load()
        .then((_) {
          _loaded = true;
        })
        .whenComplete(() => _loading = null);
  }

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null) return;
    Object? data;
    try {
      data = jsonDecode(raw);
    } on FormatException {
      // Derived, optional metadata can be regenerated from the next search.
      return;
    }
    if (data is! Map) return;
    for (final entry in data.entries.take(_limit)) {
      final v = entry.value;
      if (entry.key is! String || v is! Map) continue;
      final elapsed = v['elapsedMs'];
      final failures = v['failures'];
      final script = v['preferredScript'];
      if (elapsed is! int || elapsed < 0 || failures is! int || failures < 0) {
        continue;
      }
      _values[entry.key as String] = SearchSourceHealth(
        elapsedMs: elapsed.clamp(0, 600000),
        failures: failures.clamp(0, 10),
        preferredScript: script == 'traditional' || script == 'simplified'
            ? script as String
            : null,
      );
    }
  }

  void observe(
    String id, {
    required Duration elapsed,
    required bool failed,
    String? preferredScript,
  }) {
    final previous = _values.remove(id);
    _values[id] = SearchSourceHealth(
      elapsedMs: elapsed.inMilliseconds.clamp(0, 600000),
      failures: failed ? ((previous?.failures ?? 0) + 1).clamp(0, 10) : 0,
      preferredScript: preferredScript ?? previous?.preferredScript,
    );
    while (_values.length > _limit) {
      _values.remove(_values.keys.first);
    }
  }

  Future<void> save() {
    final json = jsonEncode({
      for (final e in _values.entries)
        e.key: {
          'elapsedMs': e.value.elapsedMs,
          'failures': e.value.failures,
          if (e.value.preferredScript != null)
            'preferredScript': e.value.preferredScript,
        },
    });
    final op = (_writes ?? Future<void>.value()).then((_) async {
      final prefs = await SharedPreferences.getInstance();
      if (!await prefs.setString(_key, json)) {
        throw StateError('未能保存搜索来源响应记录');
      }
    });
    // Let each caller observe its own error without breaking later writes.
    final pending = op.catchError((Object _) {});
    _writes = pending;
    pending.whenComplete(() {
      if (identical(_writes, pending)) _writes = null;
    });
    return op;
  }
}
