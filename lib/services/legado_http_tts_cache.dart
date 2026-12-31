import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'backend_transport.dart';
import 'legado_http_tts_rule.dart';
import 'legado_http_tts_synthesizer.dart';

/// A leased file cannot be evicted while queued, playing or paused.
class HttpTtsCachedClip {
  HttpTtsCachedClip._(this.file, this._release, this._retain, this._valid);
  final File file;
  final bool Function() _valid;
  bool get isValid => !_released && _valid();
  final void Function() _release;
  final HttpTtsCachedClip Function() _retain;

  HttpTtsCachedClip retain() {
    if (!isValid) throw StateError('Clip already released or invalidated');
    return _retain();
  }

  bool _released = false;

  void release() {
    if (_released) return;
    _released = true;
    _release();
  }
}

/// Persistent, bounded audio cache. Only complete files are published; request
/// credentials and spoken text occur only in the hashed key, never filenames.
class LegadoHttpTtsCache {
  LegadoHttpTtsCache({
    required this.directory,
    this.maxBytes = 40 * 1024 * 1024,
  });

  final Future<Directory> Function() directory;
  final int maxBytes;
  final _pins = <String, int>{};
  final _invalid = <String>{};
  Future<void> _io = Future<void>.value();
  int _serial = 0;

  static String key(LegadoHttpTtsRule rule, String text, double rate) {
    Object? canonical(Object? value) {
      if (value is Map) {
        final keys = value.keys.cast<String>().toList()..sort();
        return {for (final k in keys) k: canonical(value[k])};
      }
      if (value is List) return value.map(canonical).toList();
      return value;
    }

    return sha256
        .convert(
          utf8.encode(
            jsonEncode([
              2, // Includes listen-time speech whitespace normalization.
              canonical(rule.toJson()),
              rule.validate().usesSpeakSpeed ? rate : 1,
              LegadoHttpTtsSynthesizer.normalizeSpeakText(text),
            ]),
          ),
        )
        .toString();
  }

  Future<T> _locked<T>(Future<T> Function() action) {
    final result = _io.then((_) => action());
    _io = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  HttpTtsCachedClip _lease(File file) {
    _pins.update(file.path, (count) => count + 1, ifAbsent: () => 1);
    return HttpTtsCachedClip._(
      file,
      () {
        final count = _pins[file.path]! - 1;
        if (count == 0) {
          _pins.remove(file.path);
        } else {
          _pins[file.path] = count;
        }
        unawaited(trim());
      },
      () => _lease(file),
      () => !_invalid.contains(file.path),
    );
  }

  /// Retire a failed decoder input without deleting another player's lease.
  /// New requests bypass it; the last release removes the retired file.
  Future<void> invalidate(HttpTtsCachedClip clip) {
    _invalid.add(clip.file.path);
    return trim();
  }

  Future<HttpTtsCachedClip> obtain({
    required String key,
    required BackendRequest cancellation,
    required Future<LegadoHttpTtsAudio> Function() synthesize,
  }) async {
    if (cancellation.isCancelled) throw BackendRequestAborted('请求已取消');
    final dir = await directory();
    final hit = await _locked(() async {
      await dir.create(recursive: true);
      await for (final entry in dir.list()) {
        if (entry is! File ||
            !entry.uri.pathSegments.last.startsWith('$key.')) {
          continue;
        }
        if (entry.path.endsWith('.tmp') || _invalid.contains(entry.path)) {
          continue;
        }
        if (await entry.length() == 0) {
          await entry.delete();
          continue;
        }
        if (cancellation.isCancelled) throw BackendRequestAborted('请求已取消');
        await entry.setLastModified(DateTime.now());
        return _lease(entry);
      }
      return null;
    });
    if (hit != null) {
      if (cancellation.isCancelled) {
        hit.release();
        throw BackendRequestAborted('请求已取消');
      }
      return hit;
    }
    if (cancellation.isCancelled) throw BackendRequestAborted('请求已取消');
    LegadoHttpTtsAudio audio;
    try {
      audio = await synthesize();
    } catch (_) {
      if (cancellation.isCancelled) throw BackendRequestAborted('请求已取消');
      // listen-time retries one whole synthesis before surfacing a failure.
      await Future.any([
        Future<void>.delayed(const Duration(milliseconds: 400)),
        cancellation.whenCancelled,
      ]);
      if (cancellation.isCancelled) throw BackendRequestAborted('请求已取消');
      audio = await synthesize();
    }
    if (cancellation.isCancelled) throw BackendRequestAborted('请求已取消');
    final extension = audio.extension;
    if (extension == null || audio.bytes.isEmpty) {
      throw const LegadoHttpTtsException(
        '收到的音频格式无法识别；请检查服务器音频编码和 Content-Type',
      );
    }
    return _locked(() async {
      if (cancellation.isCancelled) throw BackendRequestAborted('请求已取消');
      var file = File('${dir.path}/$key.$extension');
      if (_invalid.contains(file.path)) {
        file = File(
          '${dir.path}/$key.retry-${DateTime.now().microsecondsSinceEpoch}-${++_serial}.$extension',
        );
      }
      // Another caller may have published this key while synthesis ran.
      // Never replace a file already open in a native decoder.
      if (await file.exists() && await file.length() > 0) {
        await file.setLastModified(DateTime.now());
        return _lease(file);
      }
      final temporary = File(
        '${file.path}.${identityHashCode(this)}-${++_serial}.tmp',
      );
      try {
        await temporary.writeAsBytes(audio.bytes, flush: true);
        if (cancellation.isCancelled) throw BackendRequestAborted('请求已取消');
        await temporary.rename(file.path);
        final clip = _lease(file);
        await _trim(dir);
        return clip;
      } finally {
        if (await temporary.exists()) await temporary.delete();
      }
    });
  }

  Future<void> trim() => _locked(() async {
    try {
      await _trim(await directory());
    } on FileSystemException {
      // OS cache cleanup or a busy decoder must not interrupt playback.
    }
  });

  Future<void> _trim(Directory dir) async {
    try {
      if (!await dir.exists()) return;
      final entries = <({File file, FileStat stat})>[];
      var total = 0;
      await for (final file in dir.list()) {
        if (file is! File || file.path.endsWith('.tmp')) continue;
        if (_invalid.contains(file.path) && !_pins.containsKey(file.path)) {
          await file.delete();
          _invalid.remove(file.path);
          continue;
        }
        final stat = await file.stat();
        total += stat.size;
        entries.add((file: file, stat: stat));
      }
      if (total <= maxBytes) return;
      entries.sort((a, b) => a.stat.modified.compareTo(b.stat.modified));
      for (final entry in entries) {
        if (total <= maxBytes * 3 ~/ 4) break;
        if (_pins.containsKey(entry.file.path)) continue;
        await entry.file.delete();
        total -= entry.stat.size;
      }
    } on FileSystemException {
      // Eviction is best effort; leased files are never deleted here.
    }
  }
}
