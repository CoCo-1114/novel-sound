import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/legado_http_tts_rule.dart';
import 'package:fqapp/services/legado_http_tts_voice.dart';

void main() {
  final source = LegadoHttpTtsRule.fromJson({
    'id': 'source',
    'name': '声音',
    'url': 'https://8.8.8.8/?t={{speakTextEncoded}}',
    'speakers': [
      {'name': '甲', 'id': 'a'},
      {'name': '乙', 'id': 'b'},
    ],
    'emotions': [
      {'name': '高兴', 'tag': 'happy'},
    ],
    'selectedToneId': 'b',
    'selectedEmotionTag': 'happy',
  });
  test('binding round trip keeps identifiers and inherits source defaults', () {
    const binding = HttpTtsVoiceBinding('source');
    final restored = HttpTtsVoiceBinding.decode(
      binding.encode(),
    ).resolve([source]);
    expect(restored.activeSpeaker!.id, 'b');
    expect(restored.activeEmotion!.id, 'happy');
    expect(binding.encode(), isNot(contains('https://')));
    final explicit = const HttpTtsVoiceBinding(
      'source',
      toneId: 'a',
      emotionTag: 'happy',
    ).resolve([source]);
    expect(explicit.activeSpeaker!.id, 'a');
  });
  test(
    'missing source and invalid tone/emotion fail rather than silently switching',
    () {
      expect(
        () => const HttpTtsVoiceBinding('deleted').resolve([source]),
        throwsFormatException,
      );
      expect(
        () => const HttpTtsVoiceBinding(
          'source',
          toneId: 'deleted',
        ).resolve([source]),
        throwsFormatException,
      );
      expect(
        () => const HttpTtsVoiceBinding(
          'source',
          emotionTag: 'deleted',
        ).resolve([source]),
        throwsFormatException,
      );
      for (final value in [
        '{}',
        '["http-voice-v1","source",1,null]',
        '[]',
        'invalid',
      ]) {
        expect(() => HttpTtsVoiceBinding.decode(value), throwsFormatException);
      }
    },
  );
}
