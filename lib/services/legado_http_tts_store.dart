import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'audio_preferences.dart';
import 'legado_http_tts_import.dart';
import 'legado_http_tts_rule.dart';
import 'platform_capabilities.dart';

/// Persisted user-defined HTTP speech rules and the currently selected source.
class LegadoHttpTtsStore extends ChangeNotifier {
  LegadoHttpTtsStore._();

  static final instance = LegadoHttpTtsStore._();
  static const _rulesKey = 'legado_http_tts_rules_v1';
  static const _selectedKey = 'legado_http_tts_selected_v1';

  List<LegadoHttpTtsRule> _rules = const [];
  String? _selectedId;
  bool _loaded = false;
  Future<void>? _loading;
  Future<void> _writes = Future<void>.value();

  List<LegadoHttpTtsRule> get rules => _rules;
  String? get selectedId => _selectedId;
  bool get hasRules => _rules.isNotEmpty;

  LegadoHttpTtsRule? get selectedRule {
    final id = _selectedId;
    if (id == null) return null;
    for (final rule in _rules) {
      if (rule.id == id) return rule;
    }
    return null;
  }

  Future<void> load() {
    if (_loaded) return Future<void>.value();
    return _loading ??= _load();
  }

  Future<void> _load() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      final raw = preferences.getString(_rulesKey);
      final parsed = <LegadoHttpTtsRule>[];
      if (raw != null && raw.isNotEmpty) {
        final values = jsonDecode(raw);
        if (values is List) {
          for (final value in values) {
            if (value is Map) {
              try {
                parsed.add(LegadoHttpTtsRule.fromJson(value));
              } on FormatException {
                // One malformed saved rule must not hide the remaining rules.
              }
            }
          }
        }
      }
      _rules = List.unmodifiable(parsed);
      final selected = preferences.get(_selectedKey);
      _selectedId =
          selected is String && _rules.any((rule) => rule.id == selected)
          ? selected
          : null;
      _loaded = true;
    } catch (_) {
      _rules = const [];
      _selectedId = null;
      _loaded = true;
    } finally {
      _loading = null;
      notifyListeners();
    }
  }

  Future<void> saveRule(LegadoHttpTtsRule rule, {bool select = false}) =>
      _enqueue(() async {
        rule.validate();
        final next = {
          for (final existing in _rules) existing.id: existing,
          rule.id: rule,
        };
        await _persist(
          next.values.toList(),
          selectedId: select ? rule.id : _selectedId ?? rule.id,
        );
      });

  LegadoHttpTtsImport planImport(
    List<LegadoHttpTtsRule> imported, {
    String? refreshUrl,
  }) => LegadoHttpTtsImport.plan(
    previous: _rules,
    selectedId: _selectedId,
    incoming: imported,
    refreshUrl: refreshUrl,
  );

  /// Only the previewed import path can revoke a previously selected service.
  Future<void> importRules(List<LegadoHttpTtsRule> imported) =>
      _enqueue(() async {
        final plan = planImport(imported);
        if (plan.clearsSelection) {
          throw const FormatException('导入会替换默认朗读服务，请先确认变更');
        }
        await _persist(plan.rules, selectedId: _selectedId);
      });

  Future<void> applyImport(LegadoHttpTtsImport plan) => _enqueue(() async {
    if (!identical(_rules, plan.previous)) {
      throw StateError('规则已发生变化，请重新预览后再导入');
    }
    await _persist(
      plan.rules,
      selectedId: plan.clearsSelection ? null : _selectedId,
    );
  });

  Future<void> select(String id) => _enqueue(() async {
    if (!_rules.any((rule) => rule.id == id)) {
      throw const FormatException('找不到所选 HTTP 朗读规则');
    }
    await _persist(_rules, selectedId: id);
  });

  Future<void> delete(String id) => _enqueue(() async {
    final wasSelected = _selectedId == id;
    final next = _rules.where((rule) => rule.id != id).toList();
    if (next.length == _rules.length) return;
    await _persist(next, selectedId: wasSelected ? null : _selectedId);
  });

  String exportJson([Set<String>? ids]) =>
      const JsonEncoder.withIndent('  ').convert([
        for (final rule in _rules)
          if (ids == null || ids.contains(rule.id)) rule.toJson(),
      ]);

  Future<void> deleteMany(
    Set<String> ids, {
    required List<LegadoHttpTtsRule> expected,
  }) => _enqueue(() async {
    if (!identical(_rules, expected)) throw StateError('规则已发生变化，请重新选择');
    final next = _rules.where((rule) => !ids.contains(rule.id)).toList();
    if (next.length == _rules.length) return;
    await _persist(
      next,
      selectedId: ids.contains(_selectedId) ? null : _selectedId,
    );
  });

  LegadoHttpTtsImport planRefreshAll(
    Map<String, List<LegadoHttpTtsRule>> sources,
  ) => LegadoHttpTtsImport.refreshAll(
    previous: _rules,
    selectedId: _selectedId,
    sources: sources,
  );

  Future<void> _revokeSelection() async {
    _selectedId = null;
    notifyListeners();
    if (!supportsSystemTts) return;
    final prefs = AudioPreferences.instance;
    await prefs.load();
    if (prefs.listenEngine.value == ListenEngine.http) {
      await prefs.setListenEngine(ListenEngine.system);
    }
  }

  // Serialize reads with writes too. A concurrent import must not restore a
  // deleted source from a snapshot taken before the delete was persisted.
  Future<void> _enqueue(Future<void> Function() action) {
    final write = _writes.then((_) async {
      await load();
      await action();
    });
    _writes = write.catchError((Object _) {});
    return write;
  }

  Future<void> _persist(
    List<LegadoHttpTtsRule> next, {
    required String? selectedId,
  }) async {
    final preferences = await SharedPreferences.getInstance();
    final encoded = jsonEncode([for (final rule in next) rule.toJson()]);
    try {
      // Never persist a replacement before clearing consent. If the second
      // write fails, a retry can keep the old rule, but cannot keep using it.
      if (selectedId == null && preferences.containsKey(_selectedKey)) {
        if (!await preferences.remove(_selectedKey)) {
          throw StateError('HTTP 朗读默认规则清除失败');
        }
      }
      if (selectedId == null && _selectedId != null) await _revokeSelection();
      if (!identical(next, _rules) &&
          !await preferences.setString(_rulesKey, encoded)) {
        throw StateError('HTTP 朗读规则保存失败');
      }
      if (selectedId != null &&
          selectedId != _selectedId &&
          !await preferences.setString(_selectedKey, selectedId)) {
        throw StateError('HTTP 朗读默认规则保存失败');
      }
    } catch (_) {
      // SharedPreferences updates its cache even when a platform write fails.
      await preferences.reload();
      rethrow;
    }
    _rules = List.unmodifiable(next);
    _selectedId = selectedId;
    _loaded = true;
    notifyListeners();
  }

  @visibleForTesting
  void resetForTest() {
    _rules = const [];
    _selectedId = null;
    _loaded = false;
    _loading = null;
    _writes = Future<void>.value();
  }
}
