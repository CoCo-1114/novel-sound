import 'dart:convert';

/// Distinguishes a native voice (and its engine) from an HTTP voice token.
/// Existing untagged native voice names remain valid in their original engine.
class SystemTtsVoiceBinding {
  const SystemTtsVoiceBinding({this.engine, this.voice});
  final String? engine;
  final String? voice;

  String encode() => jsonEncode(['system-voice-v1', engine, voice]);
  static bool isEncoded(String? value) =>
      value?.startsWith('["system-voice-v1",') == true;

  factory SystemTtsVoiceBinding.decode(String value) {
    final raw = jsonDecode(value);
    if (raw is! List ||
        raw.length != 3 ||
        raw[0] != 'system-voice-v1' ||
        raw[1] != null && raw[1] is! String ||
        raw[2] != null && raw[2] is! String) {
      throw const FormatException('系统角色音色配置无效，请重新选择');
    }
    return SystemTtsVoiceBinding(
      engine: raw[1] as String?,
      voice: raw[2] as String?,
    );
  }
}
