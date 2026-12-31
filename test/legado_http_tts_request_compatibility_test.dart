import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:fqapp/services/backend_transport.dart';
import 'package:fqapp/services/legado_http_tts_rule.dart';
import 'package:fqapp/services/legado_http_tts_synthesizer.dart';

final _mp3 = Uint8List.fromList([0x49, 0x44, 0x33, 0x04]);

LegadoHttpTtsRule _rule(
  Map<String, Object?> options, {
  String? responseType,
  String url = 'http://127.0.0.1/tts',
}) => LegadoHttpTtsRule.fromJson({
  'name': '兼容性测试',
  'url': '$url,${jsonEncode(options)}',
  'allowLocalTarget': true,
  'contentType': ?responseType,
});

http.Response _audio({String type = 'audio/mpeg'}) =>
    http.Response.bytes(_mp3, 200, headers: {'content-type': type});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'response MIME is independent of object body and request headers',
    () async {
      late http.Request sent;
      final client = MockClient((request) async {
        sent = request;
        return _audio(type: 'audio/mpeg; charset=binary');
      });
      addTearDown(client.close);
      final rule = _rule({
        'method': 'POST',
        'headers': jsonEncode({'X-Voice': '{{currentToneID}}'}),
        'body': {
          'text': '{{speakText}}',
          'config': {
            'rate': 1,
            'tags': ['a', 'b'],
          },
        },
      }, responseType: 'audio/mpeg');
      final restored = LegadoHttpTtsRule.importJson(
        jsonEncode(rule.toJson()),
      ).single;
      const text = '中文 "引号"\\路径\n第二行 & + %';
      final result = await LegadoHttpTtsSynthesizer(
        clientFactory: () => client,
      ).synthesize(rule: restored, text: text, rate: 1);
      expect(result.bytes, _mp3);
      expect(sent.headers['content-type'], startsWith('application/json'));
      expect(jsonDecode(utf8.decode(sent.bodyBytes)), {
        'text': '中文 "引号"\\路径 第二行 & + %',
        'config': {
          'rate': 1,
          'tags': ['a', 'b'],
        },
      });
    },
  );

  test('empty JSON objects keep application/json request type', () async {
    for (final body in [<String, Object?>{}, '{}']) {
      late http.Request sent;
      final client = MockClient((request) async {
        sent = request;
        return _audio();
      });
      addTearDown(client.close);
      await LegadoHttpTtsSynthesizer(clientFactory: () => client).synthesize(
        rule: _rule({'method': 'POST', 'body': body}),
        text: '测试',
        rate: 1,
      );
      expect(sent.headers['content-type'], startsWith('application/json'));
      expect(utf8.decode(sent.bodyBytes), '{}');
    }
  });

  test(
    'response regex accepts matching audio and rejects mismatched audio',
    () async {
      for (final type in ['audio/mpeg', 'audio/ogg', 'audio/wav']) {
        final client = MockClient((_) async => _audio(type: type));
        addTearDown(client.close);
        final future = LegadoHttpTtsSynthesizer(clientFactory: () => client)
            .synthesize(
              rule: _rule({}, responseType: r'^audio/(mpeg|ogg)$'),
              text: '测试',
              rate: 1,
            );
        if (type == 'audio/wav') {
          await expectLater(
            future,
            throwsA(
              isA<LegadoHttpTtsException>().having(
                (e) => e.message,
                'message',
                contains('contentType'),
              ),
            ),
          );
        } else {
          expect((await future).bytes, _mp3);
        }
      }
    },
  );

  test(
    'request content type extension and JSON array body remain supported',
    () async {
      final requests = <http.Request>[];
      final client = MockClient((request) async {
        requests.add(request);
        return _audio();
      });
      addTearDown(client.close);
      final synth = LegadoHttpTtsSynthesizer(clientFactory: () => client);
      await synth.synthesize(
        rule: _rule({
          'method': 'POST',
          'body': ['{{speakText}}', 3],
        }, responseType: 'audio/mpeg'),
        text: '你好',
        rate: 1,
      );
      await synth.synthesize(
        rule: _rule({
          'method': 'POST',
          'body': 'q={{speakText}}',
          'contentType': 'text/plain',
        }, responseType: 'audio/mpeg'),
        text: '你好 & 世界',
        rate: 1,
      );
      expect(jsonDecode(utf8.decode(requests[0].bodyBytes)), ['你好', 3]);
      expect(requests[1].headers['content-type'], 'text/plain');
      expect(utf8.decode(requests[1].bodyBytes), 'q=你好 & 世界');
    },
  );

  test(
    'JSON audio wrapper still works with expected final audio MIME',
    () async {
      final client = MockClient(
        (_) async => http.Response(
          jsonEncode({'audio': 'data:audio/mpeg;base64,${base64Encode(_mp3)}'}),
          200,
          headers: {'content-type': 'application/json'},
        ),
      );
      addTearDown(client.close);
      final audio = await LegadoHttpTtsSynthesizer(clientFactory: () => client)
          .synthesize(
            rule: _rule({}, responseType: 'audio/mpeg'),
            text: '测试',
            rate: 1,
          );
      expect(audio.bytes, _mp3);
    },
  );

  test('GBK query and form bytes reach an actual HTTP server', () async {
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previous);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final queries = <String>[];
    final bodies = <List<int>>[];
    final types = <String?>[];
    server.listen((request) async {
      queries.add(request.uri.query);
      bodies.add(
        await request.fold<List<int>>([], (all, chunk) => all..addAll(chunk)),
      );
      types.add(request.headers.contentType?.charset);
      request.response.headers.set('content-type', 'audio/mpeg');
      request.response.add(_mp3);
      await request.response.close();
    });
    final synth = LegadoHttpTtsSynthesizer();
    final base = 'http://127.0.0.1:${server.port}/tts';
    await synth.synthesize(
      rule: _rule({'charset': 'GBK'}, url: '$base?q={{speakText}}&label=中文'),
      text: '中文 &+',
      rate: 1,
    );
    await synth.synthesize(
      rule: _rule({
        'method': 'POST',
        'charset': 'GBK',
        'body': 'q={{speakText}}&label=中文',
      }, url: base),
      text: '中文 &+',
      rate: 1,
    );
    await synth.synthesize(
      rule: _rule({
        'method': 'POST',
        'charset': 'GBK',
        'body': '{{speakText}}',
      }, url: base),
      text: '中文',
      rate: 1,
    );
    expect(
      queries.first.toUpperCase(),
      'Q=%D6%D0%CE%C4%20%26%2B&LABEL=%D6%D0%CE%C4',
    );
    expect(ascii.decode(bodies[1]).toUpperCase(), queries.first.toUpperCase());
    expect(bodies[2], [0xd6, 0xd0, 0xce, 0xc4]);
    expect(types[1]?.toLowerCase(), 'gbk');
    expect(types[2]?.toLowerCase(), 'gbk');
  });

  test(
    'Big5 JSON bytes respect request header charset without descriptor charset',
    () async {
      late http.Request sent;
      final client = MockClient((request) async {
        sent = request;
        return _audio();
      });
      addTearDown(client.close);
      await LegadoHttpTtsSynthesizer(clientFactory: () => client).synthesize(
        rule: _rule({
          'method': 'POST',
          'body': {'q': '{{speakText}}'},
          'headers': {'Content-Type': 'application/json; charset=big5'},
        }),
        text: '中文',
        rate: 1,
      );
      expect(sent.bodyBytes, [
        ...ascii.encode('{"q":"'),
        0xa4,
        0xa4,
        0xa4,
        0xe5,
        ...ascii.encode('"}'),
      ]);
    },
  );

  test('GB18030 query preserves four-byte characters and UTF-8 path', () async {
    late http.Request sent;
    final client = MockClient((request) async {
      sent = request;
      return _audio();
    });
    addTearDown(client.close);
    await LegadoHttpTtsSynthesizer(clientFactory: () => client).synthesize(
      rule: _rule(
        {'charset': 'GB18030'},
        url:
            'http://127.0.0.1/{{speakText}}?q={{speakText}}&encoded={{java.encodeURI(speakText)}}',
      ),
      text: '😀',
      rate: 1,
    );
    expect(sent.url.pathSegments.single, '😀');
    expect(
      Uri.decodeQueryComponent(
        sent.url.query.split('&').first.substring(2),
        encoding: latin1,
      ).codeUnits,
      [0x94, 0x39, 0xfc, 0x36],
    );
    expect(
      Uri.decodeQueryComponent(
        sent.url.query.split('&').last.substring('encoded='.length),
      ),
      '😀',
    );
  });

  test('conflicting declared charsets fail before sending a request', () async {
    var calls = 0;
    final client = MockClient((_) async {
      calls++;
      return _audio();
    });
    addTearDown(client.close);
    await expectLater(
      LegadoHttpTtsSynthesizer(clientFactory: () => client).synthesize(
        rule: _rule({
          'method': 'POST',
          'charset': 'GBK',
          'headers': {'Content-Type': 'application/json; charset=utf-8'},
          'body': {'text': '{{speakText}}'},
        }),
        text: '中文',
        rate: 1,
      ),
      throwsA(isA<LegadoHttpTtsException>()),
    );
    expect(calls, 0);
  });

  test('retry repeats identical request only on transport failure', () async {
    final requests = <http.Request>[];
    final client = MockClient((request) async {
      requests.add(request);
      if (requests.length == 1) throw const SocketException('temporary');
      return _audio();
    });
    addTearDown(client.close);
    final audio = await LegadoHttpTtsSynthesizer(clientFactory: () => client)
        .synthesize(
          rule: _rule({
            'method': 'POST',
            'body': {'q': '{{speakText}}'},
            'retry': 1,
          }),
          text: '测试',
          rate: 1,
        );
    expect(audio.bytes, _mp3);
    expect(requests, hasLength(2));
    expect(requests[0].bodyBytes, requests[1].bodyBytes);
  });

  test('retry budget is clamped and exhausted', () async {
    var calls = 0;
    final client = MockClient((_) async {
      calls++;
      throw const SocketException('temporary');
    });
    addTearDown(client.close);
    await expectLater(
      LegadoHttpTtsSynthesizer(
        clientFactory: () => client,
      ).synthesize(rule: _rule({'retry': 100}), text: '测试', rate: 1),
      throwsA(isA<LegadoHttpTtsException>()),
    );
    expect(calls, 4);
    expect(_rule({'retry': -1}).validate().retry, 0);
  });

  test('cancel during retry backoff prevents another request', () async {
    var calls = 0;
    final entered = Completer<void>();
    final cancellation = BackendRequest();
    final client = MockClient((_) async {
      calls++;
      entered.complete();
      throw const SocketException('temporary');
    });
    addTearDown(client.close);
    final future = LegadoHttpTtsSynthesizer(clientFactory: () => client)
        .synthesize(
          rule: _rule({'retry': 3}),
          text: '测试',
          rate: 1,
          cancellation: cancellation,
        );
    final result = expectLater(future, throwsA(isA<BackendRequestAborted>()));
    await entered.future;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    cancellation.cancel();
    await result;
    expect(calls, 1);
  });

  test('HTTP errors and invalid audio do not retry', () async {
    for (final response in [
      http.Response('unavailable', 503),
      http.Response('bad audio', 200),
    ]) {
      var calls = 0;
      final client = MockClient((_) async {
        calls++;
        return response;
      });
      addTearDown(client.close);
      await expectLater(
        LegadoHttpTtsSynthesizer(
          clientFactory: () => client,
        ).synthesize(rule: _rule({'retry': 3}), text: '测试', rate: 1),
        throwsA(isA<LegadoHttpTtsException>()),
      );
      expect(calls, 1);
    }
  });

  test('invalid charset, retry and response regex fail during validation', () {
    for (final options in [
      {'charset': 'not-an-encoding'},
      {'charset': 12},
      {'retry': 1.5},
      {'body': true},
    ]) {
      expect(() => _rule(options), throwsFormatException);
    }
    expect(() => _rule({}, responseType: '['), throwsFormatException);
  });
}
