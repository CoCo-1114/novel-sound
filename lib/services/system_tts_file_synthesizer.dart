import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

import 'backend_transport.dart';
import 'legado_http_tts_synthesizer.dart';

/// Android's silent file engine is independent of the direct-speech engine.
/// Serialize across sessions: cancelling one request never stops its successor.
class SystemTtsFileSynthesizer {
  static const channel = MethodChannel('fqapp/system_tts');
  static Future<void> _queue = Future<void>.value();
  static int _serial = 0;

  static Future<bool> supported() async {
    try {
      return await channel.invokeMethod<bool>('fileSynthesisSupported') == true;
    } on MissingPluginException {
      return false;
    }
  }

  static String key({
    required String text,
    required String? engine,
    required String? voice,
    required double rate,
    required double pitch,
  }) => sha256
      .convert(
        utf8.encode(
          jsonEncode([
            'android-system-file-v2-zh-default',
            engine,
            voice,
            rate,
            pitch,
            text,
          ]),
        ),
      )
      .toString();

  Future<LegadoHttpTtsAudio> synthesize({
    required String text,
    required String? engine,
    required String? voice,
    required double rate,
    required double pitch,
    required BackendRequest cancellation,
  }) {
    final result = _queue.then((_) async {
      if (cancellation.isCancelled) throw BackendRequestAborted('合成已取消');
      final id = 'file-${++_serial}';
      void cancel() {
        unawaited(
          channel
              .invokeMethod<void>('cancelFileSynthesis', {'id': id})
              .catchError((Object _) {}),
        );
      }

      cancellation.register(cancel);
      File? file;
      try {
        final path = await channel.invokeMethod<String>('synthesizeFile', {
          'id': id,
          'text': text,
          'engine': engine,
          'voice': voice,
          'rate': rate,
          'pitch': pitch,
        });
        if (path == null) throw StateError('系统引擎未返回音频文件');
        file = File(path);
        if (cancellation.isCancelled) throw BackendRequestAborted('合成已取消');
        final length = await file.length();
        if (length <= 44 || length > 40 * 1024 * 1024) {
          throw StateError('系统语音文件为空或过大');
        }
        final bytes = await file.readAsBytes();
        if (cancellation.isCancelled) throw BackendRequestAborted('合成已取消');
        return LegadoHttpTtsAudio(bytes: bytes, contentType: 'audio/wav');
      } finally {
        cancellation.unregister(cancel);
        if (file != null && await file.exists()) await file.delete();
      }
    });
    _queue = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }
}

/// Match the direct engine's conservative loudness attenuation for PCM16 WAV.
/// Unsupported encodings keep their original level; quiet audio is not boosted.
double systemTtsWavGain(Uint8List bytes) {
  if (bytes.length < 44 ||
      String.fromCharCodes(bytes.take(4)) != 'RIFF' ||
      String.fromCharCodes(bytes.skip(8).take(4)) != 'WAVE') {
    return 1;
  }
  final data = ByteData.sublistView(bytes);
  var pcm16 = false;
  var sum = 0.0;
  var samples = 0;
  for (var offset = 12; offset + 8 <= bytes.length;) {
    final kind = String.fromCharCodes(bytes.sublist(offset, offset + 4));
    final length = data.getUint32(offset + 4, Endian.little);
    final start = offset + 8;
    if (length > bytes.length - start) return 1;
    if (kind == 'fmt ' && length >= 16) {
      pcm16 =
          data.getUint16(start, Endian.little) == 1 &&
          data.getUint16(start + 14, Endian.little) == 16;
    } else if (kind == 'data' && pcm16) {
      for (var i = start; i + 1 < start + length; i += 2) {
        final value = data.getInt16(i, Endian.little) / 32768;
        if (value.abs() < .005) continue;
        sum += value * value;
        samples++;
      }
    }
    offset = start + length + (length & 1);
  }
  return samples < 1600 ? 1 : (.12 / math.sqrt(sum / samples)).clamp(.35, 1);
}
