import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:fqapp/services/reader_epub_document.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/services/audio_preferences.dart';
import 'package:fqapp/services/backend_transport.dart';
import 'package:fqapp/services/chapter_text_formatter.dart';
import 'package:fqapp/services/legado_http_tts_preview.dart';
import 'package:fqapp/services/legado_http_tts_rule.dart';
import 'package:fqapp/services/legado_http_tts_cache.dart';
import 'package:fqapp/services/legado_http_tts_store.dart';
import 'package:fqapp/services/legado_http_tts_synthesizer.dart';
import 'package:fqapp/services/system_tts.dart';
import 'package:fqapp/services/narration_roles.dart';
import 'package:fqapp/services/legado_http_tts_voice.dart';
import 'package:fqapp/services/audio_playback_choice.dart';

import 'support/controlled_player.dart';
import 'support/fakes.dart' show MemoryReaderStore;

const _source = 'https://8.8.8.8/catalog.json';
const _speech =
    'https://8.8.4.4/read?t={{speakTextEncoded}}&id={{currentToneID}}';

Map<String, Object> _rule(int id) => {
  'id': id,
  'name': '规则$id',
  'url': _speech,
  'speakersJson': jsonEncode([
    {'speakerName': '甲', 'toneID': 5},
    {
      'groupName': '普通话',
      'items': [
        {
          'name': '乙',
          'toneId': 'A&B',
          'tags': ['女声'],
        },
      ],
    },
  ]),
  'emotions': [
    {'name': '高兴', 'tag': 'happy'},
    {'emotionName': '平静', 'emotionTag': 'neutral'},
  ],
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final store = LegadoHttpTtsStore.instance;
  final prefs = AudioPreferences.instance;

  late LegadoHttpTtsCache cache;
  setUp(() async {
    final directory = await Directory.systemTemp.createTemp(
      'http-playback-test-',
    );
    cache = LegadoHttpTtsCache(directory: () async => directory);
    addTearDown(() async {
      await cache.trim();
      await directory.delete(recursive: true);
    });
    SharedPreferences.setMockInitialValues({});
    store.resetForTest();
    prefs.resetForTest();
    await store.load();
    await prefs.load();
  });

  test('撤销默认后写规则失败，原规则保留但重启后也不再自动使用', () async {
    final original = SharedPreferencesStorePlatform.instance;
    final storage = _FailRules();
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = storage;
    addTearDown(() {
      SharedPreferences.resetStatic();
      SharedPreferencesStorePlatform.instance = original;
    });
    await store.saveRule(LegadoHttpTtsRule.fromJson(_rule(1)));
    await prefs.setListenEngine(ListenEngine.http);
    storage.fail = true;
    await expectLater(store.delete('1'), throwsStateError);
    expect(store.selectedRule, isNull);
    expect(store.rules.single.id, '1');
    store.resetForTest();
    await store.load();
    expect(store.selectedRule, isNull);
    expect(store.rules.single.id, '1');
    expect(prefs.listenEngine.value, ListenEngine.system);
  });

  test('批量删除不自动选择其他音源，导出选中项可往返保留音色情绪', () async {
    final first = LegadoHttpTtsRule.fromJson(
      _rule(1),
    ).copyWith(selectedToneId: 'A&B', selectedEmotionTag: 'happy');
    await store.saveRule(first, select: true);
    await store.saveRule(LegadoHttpTtsRule.fromJson(_rule(2)));
    final exported = LegadoHttpTtsRule.importJson(
      store.exportJson({'1'}),
    ).single;
    expect(exported.toJson(), first.toJson());
    expect(LegadoHttpTtsRule.importJson(store.exportJson()), hasLength(2));
    final snapshot = store.rules;
    await store.deleteMany({'1'}, expected: snapshot);
    expect(store.selectedRule, isNull);
    expect(store.rules.single.id, '2');
    store.resetForTest();
    await store.load();
    expect(store.selectedRule, isNull);
    expect(store.rules.single.id, '2');
  });

  test('批量删除拒绝过时选择，全部来源刷新可原子预览并保留无关规则', () async {
    final a = LegadoHttpTtsRule.fromJson(_rule(1)).copyWith(importUrl: _source);
    const otherUrl = 'https://8.8.8.8/other.json';
    final b = LegadoHttpTtsRule.fromJson(
      _rule(2),
    ).copyWith(importUrl: otherUrl);
    await store.importRules([a, b]);
    await store.select('1');
    final old = store.rules;
    await store.saveRule(LegadoHttpTtsRule.fromJson(_rule(3)));
    await expectLater(store.deleteMany({'1'}, expected: old), throwsStateError);
    final before = store.rules;
    final plan = store.planRefreshAll({
      _source: [a.copyWith(name: '新甲')],
      otherUrl: [b.copyWith(name: '新乙')],
    });
    expect(store.rules, same(before));
    expect(plan.updated, 2);
    expect(plan.clearsSelection, isFalse);
    await store.applyImport(plan);
    expect(store.rules.map((rule) => rule.name), ['新甲', '新乙', '规则3']);
    expect(store.selectedId, '1');
    final snapshot = store.rules;
    expect(
      () => store.planRefreshAll({
        _source: [a],
        otherUrl: [a],
      }),
      throwsFormatException,
    );
    expect(store.rules, same(snapshot));
  });

  test('全部来源刷新删除默认项前撤销选择，过时计划不能覆盖新配置', () async {
    final a = LegadoHttpTtsRule.fromJson(_rule(1)).copyWith(importUrl: _source);
    final replacement = LegadoHttpTtsRule.fromJson(
      _rule(2),
    ).copyWith(importUrl: _source);
    await store.importRules([a]);
    await store.select('1');
    final plan = store.planRefreshAll({
      _source: [replacement],
    });
    expect(plan.clearsSelection, isTrue);
    await store.applyImport(plan);
    expect(store.selectedRule, isNull);
    expect(store.rules.single.id, '2');
    await expectLater(store.applyImport(plan), throwsStateError);
  });

  test('分组与扁平音色可混用，真实请求按选择展开 URL、请求头和 body', () async {
    final rule = LegadoHttpTtsRule.fromJson({
      ..._rule(5),
      'url':
          '$_speech,${jsonEncode({
            'method': 'POST',
            'headers': {'X-Emotion': '{{currentEmotionTag}}'},
            'body': '{{currentSpeakerName}}/{{currentEmotionName}}:{{speakText}}',
          })}',
    });
    expect(rule.id, '5');
    expect(rule.speakers.map((e) => e.id), ['5', 'A&B']);
    expect(rule.speakers.last.group, '普通话');
    expect(rule.speakers.last.tags, ['女声']);
    expect(rule.activeSpeaker?.name, '甲');
    expect(rule.activeEmotion, isNull);
    final selected = rule.copyWith(
      selectedToneId: 'A&B',
      selectedEmotionTag: 'happy',
    );
    late http.Request sent;
    final synth = LegadoHttpTtsSynthesizer(
      clientFactory: () => MockClient((request) async {
        sent = request;
        return http.Response.bytes(
          _sample(),
          200,
          headers: {'content-type': 'audio/wav'},
        );
      }),
    );
    await synth.synthesize(rule: selected, text: '海风 & 灯塔', rate: 1);
    expect(sent.url.queryParameters, {'t': '海风 & 灯塔', 'id': 'A&B'});
    expect(sent.headers['X-Emotion'], 'happy');
    expect(utf8.decode(sent.bodyBytes), '乙/高兴:海风 & 灯塔');
    expect(selected.copyWith(selectedEmotionTag: null).activeEmotion, isNull);
  });

  test('模板拒绝可执行表达式、动态主机与非法音色标识', () {
    for (final url in [
      'https://{{currentToneID}}/tts',
      'https://8.8.4.4/?x={{currentToneID.trim()}}',
    ]) {
      expect(
        () => LegadoHttpTtsRule.fromJson({..._rule(1), 'url': url}),
        throwsFormatException,
      );
    }
    expect(
      () => LegadoHttpTtsRule.fromJson({..._rule(1), 'speakersJson': '[{}]'}),
      throwsFormatException,
    );
    expect(
      () => LegadoHttpTtsRule.fromJson({
        ..._rule(1),
        'selectedToneId': 'unknown',
      }),
      throwsFormatException,
    );
  });

  test('URL 批量导入和刷新只修改同来源，保留音色、情绪和显式选择，重启后可继续刷新', () async {
    var payload = jsonEncode([
      {..._rule(1), 'allowLocalTarget': true},
      _rule(2),
    ]);
    final synth = LegadoHttpTtsSynthesizer(
      clientFactory: () => MockClient((request) async {
        expect(request.url.toString(), _source);
        expect(request.followRedirects, isFalse);
        return http.Response.bytes(utf8.encode(payload), 200);
      }),
    );
    await store.importRules([LegadoHttpTtsRule.fromJson(_rule(88))]);
    await store.importRules(await synth.fetchRules(_source));
    expect(store.selectedId, isNull);
    final first = store.rules.firstWhere((rule) => rule.id == '1');
    expect(first.allowLocalTarget, isFalse);
    expect(first.importUrl, _source);
    await store.saveRule(
      first.copyWith(selectedToneId: 'A&B', selectedEmotionTag: 'neutral'),
    );
    await store.select('1');
    await prefs.setListenEngine(ListenEngine.http);
    store.resetForTest();
    await store.load();
    expect(store.selectedRule!.importUrl, _source);
    payload = jsonEncode([
      {..._rule(1), 'name': '更新后'},
      _rule(3),
    ]);
    final change = store.planImport(
      await synth.fetchRules(_source),
      refreshUrl: _source,
    );
    expect(change.added, 1);
    expect(change.removed, 1);
    expect(change.updated, 1);
    expect(change.clearsSelection, isFalse);
    expect(store.rules.map((rule) => rule.id), ['88', '1', '2']);
    await store.applyImport(change);
    store.resetForTest();
    await store.load();
    expect(store.rules.map((rule) => rule.id), ['88', '1', '3']);
    expect(store.selectedRule?.name, '更新后');
    expect(store.selectedRule?.activeSpeaker?.name, '乙');
    expect(store.selectedRule?.activeEmotion?.name, '平静');
    expect(prefs.listenEngine.value, ListenEngine.http);
  });

  test('来源冲突、服务变化和删除当前音色不能静默改投，过时预览不能覆盖新改动', () async {
    final first = LegadoHttpTtsRule.fromJson(
      _rule(1),
    ).copyWith(importUrl: _source, selectedToneId: 'A&B');
    await store.saveRule(first);
    await prefs.setListenEngine(ListenEngine.http);
    expect(
      () => store.planImport([
        first.copyWith(importUrl: 'https://other.test/sub'),
      ]),
      throwsFormatException,
    );
    final stale = store.planImport([
      first.copyWith(name: '更新'),
    ], refreshUrl: _source);
    final lost = store.planImport([
      LegadoHttpTtsRule.fromJson({
        ..._rule(1),
        'speakersJson': '[]',
        'importUrl': _source,
      }),
    ], refreshUrl: _source);
    expect(lost.clearsSelection, isTrue);
    final change = store.planImport([
      first.copyWith(urlRule: 'https://example.com/other'),
    ], refreshUrl: _source);
    expect(change.clearsSelection, isTrue);
    await store.applyImport(change);
    await expectLater(store.applyImport(stale), throwsStateError);
    expect(store.selectedRule, isNull);
    expect(prefs.listenEngine.value, ListenEngine.system);
  });

  test('刷新前校验地址并限制响应，来源错误与取消不改变原配置', () async {
    final original = LegadoHttpTtsRule.fromJson(
      _rule(1),
    ).copyWith(importUrl: _source);
    await store.saveRule(original);
    final responses = [
      http.Response(
        'redirect',
        302,
        headers: {'location': 'https://other.test'},
      ),
      http.Response('x' * (256 * 1024 + 1), 200),
      http.Response('invalid', 200),
      http.Response('[]', 200),
      http.Response('failed', 500),
    ];
    final synth = LegadoHttpTtsSynthesizer(
      clientFactory: () => MockClient((_) async => responses.removeAt(0)),
    );
    for (final url in [
      'file:///tmp/test',
      'https://user@8.8.8.8/path',
      'http://127.0.0.1/test',
      'http://169.254.169.254/',
    ]) {
      await expectLater(
        synth.fetchRules(url),
        throwsA(anyOf(isA<LegadoHttpTtsException>(), isA<FormatException>())),
      );
    }
    expect(responses, hasLength(5));
    for (var i = 0; i < 5; ++i) {
      await expectLater(
        synth.fetchRules(_source),
        throwsA(anyOf(isA<LegadoHttpTtsException>(), isA<FormatException>())),
      );
    }
    await expectLater(
      synth.fetchRules(_source, cancellation: BackendRequest()..cancel()),
      throwsA(isA<BackendRequestAborted>()),
    );
    expect(responses, isEmpty);
    expect(store.selectedRule, same(original));
  });

  void mockPlayerChannels() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in [
      'fqapp/system_tts',
      'fqapp/native_player',
      'plugins.flutter.io/path_provider',
    ]) {
      final channel = MethodChannel(name);
      messenger.setMockMethodCallHandler(
        channel,
        (_) async =>
            name.endsWith('path_provider') ? Directory.systemTemp.path : null,
      );
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    }
  }

  Future<SystemTtsPlayback> startSpeech(
    LegadoHttpTtsRule rule,
    List<ControlledNativePlayer> players,
    List<http.Request> requests, {
    int startOffset = 0,
    double rate = 1,
    String firstBody = '天晴。',
    MemoryReaderStore? history,
    Future<http.Response> Function(http.Request)? respond,
    LegadoHttpTtsSynthesizer? synthesizer,
    bool prewarmNextChapter = false,
    Future<String> Function(Chapter)? loadText,
    String nextBody = '日落。',
    EpubChapterIndex? outline,
  }) async {
    mockPlayerChannels();
    await store.saveRule(rule, select: true);
    await SystemTtsPreferences(rate: rate).save();
    var next = 0;
    final playback = SystemTtsPlayback(
      SystemTtsBook(
        bookId: 'http-pause',
        title: '听书',
        startIndex: 0,
        startOffset: startOffset,
        chapters: [
          for (final id in ['1', '2'])
            Chapter(itemId: id, title: '', volumeName: ''),
        ],
        initialContent: ChapterContent.fromPlainText(firstBody),
        outline: outline,
        localOnly: true,
        textLoader: loadText ?? (chapter) async => nextBody,
        historyStore: history ?? MemoryReaderStore(),
      ),
      beforePlay: () async {},
      onStop: () {},
      httpRule: store.selectedRule,
      httpCache: cache,
      httpPrewarmNextChapter: prewarmNextChapter,
      httpSynthesizer:
          synthesizer ??
          LegadoHttpTtsSynthesizer(
            clientFactory: () => MockClient((request) async {
              requests.add(request);
              if (respond != null) return respond(request);
              return http.Response.bytes(
                _sample(),
                200,
                headers: {'content-type': 'audio/wav'},
              );
            }),
          ),
      httpPlayerFactory: () => players[next++],
    );
    addTearDown(playback.close);
    final started = playing(players.first);
    playback.start();
    await started;
    return playback;
  }

  Future<void> until(bool Function() ready) async {
    final watch = Stopwatch()..start();
    while (!ready() && watch.elapsed < const Duration(seconds: 5)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(ready(), isTrue);
  }

  http.Response sound() => http.Response.bytes(
    _sample(),
    200,
    headers: {'content-type': 'audio/wav'},
  );

  test('HTTP 进入末段后预热下一章前三段，切章复用正文与音频', () async {
    final players = List.generate(8, (_) => ControlledNativePlayer());
    final requests = <http.Request>[];
    var loads = 0;
    final playback = await startSpeech(
      LegadoHttpTtsRule.fromJson(_rule(1)),
      players,
      requests,
      firstBody: '甲。乙。丙。丁。戊。己。庚。',
      prewarmNextChapter: true,
      loadText: (_) async {
        loads++;
        return '日。月。星。海。';
      },
    );
    await until(() => requests.length == 3);
    expect(loads, 0); // 7 segments: threshold is index 1, not the first clip.
    var started = playing(players[1]);
    players[0].emitCompleted();
    await started;
    final directory = await cache.directory();
    final key = LegadoHttpTtsCache.key(playback.httpRule!, '星。', 1);
    await until(() => File('${directory.path}/$key.wav').existsSync());
    expect(loads, 1);
    expect(requests.any((r) => r.url.queryParameters['t'] == '海。'), isFalse);
    for (var i = 1; i < 7; i++) {
      started = playing(players[i + 1]);
      players[i].emitCompleted();
      await started;
    }
    expect(playback.index, 1);
    expect(loads, 1);
    expect(
      requests.where((r) => r.url.queryParameters['t'] == '日。'),
      hasLength(1),
    );
  });

  test('HTTP 多角色跨章预热四段并按下一章绑定复用缓存', () async {
    const body = '“一。”“二。”“三。”“四。”“五。”';
    await store.saveRule(LegadoHttpTtsRule.fromJson(_rule(2)));
    final current = NarrationRoles('http-pause', '1', '开场。', 'http:1')
      ..enabled = true;
    await current.save();
    final nextScript = NarrationRoles('http-pause', '2', body, 'http:1')
      ..enabled = true;
    nextScript.voices[NarrationRoles.fallback] = const HttpTtsVoiceBinding(
      '2',
      toneId: 'A&B',
    ).encode();
    await nextScript.save();
    final players = List.generate(2, (_) => ControlledNativePlayer());
    final requests = <http.Request>[];
    final playback = await startSpeech(
      LegadoHttpTtsRule.fromJson(_rule(1)),
      players,
      requests,
      firstBody: '开场。',
      nextBody: body,
      prewarmNextChapter: true,
    );
    final resolved = const HttpTtsVoiceBinding(
      '2',
      toneId: 'A&B',
    ).resolve(store.rules);
    final key = LegadoHttpTtsCache.key(resolved, '“四。”', 1);
    final directory = await cache.directory();
    await until(() => File('${directory.path}/$key.wav').existsSync());
    expect(requests.any((r) => r.url.queryParameters['t'] == '“五。”'), isFalse);
    final next = playing(players[1]);
    players[0].emitCompleted();
    await next;
    expect(playback.index, 1);
    final first = requests.where((r) => r.url.queryParameters['t'] == '“一。”');
    expect(first, hasLength(1));
    expect(first.single.url.queryParameters['id'], 'A&B');
  });

  test('删除下一章角色音源取消进行中的预热，但不停止当前旁白', () async {
    await store.saveRule(LegadoHttpTtsRule.fromJson(_rule(2)));
    final script = NarrationRoles('http-pause', '2', '“你好。”', 'http:1')
      ..enabled = true;
    script.voices[NarrationRoles.fallback] = const HttpTtsVoiceBinding(
      '2',
    ).encode();
    final synthesis = _ControlledSynthesis();
    addTearDown(() {
      for (final call in synthesis.calls) {
        if (!call.response.isCompleted) call.response.complete();
      }
    });
    final players = List.generate(2, (_) => ControlledNativePlayer());
    final playback = await startSpeech(
      LegadoHttpTtsRule.fromJson(_rule(1)),
      players,
      [],
      firstBody: '甲。甲。甲。甲。甲。甲。甲。',
      nextBody: '“你好。”',
      prewarmNextChapter: true,
      synthesizer: synthesis,
    );
    await script.save();
    final second = playing(players[1]);
    players.first.emitCompleted();
    await second;
    await until(() => synthesis.calls.any((call) => call.text == '“你好。”'));
    final preload = synthesis.calls.singleWhere((call) => call.text == '“你好。”');
    await store.delete('2');
    expect(preload.request.isCancelled, isTrue);
    expect(playback.closed, isFalse);
    expect(players.last.disposed, isFalse);
    preload.response.complete();
  });

  test('HTTP EPUB 同一文件中的逻辑章节预热与正式切章使用相同文字', () async {
    final players = List.generate(2, (_) => ControlledNativePlayer());
    final requests = <http.Request>[];
    final playback = await startSpeech(
      LegadoHttpTtsRule.fromJson(_rule(1)),
      players,
      requests,
      firstBody: '甲。\n乙。\n丙。',
      prewarmNextChapter: true,
      outline: EpubChapterIndex.decode([
        {
          'label': '甲',
          'chapterId': '1',
          'sectionIndex': 0,
          'start': 0,
          'end': 3,
        },
        {
          'label': '乙',
          'chapterId': '1',
          'sectionIndex': 0,
          'start': 3,
          'end': 6,
        },
        {
          'label': '丙',
          'chapterId': '1',
          'sectionIndex': 0,
          'start': 6,
          'end': 8,
        },
      ]),
    );
    final directory = await cache.directory();
    final key = LegadoHttpTtsCache.key(playback.httpRule!, '乙。', 1);
    await until(() => File('${directory.path}/$key.wav').existsSync());
    expect(playback.spokenText.trim(), '甲。');
    final next = playing(players.last);
    players.first.emitCompleted();
    await next;
    expect(playback.spokenText.trim(), '乙。');
    expect(playback.speechId, '1@3');
    expect(
      requests.where((r) => r.url.queryParameters['t'] == '乙。'),
      hasLength(1),
    );
  });

  test('HTTP 听完本章阻止跨章预热，解除定时后可预热', () async {
    final players = List.generate(3, (_) => ControlledNativePlayer());
    final requests = <http.Request>[];
    var loads = 0;
    final playback = await startSpeech(
      LegadoHttpTtsRule.fromJson(_rule(1)),
      players,
      requests,
      firstBody: '甲。乙。丙。丁。戊。己。庚。',
      prewarmNextChapter: true,
      loadText: (_) async {
        loads++;
        return '日落。';
      },
    );
    playback.setSleepTimer(const SleepTimerChoice.endOfChapter());
    var started = playing(players[1]);
    players[0].emitCompleted();
    await started;
    expect(loads, 0);
    playback.cancelSleepTimer();
    started = playing(players[2]);
    players[1].emitCompleted();
    await started;
    await until(() => loads == 1);
  });

  test('HTTP 暂停取消跨章正文预加载，迟到正文不能触发合成', () async {
    final body = Completer<String>();
    var loads = 0;
    final requests = <http.Request>[];
    final playback = await startSpeech(
      LegadoHttpTtsRule.fromJson(_rule(1)),
      [ControlledNativePlayer()],
      requests,
      prewarmNextChapter: true,
      loadText: (_) {
        loads++;
        return body.future;
      },
    );
    await until(() => loads == 1);
    await playback.pause();
    body.complete('迟到。');
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(requests.map((r) => r.url.queryParameters['t']), ['天晴。']);
    expect(playback.error, isNull);
  });

  test('HTTP 跨章预加载失败不打断当前段，正常切章可重试', () async {
    var loads = 0;
    final players = List.generate(2, (_) => ControlledNativePlayer());
    final requests = <http.Request>[];
    final playback = await startSpeech(
      LegadoHttpTtsRule.fromJson(_rule(1)),
      players,
      requests,
      prewarmNextChapter: true,
      loadText: (_) async {
        if (++loads == 1) throw StateError('temporary failure');
        return '日落。';
      },
    );
    await until(() => loads == 1);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(playback.error, isNull);
    final next = playing(players.last);
    players.first.emitCompleted();
    await next;
    expect(playback.index, 1);
    expect(loads, 2);
  });

  test('HTTP 多角色分别使用音源音色情绪，相同台词不混用缓存且语速只应用一次', () async {
    const body = '张三说：“你好。”李四说：“你好。”';
    final second = LegadoHttpTtsRule.fromJson({
      ..._rule(2),
      'url': '$_speech&em={{currentEmotionTag}}&speed={{speakSpeed}}',
      'header': {'X-Source': 'second'},
    });
    await store.saveRule(second);
    final script = NarrationRoles('http-pause', '1', body, 'http:1')
      ..enabled = true;
    script.manual[0] = '张三';
    script.manual[1] = '李四';
    script.voices['张三'] = const HttpTtsVoiceBinding('1', toneId: '5').encode();
    script.voices['李四'] = const HttpTtsVoiceBinding(
      '2',
      toneId: 'A&B',
      emotionTag: 'happy',
    ).encode();
    await script.save();
    final players = List.generate(4, (_) => ControlledNativePlayer());
    final requests = <http.Request>[];
    final playback = await startSpeech(
      LegadoHttpTtsRule.fromJson(_rule(1)),
      players,
      requests,
      firstBody: body,
      rate: 1.5,
    );
    for (var i = 0; i < 3; i++) {
      final next = playing(players[i + 1]);
      players[i].emitCompleted();
      await next;
    }
    expect(playback.roles!.enabled, isTrue);
    expect(players.map((p) => p.rate), [1.5, 1.5, 1.5, 1]);
    final dialogues = requests
        .where((r) => r.url.queryParameters['t'] == '“你好。”')
        .toList();
    expect(dialogues, hasLength(2));
    expect(dialogues.map((r) => r.url.queryParameters['id']), ['5', 'A&B']);
    expect(dialogues.last.url.queryParameters['em'], 'happy');
    expect(dialogues.last.url.queryParameters['speed'], '15');
    expect(dialogues.last.headers['X-Source'], 'second');
  });

  test('多角色中本地调速不重建当前音频，暂停后保留精确位置', () async {
    const body = '旁白。“你好。”';
    await store.saveRule(
      LegadoHttpTtsRule.fromJson({
        ..._rule(2),
        'url': '$_speech&speed={{speakSpeed}}',
      }),
    );
    final script = NarrationRoles('http-pause', '1', body, 'http:1')
      ..enabled = true;
    script.voices[NarrationRoles.fallback] = const HttpTtsVoiceBinding(
      '2',
    ).encode();
    await script.save();
    final players = List.generate(3, (_) => ControlledNativePlayer());
    final requests = <http.Request>[];
    final playback = await startSpeech(
      LegadoHttpTtsRule.fromJson(_rule(1)),
      players,
      requests,
      firstBody: body,
    );
    await until(() => !playback.loading && requests.length >= 2);
    await playback.setLiveRate(1.5);
    expect(players.first.disposed, isFalse);
    expect(players.first.rate, 1.5);
    players.first.emitPosition(const Duration(milliseconds: 432));
    await playback.pause();
    await playback.setLiveRate(2);
    final resumed = playing(players[1]);
    await playback.resume();
    await resumed;
    expect(players[1].createdStartMs, [432]);
    expect(players[1].rate, 2);
    final dialogue = playing(players[2]);
    players[1].emitCompleted();
    await dialogue;
    expect(players[2].rate, 1);
    expect(requests.last.url.queryParameters['speed'], '20');
    expect(
      requests.where((r) => r.url.queryParameters['t'] == '旁白。'),
      hasLength(1),
    );
  });

  test('HTTP 暂停后修改角色会丢弃旧时间戳，删除角色引用的非默认音源终止会话', () async {
    final second = LegadoHttpTtsRule.fromJson(_rule(2));
    await store.saveRule(second);
    final players = List.generate(2, (_) => ControlledNativePlayer());
    final requests = <http.Request>[];
    final playback = await startSpeech(
      LegadoHttpTtsRule.fromJson(_rule(1)),
      players,
      requests,
      firstBody: '“你好。”',
    );
    players.first.emitPosition(const Duration(milliseconds: 432));
    await playback.pause();
    final script = playback.roles!.draft()..enabled = true;
    script.voices[NarrationRoles.fallback] = const HttpTtsVoiceBinding(
      '2',
      toneId: 'A&B',
    ).encode();
    await playback.applyRoles(script);
    await playback.resume();
    expect(players.last.createdStartMs, isEmpty);
    expect(requests.last.url.queryParameters['id'], 'A&B');
    await store.delete('2');
    await playback.close();
    expect(playback.closed, isTrue);
    expect(players.last.disposed, isTrue);
  });

  test('HTTP 角色试听使用指定情绪和本地语速，取消试听不恢复正文', () async {
    TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
      AppLifecycleState.resumed,
    );
    final players = List.generate(2, (_) => ControlledNativePlayer());
    final requests = <http.Request>[];
    final playback = await startSpeech(
      LegadoHttpTtsRule.fromJson({
        ..._rule(1),
        'url': '$_speech&em={{currentEmotionTag}}',
      }),
      players,
      requests,
      rate: 1.5,
    );
    await until(() => !playback.loading);
    final started = playing(players.last);
    final sampling = playback.sampleRole(
      const HttpTtsVoiceBinding(
        '1',
        toneId: 'A&B',
        emotionTag: 'happy',
      ).encode(),
    );
    final ended = expectLater(sampling, throwsA(isA<BackendRequestAborted>()));
    await started;
    expect(players.last.rate, 1.5);
    expect(requests.last.url.queryParameters['em'], 'happy');
    await playback.stopRoleSample();
    await ended;
    expect(players.last.disposed, isTrue);
    expect(playback.wantPlay, isFalse);
  });

  test('HTTP 只预取后两段，切换到未完成的预取不会重复请求', () async {
    final gate = Completer<http.Response>();
    addTearDown(() {
      if (!gate.isCompleted) gate.complete(sound());
    });
    final players = List.generate(2, (_) => ControlledNativePlayer());
    final requests = <http.Request>[];
    final playback = await startSpeech(
      LegadoHttpTtsRule.fromJson(_rule(1)),
      players,
      requests,
      firstBody: '甲。乙。丙。丁。',
      respond: (r) async =>
          r.url.queryParameters['t'] == '乙。' ? gate.future : sound(),
    );
    await until(() => requests.length == 3);
    expect(requests.map((r) => r.url.queryParameters['t']), ['甲。', '乙。', '丙。']);
    final second = playing(players[1]);
    players.first.emitCompleted();
    await until(() => players.first.disposed && playback.loading);
    expect(
      requests.where((r) => r.url.queryParameters['t'] == '乙。'),
      hasLength(1),
    );
    gate.complete(sound());
    await second;
    await until(() => requests.length == 4);
    expect(
      requests.where((r) => r.url.queryParameters['t'] == '乙。'),
      hasLength(1),
    );
    expect(requests.last.url.queryParameters['t'], '丁。');
  });

  test('HTTP 暂停取消两段预取，恢复不等待旧请求且拒绝迟到结果', () async {
    final synth = _ControlledSynthesis();
    addTearDown(() {
      for (final call in synth.calls) {
        if (!call.response.isCompleted) call.response.complete();
      }
    });
    final players = List.generate(3, (_) => ControlledNativePlayer());
    final playback = await startSpeech(
      LegadoHttpTtsRule.fromJson(_rule(1)),
      players,
      [],
      firstBody: '甲。乙。丙。',
      synthesizer: synth,
    );
    await until(() => synth.calls.length == 3);
    final old = synth.calls.skip(1).toList();
    players.first.emitPosition(const Duration(milliseconds: 321));
    await playback.pause();
    expect(old.every((call) => call.request.isCancelled), isTrue);
    await playback.resume().timeout(const Duration(seconds: 5));
    expect(players[1].createdStartMs, [321]);
    await until(() => synth.calls.length == 5);
    final fresh = synth.calls.skip(3).toList();
    expect(fresh.every((call) => !call.request.isCancelled), isTrue);
    for (final call in old) {
      call.response.complete();
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final directory = await cache.directory();
    expect(await directory.list().length, 1); // Stale requests cannot publish.
    expect(playback.error, isNull);
    final next = playing(players.last);
    players[1].emitCompleted(); // Foreground now waits for the fresh prefetch.
    await until(() => playback.loading);
    expect(synth.calls, hasLength(5));
    fresh.first.response.complete();
    await next;
    expect(playback.error, isNull);
    expect(players.last.isPlaying, isTrue);
    await playback.close();
    expect(fresh.last.request.isCancelled, isTrue);
  });

  test('HTTP 预取失败不打断当前音频，轮到该段时重新请求', () async {
    var attempts = 0;
    final players = List.generate(2, (_) => ControlledNativePlayer());
    final requests = <http.Request>[];
    final playback = await startSpeech(
      LegadoHttpTtsRule.fromJson(_rule(1)),
      players,
      requests,
      firstBody: '甲。乙。',
      respond: (r) async {
        if (r.url.queryParameters['t'] == '乙。' && ++attempts == 1) {
          return http.Response('unavailable', 503);
        }
        return sound();
      },
    );
    await until(() => attempts == 1);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(playback.error, isNull);
    expect(players.first.isPlaying, isTrue);
    final second = playing(players[1]);
    players.first.emitCompleted();
    await second;
    expect(attempts, 2);
    expect(playback.error, isNull);
  });

  test('HTTP 暂停期间本地调速仍复用原音频并从精确毫秒恢复', () async {
    final players = List.generate(2, (_) => ControlledNativePlayer());
    final requests = <http.Request>[];
    final playback = await startSpeech(
      LegadoHttpTtsRule.fromJson(_rule(1)),
      players,
      requests,
      firstBody: '一段足够长的测试文字。',
    );
    players.first
      ..emitDuration(const Duration(seconds: 10))
      ..emitPosition(const Duration(milliseconds: 4321));
    await playback.pause();
    await playback.pause(); // Repeated pause retains the same snapshot.
    await playback.setLiveRate(1.5);
    await playback.resume();
    expect(players.last.createdStartMs, [4321]);
    expect(players.last.rate, 1.5);
    expect(requests, hasLength(1));
    expect(
      players.first.calls.firstWhere((v) => v.startsWith('create:')),
      players.last.calls.firstWhere((v) => v.startsWith('create:')),
    );
  });

  test('HTTP 恢复解码器尚未就绪时再次暂停仍保留精确位置', () async {
    final gate = Completer<void>();
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    final players = [
      ControlledNativePlayer(),
      ControlledNativePlayer(createGate: gate),
      ControlledNativePlayer(),
    ];
    final requests = <http.Request>[];
    final playback = await startSpeech(
      LegadoHttpTtsRule.fromJson(_rule(1)),
      players,
      requests,
      firstBody: '一段足够长的测试文字。',
    );
    players.first
      ..emitDuration(const Duration(seconds: 10))
      ..emitPosition(const Duration(milliseconds: 4321));
    await playback.pause();
    final resuming = playback.resume();
    await until(
      () => players[1].calls.any((call) => call.startsWith('create:')),
    );
    await playback.pause();
    gate.complete();
    await resuming;
    await playback.resume();
    expect(players.last.createdStartMs, [4321]);
    expect(requests, hasLength(1));
    expect(playback.error, isNull);
  });

  test('HTTP 恢复加载状态发布时立即暂停仍保留原音频位置', () async {
    final players = List.generate(2, (_) => ControlledNativePlayer());
    final requests = <http.Request>[];
    final playback = await startSpeech(
      LegadoHttpTtsRule.fromJson(_rule(1)),
      players,
      requests,
      firstBody: '一段足够长的测试文字。',
    );
    players.first.emitPosition(const Duration(milliseconds: 4321));
    await playback.pause();
    Future<void>? stopped;
    var armed = true;
    void pauseOnLoading() {
      if (armed && playback.wantPlay && playback.loading) {
        armed = false;
        stopped = playback.pause();
      }
    }

    playback.addListener(pauseOnLoading);
    await playback.resume();
    expect(stopped, isNotNull);
    await stopped;
    playback.removeListener(pauseOnLoading);
    await playback.resume();
    expect(players.last.createdStartMs, [4321]);
    expect(requests, hasLength(1));
    expect(playback.error, isNull);
  });

  test('HTTP 暂停后更改服务端语速会丢弃旧音频时间戳', () async {
    final players = List.generate(2, (_) => ControlledNativePlayer());
    final requests = <http.Request>[];
    final playback = await startSpeech(
      LegadoHttpTtsRule.fromJson({
        ..._rule(1),
        'url': '$_speech&speed={{speakSpeed}}',
      }),
      players,
      requests,
    );
    players.first
      ..emitDuration(const Duration(seconds: 1))
      ..emitPosition(const Duration(milliseconds: 500));
    await playback.pause();
    await playback.setLiveRate(2);
    await playback.resume();
    expect(players.last.createdStartMs, isEmpty);
    expect(requests, hasLength(2));
    expect(requests.last.url.queryParameters['speed'], '20');
  });

  test('HTTP 暂停后跳句不能使用上一句时间戳，已预取文件可复用', () async {
    final players = List.generate(2, (_) => ControlledNativePlayer());
    final requests = <http.Request>[];
    final playback = await startSpeech(
      LegadoHttpTtsRule.fromJson(_rule(1)),
      players,
      requests,
      firstBody: '甲。乙。',
    );
    await until(() => requests.length == 2);
    // Wait for the speculative file to be fully published before pausing.
    final key = LegadoHttpTtsCache.key(playback.httpRule!, '乙。', 1);
    final directory = await cache.directory();
    await until(() => File('${directory.path}/$key.wav').existsSync());
    players.first.emitPosition(const Duration(milliseconds: 123));
    await playback.pause();
    playback.seekToSentence('1', playback.spokenText.indexOf('乙。'));
    await playback.resume();
    expect(players.last.createdStartMs, isEmpty);
    expect(requests, hasLength(2));
  });

  test('HTTP 暂停音频被系统清理后重新合成整句，不沿用旧时间戳', () async {
    final players = List.generate(2, (_) => ControlledNativePlayer());
    final requests = <http.Request>[];
    final playback = await startSpeech(
      LegadoHttpTtsRule.fromJson(_rule(1)),
      players,
      requests,
      firstBody: '一段足够长的测试文字。',
    );
    players.first
      ..emitDuration(const Duration(seconds: 10))
      ..emitPosition(const Duration(milliseconds: 4321));
    await playback.pause();
    final uri = players.first.calls
        .firstWhere((c) => c.startsWith('create:'))
        .substring(7);
    await File.fromUri(Uri.parse(uri)).delete();
    await playback.resume();
    expect(players.last.createdStartMs, isEmpty);
    expect(requests.map((r) => r.url.queryParameters['t']), [
      '一段足够长的测试文字。',
      '一段足够长的测试文字。',
    ]);
  });

  test('HTTP 切章取消旧章节预取，不接入迟到的旧音频', () async {
    final gate = Completer<http.Response>();
    addTearDown(() {
      if (!gate.isCompleted) gate.complete(sound());
    });
    final players = List.generate(2, (_) => ControlledNativePlayer());
    final requests = <http.Request>[];
    final playback = await startSpeech(
      LegadoHttpTtsRule.fromJson(_rule(1)),
      players,
      requests,
      firstBody: '甲。乙。丙。',
      respond: (r) async => ['乙。', '丙。'].contains(r.url.queryParameters['t'])
          ? gate.future
          : sound(),
    );
    await until(() => requests.length == 3);
    final next = playing(players.last);
    await playback.openChapter(1);
    await next;
    gate.complete(sound());
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(playback.index, 1);
    expect(players.first.disposed, isTrue);
    expect(players.last.isPlaying, isTrue);
    expect(requests.last.url.queryParameters['t'], '日落。');
    expect(playback.error, isNull);
  });

  test('HTTP 关闭取消预取，迟到的响应不能启动新播放器', () async {
    final gate = Completer<http.Response>();
    addTearDown(() {
      if (!gate.isCompleted) gate.complete(sound());
    });
    final players = [ControlledNativePlayer()];
    final requests = <http.Request>[];
    final playback = await startSpeech(
      LegadoHttpTtsRule.fromJson(_rule(1)),
      players,
      requests,
      firstBody: '甲。乙。丙。',
      respond: (r) async =>
          r.url.queryParameters['t'] == '甲。' ? sound() : gate.future,
    );
    await until(() => requests.length == 3);
    await playback.close();
    gate.complete(sound());
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(players.single.disposed, isTrue);
    expect(playback.closed, isTrue);
    final directory = await cache.directory();
    expect(await directory.list().length, 1); // Only the played sentence.
  });

  test('HTTP 末句暂停后仍可续播，完成后只翻一章，末章不空转', () async {
    final players = List.generate(4, (_) => ControlledNativePlayer());
    final requests = <http.Request>[];
    final playback = await startSpeech(
      LegadoHttpTtsRule.fromJson(_rule(1)),
      players,
      requests,
    );
    final finished = Completer<void>();
    playback.addListener(() {
      if (playback.completed && !playback.wantPlay && !finished.isCompleted) {
        finished.complete();
      }
    });
    for (final i in [0, 2]) {
      final player = players[i];
      // 90% through a three-character sentence rounds to its end, but the
      // decoder has not emitted its completion event.
      player.emitDuration(const Duration(seconds: 1));
      player.emitPosition(const Duration(milliseconds: 900));
      await playback.pause();
      expect(player.disposed, isTrue);
      await playback.resume().timeout(const Duration(seconds: 5));
      expect(players[i + 1].isPlaying, isTrue);
      expect(players[i + 1].createdStartMs, [900]);
      expect(playback.index, i ~/ 2);
      final done = i == 0 ? playing(players[2]) : finished.future;
      players[i + 1]
        ..emitCompleted()
        ..emitCompleted();
      await done.timeout(const Duration(seconds: 5));
    }
    expect(playback.error, isNull);
    expect(playback.completed, isTrue);
    expect(playback.wantPlay, isFalse);
    expect(requests.map((r) => r.url.queryParameters['t']), ['天晴。', '日落。']);
  });

  for (final (sentence, remaining, at) in [
    ('天晴。', '天晴。', 700),
    ('Good night!”', 'night!”', 900),
  ]) {
    test('HTTP 在句末调速不能单独合成标点 $sentence', () async {
      final players = List.generate(2, (_) => ControlledNativePlayer());
      final requests = <http.Request>[];
      final playback = await startSpeech(
        LegadoHttpTtsRule.fromJson({
          ..._rule(1),
          'url': '$_speech&speed={{speakSpeed}}',
        }),
        players,
        requests,
        firstBody: sentence,
      );
      players.first
        ..emitDuration(const Duration(seconds: 1))
        ..emitPosition(Duration(milliseconds: at));
      final changed = playing(players.last);
      await playback.setLiveRate(1.5);
      await changed;
      expect(players.first.disposed, isTrue);
      expect(requests.map((r) => r.url.queryParameters['t']), [
        sentence,
        remaining,
      ]);
      expect(requests.last.url.queryParameters['speed'], '15');
    });
  }

  test('HTTP 末句尚未完成，切引擎和重开保留可朗读文字', () async {
    final rule = LegadoHttpTtsRule.fromJson(_rule(1));
    final history = MemoryReaderStore();
    final requests = <http.Request>[];
    final player = ControlledNativePlayer();
    final playback = await startSpeech(
      rule,
      [player],
      requests,
      history: history,
    );
    player
      ..emitDuration(const Duration(seconds: 1))
      ..emitPosition(const Duration(milliseconds: 900));
    await Future<void>.delayed(Duration.zero);
    expect(playback.progress, lessThan(1));
    expect(playback.enginePosition.index, 0);
    expect(playback.enginePosition.offset, 0);
    await playback.close();
    expect(history.entry!['chapterId'], '1');
    final offset = history.entry!['textOffset'] as int;
    expect(offset, 0);
    final reopened = await startSpeech(
      rule,
      [ControlledNativePlayer()],
      requests,
      startOffset: offset,
      history: history,
    );
    expect(reopened.index, 0);
    expect(requests.map((r) => r.url.queryParameters['t']), ['天晴。']);
  });

  test('HTTP 从已读完的章末恢复只合成下一章', () async {
    final requests = <http.Request>[];
    final playback = await startSpeech(
      LegadoHttpTtsRule.fromJson(_rule(1)),
      [ControlledNativePlayer()],
      requests,
      startOffset: '天晴。'.length,
    );
    expect(playback.chapter.itemId, '2');
    expect(requests.single.url.queryParameters['t'], '日落。');
  });

  for (final location in ['query', 'header', 'body', 'local']) {
    test('HTTP 调速只生效一次，跨章沿用最新语速 $location', () async {
      final remote = location != 'local';
      final rule = LegadoHttpTtsRule.fromJson({
        ..._rule(1),
        'url': switch (location) {
          'query' => '$_speech&speed={{speakSpeed}}',
          'body' =>
            '$_speech,{"method":"POST","body":"speed={{ speakSpeed }}"}',
          'local' => '$_speech&fixed=speakSpeed',
          _ => _speech,
        },
        if (location == 'header') 'header': {'X-Speed': '{{speakSpeed}}'},
      });
      final players = List.generate(
        remote ? 3 : 2,
        (_) => ControlledNativePlayer(),
      );
      final requests = <http.Request>[];
      final playback = await startSpeech(rule, players, requests, rate: 1.5);
      expect(players.first.rate, remote ? 1 : 1.5);
      final changed = remote ? playing(players[1]) : null;
      await playback.setLiveRate(2);
      if (changed != null) await changed;
      final current = players[remote ? 1 : 0];
      expect(current.rate, remote ? 1 : 2);
      final next = playing(players.last);
      current.emitCompleted();
      await next;
      expect(players.last.rate, remote ? 1 : 2);
      expect(playback.rate, 2);
      expect(playback.index, 1);
      expect(requests.map((r) => r.url.queryParameters['t']), [
        '天晴。',
        if (remote) '天晴。',
        '日落。',
      ]);
      if (remote) {
        expect(
          requests.map(
            (r) => switch (location) {
              'query' => r.url.queryParameters['speed'],
              'header' => r.headers['X-Speed'],
              _ => Uri.splitQueryString(r.body)['speed'],
            },
          ),
          ['15', '20', '20'],
        );
      }
    });
  }

  test('播放中刷新移除默认服务，释放解码器且下一段不发往剩余服务', () async {
    mockPlayerChannels();
    final entries = [
      for (final id in [1, 2])
        LegadoHttpTtsRule.fromJson(_rule(id)).copyWith(importUrl: _source),
    ];
    await store.importRules(entries);
    await store.select('1');
    await prefs.setListenEngine(ListenEngine.http);
    final player = ControlledNativePlayer();
    final requests = <Uri>[];
    final synth = LegadoHttpTtsSynthesizer(
      clientFactory: () => MockClient((request) async {
        requests.add(request.url);
        return http.Response.bytes(
          _sample(),
          200,
          headers: {'content-type': 'audio/wav'},
        );
      }),
    );
    final playback = SystemTtsPlayback(
      SystemTtsBook(
        bookId: 'http-refresh',
        title: '听书',
        startIndex: 0,
        chapters: [Chapter(itemId: '1', title: '第一章', volumeName: '')],
        initialContent: ChapterContent.fromCacheText('第一段。第二段。'),
        historyStore: MemoryReaderStore(),
      ),
      beforePlay: () async {},
      onStop: () {},
      httpRule: store.selectedRule,
      httpCache: cache,
      httpSynthesizer: synth,
      httpPlayerFactory: () => player,
    );
    addTearDown(playback.close);
    final playing = player.playingStream.firstWhere((value) => value);
    playback.start();
    await playing.timeout(const Duration(seconds: 5));
    expect(player.isPlaying, isTrue);
    final update = store.planImport([entries.last], refreshUrl: _source);
    expect(update.clearsSelection, isTrue);
    await store.applyImport(update);
    expect(playback.closed, isTrue);
    await playback.close();
    expect(player.disposed, isTrue);
    expect(store.rules.single.id, '2');
    expect(store.selectedRule, isNull);
    expect(requests, isNotEmpty);
    expect(requests.length, lessThanOrEqualTo(3));
    expect(requests.every((r) => r.queryParameters['id'] == '5'), isTrue);
    final count = requests.length;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(requests, hasLength(count));
  });

  for (final finish in ['complete', 'cancel', 'error']) {
    test('草稿 WAV 试听使用独立本地文件且结束后清理，默认设置不变 $finish', () async {
      final original = LegadoHttpTtsRule.fromJson(_rule(1));
      await store.saveRule(original);
      final temp = await Directory.systemTemp.createTemp('fq-tts-preview-test');
      addTearDown(() => temp.delete(recursive: true));
      final player = ControlledNativePlayer();
      final preview = LegadoHttpTtsPreview(
        playerFactory: () => player,
        temporaryDirectory: () async => temp,
      );
      final sound = LegadoHttpTtsAudio(
        bytes: _sample(),
        contentType: 'audio/wav',
      );
      final request = BackendRequest();
      final started = Completer<void>();
      final playing = preview.play(
        sound,
        cancellation: request,
        onPlaying: started.complete,
      );
      await started.future.timeout(const Duration(seconds: 3));
      expect(player.isPlaying, isTrue);
      final path = Uri.parse(player.calls.first.substring('create:'.length));
      expect(path.scheme, 'file');
      expect(await File.fromUri(path).readAsBytes(), sound.bytes);
      switch (finish) {
        case 'complete':
          player.emitCompleted();
          await playing;
        case 'cancel':
          request.cancel();
          await expectLater(playing, throwsA(isA<BackendRequestAborted>()));
        case 'error':
          player.errors.add(StateError('bad audio'));
          await expectLater(playing, throwsA(isA<LegadoHttpTtsException>()));
      }
      expect(player.disposed, isTrue);
      expect(await temp.list().isEmpty, isTrue);
      expect(store.selectedRule, same(original));
      expect(prefs.listenEngine.value, ListenEngine.smart);
    });
  }
}

class _FailRules extends InMemorySharedPreferencesStore {
  _FailRules() : super.withData({});
  bool fail = false;

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (fail && key.endsWith('legado_http_tts_rules_v1')) return false;
    return super.setValue(valueType, key, value);
  }
}

Future<void> playing(ControlledNativePlayer player) async {
  await player.playingStream
      .firstWhere((v) => v)
      .timeout(const Duration(seconds: 5));
}

Uint8List _sample() {
  // A 100 ms 440 Hz tone in mono PCM WAV.
  const frames = 800;
  final data = ByteData(44 + frames * 2);
  final bytes = data.buffer.asUint8List();
  bytes.setAll(0, ascii.encode('RIFF'));
  data.setUint32(4, bytes.length - 8, Endian.little);
  bytes.setAll(8, ascii.encode('WAVEfmt '));
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, 1, Endian.little);
  data.setUint32(24, 8000, Endian.little);
  data.setUint32(28, 16000, Endian.little);
  data.setUint16(32, 2, Endian.little);
  data.setUint16(34, 16, Endian.little);
  bytes.setAll(36, ascii.encode('data'));
  data.setUint32(40, frames * 2, Endian.little);
  for (var i = 0; i < frames; i++) {
    data.setInt16(
      44 + 2 * i,
      (math.sin(2 * math.pi * 440 * i / 8000) * 4096).round(),
      Endian.little,
    );
  }
  return bytes;
}

/// Deliberately ignores cancellation until the test releases the response.
/// This exercises generation guards even when a transport delivers late data.
class _ControlledSynthesis extends LegadoHttpTtsSynthesizer {
  final calls =
      <({String text, BackendRequest request, Completer<void> response})>[];

  @override
  Future<LegadoHttpTtsAudio> synthesize({
    required LegadoHttpTtsRule rule,
    required String text,
    required double rate,
    BackendRequest? cancellation,
  }) async {
    final response = Completer<void>();
    calls.add((text: text, request: cancellation!, response: response));
    if (text == '甲。') response.complete();
    await response.future;
    return LegadoHttpTtsAudio(bytes: _sample(), contentType: 'audio/wav');
  }
}
