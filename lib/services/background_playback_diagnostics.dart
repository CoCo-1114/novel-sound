import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class BackgroundPlaybackStatus {
  const BackgroundPlaybackStatus({
    required this.notificationsEnabled,
    required this.channelEnabled,
    required this.batteryExempt,
    this.channelSupported = true,
  });

  final bool notificationsEnabled;
  final bool? channelEnabled;
  final bool batteryExempt;
  final bool channelSupported;

  factory BackgroundPlaybackStatus.fromMap(Map<Object?, Object?> map) {
    if (map['notificationsEnabled'] is! bool ||
        map['batteryExempt'] is! bool ||
        (map['channelEnabled'] != null && map['channelEnabled'] is! bool)) {
      throw const FormatException('Invalid background playback status');
    }
    return BackgroundPlaybackStatus(
      notificationsEnabled: map['notificationsEnabled'] as bool,
      channelEnabled: map['channelEnabled'] as bool?,
      batteryExempt: map['batteryExempt'] as bool,
      channelSupported: map['channelSupported'] != false,
    );
  }
}

abstract final class BackgroundPlaybackDiagnostics {
  static const _channel = MethodChannel('fqapp/native_player');
  static bool get supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  static Future<BackgroundPlaybackStatus> read() async {
    if (!supported) throw UnsupportedError('Android only');
    final data = await _channel.invokeMapMethod<Object?, Object?>(
      'backgroundPlaybackStatus',
    );
    if (data == null) throw const FormatException('Missing status');
    return BackgroundPlaybackStatus.fromMap(data);
  }

  static Future<bool> openSettings({required bool battery}) async {
    if (!supported) return false;
    return await _channel.invokeMethod<bool>('openBackgroundPlaybackSettings', {
          'target': battery ? 'battery' : 'notifications',
        }) ??
        false;
  }
}
