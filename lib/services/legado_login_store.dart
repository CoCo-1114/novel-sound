import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/legado_book_source.dart';
import 'native_secure_key_storage.dart';
import 'secure_key_storage.dart';

/// User-entered fields stay outside source JSON, backups and preferences.
/// A changed script at the same URL must ask for its own permission again.
class LegadoLoginStore {
  LegadoLoginStore({SecureKeyStorage? storage})
    : _storage = storage ?? NativeSecureKeyStorage();

  final SecureKeyStorage _storage;
  final _entries =
      <String, ({String signature, Map<String, String> fields, bool saved})>{};
  final _epochs = <String, int>{};
  final _signatures = Expando<String>();
  late Future<void> _pending = Future.value();

  String _key(String id) => 'fq_login_v1_$id';

  String _signature(LegadoBookSource source) {
    return _signatures[source] ??= sha256
        .convert(
          utf8.encode(
            jsonEncode(
              source.toJson()..removeWhere(
                (k, _) => const {
                  'bookSourceName',
                  'bookSourceGroup',
                  'bookSourceComment',
                  'enabled',
                  'enabledExplore',
                  'lastUpdateTime',
                  'respondTime',
                  'customOrder',
                  'weight',
                }.contains(k),
              ),
            ),
          ),
        )
        .toString();
  }

  Future<T> _queue<T>(Future<T> Function() action) {
    final operation = _pending.then((_) => action());
    // The caller observes the original failure. Keep subsequent deletes runnable.
    _pending = operation.then<void>((_) {}, onError: (Object _) {});
    return operation;
  }

  Future<Map<String, String>?> read(LegadoBookSource source) {
    final id = source.sourceKey;
    final epoch = _epochs[id];
    final signature = _signature(source);
    return _queue(() async {
      if (epoch != _epochs[id]) return null;
      final entry = _entries[id];
      if (entry != null) {
        return entry.signature == signature ? entry.fields : null;
      }
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getString(_key(id)) != signature) return null;
      final raw = await _storage.read(_key(id));
      if (raw == null || epoch != _epochs[id]) return null;
      final data = jsonDecode(raw) as Map;
      if (data['signature'] != signature) return null;
      final values = Map<String, String>.unmodifiable(
        (data['fields'] as Map).cast<String, String>(),
      );
      _entries[id] = (signature: signature, fields: values, saved: true);
      return values;
    });
  }

  bool remembered(LegadoBookSource source) {
    final entry = _entries[source.sourceKey];
    return entry != null &&
        entry.saved &&
        entry.signature == _signature(source);
  }

  Future<void> save(
    LegadoBookSource source,
    Map<String, String> fields, {
    required bool remember,
  }) {
    final id = source.sourceKey;
    final signature = _signature(source);
    final epoch = _epochs[id];
    final values = Map<String, String>.unmodifiable(fields);
    return _queue(() async {
      if (epoch != _epochs[id]) throw StateError('登录状态已清除');
      if (remember) {
        final prefs = await SharedPreferences.getInstance();
        await _storage.write(
          _key(id),
          jsonEncode({'signature': signature, 'fields': values}),
        );
        if (!await prefs.setString(_key(id), signature)) {
          await _storage.delete(_key(id));
          throw StateError('无法保存登录资料');
        }
      } else {
        await _removeSaved(id);
      }
      if (epoch != _epochs[id]) throw StateError('登录状态已清除');
      _entries[id] = (signature: signature, fields: values, saved: remember);
    });
  }

  Future<void> _removeSaved(String id) async {
    final prefs = await SharedPreferences.getInstance();
    final key = _key(id);
    if (!prefs.containsKey(key)) return;
    await _storage.delete(key);
    if (!await prefs.remove(key)) throw StateError('无法清除登录资料');
  }

  Future<void> clear(String id) {
    _epochs[id] = (_epochs[id] ?? 0) + 1;
    _entries.remove(id);
    return _queue(() => _removeSaved(id));
  }

  @visibleForTesting
  void forgetMemory() => _entries.clear();
}
