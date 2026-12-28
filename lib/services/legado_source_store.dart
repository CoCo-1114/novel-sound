import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/legado_book_source.dart';

/// Persistent store for Legado JSON book sources plus per-source isolated
/// cookies, login headers, and custom variables.
///
/// Completely isolated from the host app's Fanqie account login state,
/// bookshelf, reading history, and chapter cache.
class LegadoSourceStore extends ChangeNotifier {
  LegadoSourceStore._();

  static final LegadoSourceStore instance = LegadoSourceStore._();

  static const _sourcesPrefsKey = 'fq_legado_book_sources_v1';
  static const _activeSourcePrefsKey = 'fq_legado_active_source_url_v1';
  static const _cookiesPrefsPrefix = 'fq_legado_cookies_v1_';
  static const _loginHeaderPrefsPrefix = 'fq_legado_login_header_v1_';
  static const _variablePrefsPrefix = 'fq_legado_variable_v1_';

  final List<LegadoBookSource> _sources = [];
  final Map<String, LegadoSourceCheckResult> _checkResults = {};
  final Map<String, Map<String, String>> _cookieCache = {};
  final Map<String, String> _loginHeaderCache = {};
  final Map<String, String> _variableCache = {};

  String? _activeSourceUrl;
  bool _initialized = false;
  Future<void>? _initFuture;

  @visibleForTesting
  Future<SharedPreferences> Function()? preferencesProviderForTest;

  Future<SharedPreferences> _getPrefs() =>
      (preferencesProviderForTest ?? SharedPreferences.getInstance)();

  List<LegadoBookSource> get sources => List.unmodifiable(_sources);

  List<LegadoBookSource> get enabledSources =>
      _sources.where((s) => s.enabled).toList(growable: false);

  String? get activeSourceUrl => _activeSourceUrl;

  LegadoBookSource? get activeSource {
    final url = _activeSourceUrl;
    if (url == null || url.isEmpty) return null;
    for (final s in _sources) {
      if (s.sourceId == url && s.enabled) return s;
    }
    return null;
  }

  /// All distinct group names across imported sources, sorted alphabetically.
  List<String> get allGroups {
    final set = <String>{};
    for (final s in _sources) {
      set.addAll(s.groups);
    }
    final list = set.toList()..sort();
    return list;
  }

  LegadoSourceCheckResult? checkResultOf(String sourceUrl) =>
      _checkResults[sourceUrl];

  LegadoBookSource? findByUrl(String sourceUrl) {
    for (final s in _sources) {
      if (s.sourceId == sourceUrl) return s;
    }
    return null;
  }

  /// Resolve third-party names against installed rules before preview and save.
  /// The first rule at a site retains the pre-variant URL-based identity.
  /// Siblings never change that rule's shelf, session, or active selection.
  List<LegadoBookSource> prepareImport(Iterable<LegadoBookSource> incoming) {
    final byName = <(String, String), LegadoBookSource>{};
    final occupied = <String>{};
    for (final source in _sources) {
      final url = source.bookSourceUrl;
      occupied.add(source.sourceId);
      byName[(url, source.bookSourceName)] = source;
      byName[(url, source.importedName ?? source.bookSourceName)] = source;
    }
    final planned = <String, LegadoBookSource>{};
    for (final row in incoming) {
      final url = row.bookSourceUrl;
      final key = (url, row.bookSourceName);
      final previous = byName[key];
      final source = previous != null
          ? row.copyWith(
              variantName: previous.variantName,
              importedName: previous.importedName,
              bookSourceName: previous.bookSourceName,
            )
          : occupied.contains(url)
          ? row.copyWith(variantName: row.bookSourceName)
          : row;
      byName[key] = source;
      occupied.add(source.sourceId);
      planned[source.sourceId] = source;
    }
    return planned.values.toList(growable: false);
  }

  LegadoBookSource? findByKey(String sourceKey) {
    for (final s in _sources) {
      if (s.sourceKey == sourceKey) return s;
    }
    return null;
  }

  Future<void> init() {
    if (_initialized) return Future<void>.value();
    return _initFuture ??= _init().whenComplete(() => _initFuture = null);
  }

  Future<void> _init() async {
    final prefs = await _getPrefs();
    final raw = prefs.getString(_sourcesPrefsKey);
    _activeSourceUrl = prefs.getString(_activeSourcePrefsKey);
    if (raw != null && raw.isNotEmpty) {
      try {
        final saved = jsonDecode(raw);
        final parsed = <LegadoBookSource>[];
        for (final row in saved is List ? saved : [saved]) {
          if (row is! Map<String, dynamic>) continue;
          // Only trust local identity metadata from our preferences. The
          // public Legado decoder never assigns IDs supplied by a source.
          final variant = row.remove('_fqVariantName');
          final imported = row.remove('_fqImportedName');
          final source = LegadoBookSource.tryFromJson(row);
          if (source == null) continue;
          parsed.add(
            source.copyWith(
              variantName: variant is String ? variant : null,
              importedName: imported is String ? imported : null,
            ),
          );
        }
        _sources
          ..clear()
          ..addAll(parsed);
      } catch (_) {
        // Keep empty list if corrupt rather than crashing startup.
      }
    }
    _initialized = true;
    notifyListeners();
  }

  // Serialize edits with check results so a late response cannot undo an
  // import. A failed write reaches its caller without blocking future edits.
  Future<void>? _writes;

  Future<T> _write<T>(Future<T> Function() change) {
    final previous = _writes;
    Future<T> run() async {
      if (previous != null) await previous;
      await init();
      return change();
    }

    final result = run();
    final pending = result.then<void>((_) {}, onError: (Object _) {});
    _writes = pending;
    pending.whenComplete(() {
      if (identical(_writes, pending)) _writes = null;
    });
    return result;
  }

  Future<void> _commit(
    List<LegadoBookSource> next, {
    Iterable<String> invalidate = const [],
    Map<String, LegadoSourceCheckResult> checks = const {},
  }) async {
    final prefs = await _getPrefs();
    final encoded = jsonEncode(
      next
          .map(
            (s) => {
              ...s.toJson(),
              '_fqVariantName': s.variantName,
              '_fqImportedName': s.importedName,
            },
          )
          .toList(growable: false),
    );
    if (!await prefs.setString(_sourcesPrefsKey, encoded)) {
      throw StateError('书源保存失败');
    }
    _sources
      ..clear()
      ..addAll(next);
    for (final url in invalidate) {
      _checkResults.remove(url);
    }
    _checkResults.addAll(checks);
    if (_activeSourceUrl != null && activeSource == null) {
      _activeSourceUrl = null;
      try {
        await prefs.remove(_activeSourcePrefsKey);
      } finally {
        notifyListeners();
      }
    } else {
      notifyListeners();
    }
  }

  /// Low-level edits address an existing ID. External imports resolve names
  /// again within the write queue in case a previous import has just finished.
  Future<({int added, int updated})> upsertAll(
    List<LegadoBookSource> incoming, {
    bool matchByName = false,
  }) => _write(() async {
    final byUrl = {for (final s in _sources) s.sourceId: s};
    final rows = matchByName ? prepareImport(incoming) : incoming;
    final updates = {for (final s in rows) s.sourceId: s};
    var updated = 0;
    for (final entry in updates.entries) {
      final previous = byUrl[entry.key];
      if (previous != null) updated++;
      byUrl[entry.key] = previous == null
          ? entry.value
          : entry.value.copyWith(
              enabled: previous.enabled,
              bookSourceGroup: previous.bookSourceGroup,
            );
    }
    if (updates.isNotEmpty) {
      await _commit(byUrl.values.toList(), invalidate: updates.keys);
    }
    return (added: updates.length - updated, updated: updated);
  });

  Future<void> _edit(
    Iterable<String> urls,
    LegadoBookSource Function(LegadoBookSource) change,
  ) {
    final selected = urls.toSet();
    return _write(() async {
      if (!_sources.any((s) => selected.contains(s.sourceId))) return;
      await _commit([
        for (final s in _sources) selected.contains(s.sourceId) ? change(s) : s,
      ]);
    });
  }

  Future<void> setEnabled(String sourceUrl, bool enabled) =>
      setAllEnabled([sourceUrl], enabled);

  Future<void> setAllEnabled(Iterable<String> urls, bool enabled) =>
      _edit(urls, (s) => s.copyWith(enabled: enabled));

  Future<void> setGroup(String sourceUrl, String group) =>
      setGroups([sourceUrl], group);

  Future<void> setGroups(Iterable<String> urls, String group) =>
      _edit(urls, (s) => s.copyWith(bookSourceGroup: group.trim()));

  Future<void> setDetails(
    String url, {
    required String name,
    required String group,
    required String comment,
  }) {
    if (name.trim().isEmpty) throw const FormatException('书源名称不能为空');
    return _edit([url], (s) {
      final label = name.trim();
      if (_sources.any(
        (other) =>
            other.sourceId != s.sourceId &&
            other.bookSourceUrl == s.bookSourceUrl &&
            (other.bookSourceName == label || other.importedName == label),
      )) {
        throw const FormatException('同一地址已存在这个名称的书源');
      }
      return s.copyWith(
        bookSourceName: label,
        importedName: label == s.bookSourceName
            ? null
            : s.importedName ?? s.bookSourceName,
        bookSourceGroup: group.trim(),
        bookSourceComment: comment.trim(),
      );
    });
  }

  Future<void> remove(String sourceUrl) async {
    await removeAll([sourceUrl]);
  }

  Future<int> removeAll(Iterable<String> sourceUrls) {
    final selected = sourceUrls.toSet();
    return _write(() async {
      final targets = _sources
          .where((s) => selected.contains(s.sourceId))
          .toList();
      if (targets.isEmpty) return 0;
      await _commit([
        for (final s in _sources)
          if (!selected.contains(s.sourceId)) s,
      ], invalidate: selected);
      for (final s in targets) {
        await clearSourceSession(s.sourceKey);
      }
      return targets.length;
    });
  }

  Future<void> setActiveSource(String? sourceUrl) => _write(() async {
    final norm = (sourceUrl == null || sourceUrl.trim().isEmpty)
        ? null
        : sourceUrl.trim();
    if (norm != null && findByUrl(norm)?.enabled != true) {
      throw StateError('该 Legado 书源未安装或未启用');
    }
    if (_activeSourceUrl == norm) return;
    final prefs = await _getPrefs();
    final saved = norm == null
        ? await prefs.remove(_activeSourcePrefsKey)
        : await prefs.setString(_activeSourcePrefsKey, norm);
    if (!saved) throw StateError('当前书源保存失败');
    _activeSourceUrl = norm;
    notifyListeners();
  });

  Future<bool> recordCheckResult(
    LegadoSourceCheckResult result, {
    required LegadoBookSource checked,
  }) async => (await recordCheckResults({checked: result})).isNotEmpty;

  /// Persist a batch once. Replaced or removed sources must not inherit a
  /// previous rule's result, even when they have the same URL.
  Future<List<LegadoSourceCheckResult>> recordCheckResults(
    Map<LegadoBookSource, LegadoSourceCheckResult> results,
  ) => _write(() async {
    final applied = <String, LegadoSourceCheckResult>{};
    final next = _sources.map((source) {
      final result = results[source];
      if (result == null || result.sourceUrl != source.sourceId) {
        return source;
      }
      applied[result.sourceUrl] = result;
      return source.copyWith(
        respondTime: result.ok ? result.elapsedMs : 180000,
      );
    }).toList();
    if (applied.isNotEmpty) await _commit(next, checks: applied);
    return applied.values.toList();
  });

  /// A batch banner passes its own results. Re-check identity in case the
  /// source was replaced or re-tested after that banner was displayed.
  Future<int> disableFailedSources({Iterable<LegadoSourceCheckResult>? scope}) {
    final selected = scope?.toSet();
    return _write(() async {
      var count = 0;
      final next = _sources.map((source) {
        final result = _checkResults[source.sourceId];
        if (!source.enabled ||
            result == null ||
            result.ok ||
            (selected != null && !selected.contains(result))) {
          return source;
        }
        count++;
        return source.copyWith(
          enabled: false,
          bookSourceGroup: {...source.groups, '失效'}.join(','),
        );
      }).toList();
      if (count > 0) await _commit(next);
      return count;
    });
  }

  // ── Per-source isolated cookie jar, login headers, and variables ───────────

  Future<Map<String, String>> _loadCookies(String sourceKey) async {
    final cached = _cookieCache[sourceKey];
    if (cached != null) return cached;
    try {
      final prefs = await _getPrefs();
      final raw = prefs.getString('$_cookiesPrefsPrefix$sourceKey');
      final map = <String, String>{};
      if (raw != null && raw.isNotEmpty) {
        try {
          final decoded = jsonDecode(raw);
          if (decoded is Map) {
            decoded.forEach((k, v) => map[k.toString()] = v.toString());
          }
        } catch (_) {}
      }
      _cookieCache[sourceKey] = map;
      return map;
    } catch (_) {
      // Optional per-source cookie state failure must degrade to empty instead
      // of crashing source requests or poisoning the in-memory cache.
      return <String, String>{};
    }
  }

  Future<String> getCookieHeader(String sourceKey, {String? key}) async {
    final cookies = await _loadCookies(sourceKey);
    if (key != null && key.isNotEmpty) {
      return cookies[key] ?? '';
    }
    return cookies.entries.map((e) => '${e.key}=${e.value}').join('; ');
  }

  /// Synchronous snapshot of loaded cookies for JS `cookie.getCookie(...)`.
  String getCookieHeaderSync(String sourceKey, {String? key}) {
    final cookies = _cookieCache[sourceKey] ?? const <String, String>{};
    if (key != null && key.isNotEmpty) {
      return cookies[key] ?? '';
    }
    return cookies.entries.map((e) => '${e.key}=${e.value}').join('; ');
  }

  Future<void> mergeCookiesFromHeader(
    String sourceKey,
    String cookieHeader,
  ) async {
    final cookies = await _loadCookies(sourceKey);
    for (final part in cookieHeader.split(';')) {
      final eq = part.indexOf('=');
      if (eq <= 0) continue;
      final k = part.substring(0, eq).trim();
      final v = part.substring(eq + 1).trim();
      final lower = k.toLowerCase();
      if (lower == 'path' ||
          lower == 'domain' ||
          lower == 'expires' ||
          lower == 'max-age' ||
          lower == 'samesite' ||
          lower == 'secure' ||
          lower == 'httponly') {
        continue;
      }
      if (k.isNotEmpty) {
        cookies[k] = v;
      }
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      '$_cookiesPrefsPrefix$sourceKey',
      jsonEncode(cookies),
    );
  }

  void setCookieSync(String sourceKey, String cookieHeader) {
    final cookies = _cookieCache.putIfAbsent(sourceKey, () => {});
    for (final part in cookieHeader.split(';')) {
      final eq = part.indexOf('=');
      if (eq <= 0) continue;
      final k = part.substring(0, eq).trim();
      final v = part.substring(eq + 1).trim();
      if (k.isNotEmpty) cookies[k] = v;
    }
    SharedPreferences.getInstance().then((prefs) {
      prefs.setString('$_cookiesPrefsPrefix$sourceKey', jsonEncode(cookies));
    });
  }

  Future<void> removeCookies(String sourceKey) async {
    _cookieCache.remove(sourceKey);
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('$_cookiesPrefsPrefix$sourceKey');
  }

  Future<String> getLoginHeader(String sourceKey) async {
    final cached = _loginHeaderCache[sourceKey];
    if (cached != null) return cached;
    try {
      final prefs = await _getPrefs();
      final val = prefs.getString('$_loginHeaderPrefsPrefix$sourceKey') ?? '';
      _loginHeaderCache[sourceKey] = val;
      return val;
    } catch (_) {
      return '';
    }
  }

  String getLoginHeaderSync(String sourceKey) =>
      _loginHeaderCache[sourceKey] ?? '';

  Future<void> putLoginHeader(String sourceKey, String headerJson) async {
    _loginHeaderCache[sourceKey] = headerJson;
    final prefs = await _getPrefs();
    await prefs.setString('$_loginHeaderPrefsPrefix$sourceKey', headerJson);
  }

  Future<String> getSourceVariable(String sourceKey) async {
    final cached = _variableCache[sourceKey];
    if (cached != null) return cached;
    try {
      final prefs = await _getPrefs();
      final val = prefs.getString('$_variablePrefsPrefix$sourceKey') ?? '';
      _variableCache[sourceKey] = val;
      return val;
    } catch (_) {
      return '';
    }
  }

  String getSourceVariableSync(String sourceKey) =>
      _variableCache[sourceKey] ?? '';

  Future<void> setSourceVariable(String sourceKey, String value) async {
    _variableCache[sourceKey] = value;
    final prefs = await _getPrefs();
    await prefs.setString('$_variablePrefsPrefix$sourceKey', value);
  }

  /// Hydrate per-source cookies, login headers, and variables into memory
  /// before executing JS rules synchronously. Optional state failures degrade
  /// cleanly per field so one unreadable key never aborts JS evaluation.
  Future<void> hydrateSourceSession(
    String sourceKey, {
    bool loadCookies = true,
  }) async {
    if (loadCookies) {
      try {
        await _loadCookies(sourceKey);
      } catch (_) {}
    }
    try {
      await getLoginHeader(sourceKey);
    } catch (_) {}
    try {
      await getSourceVariable(sourceKey);
    } catch (_) {}
  }

  /// Clear all isolated cookies, login headers, and custom variables for a
  /// single Legado book source. Never touches any other source or host login.
  Future<void> clearSourceSession(String sourceKey) async {
    _cookieCache.remove(sourceKey);
    _loginHeaderCache.remove(sourceKey);
    _variableCache.remove(sourceKey);
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('$_cookiesPrefsPrefix$sourceKey');
    await prefs.remove('$_loginHeaderPrefsPrefix$sourceKey');
    await prefs.remove('$_variablePrefsPrefix$sourceKey');
  }

  @visibleForTesting
  void resetForTest() {
    _writes = null;
    _sources.clear();
    _checkResults.clear();
    _cookieCache.clear();
    _loginHeaderCache.clear();
    _variableCache.clear();
    _activeSourceUrl = null;
    _initialized = false;
    _initFuture = null;
    preferencesProviderForTest = null;
  }
}
