import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/backend_transport.dart';
import 'package:fqapp/services/legado_http_tts_cache.dart';
import 'package:fqapp/services/legado_http_tts_rule.dart';
import 'package:fqapp/services/legado_http_tts_synthesizer.dart';

void main() {
  late Directory dir;
  late LegadoHttpTtsCache cache;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('http-tts-cache-test-');
    cache = LegadoHttpTtsCache(directory: () async => dir, maxBytes: 100);
  });
  tearDown(() async {
    await cache.trim();
    await dir.delete(recursive: true);
  });

  LegadoHttpTtsRule rule({
    bool remote = false,
    Map<String, String>? headers,
  }) => LegadoHttpTtsRule.fromJson({
    'id': 'test',
    'name': 'test',
    'url':
        'https://8.8.8.8/tts?t={{speakTextEncoded}}${remote ? '&rate={{speakSpeed}}' : ''}',
    'header': headers ?? {},
  });
  LegadoHttpTtsAudio audio([int size = 20]) =>
      LegadoHttpTtsAudio(bytes: Uint8List(size), contentType: 'audio/wav');
  Future<HttpTtsCachedClip> obtain(String key, {int size = 20}) => cache.obtain(
    key: key,
    cancellation: BackendRequest(),
    synthesize: () async => audio(size),
  );

  test(
    'invalidated audio is bypassed while existing leases are protected',
    () async {
      final old = await obtain('broken');
      final other = old.retain();
      await cache.invalidate(old);
      expect(old.isValid, isFalse);
      expect(other.isValid, isFalse);
      expect(await old.file.exists(), isTrue);
      final fresh = await obtain('broken', size: 30);
      expect(fresh.isValid, isTrue);
      expect(fresh.file.path, isNot(old.file.path));
      old.release();
      await cache.trim();
      expect(await other.file.exists(), isTrue);
      other.release();
      await cache.trim();
      expect(await other.file.exists(), isFalse);
      expect(await fresh.file.length(), 30);
      fresh.release();
    },
  );

  test('speech whitespace normalization shares the same audio key', () {
    expect(
      LegadoHttpTtsSynthesizer.normalizeSpeakText('  甲\r\n\t  乙  '),
      '甲 乙',
    );
    expect(
      LegadoHttpTtsCache.key(rule(), '  甲\r\n\t  乙  ', 1),
      LegadoHttpTtsCache.key(rule(), '甲 乙', 1),
    );
  });

  test(
    'cache synthesis retries once and reuses the successful result',
    () async {
      var attempts = 0;
      final clip = await cache.obtain(
        key: 'transient',
        cancellation: BackendRequest(),
        synthesize: () async {
          if (++attempts == 1) throw const LegadoHttpTtsException('temporary');
          return audio();
        },
      );
      expect(attempts, 2);
      final hit = await obtain('transient');
      expect(hit.file.path, clip.file.path);
      clip.release();
      hit.release();
    },
  );

  test(
    'cancel during synthesis retry delay prevents the second request',
    () async {
      var attempts = 0;
      final failed = Completer<void>();
      final cancellation = BackendRequest();
      final result = cache.obtain(
        key: 'retry-cancel',
        cancellation: cancellation,
        synthesize: () async {
          attempts++;
          failed.complete();
          throw StateError('offline');
        },
      );
      final expected = expectLater(
        result,
        throwsA(isA<BackendRequestAborted>()),
      );
      await failed.future;
      cancellation.cancel();
      await expected;
      expect(attempts, 1);
      expect(await dir.list().toList(), isEmpty);
    },
  );

  test(
    'cache key covers text, source headers, voice and remote speed only',
    () {
      final local = rule();
      expect(
        LegadoHttpTtsCache.key(local, '甲', 1),
        LegadoHttpTtsCache.key(local, '甲', 2),
      );
      expect(
        LegadoHttpTtsCache.key(rule(remote: true), '甲', 1),
        isNot(LegadoHttpTtsCache.key(rule(remote: true), '甲', 2)),
      );
      expect(
        LegadoHttpTtsCache.key(local, '甲', 1),
        isNot(LegadoHttpTtsCache.key(local, '乙', 1)),
      );
      expect(
        LegadoHttpTtsCache.key(local, '甲', 1),
        isNot(
          LegadoHttpTtsCache.key(
            rule(headers: {'Authorization': 'new'}),
            '甲',
            1,
          ),
        ),
      );
      expect(
        LegadoHttpTtsCache.key(rule(headers: {'A': '1', 'B': '2'}), '甲', 1),
        LegadoHttpTtsCache.key(rule(headers: {'B': '2', 'A': '1'}), '甲', 1),
      );
      final voices = LegadoHttpTtsRule.fromJson({
        ...local.toJson(),
        'speakers': [
          {'name': '甲', 'id': 'a'},
          {'name': '乙', 'id': 'b'},
        ],
      });
      expect(
        LegadoHttpTtsCache.key(voices.copyWith(selectedToneId: 'a'), '甲', 1),
        isNot(
          LegadoHttpTtsCache.key(voices.copyWith(selectedToneId: 'b'), '甲', 1),
        ),
      );
    },
  );

  test(
    'completed audio survives a new cache instance without another synthesis',
    () async {
      final first = await obtain('reuse');
      first.release();
      await cache.trim();
      final reopened = LegadoHttpTtsCache(directory: () async => dir);
      final hit = await reopened.obtain(
        key: 'reuse',
        cancellation: BackendRequest(),
        synthesize: () => throw StateError('cache miss'),
      );
      expect(hit.file.path, first.file.path);
      expect(await hit.file.length(), 20);
      hit.release();
      await reopened.trim();
    },
  );

  test('cancelled synthesis never publishes a partial cache file', () async {
    final gate = Completer<LegadoHttpTtsAudio>();
    final started = Completer<void>();
    final cancellation = BackendRequest();
    final future = cache.obtain(
      key: 'cancel',
      cancellation: cancellation,
      synthesize: () {
        started.complete();
        return gate.future;
      },
    );
    final failed = expectLater(future, throwsA(isA<BackendRequestAborted>()));
    await started.future;
    cancellation.cancel();
    gate.complete(audio());
    await failed;
    expect(await dir.list().toList(), isEmpty);
  });

  test(
    'concurrent writers reuse the published file without replacing it',
    () async {
      final gate = Completer<LegadoHttpTtsAudio>();
      final started = Completer<void>();
      final pending = cache.obtain(
        key: 'same',
        cancellation: BackendRequest(),
        synthesize: () {
          started.complete();
          return gate.future;
        },
      );
      await started.future;
      final first = await obtain('same', size: 12);
      gate.complete(audio(24));
      final second = await pending;
      expect(second.file.path, first.file.path);
      expect(await first.file.length(), 12);
      expect((await dir.list().toList()).length, 1);
      first.release();
      second.release();
    },
  );

  test(
    'retained paused clip stays pinned until decoder teardown also releases',
    () async {
      final playing = await obtain('held', size: 80);
      final paused = playing.retain();
      paused.release();
      final next = await obtain('new', size: 80);
      await cache.trim();
      expect(await playing.file.exists(), isTrue);
      playing.release();
      await cache.trim();
      expect(await playing.file.exists(), isFalse);
      expect(await next.file.exists(), isTrue);
      next.release();
    },
  );

  test('failed and empty audio are not cached and can retry', () async {
    await expectLater(
      cache.obtain(
        key: 'retry',
        cancellation: BackendRequest(),
        synthesize: () async => throw StateError('offline'),
      ),
      throwsStateError,
    );
    await expectLater(
      cache.obtain(
        key: 'retry',
        cancellation: BackendRequest(),
        synthesize: () async => audio(0),
      ),
      throwsA(isA<LegadoHttpTtsException>()),
    );
    final clip = await obtain('retry');
    expect(await clip.file.length(), 20);
    expect((await dir.list().toList()).length, 1);
    clip.release();
  });

  test(
    'zero-byte leftovers are regenerated and hits refresh LRU age',
    () async {
      final empty = File('${dir.path}/empty.wav');
      await empty.writeAsBytes([]);
      final clip = await obtain('empty');
      expect(await clip.file.length(), 20);
      await clip.file.setLastModified(DateTime(2000));
      final hit = await obtain('empty');
      expect((await hit.file.stat()).modified.year, greaterThan(2000));
      clip.release();
      hit.release();
    },
  );

  test('LRU trims to 75 percent and protects playing/paused leases', () async {
    final old = await obtain('old', size: 40);
    old.release();
    await cache.trim();
    await old.file.setLastModified(DateTime(2000));
    final playing = await obtain('playing', size: 40);
    final next = await obtain('next', size: 40);
    expect(await old.file.exists(), isFalse);
    expect(await playing.file.exists(), isTrue);
    expect(await next.file.exists(), isTrue);
    // Pins can temporarily exceed the budget; releasing them permits eviction.
    final paused = await obtain('paused', size: 40);
    expect(await playing.file.exists(), isTrue);
    playing.release();
    playing.release(); // Idempotent even during cancellation races.
    await cache.trim();
    expect(await playing.file.exists(), isFalse);
    next.release();
    paused.release();
  });
}
