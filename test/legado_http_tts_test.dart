import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/services/audio_preferences.dart';
import 'package:fqapp/services/backend_transport.dart';
import 'package:fqapp/services/legado_http_tts_rule.dart';
import 'package:fqapp/services/legado_http_tts_store.dart';
import 'package:fqapp/services/legado_http_tts_synthesizer.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final fakeMp3 = Uint8List.fromList([
    0x49, 0x44, 0x33, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, // ID3v2 header
    0xff, 0xfb, 0x90, 0x00,
  ]);

  group('LegadoHttpTtsRule', () {
    test('按 Legado 默认语速 5 + 5 和音源 speed 基准换算 speakSpeed', () {
      LegadoHttpTtsRule makeRule([int? speed]) => LegadoHttpTtsRule.fromJson({
        'name': '语速测试',
        'url': 'https://tts.example.com/?speed={{speakSpeed}}',
        'speed': ?speed,
      });
      List<String> speeds(LegadoHttpTtsRule rule) => [
        for (final rate in [0.5, 1.0, 1.5, 2.0, 3.0])
          rule.expand('{{speakSpeed}}', text: '测试', rate: rate),
      ];
      expect(speeds(makeRule()), ['5', '10', '15', '20', '30']);
      expect(speeds(makeRule(0)), ['5', '5', '8', '10', '15']);
      final fast = makeRule(30).copyWith(name: '自定义');
      final restored = LegadoHttpTtsRule.fromJson(fast.toJson());
      expect(speeds(restored), ['18', '35', '53', '70', '85']);
    });

    test('parses single rule and Legado array JSON with POST options', () {
      final json = jsonEncode([
        {
          'id': 'rule-a',
          'name': '示例朗读',
          'url':
              'https://tts.example.com/speak,{"method":"POST","body":"text={{java.encodeURI(speakText)}}&speed={{speakSpeed}}","headers":{"X-Voice":"zh"}}',
          'contentType': 'application/x-www-form-urlencoded',
        },
      ]);
      final rules = LegadoHttpTtsRule.importJson(json);
      expect(rules, hasLength(1));
      final rule = rules.single;
      expect(rule.id, 'rule-a');
      expect(rule.name, '示例朗读');
      expect(rule.allowLocalTarget, isFalse);

      final template = rule.validate();
      expect(template.method, 'POST');
      expect(template.headers['X-Voice'], 'zh');
      expect(
        LegadoHttpTtsRule.expandTemplate(
          template.body!,
          text: '你好 世界',
          rate: 1.0,
        ),
        contains(Uri.encodeComponent('你好 世界')),
      );
    });

    test(
      'rejects arbitrary JS expressions, host injection, and forbidden headers',
      () {
        expect(
          () => LegadoHttpTtsRule.fromJson({
            'name': 'js',
            'url': 'https://tts.example.com/s?t={{java.ajax("http://x")}}',
          }),
          throwsFormatException,
        );
        expect(
          () => LegadoHttpTtsRule.fromJson({
            'name': 'host-inject',
            'url': 'https://{{speakText}}.example.com/s',
          }),
          throwsFormatException,
        );
        expect(
          () => LegadoHttpTtsRule.fromJson({
            'name': 'bad-header',
            'url':
                'https://tts.example.com/s,{"headers":{"Host":"evil.local"}}',
          }),
          throwsFormatException,
        );
        expect(
          () => LegadoHttpTtsRule.fromJson({
            'name': 'bad-scheme',
            'url': 'file:///etc/passwd',
          }),
          throwsFormatException,
        );
      },
    );
  });

  group('LegadoHttpTtsSynthesizer (real local HttpServer)', () {
    late HttpServer server;
    HttpOverrides? previousHttpOverrides;

    setUp(() async {
      previousHttpOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    });

    tearDown(() async {
      await server.close(force: true);
      HttpOverrides.global = previousHttpOverrides;
    });

    test(
      'blocks loopback by default and succeeds when allowLocalTarget=true',
      () async {
        final requests = <Uri>[];
        server.listen((req) async {
          requests.add(req.uri);
          req.response.headers.set('content-type', 'audio/mpeg');
          req.response.add(fakeMp3);
          await req.response.close();
        });

        final blockedRule = LegadoHttpTtsRule(
          id: 'local-blocked',
          name: '本地阻断',
          urlRule: 'http://127.0.0.1:${server.port}/tts?t={{speakTextEncoded}}',
          allowLocalTarget: false,
        );
        final synth = LegadoHttpTtsSynthesizer();
        await expectLater(
          synth.synthesize(rule: blockedRule, text: '测试', rate: 1.0),
          throwsA(isA<LegadoHttpTtsException>()),
        );

        final allowedRule = blockedRule.copyWith(allowLocalTarget: true);
        final audio = await synth.synthesize(
          rule: allowedRule,
          text: '测试朗读',
          rate: 1.5,
        );
        expect(audio.bytes, fakeMp3);
        expect(audio.contentType, 'audio/mpeg');
        expect(requests.single.queryParameters['t'], '测试朗读');
      },
    );

    test('表单、JSON 与纯文本请求独立处理音色和正文中的特殊字符', () async {
      const text = '海风 & + "灯塔"\n100%\\';
      const spoken = '海风 & + "灯塔" 100%\\';
      const name = '海风"乙"\\A';
      const id = 'A&B=x+2';
      final bodies = <String>[];
      final types = <String?>[];
      server.listen((req) async {
        bodies.add(await utf8.decoder.bind(req).join());
        types.add(req.headers.contentType?.mimeType);
        req.response.headers.set('content-type', 'audio/mpeg');
        req.response.add(fakeMp3);
        await req.response.close();
      });
      final synth = LegadoHttpTtsSynthesizer();
      for (final options in [
        {
          'body':
              'id={{currentToneID}}&name={{currentSpeakerName}}&q={{speakText}}'
              '&e={{speakTextEncoded}}&j={{java.encodeURI(speakText)}}',
        },
        {
          'headers': {'Content-Type': 'application/json; charset=utf-8'},
          'body':
              '{"data":{"id":{{currentToneID}},"name":"{{currentSpeakerName}}",'
              '"q":"{{speakText}}","speed":{{speakSpeed}},"encoded":"{{speakTextEncoded}}"}}',
        },
        {'body': '{{currentToneID}}/{{speakText}}'},
        {'body': 'q={{speakText}}', 'contentType': 'text/plain'},
      ]) {
        final descriptor = jsonEncode({'method': 'POST', ...options});
        final rule = LegadoHttpTtsRule.fromJson({
          'id': 'local',
          'name': '本地',
          'url': 'http://127.0.0.1:${server.port}/tts,$descriptor',
          'speakers': [
            {'name': name, 'toneID': id},
          ],
          'allowLocalTarget': true,
        });
        await synth.synthesize(rule: rule, text: text, rate: 1);
      }
      expect(types[0], 'application/x-www-form-urlencoded');
      expect(Uri.splitQueryString(bodies[0]), {
        'id': id,
        'name': name,
        'q': spoken,
        'e': spoken,
        'j': spoken,
      });
      expect(types[1], 'application/json');
      expect(jsonDecode(bodies[1]), {
        'data': {
          'id': id,
          'name': name,
          'q': spoken,
          'speed': 10,
          'encoded': Uri.encodeComponent(spoken),
        },
      });
      expect(bodies[2], '$id/$spoken');
      expect(types[3], 'text/plain');
      expect(bodies[3], 'q=$spoken');
    });

    test(
      'parses inline base64 JSON audio and rejects redirects & cross-origin audioUrl',
      () async {
        server.listen((req) async {
          if (req.uri.path == '/inline') {
            req.response.headers.set('content-type', 'application/json');
            req.response.write(
              jsonEncode({'audioBase64': base64.encode(fakeMp3)}),
            );
            await req.response.close();
          } else if (req.uri.path == '/redirect') {
            req.response.statusCode = HttpStatus.found;
            req.response.headers.set(
              'location',
              'http://169.254.169.254/latest',
            );
            await req.response.close();
          } else if (req.uri.path == '/cross-origin') {
            req.response.headers.set('content-type', 'application/json');
            req.response.write(
              jsonEncode({'audioUrl': 'http://evil.example/a.mp3'}),
            );
            await req.response.close();
          } else if (req.uri.path == '/secret-error') {
            req.response.statusCode = 200;
            req.response.headers.set('content-type', 'application/json');
            req.response.write(
              jsonEncode({
                'error':
                    'invalid token=super-secret-xyz at https://internal/path',
              }),
            );
            await req.response.close();
          }
        });

        final synth = LegadoHttpTtsSynthesizer();
        final inlineAudio = await synth.synthesize(
          rule: LegadoHttpTtsRule(
            id: 'inline',
            name: 'inline',
            urlRule:
                'http://127.0.0.1:${server.port}/inline?t={{speakTextEncoded}}',
            allowLocalTarget: true,
          ),
          text: '测试',
          rate: 1.0,
        );
        expect(inlineAudio.bytes, fakeMp3);

        await expectLater(
          synth.synthesize(
            rule: LegadoHttpTtsRule(
              id: 'redir',
              name: 'redir',
              urlRule: 'http://127.0.0.1:${server.port}/redirect',
              allowLocalTarget: true,
            ),
            text: '测试',
            rate: 1.0,
          ),
          throwsA(
            isA<LegadoHttpTtsException>().having(
              (e) => e.message,
              'message',
              contains('重定向'),
            ),
          ),
        );

        await expectLater(
          synth.synthesize(
            rule: LegadoHttpTtsRule(
              id: 'cross',
              name: 'cross',
              urlRule: 'http://127.0.0.1:${server.port}/cross-origin',
              allowLocalTarget: true,
            ),
            text: '测试',
            rate: 1.0,
          ),
          throwsA(
            isA<LegadoHttpTtsException>().having(
              (e) => e.message,
              'message',
              contains('同一服务器'),
            ),
          ),
        );

        await expectLater(
          synth.synthesize(
            rule: LegadoHttpTtsRule(
              id: 'redact',
              name: 'redact',
              urlRule: 'http://127.0.0.1:${server.port}/secret-error',
              allowLocalTarget: true,
            ),
            text: '测试',
            rate: 1.0,
          ),
          throwsA(
            isA<LegadoHttpTtsException>().having(
              (e) => e.message,
              'message',
              allOf(isNot(contains('super-secret-xyz')), contains('<已隐藏>')),
            ),
          ),
        );
      },
    );

    test('supports request cancellation and timeout', () async {
      final held = Completer<void>();
      server.listen((req) async {
        await held.future;
        req.response.statusCode = 200;
        await req.response.close();
      });

      final synth = LegadoHttpTtsSynthesizer();
      final cancel = BackendRequest();
      final future = synth.synthesize(
        rule: LegadoHttpTtsRule(
          id: 'cancel',
          name: 'cancel',
          urlRule: 'http://127.0.0.1:${server.port}/slow',
          allowLocalTarget: true,
          timeoutMs: 5000,
        ),
        text: '测试取消',
        rate: 1.0,
        cancellation: cancel,
      );
      await Future<void>.delayed(const Duration(milliseconds: 80));
      cancel.cancel();
      await expectLater(future, throwsA(isA<BackendRequestAborted>()));
      held.complete();
    });
  });

  group('LegadoHttpTtsStore & AudioPreferences', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      LegadoHttpTtsStore.instance.resetForTest();
      AudioPreferences.instance.resetForTest();
    });

    test(
      'persists rules, selection, and ListenEngine.http preference',
      () async {
        final store = LegadoHttpTtsStore.instance;
        final rule = LegadoHttpTtsRule(
          id: 'my-http-tts',
          name: '自定义在线语音',
          urlRule: 'https://tts.example.com/speak?text={{speakTextEncoded}}',
        );
        await store.saveRule(rule);
        await store.select(rule.id);
        await AudioPreferences.instance.setListenEngine(ListenEngine.http);

        store.resetForTest();
        AudioPreferences.instance.resetForTest();
        await store.load();
        await AudioPreferences.instance.load();

        expect(store.rules.map((r) => r.id), ['my-http-tts']);
        expect(store.selectedRule?.name, '自定义在线语音');
        expect(AudioPreferences.instance.listenEngine.value, ListenEngine.http);
      },
    );
  });
}
