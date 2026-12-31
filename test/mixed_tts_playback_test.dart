import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:fqapp/services/desktop_listening_volume.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/services/audio_preferences.dart';
import 'package:fqapp/services/backend_transport.dart';
import 'package:fqapp/services/chapter_text_formatter.dart';
import 'package:fqapp/services/legado_http_tts_cache.dart';
import 'package:fqapp/services/legado_http_tts_rule.dart';
import 'package:fqapp/services/legado_http_tts_store.dart';
import 'package:fqapp/services/legado_http_tts_synthesizer.dart';
import 'package:fqapp/services/legado_http_tts_voice.dart';
import 'package:fqapp/services/narration_roles.dart';
import 'package:fqapp/services/system_tts.dart';
import 'package:fqapp/services/system_tts_voice_binding.dart';
import 'support/controlled_player.dart';
import 'support/fakes.dart' show MemoryReaderStore;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final store = LegadoHttpTtsStore.instance;
  late List<MethodCall> calls;
  late List<ControlledNativePlayer> players;
  late _Synthesis synthesis;
  late Directory directory;
  Completer<int>? initGate;
  bool failEngine = false;
  bool nativeFocus = false;
  final notices = <Map>[];
  const native = MethodChannel('fqapp/system_tts');
  const events = MethodChannel('fqapp/system_tts_events');
  const codec = StandardMethodCodec();

  Future<void> until(bool Function() ready) async {
    final watch = Stopwatch()..start();
    while (!ready() && watch.elapsed < const Duration(seconds: 5)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(ready(), isTrue);
  }

  List<MethodCall> spoken() => calls.where((c) => c.method == 'speak').toList();
  Future<void> emit(String type, {MethodCall? call, int? start}) =>
      messenger.handlePlatformMessage(
        events.name,
        codec.encodeSuccessEnvelope({
          'type': type,
          'id': ((call ?? spoken().last).arguments as Map)['id'],
          'start': ?start,
        }),
        (_) {},
      );

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    store.resetForTest();
    AudioPreferences.instance.resetForTest();
    await AudioPreferences.instance.load();
    await store.saveRule(
      LegadoHttpTtsRule.fromJson({
        'id': 'web',
        'name': '在线音源',
        'url': 'https://8.8.8.8/?text={{speakTextEncoded}}',
      }),
      select: true,
    );
    await const SystemTtsPreferences(
      engine: 'native.a',
      voice: 'default',
      rate: 1.5,
    ).save();
    TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
      AppLifecycleState.resumed,
    );
    directory = await Directory.systemTemp.createTemp('mixed-tts-');
    calls = [];
    players = [];
    synthesis = _Synthesis();
    initGate = null;
    failEngine = false;
    nativeFocus = false;
    notices.clear();
    messenger.setMockMethodCallHandler(native, (call) async {
      calls.add(call);
      if (['initialize', 'stop', 'shutdown'].contains(call.method)) {
        nativeFocus = false;
      }
      if (call.method == 'speak') {
        final args = call.arguments as Map;
        if ((args['queue'] == true || args['retryAfterIdle'] == true) &&
            !nativeFocus) {
          throw PlatformException(code: 'tts_interrupted', details: false);
        }
        nativeFocus = true;
      }
      if (call.method == 'initialize') {
        if (failEngine && (call.arguments as Map)['engine'] == 'native.b') {
          throw PlatformException(code: 'engine_unavailable');
        }
        return initGate?.future ?? 300;
      }
      if (call.method == 'voices') {
        return [
          {'name': 'female', 'locale': 'zh-CN', 'label': '女声'},
        ];
      }
      if (call.method == 'engines') {
        return {
          'engines': [
            {'package': 'native.a', 'label': '引擎 A'},
          ],
        };
      }
      return null;
    });
    for (final channel in [
      events,
      const MethodChannel('fqapp/native_player'),
      const MethodChannel('plugins.flutter.io/path_provider'),
    ]) {
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'startListenForeground') {
          notices.add(call.arguments as Map);
        }
        return channel.name.endsWith('path_provider') ? directory.path : null;
      });
    }
  });
  tearDown(() async {
    if (initGate != null && !initGate!.isCompleted) initGate!.complete(300);
    for (final channel in [
      native,
      events,
      const MethodChannel('fqapp/native_player'),
      const MethodChannel('plugins.flutter.io/path_provider'),
    ]) {
      messenger.setMockMethodCallHandler(channel, null);
    }
    await directory.delete(recursive: true);
  });

  Future<SystemTtsPlayback> launch({
    required bool httpDefault,
    String body = '甲。“你好。”乙。',
    String? dialogue,
    String? narrator,
  }) async {
    final script = NarrationRoles(
      'mixed',
      '1',
      body,
      httpDefault ? 'http:web' : 'native.a',
    )..enabled = true;
    if (dialogue != null) script.voices[NarrationRoles.fallback] = dialogue;
    if (narrator != null) script.voices[NarrationRoles.narrator] = narrator;
    await script.save();
    final playback = SystemTtsPlayback(
      SystemTtsBook(
        bookId: 'mixed',
        title: '书',
        startIndex: 0,
        chapters: [Chapter(itemId: '1', title: '', volumeName: '')],
        initialContent: ChapterContent.fromPlainText(body),
        historyStore: MemoryReaderStore(),
      ),
      beforePlay: () async {},
      onStop: () {},
      httpRule: httpDefault ? store.selectedRule : null,
      httpSynthesizer: synthesis,
      httpCache: LegadoHttpTtsCache(directory: () async => directory),
      httpPlayerFactory: () {
        final player = ControlledNativePlayer();
        players.add(player);
        return player;
      },
    );
    addTearDown(playback.close);
    playback.start();
    return playback;
  }

  test('系统默认混合会话锁屏拖动使用整章坐标，不跳入当前 HTTP 片段', () async {
    final playback = await launch(
      httpDefault: false,
      dialogue: const HttpTtsVoiceBinding('web').encode(),
      body: '开场。“你好。”这里是章节后半部分的系统旁白。',
    );
    await until(() => spoken().isNotEmpty);
    await emit('done');
    await until(
      () => players.isNotEmpty && players.first.playing && notices.isNotEmpty,
    );
    final player = players.first;
    player.emitDuration(const Duration(seconds: 1));
    final notice = notices.last;
    await messenger.handlePlatformMessage(
      'fqapp/native_player',
      codec.encodeMethodCall(
        MethodCall('onNotificationAction', {
          'action': 'seekTo',
          'owner': notice['owner'],
          'chapterId': notice['chapterId'],
          'positionMs': ((notice['durationMs'] as int) * .8).round(),
        }),
      ),
      (_) {},
    );
    await until(() => spoken().length == 2);
    expect(player.calls.where((c) => c.startsWith('seek:')), isEmpty);
    expect(player.disposed, isTrue);
    expect(playback.progress, greaterThan(.7));
  });

  test('Linux HTTP 角色切入系统角色和试听都保持静音', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    DesktopListeningVolume.resetForTest();
    DesktopListeningVolume.select(0);
    addTearDown(() {
      DesktopListeningVolume.resetForTest();
      debugDefaultTargetPlatformOverride = null;
    });
    final playback = await launch(
      httpDefault: true,
      body: '“你好。”',
      dialogue: const SystemTtsVoiceBinding(
        engine: 'native.a',
        voice: 'female',
      ).encode(),
    );
    await until(() => spoken().isNotEmpty);
    expect(calls.where((c) => c.method == 'setVolume').last.arguments, {
      'volume': 0.0,
    });
    await playback.sampleRole(
      const SystemTtsVoiceBinding(engine: 'native.b', voice: 'female').encode(),
    );
    expect(calls.where((c) => c.method == 'setVolume'), hasLength(2));
    expect(playback.error, isNull);
  });

  test('已删除音源的持久角色配置仍可直接关闭多角色并恢复默认朗读', () async {
    final playback = await launch(
      httpDefault: false,
      body: '“你好。”',
      dialogue: const HttpTtsVoiceBinding('deleted').encode(),
    );
    await until(() => playback.error != null);
    final off = playback.roles!.draft()..enabled = false;
    await playback.applyRoles(off);
    expect(playback.roles!.enabled, isFalse);
    await playback.resume();
    await until(() => spoken().isNotEmpty);
    expect(playback.error, isNull);
    expect(synthesis.texts, isEmpty);
  });

  test('HTTP 解码失败后重试重新合成，成功缓存继续复用', () async {
    final playback = await launch(httpDefault: true, body: '甲。');
    await until(() => players.isNotEmpty && players.first.playing);
    players.first.errors.add(StateError('decoder failed'));
    await until(() => !playback.wantPlay && players.first.disposed);
    await playback.resume();
    await until(() => players.length == 2 && players.last.playing);
    expect(synthesis.texts, ['甲。', '甲。']);
    await playback.pause();
    await playback.resume();
    await until(() => players.length == 3 && players.last.playing);
    expect(synthesis.texts, hasLength(2));
  });

  test('系统绑定可往返并区分同名音色的引擎，旧系统音色名不误判 HTTP', () {
    final a = const SystemTtsVoiceBinding(engine: 'a', voice: 'same').encode();
    final b = const SystemTtsVoiceBinding(engine: 'b', voice: 'same').encode();
    expect(a, isNot(b));
    expect(SystemTtsVoiceBinding.decode(a).engine, 'a');
    expect(HttpTtsVoiceBinding.isEncoded(a), isFalse);
    expect(SystemTtsVoiceBinding.isEncoded('same'), isFalse);
    expect(
      () => SystemTtsVoiceBinding.decode('["system-voice-v1",1,null]'),
      throwsFormatException,
    );
  });

  test('HTTP → 系统 → HTTP 串行切换，预取不把系统台词发送到网络', () async {
    final playback = await launch(
      httpDefault: true,
      dialogue: const SystemTtsVoiceBinding(
        engine: 'native.b',
        voice: 'female',
      ).encode(),
    );
    await until(
      () =>
          players.isNotEmpty &&
          players.first.playing &&
          synthesis.texts.length == 2,
    );
    expect(synthesis.texts, ['甲。', '乙。']);
    expect(spoken(), isEmpty);
    players.first.emitCompleted();
    await until(() => spoken().length == 1);
    expect(players.first.disposed, isTrue);
    expect((spoken().single.arguments as Map)['text'], '“你好。”');
    expect(
      (calls.lastWhere((c) => c.method == 'initialize').arguments
          as Map)['engine'],
      'native.b',
    );
    final old = spoken().single;
    await emit('done');
    await until(() => players.length == 2 && players.last.playing);
    expect(players.last.rate, 1.5);
    await emit('done', call: old);
    expect(players.length, 2);
    expect(synthesis.texts, ['甲。', '乙。']);
    expect(playback.error, isNull);
  });

  test('系统 → HTTP → 系统：HTTP 暂停按毫秒续播，系统按文字范围恢复', () async {
    final playback = await launch(
      httpDefault: false,
      dialogue: const HttpTtsVoiceBinding('web').encode(),
      body: '甲。“你好。”最后旁白。',
    );
    await until(() => spoken().length == 1 && synthesis.texts.isNotEmpty);
    expect(players, isEmpty);
    expect(synthesis.texts, ['“你好。”']);
    await emit('done');
    await until(() => players.isNotEmpty && players.first.playing);
    players.first.emitPosition(const Duration(milliseconds: 432));
    await playback.pause();
    await playback.resume();
    await until(() => players.length == 2 && players.last.playing);
    expect(players.last.createdStartMs, [432]);
    expect(synthesis.texts, ['“你好。”']);
    players.last.emitCompleted();
    await until(() => spoken().length == 2);
    await emit('start');
    await emit('range', start: 2);
    await playback.pause();
    await playback.resume();
    await until(() => spoken().length == 3);
    expect((spoken().last.arguments as Map)['text'], '旁白。');
    expect(playback.error, isNull);
  });

  test('系统引擎初始化期间暂停，迟到初始化不得开口；恢复使用指定引擎', () async {
    initGate = Completer<int>();
    final playback = await launch(
      httpDefault: true,
      body: '“你好。”',
      dialogue: const SystemTtsVoiceBinding(
        engine: 'native.b',
        voice: 'female',
      ).encode(),
    );
    await until(() => calls.any((c) => c.method == 'initialize'));
    final pausing = playback.pause();
    initGate!.complete(300);
    await pausing;
    expect(spoken(), isEmpty);
    await playback.resume();
    await until(() => spoken().length == 1);
    expect(synthesis.texts, isEmpty);
    expect(
      (calls.firstWhere((c) => c.method == 'initialize').arguments
          as Map)['voice'],
      'female',
    );
  });

  test('系统默认会话删除角色引用的 HTTP 音源后停止，不自动替换音源', () async {
    final playback = await launch(
      httpDefault: false,
      dialogue: const HttpTtsVoiceBinding('web').encode(),
    );
    await until(() => spoken().isNotEmpty);
    await store.delete('web');
    await playback.close();
    expect(playback.closed, isTrue);
    expect(calls.any((c) => c.method == 'stop'), isTrue);
    expect(players, isEmpty);
  });

  test('HTTP 默认会话切换系统引擎时同名音色不串用', () async {
    final playback = await launch(
      httpDefault: true,
      narrator: const SystemTtsVoiceBinding(
        engine: 'native.a',
        voice: 'same',
      ).encode(),
      dialogue: const SystemTtsVoiceBinding(
        engine: 'native.b',
        voice: 'same',
      ).encode(),
    );
    await until(() => spoken().length == 1);
    await emit('done');
    await until(() => spoken().length == 2);
    await emit('done');
    await until(() => spoken().length == 3);
    expect(
      calls
          .where((c) => c.method == 'initialize')
          .map((c) => (c.arguments as Map)['engine']),
      ['native.a', 'native.b', 'native.a'],
    );
    expect(playback.error, isNull);
    expect(synthesis.texts, isEmpty);
  });

  test('系统片段暂停会取消 HTTP 预取，迟到结果不启动播放器', () async {
    synthesis.gate = Completer<void>();
    final playback = await launch(
      httpDefault: false,
      dialogue: const HttpTtsVoiceBinding('web').encode(),
    );
    await until(() => synthesis.requests.isNotEmpty);
    final pending = synthesis.requests.single;
    await playback.pause();
    expect(pending.isCancelled, isTrue);
    synthesis.gate!.complete();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(players, isEmpty);
    expect(playback.wantPlay, isFalse);
    synthesis.gate = null;
    await playback.resume();
    await until(() => spoken().length == 2 && synthesis.texts.length == 2);
    await emit('done');
    await until(() => players.isNotEmpty && players.first.playing);
    expect(synthesis.texts, ['“你好。”', '“你好。”']);
  });

  test('系统片段跳到 HTTP 后忽略旧原生回调，HTTP 角色改成系统立即释放解码器', () async {
    final playback = await launch(
      httpDefault: false,
      dialogue: const HttpTtsVoiceBinding('web').encode(),
    );
    await until(() => spoken().isNotEmpty);
    final old = spoken().first;
    playback.seekToSentence('1', 2);
    await until(() => players.isNotEmpty && players.first.playing);
    await emit('done', call: old);
    expect(spoken(), hasLength(1));
    final draft = playback.roles!.draft();
    draft.voices[NarrationRoles.fallback] = const SystemTtsVoiceBinding(
      engine: 'native.b',
      voice: 'female',
    ).encode();
    await playback.applyRoles(draft);
    await until(() => spoken().length == 2);
    expect(players.first.disposed, isTrue);
    expect((spoken().last.arguments as Map)['text'], '“你好。”');
    players.first.emitCompleted();
    expect(spoken(), hasLength(2));
  });

  test('系统和 HTTP 试听均可从混合池选择，取消试听不恢复正文', () async {
    final playback = await launch(httpDefault: true);
    await until(
      () => players.isNotEmpty && players.first.playing && !playback.loading,
    );
    await playback.sampleRole(
      const SystemTtsVoiceBinding(engine: 'native.b', voice: 'female').encode(),
    );
    expect((spoken().last.arguments as Map)['text'], '你好，这是我的声音。');
    expect(playback.wantPlay, isFalse);
    await playback.stopRoleSample();
    final sampling = playback.sampleRole(
      const HttpTtsVoiceBinding('web').encode(),
    );
    final ended = expectLater(sampling, throwsA(isA<BackendRequestAborted>()));
    await until(() => players.length == 2 && players.last.playing);
    await playback.stopRoleSample();
    await ended;
    expect(players.last.disposed, isTrue);
    expect(playback.wantPlay, isFalse);
  });

  test('系统角色初始化失败时暂停并显示错误，不把该角色台词改投 HTTP', () async {
    failEngine = true;
    final playback = await launch(
      httpDefault: true,
      dialogue: const SystemTtsVoiceBinding(
        engine: 'native.b',
        voice: 'female',
      ).encode(),
    );
    await until(() => players.isNotEmpty && players.first.playing);
    players.first.emitCompleted();
    await until(() => playback.error != null);
    expect(playback.wantPlay, isFalse);
    expect(spoken(), isEmpty);
    expect(synthesis.texts.contains('“你好。”'), isFalse);
  });

  test('当前系统片段调速会更新后续服务端语速预取，原生和 HTTP 各应用一次', () async {
    await store.saveRule(
      LegadoHttpTtsRule.fromJson({
        'id': 'web',
        'name': '语速服务',
        'url': 'https://8.8.8.8/?t={{speakTextEncoded}}&r={{speakSpeed}}',
      }),
      select: true,
    );
    final playback = await launch(
      httpDefault: false,
      dialogue: const HttpTtsVoiceBinding('web').encode(),
    );
    await until(() => spoken().length == 1 && synthesis.texts.isNotEmpty);
    await playback.setLiveRate(2);
    await until(() => spoken().length == 2 && synthesis.rates.contains(2));
    await emit('done');
    await until(() => players.isNotEmpty && players.first.playing);
    expect(players.first.rate, 1);
    expect(synthesis.rates.last, 2);
    expect(
      (calls.lastWhere((c) => c.method == 'setRate').arguments as Map)['rate'],
      2,
    );
  });

  test('角色配置导入校验引擎及音色，显式引擎默认音色不借用其他引擎的声音', () async {
    final playback = await launch(
      httpDefault: true,
      body: '“你好。”',
      dialogue: const SystemTtsVoiceBinding(engine: 'native.b').encode(),
    );
    await until(() => spoken().isNotEmpty);
    expect(
      (calls.firstWhere((c) => c.method == 'initialize').arguments as Map)
          .containsKey('voice'),
      isFalse,
    );
    expect(
      await playback.roleVoiceAvailable(
        const SystemTtsVoiceBinding(
          engine: 'native.a',
          voice: 'female',
        ).encode(),
      ),
      isTrue,
    );
    expect(
      await playback.roleVoiceAvailable(
        const SystemTtsVoiceBinding(
          engine: 'missing',
          voice: 'female',
        ).encode(),
      ),
      isFalse,
    );
    expect(
      await playback.roleVoiceAvailable(
        const SystemTtsVoiceBinding(
          engine: 'native.a',
          voice: 'missing',
        ).encode(),
      ),
      isFalse,
    );
    expect(
      await playback.roleVoiceAvailable(
        const HttpTtsVoiceBinding('web').encode(),
      ),
      isTrue,
    );
  });

  test('HTTP 默认下系统角色永久失焦时停止，手动恢复重新初始化原生引擎', () async {
    final playback = await launch(
      httpDefault: true,
      body: '“你好。”',
      dialogue: const SystemTtsVoiceBinding(
        engine: 'native.b',
        voice: 'female',
      ).encode(),
    );
    await until(() => spoken().isNotEmpty);
    await messenger.handlePlatformMessage(
      events.name,
      codec.encodeSuccessEnvelope({'type': 'interrupted', 'keepFocus': false}),
      (_) {},
    );
    await until(
      () => !playback.wantPlay && calls.any((c) => c.method == 'stop'),
    );
    await playback.resume();
    await until(() => spoken().length == 2);
    expect(calls.where((c) => c.method == 'initialize'), hasLength(2));
    expect(playback.error, isNull);
  });

  test('混合音源池包含系统默认、系统音色与 HTTP 标识；旧角色配置仍可重载', () async {
    final playback = await launch(httpDefault: false, dialogue: 'legacy');
    await until(() => spoken().isNotEmpty);
    final pool = await playback.roleVoices();
    expect(pool.any((v) => SystemTtsVoiceBinding.isEncoded(v.name)), isTrue);
    expect(pool.any((v) => HttpTtsVoiceBinding.isEncoded(v.name)), isTrue);
    final restored = NarrationRoles(
      'mixed',
      '1',
      playback.spokenText,
      'native.a',
    );
    await restored.load();
    expect(restored.voices[NarrationRoles.fallback], 'legacy');
  });
}

class _Synthesis extends LegadoHttpTtsSynthesizer {
  final texts = <String>[];
  final requests = <BackendRequest>[];
  final rates = <double>[];
  Completer<void>? gate;
  @override
  Future<LegadoHttpTtsAudio> synthesize({
    required LegadoHttpTtsRule rule,
    required String text,
    required double rate,
    BackendRequest? cancellation,
  }) async {
    texts.add(text);
    rates.add(rate);
    requests.add(cancellation!);
    await gate?.future;
    return LegadoHttpTtsAudio(
      bytes: Uint8List.fromList([1, 2, 3]),
      contentType: 'audio/wav',
    );
  }
}
