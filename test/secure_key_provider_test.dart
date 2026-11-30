import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/secure_key_provider.dart';

/// The bootstrap awaits this provider during startup, so a secure-storage
/// call that never resolves must degrade (null) instead of hanging startup
/// forever — a wedged Keystore, or an unmocked platform channel in widget
/// tests, both present as a Future that never completes.
void main() {
  test('Linux never replaces a malformed persisted key', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final storage = InMemorySecureKeyStorage();
    await storage.write(SecureKeyProvider.hiveBoxKeyName, 'malformed');
    expect(await SecureKeyProvider(storage: storage).getOrCreateKey(), isNull);
    expect(await storage.read(SecureKeyProvider.hiveBoxKeyName), 'malformed');
  });

  test('timed-out storage operations do not overlap retries', () async {
    final provider = SecureKeyProvider(
      storage: _HangingStorage(),
      storageTimeout: const Duration(milliseconds: 100),
    );
    final stopwatch = Stopwatch()..start();
    expect(await provider.getOrCreateKey(), isNull);
    expect(stopwatch.elapsedMilliseconds, lessThan(5000));

    final storage = _HangingStorage(hangRead: false);
    final writing = SecureKeyProvider(
      storage: storage,
      storageTimeout: const Duration(milliseconds: 100),
    );
    expect(await writing.getOrCreateKey(), isNull);
    writing.retryFailedKey();
    expect(await writing.getOrCreateKey(), isNull);
    expect(storage.reads, 1);
    expect(storage.writes, 1);
    storage.writeCompleted.complete();
    await Future<void>.delayed(Duration.zero);
    writing.retryFailedKey();
    expect(await writing.getOrCreateKey(), base64Decode(storage.value!));
    expect(storage.reads, 2);
    expect(storage.writes, 1);
  });

  test(
    'a failed load is cached: the next lookup returns null at once',
    () async {
      final storage = _HangingStorage();
      final provider = SecureKeyProvider(
        storage: storage,
        storageTimeout: const Duration(milliseconds: 100),
      );
      expect(await provider.getOrCreateKey(), isNull);
      final stopwatch = Stopwatch()..start();
      expect(await provider.getOrCreateKey(), isNull);
      // Would take another full timeout if the failure were not cached.
      expect(stopwatch.elapsedMilliseconds, lessThan(50));
      provider.retryFailedKey();
      expect(await provider.getOrCreateKey(), isNull);
      expect(storage.reads, 1);
    },
  );

  test('a failed read retries the persisted key on explicit retry', () async {
    final storage = _ThrowingStorage();
    final key = List<int>.filled(32, 17);
    storage.values[SecureKeyProvider.hiveBoxKeyName] = base64Encode(key);
    final provider = SecureKeyProvider(
      storage: storage,
      storageTimeout: const Duration(milliseconds: 100),
    );
    expect(await provider.getOrCreateKey(), isNull);
    storage.throwOnRead = false;
    expect(await provider.getOrCreateKey(), isNull);
    expect(storage.reads, 1);
    provider.retryFailedKey();
    expect(await provider.getOrCreateKey(), key);
    expect(storage.reads, 2);
    provider.retryFailedKey();
    expect(await provider.getOrCreateKey(), key);
    expect(storage.reads, 2);
    expect(storage.values[SecureKeyProvider.hiveBoxKeyName], base64Encode(key));
  });

  test('a working store generates once and reuses the persisted key', () async {
    final storage = _MapStorage();
    final first = SecureKeyProvider(
      storage: storage,
      storageTimeout: const Duration(milliseconds: 100),
    );
    final key = await first.getOrCreateKey();
    expect(key, isNotNull);
    expect(key!.length, 32);
    expect(await first.getOrCreateKey(), same(key));

    // A fresh provider reads the persisted key instead of generating anew.
    final second = SecureKeyProvider(
      storage: storage,
      storageTimeout: const Duration(milliseconds: 100),
    );
    expect(await second.getOrCreateKey(), key);
  });
}

class _HangingStorage implements SecureKeyStorage {
  _HangingStorage({this.hangRead = true});

  final bool hangRead;
  final writeCompleted = Completer<void>();
  String? value;
  int reads = 0;
  int writes = 0;

  @override
  Future<String?> read(String key) {
    reads++;
    return hangRead ? Completer<String?>().future : Future.value(value);
  }

  @override
  Future<void> write(String key, String value) {
    writes++;
    return writeCompleted.future.then((_) => this.value = value);
  }

  @override
  Future<void> delete(String key) => Completer<void>().future;
}

class _ThrowingStorage extends _MapStorage {
  bool throwOnRead = true;
  int reads = 0;

  @override
  Future<String?> read(String key) async {
    reads++;
    if (throwOnRead) throw StateError('no keystore');
    return super.read(key);
  }

  @override
  Future<void> write(String key, String value) async =>
      throw StateError('no keystore');

  @override
  Future<void> delete(String key) async => throw StateError('no keystore');
}

class _MapStorage implements SecureKeyStorage {
  final Map<String, String> values = {};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}
