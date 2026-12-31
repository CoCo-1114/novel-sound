import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'desktop_media.dart';
import 'platform_channel.dart';

/// A temporary plaintext file produced by decrypting cached CENC content for
/// export. The caller must invoke [cleanup] even if saving fails.
class DecryptedMedia {
  DecryptedMedia({
    required this.file,
    required this.bytes,
    required this.cleanup,
  });

  final File file;
  final int bytes;
  final Future<void> Function() cleanup;
}

/// Decrypts one cached CENC media file into a temporary plaintext file.
///
/// Implementations must never overwrite the cached encrypted file and must
/// return null when [stopped] ends the export before a usable file exists.
abstract interface class CencMediaDecryptor {
  Future<DecryptedMedia?> decrypt(
    File source, {
    required String keyHex,
    required bool Function() stopped,
  });
}

/// Cache records store a 16-byte CENC content key as 32 hex characters.
bool isValidCencKeyHex(String keyHex) =>
    RegExp(r'^[0-9a-fA-F]{32}$').hasMatch(keyHex);

/// Platform implementation: the Rust loopback media core on desktop/iOS and
/// the shortplay C stream bridge (via `fqapp/downloads`) on Android.
class PlatformCencMediaDecryptor implements CencMediaDecryptor {
  const PlatformCencMediaDecryptor();

  static const instance = PlatformCencMediaDecryptor();

  @override
  Future<DecryptedMedia?> decrypt(
    File source, {
    required String keyHex,
    required bool Function() stopped,
  }) async {
    if (!isValidCencKeyHex(keyHex)) {
      throw const FormatException('加密密钥无效');
    }
    if (stopped()) return null;
    if (Platform.isAndroid) {
      return _decryptAndroid(source, keyHex, stopped);
    }
    return _decryptDesktop(source, keyHex, stopped);
  }

  Future<DecryptedMedia?> _decryptDesktop(
    File source,
    String keyHex,
    bool Function() stopped,
  ) async {
    final url = Platform.isWindows
        ? Uri.file(source.path).toString()
        : 'file://${source.path}';
    final DesktopMedia session;
    try {
      session = await DesktopMedia.open(url, keyHex);
    } catch (_) {
      throw const FormatException('无法解密该加密内容');
    }
    // Always reach the loopback media server directly. Flutter widget tests
    // install an HttpOverrides mock that rejects every request with 400.
    final client = HttpOverrides.runWithHttpOverrides(
      () => HttpClient()
        ..connectionTimeout = const Duration(seconds: 15)
        ..idleTimeout = const Duration(seconds: 15)
        ..findProxy = ((_) => 'DIRECT'),
      _LoopbackHttpOverrides(),
    );
    Directory? stage;
    IOSink? sink;
    try {
      final request = await client.getUrl(Uri.parse(session.url));
      final response = await request.close();
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>();
        throw const FormatException('无法解密该加密内容');
      }
      if (stopped()) return null;
      stage = await Directory.systemTemp.createTemp('media-export-');
      final output = File(p.join(stage.path, p.basename(source.path)));
      sink = output.openWrite();
      var total = 0;
      var cancelled = false;
      await for (final chunk in response) {
        if (stopped()) {
          cancelled = true;
          break;
        }
        sink.add(chunk);
        total += chunk.length;
      }
      await sink.flush();
      await sink.close();
      sink = null;
      if (cancelled || stopped()) return null;
      final expected = await source.length();
      if (total <= 0 || total != expected) {
        throw const FormatException('解密后的文件不完整');
      }
      final file = output;
      final directory = stage;
      stage = null;
      return DecryptedMedia(
        file: file,
        bytes: total,
        cleanup: () async {
          try {
            await directory.delete(recursive: true);
          } catch (_) {}
        },
      );
    } on FormatException {
      rethrow;
    } catch (_) {
      if (stopped()) return null;
      throw const FormatException('无法解密该加密内容');
    } finally {
      try {
        await sink?.close();
      } catch (_) {}
      if (stage != null) {
        try {
          await stage.delete(recursive: true);
        } catch (_) {}
      }
      session.close();
      client.close(force: true);
    }
  }

  Future<DecryptedMedia?> _decryptAndroid(
    File source,
    String keyHex,
    bool Function() stopped,
  ) async {
    final Map<String, Object?>? response;
    try {
      response = await const AppMethodChannel('fqapp/downloads')
          .invokeMapMethod<String, Object?>('decryptMediaFile', {
            'sourcePath': source.path,
            'keyHex': keyHex,
            'size': await source.length(),
          });
    } on PlatformException {
      if (stopped()) return null;
      throw const FormatException('无法解密该加密内容');
    } on MissingPluginException {
      if (stopped()) return null;
      throw const FormatException('当前设备不支持解密导出');
    }
    final path = response?['path'];
    final size = response?['size'];
    if (stopped()) {
      if (path is String && path.isNotEmpty) {
        await _cleanupAndroid(File(path));
      }
      return null;
    }
    if (path is! String || path.isEmpty || size is! num) {
      throw const FormatException('无法解密该加密内容');
    }
    final file = File(path);
    final bytes = size.toInt();
    if (bytes <= 0 || !await file.exists() || await file.length() != bytes) {
      await _cleanupAndroid(file);
      throw const FormatException('无法解密该加密内容');
    }
    return DecryptedMedia(
      file: file,
      bytes: bytes,
      cleanup: () => _cleanupAndroid(file),
    );
  }

  static Future<void> _cleanupAndroid(File file) async {
    try {
      if (await file.exists()) await file.delete();
      final parent = file.parent;
      if (p.basename(parent.path).startsWith('media-export-')) {
        await parent.delete(recursive: true);
      }
    } catch (_) {}
  }
}

class _LoopbackHttpOverrides extends HttpOverrides {}
