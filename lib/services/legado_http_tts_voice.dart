import 'dart:convert';

import 'legado_http_tts_rule.dart';

/// Persist only identifiers, never a second copy of credentials or URLs.
class HttpTtsVoiceBinding {
  const HttpTtsVoiceBinding(this.sourceId, {this.toneId, this.emotionTag});
  final String sourceId;
  final String? toneId;
  final String? emotionTag;

  String encode() =>
      jsonEncode(['http-voice-v1', sourceId, toneId, emotionTag]);

  static bool isEncoded(String? value) =>
      value?.startsWith('["http-voice-v1",') == true;

  factory HttpTtsVoiceBinding.decode(String value) {
    final raw = jsonDecode(value);
    if (raw is! List ||
        raw.length != 4 ||
        raw[0] != 'http-voice-v1' ||
        raw[1] is! String ||
        raw[2] != null && raw[2] is! String ||
        raw[3] != null && raw[3] is! String) {
      throw const FormatException('HTTP 角色音色配置无效，请重新选择');
    }
    return HttpTtsVoiceBinding(
      raw[1] as String,
      toneId: raw[2] as String?,
      emotionTag: raw[3] as String?,
    );
  }

  LegadoHttpTtsRule resolve(Iterable<LegadoHttpTtsRule> sources) {
    final source = sources.where((s) => s.id == sourceId).firstOrNull;
    if (source == null) throw const FormatException('角色使用的 HTTP 音源已删除，请重新配音');
    final rule = source.copyWith(
      selectedToneId: toneId ?? source.selectedToneId,
      selectedEmotionTag: emotionTag ?? source.selectedEmotionTag,
    );
    rule.validate();
    return rule;
  }
}
