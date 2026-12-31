import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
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
import 'package:fqapp/services/narration_delivery.dart';
import 'package:fqapp/services/system_tts.dart';
import 'package:fqapp/services/playback_clock.dart';
import 'package:fqapp/services/audio_playback_choice.dart';
import 'package:fqapp/services/system_tts_file_synthesizer.dart';
import 'package:fqapp/services/system_tts_voice_binding.dart';
import 'support/controlled_player.dart';
import 'support/fakes.dart' show MemoryReaderStore;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel('fqapp/system_tts');
  late Directory directory;
  late List<Map> synths;
  late List<MethodCall> calls;
  late List<MethodCall> nativeCalls;
  var focusGranted = true;
  late List<ControlledNativePlayer> players;
  late _Http http;
  String? blockText;
  var failSynthesis = false;
  Completer<String>? pending;
  String? pendingId;
  Completer<void>? createGate;
  Completer<Map<String, Object>>? engineGate;
  var serial = 0;

  Future<void> until(bool Function() check) async {
    for (var i = 0; i < 200 && !check(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(check(), isTrue);
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    AudioPreferences.instance.resetForTest();
    await AudioPreferences.instance.load();
    final store = LegadoHttpTtsStore.instance..resetForTest();
    await store.load();
    await store.saveRule(
      LegadoHttpTtsRule.fromJson({
        'id': 'web',
        'name': 'HTTP',
        'url': 'https://8.8.8.8/?t={{speakTextEncoded}}',
      }),
      select: true,
    );
    await const SystemTtsPreferences(
      engine: 'native.a',
      voice: 'voice-a',
      rate: 1.5,
    ).save();
    TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
      AppLifecycleState.resumed,
    );
    directory = await Directory.systemTemp.createTemp('system-file-test-');
    synths = [];
    calls = [];
    nativeCalls = [];
    focusGranted = true;
    players = [];
    http = _Http();
    blockText = null;
    failSynthesis = false;
    pending = null;
    pendingId = null;
    createGate = null;
    engineGate = null;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'fileSynthesisSupported') return true;
      if (call.method == 'engines') {
        return engineGate?.future ?? {'defaultEngine': 'native.a'};
      }
      if (call.method == 'synthesizeFile') {
        final args = call.arguments as Map;
        synths.add(args);
        if ((args['text'] as String).length > 4000) {
          throw PlatformException(code: 'invalid_text');
        }
        if (failSynthesis) throw PlatformException(code: "synthesis_failed");
        if (args['text'] == blockText) {
          pendingId = args['id'] as String;
          pending = Completer<String>();
          return pending!.future;
        }
        final file = File('${directory.path}/stage-${++serial}.wav');
        await file.writeAsBytes(List.filled(100, 1));
        return file.path;
      }
      if (call.method == 'cancelFileSynthesis' &&
          (call.arguments as Map)['id'] == pendingId &&
          pending?.isCompleted == false) {
        pending!.completeError(PlatformException(code: 'cancelled'));
      }
      return null;
    });
    for (final name in [
      'fqapp/native_player',
      'fqapp/system_tts_events',
      'plugins.flutter.io/path_provider',
    ]) {
      messenger.setMockMethodCallHandler(MethodChannel(name), (call) async {
        if (name == 'fqapp/native_player') nativeCalls.add(call);
        if (call.method == 'requestNarrationFocus') return focusGranted;
        return name.endsWith('path_provider') ? directory.path : null;
      });
    }
  });
  tearDown(() async {
    if (pending?.isCompleted == false) {
      pending!.completeError(PlatformException(code: 'cancelled'));
    }
    for (final name in [
      'fqapp/system_tts',
      'fqapp/native_player',
      'fqapp/system_tts_events',
      'plugins.flutter.io/path_provider',
    ]) {
      messenger.setMockMethodCallHandler(MethodChannel(name), null);
    }
    await directory.delete(recursive: true);
  });

  Future<SystemTtsPlayback> launch({
    String body = '甲。乙。丙。丁。',
    bool httpDefault = false,
    String? dialogue,
    String? nextBody,
    Future<String> Function()? firstLoader,
    Duration preparationTimeout = const Duration(seconds: 60),
    Future<void> Function()? handoff,
    PlaybackClock? clock,
  }) async {
    final script = NarrationRoles(
      'file-book',
      '1',
      body,
      httpDefault ? 'http:web' : 'native.a',
    )..enabled = dialogue != null;
    if (dialogue != null) script.voices[NarrationRoles.fallback] = dialogue;
    await script.save();
    final playback = SystemTtsPlayback(
      SystemTtsBook(
        bookId: 'file-book',
        title: '书',
        startIndex: 0,
        chapters: [
          Chapter(itemId: '1', title: '', volumeName: ''),
          if (nextBody != null || firstLoader != null)
            Chapter(itemId: '2', title: '', volumeName: ''),
        ],
        textLoader: firstLoader != null
            ? (_) => firstLoader()
            : nextBody == null
            ? null
            : (_) async => nextBody,
        initialContent: ChapterContent.fromPlainText(body),
        historyStore: MemoryReaderStore(),
      ),
      beforePlay: handoff ?? () async {},
      preparationTimeout: preparationTimeout,
      clock: clock,
      onStop: () {},
      httpRule: httpDefault ? LegadoHttpTtsStore.instance.selectedRule : null,
      httpSynthesizer: http,
      httpCache: LegadoHttpTtsCache(
        directory: () async => Directory('${directory.path}/cache'),
      ),
      httpPlayerFactory: () {
        final player = ControlledNativePlayer(createGate: createGate);
        players.add(player);
        return player;
      },
    );
    addTearDown(playback.close);
    playback.start(
      resumeAt: firstLoader == null ? null : (index: 1, offset: 0),
    );
    return playback;
  }

  test(
    'foreground loading precedes synthesis and pause clears play intent',
    () async {
      final notices = <Map>[];
      final gate = Completer<void>();
      messenger.setMockMethodCallHandler(
        const MethodChannel('fqapp/native_player'),
        (call) async {
          if (call.method == 'requestNarrationFocus') return true;
          if (call.method == 'startListenForeground') {
            notices.add(call.arguments as Map);
            if (!gate.isCompleted) await gate.future;
          }
          return null;
        },
      );
      final playback = await launch();
      await until(() => notices.isNotEmpty);
      expect(notices.last['playWhenReady'], isTrue);
      expect(notices.last['playing'], isFalse);
      expect(synths, isEmpty);
      gate.complete();
      await until(() => players.isNotEmpty && players.first.playing);
      await playback.pause();
      await until(() => notices.last['playWhenReady'] == false);
      expect(notices.last['playing'], isFalse);
    },
  );

  test('segment and chapter handoff retain foreground play intent', () async {
    final notices = <Map>[];
    messenger.setMockMethodCallHandler(
      const MethodChannel('fqapp/native_player'),
      (call) async {
        if (call.method == 'requestNarrationFocus') return true;
        if (call.method == 'startListenForeground') {
          notices.add(call.arguments as Map);
        }
        return null;
      },
    );
    await launch(body: '甲。乙。', nextBody: '丙。');
    await until(() => players.isNotEmpty && players.last.playing);
    players.last.emitCompleted();
    await until(() => players.length == 2 && players.last.playing);
    players.last.emitCompleted();
    await until(() => players.length == 3 && players.last.playing);
    expect(notices.where((n) => n['playing'] == false), isNotEmpty);
    expect(notices.every((n) => n['playWhenReady'] == true), isTrue);
  });

  test(
    'initial chapter request has foreground ownership before it loads',
    () async {
      final notices = <Map>[];
      final content = Completer<String>();
      var requested = false;
      messenger.setMockMethodCallHandler(
        const MethodChannel('fqapp/native_player'),
        (call) async {
          if (call.method == 'requestNarrationFocus') return true;
          if (call.method == 'startListenForeground') {
            notices.add(call.arguments as Map);
          }
          return null;
        },
      );
      final playback = await launch(
        firstLoader: () {
          requested = true;
          expect(notices, isNotEmpty);
          expect(notices.last['playWhenReady'], isTrue);
          expect(notices.last['playing'], isFalse);
          return content.future;
        },
      );
      await until(() => requested);
      await playback.pause();
      await until(() => notices.last['playWhenReady'] == false);
      content.complete('甲。');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(synths, isEmpty);
      expect(players, isEmpty);
    },
  );

  test(
    'synthesis failure clears foreground play intent and close stops service',
    () async {
      final notices = <Map>[];
      var stopped = false;
      messenger.setMockMethodCallHandler(
        const MethodChannel('fqapp/native_player'),
        (call) async {
          if (call.method == 'requestNarrationFocus') return true;
          if (call.method == 'startListenForeground') {
            notices.add(call.arguments as Map);
          }
          if (call.method == 'stopListenForeground') stopped = true;
          return null;
        },
      );
      failSynthesis = true;
      final playback = await launch();
      await until(() => playback.error != null);
      await until(
        () => notices.isNotEmpty && notices.last['playWhenReady'] == false,
      );
      expect(notices.last['playing'], isFalse);
      await playback.close();
      expect(stopped, isTrue);
    },
  );

  Future<void> focusEvent(String action, {String? owner}) async {
    final current = nativeCalls.lastWhere(
      (c) => c.method == 'requestNarrationFocus',
    );
    final done = Completer<void>();
    messenger.handlePlatformMessage(
      'fqapp/native_player',
      const StandardMethodCodec().encodeMethodCall(
        MethodCall('onNotificationAction', {
          'owner': owner ?? (current.arguments as Map)['owner'],
          'action': action,
        }),
      ),
      (_) => done.complete(),
    );
    await done.future;
  }

  test(
    'temporary focus loss cancels prefetch and resumes exact cached position',
    () async {
      blockText = '乙。';
      final playback = await launch();
      await until(
        () => players.isNotEmpty && players.first.playing && pending != null,
      );
      players.first.emitPosition(const Duration(milliseconds: 1379));
      await focusEvent('interruptionPause');
      await until(() => !playback.wantPlay && players.first.disposed);
      expect(pending!.isCompleted, isTrue);
      await until(
        () =>
            nativeCalls
                .where((c) => c.method == 'startListenForeground')
                .last
                .arguments['playWhenReady'] ==
            false,
      );
      expect(
        nativeCalls.where((c) => c.method == 'releaseNarrationFocus'),
        isEmpty,
      );
      blockText = null;
      final firstClipCount = synths.where((s) => s['text'] == '甲。').length;
      await focusEvent('interruptionResume');
      await until(() => players.length == 2 && players.last.playing);
      expect(players.last.createdStartMs, [1379]);
      expect(synths.where((s) => s['text'] == '甲。').length, firstClipCount);
    },
  );

  test(
    'manual pause during interruption prevents gain from restarting speech',
    () async {
      final playback = await launch();
      await until(() => players.isNotEmpty && players.first.playing);
      await focusEvent('interruptionPause');
      await until(() => !playback.wantPlay && players.first.disposed);
      await playback.pause();
      await focusEvent('interruptionResume');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(playback.wantPlay, isFalse);
      expect(players.length, 1);
      expect(
        nativeCalls.where((c) => c.method == 'releaseNarrationFocus'),
        isNotEmpty,
      );
    },
  );

  test('focus gain waits for interrupted decoder release', () async {
    final playback = await launch();
    await until(() => players.isNotEmpty && players.first.playing);
    final release = players.first.releaseGate = Completer<void>();
    players.first.emitPosition(const Duration(milliseconds: 987));
    await focusEvent('interruptionPause');
    await focusEvent('interruptionResume');
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(players.length, 1);
    release.complete();
    await until(() => players.length == 2 && players.last.playing);
    expect(playback.wantPlay, isTrue);
    expect(players.last.createdStartMs, [987]);
  });

  test(
    'earphone removal during synthesis cancels work and never auto resumes',
    () async {
      blockText = '甲。';
      final playback = await launch();
      await until(() => pending != null);
      await focusEvent('interruptionStop');
      await until(() => !playback.wantPlay && pending!.isCompleted);
      await focusEvent('interruptionResume');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(players, isEmpty);
      expect(playback.wantPlay, isFalse);
      expect(
        nativeCalls.where((c) => c.method == 'releaseNarrationFocus'),
        isNotEmpty,
      );
    },
  );

  test(
    'denied focus prevents synthesis and stale owner cannot pause playback',
    () async {
      focusGranted = false;
      final playback = await launch();
      await until(
        () => nativeCalls.any((c) => c.method == 'releaseNarrationFocus'),
      );
      expect(synths, isEmpty);
      expect(playback.wantPlay, isFalse);
      focusGranted = true;
      await playback.resume();
      await until(() => players.isNotEmpty && players.first.playing);
      await focusEvent('interruptionStop', owner: 'retired-owner');
      expect(playback.wantPlay, isTrue);
    },
  );

  test(
    'late gain cannot reacquire focus while another interruption is active',
    () async {
      final playback = await launch();
      await until(() => players.isNotEmpty && players.first.playing);
      await focusEvent('interruptionPause');
      await until(() => players.first.disposed);
      focusGranted = false;
      await focusEvent('interruptionResume');
      await until(
        () => nativeCalls.any(
          (c) =>
              c.method == 'requestNarrationFocus' &&
              c.arguments['resumeOnly'] == true,
        ),
      );
      await until(() => !playback.wantPlay);
      expect(
        nativeCalls.where((c) => c.method == 'releaseNarrationFocus'),
        isEmpty,
      );
      expect(players.length, 1);
      focusGranted = true;
      await focusEvent('interruptionResume');
      await until(() => players.length == 2 && players.last.playing);
    },
  );

  test(
    'noisy callback pauses file playback even without a foreground service',
    () async {
      await AudioPreferences.instance.setBackgroundPlayback(false);
      final playback = await launch();
      await until(() => players.isNotEmpty && players.first.playing);
      final done = Completer<void>();
      messenger.handlePlatformMessage(
        'fqapp/native_player',
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('onAudioBecomingNoisy'),
        ),
        (_) => done.complete(),
      );
      await done.future;
      await until(() => !playback.wantPlay && players.first.disposed);
      expect(
        nativeCalls.where((c) => c.method == 'releaseNarrationFocus'),
        isNotEmpty,
      );
    },
  );

  test(
    'focus loss during chapter decoder creation cannot start stale audio',
    () async {
      final playback = await launch(body: '甲。', nextBody: '乙。');
      await until(() => players.isNotEmpty && players.first.playing);
      final gate = createGate = Completer<void>();
      players.first.emitCompleted();
      await until(() => players.length == 2);
      await focusEvent('interruptionPause');
      await until(() => !playback.wantPlay && players[1].disposed);
      createGate = null;
      gate.complete();
      await focusEvent('interruptionResume');
      await until(() => players.length == 3 && players.last.playing);
      expect(players[1].calls.where((c) => c == 'play'), isEmpty);
      expect(playback.index, 1);
    },
  );

  test(
    'interruption during completed clip release keeps the next sentence boundary',
    () async {
      final playback = await launch(body: '甲。乙。');
      await until(() => players.isNotEmpty && players.first.playing);
      final release = players.first.releaseGate = Completer<void>();
      players.first.emitCompleted();
      await until(() => players.first.calls.contains('dispose'));
      await focusEvent('interruptionPause');
      expect(playback.spokenOffset, 2);
      release.complete();
      await focusEvent('interruptionResume');
      await until(() => players.length == 2 && players.last.playing);
      expect(playback.spokenOffset, 2);
    },
  );

  test(
    'whole preparation deadline covers handoff and permits a clean retry',
    () async {
      final handoff = Completer<void>();
      final playback = await launch(
        preparationTimeout: const Duration(milliseconds: 500),
        handoff: () => handoff.future,
      );
      await until(() => playback.error != null);
      expect(playback.wantPlay, isFalse);
      expect(synths, isEmpty);
      handoff.complete();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(players, isEmpty);
      await playback.resume();
      await until(() => players.isNotEmpty && players.last.playing);
    },
  );

  test(
    'late foreground receipt cannot restart an expired preparation',
    () async {
      final ready = Completer<void>();
      var stopped = false;
      messenger.setMockMethodCallHandler(
        const MethodChannel('fqapp/native_player'),
        (call) async {
          if (call.method == 'startListenForeground') await ready.future;
          if (call.method == 'stopListenForeground') stopped = true;
          if (call.method == 'requestNarrationFocus') return true;
          return null;
        },
      );
      final playback = await launch(
        preparationTimeout: const Duration(milliseconds: 500),
      );
      await until(() => playback.error != null && stopped);
      ready.complete();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(synths, isEmpty);
      expect(playback.wantPlay, isFalse);
      expect(playback.loading, isFalse);
    },
  );

  test('foreground start rejection stops loading before synthesis', () async {
    messenger.setMockMethodCallHandler(
      const MethodChannel('fqapp/native_player'),
      (call) async {
        if (call.method == 'startListenForeground') {
          throw PlatformException(code: 'FOREGROUND_SERVICE_NOT_ALLOWED');
        }
        return null;
      },
    );
    final playback = await launch();
    await until(() => playback.error != null);
    expect(playback.wantPlay, isFalse);
    expect(playback.loading, isFalse);
    expect(synths, isEmpty);
  });

  test(
    'preparation timeout cancels a pending decoder and ignores late creation',
    () async {
      final gate = createGate = Completer<void>();
      final playback = await launch(
        preparationTimeout: const Duration(milliseconds: 500),
      );
      await until(() => players.isNotEmpty);
      await until(() => playback.error != null && players.first.disposed);
      gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(players.first.calls.contains('play'), isFalse);
      expect(playback.wantPlay, isFalse);
    },
  );

  test(
    'close does not wait for a foreground receipt that never arrives',
    () async {
      final ready = Completer<void>();
      var requested = false;
      messenger.setMockMethodCallHandler(
        const MethodChannel('fqapp/native_player'),
        (call) async {
          if (call.method == 'startListenForeground') {
            requested = true;
            await ready.future;
          }
          return null;
        },
      );
      final playback = await launch();
      await until(() => requested);
      await playback.close().timeout(const Duration(seconds: 1));
      ready.complete();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(synths, isEmpty);
      expect(playback.closed, isTrue);
    },
  );

  test(
    'sleep deadline follows monotonic elapsed time and expires once',
    () async {
      var elapsed = 0;
      final playback = await launch(
        clock: PlaybackClock(readLocal: () => elapsed),
      );
      await until(() => players.isNotEmpty && players.first.playing);
      playback.setSleepTimer(const SleepTimerChoice.minutes(1));
      elapsed = 20000;
      expect(playback.sleepRemaining, const Duration(seconds: 40));
      elapsed = 61000;
      await until(() => !playback.wantPlay);
      expect(playback.hasSleepTimer, isFalse);
      expect(
        nativeCalls.where((c) => c.method == 'releaseNarrationFocus').length,
        1,
      );
    },
  );

  test('successful playback cancels the preparation deadline', () async {
    final playback = await launch(
      preparationTimeout: const Duration(milliseconds: 500),
    );
    await until(() => players.isNotEmpty && players.last.playing);
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(playback.error, isNull);
    expect(playback.wantPlay, isTrue);
  });

  test(
    'pause cancels preparation timeout while the foreground receipt is pending',
    () async {
      final ready = Completer<void>();
      var requested = false;
      var cancelled = false;
      messenger.setMockMethodCallHandler(
        const MethodChannel('fqapp/native_player'),
        (call) async {
          if (call.method == 'cancelListenForegroundStart') cancelled = true;
          if (call.method == 'startListenForeground') {
            requested = true;
            await ready.future;
          }
          return null;
        },
      );
      final playback = await launch(
        preparationTimeout: const Duration(milliseconds: 500),
      );
      await until(() => requested);
      await playback.pause();
      await until(() => cancelled);
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(playback.error, isNull);
      ready.complete();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(synths, isEmpty);
      expect(playback.wantPlay, isFalse);
    },
  );

  test(
    'transition deadline also covers release of the completed decoder',
    () async {
      final playback = await launch(
        body: '甲。乙。',
        preparationTimeout: const Duration(milliseconds: 500),
      );
      await until(() => players.isNotEmpty && players.first.playing);
      final release = players.first.releaseGate = Completer<void>();
      players.first.emitCompleted();
      await until(() => playback.error != null);
      expect(playback.wantPlay, isFalse);
      release.complete();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(players.length, 1);
    },
  );

  test('overlapping preferences keep the latest default engine', () async {
    final playback = await launch(
      body: '甲。“你好。”乙。',
      httpDefault: true,
      dialogue: const SystemTtsVoiceBinding(voice: 'role-voice').encode(),
    );
    await until(
      () => players.isNotEmpty && players.first.playing && synths.isNotEmpty,
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    engineGate = Completer<Map<String, Object>>();
    final older = playback.applyPreferences(
      const SystemTtsPreferences(engine: null, voice: 'voice-a', rate: 1.5),
    );
    await until(() => calls.any((c) => c.method == 'engines'));
    const latest = SystemTtsPreferences(
      engine: 'native.b',
      voice: 'voice-a',
      rate: 1.5,
    );
    await latest.save();
    await playback.applyPreferences(latest);
    engineGate!.complete({'defaultEngine': 'native.a'});
    await older;
    engineGate = null;
    players.first.emitCompleted();
    await until(() => players.length == 2 && players.last.playing);
    expect(
      synths.last['engine'],
      'native.b',
      reason: 'latest explicit engine must own subsequent system-role audio',
    );
  });

  test(
    'repeated default-engine changes only publish the latest query',
    () async {
      final playback = await launch(
        body: '甲。“你好。”乙。',
        httpDefault: true,
        dialogue: const SystemTtsVoiceBinding(voice: 'role-voice').encode(),
      );
      await until(
        () => players.isNotEmpty && players.first.playing && synths.isNotEmpty,
      );
      final oldGate = engineGate = Completer<Map<String, Object>>();
      final count = calls.where((c) => c.method == 'engines').length;
      const defaults = SystemTtsPreferences(voice: 'voice-a', rate: 1.5);
      final older = playback.applyPreferences(defaults);
      await until(
        () => calls.where((c) => c.method == 'engines').length > count,
      );
      final newGate = engineGate = Completer<Map<String, Object>>();
      final newer = playback.applyPreferences(defaults);
      await until(
        () => calls.where((c) => c.method == 'engines').length > count + 1,
      );
      newGate.complete({'defaultEngine': 'native.b'});
      await newer;
      oldGate.completeError(PlatformException(code: 'obsolete_query_failed'));
      await older;
      engineGate = null;
      players.first.emitCompleted();
      await until(() => players.length == 2 && players.last.playing);
      expect(synths.last['engine'], 'native.b');
      expect(playback.error, isNull);
    },
  );

  for (final suffix in ['。', '。”」']) {
    test(
      'system file playback accepts sentence boundary punctuation $suffix',
      () async {
        final text = '${'甲' * 300}$suffix';
        final playback = await launch(body: text);
        await until(
          () =>
              playback.error != null ||
              players.isNotEmpty && players.first.playing,
        );
        expect(playback.error, isNull);
        expect(players.single.playing, isTrue);
        expect(synths.single['text'], text);
      },
    );
  }

  test(
    'Android default system voice synthesizes and prefetches files without speak',
    () async {
      final playback = await launch();
      await until(() => synths.length >= 3 && players.first.playing);
      expect(playback.usesSystemAudioFiles, isTrue);
      expect(synths.map((a) => a['text']), ['甲。', '乙。', '丙。']);
      expect(synths.first, containsPair('engine', 'native.a'));
      expect(synths.first, containsPair('voice', 'voice-a'));
      expect(synths.first, containsPair('rate', 1.5));
      expect(players.first.rate, 1);
      expect(
        calls.where((c) => c.method == 'speak' || c.method == 'initialize'),
        isEmpty,
      );
      players.first.emitCompleted();
      await until(() => players.length == 2 && players.last.playing);
      expect(synths.where((a) => a['text'] == '乙。'), hasLength(1));
      expect(http.texts, isEmpty);
    },
  );

  test(
    'pause restores exact milliseconds and reuses cache through decoder creation',
    () async {
      final playback = await launch(body: '甲。');
      await until(() => players.isNotEmpty && players.first.playing);
      players.first.emitDuration(const Duration(seconds: 5));
      players.first.emitPosition(const Duration(milliseconds: 1739));
      await playback.pause();
      createGate = Completer<void>();
      final resuming = playback.resume();
      await until(() => players.length == 2);
      final pausing = playback.pause();
      createGate!.complete();
      await pausing;
      await resuming;
      createGate = null;
      await playback.resume();
      await until(() => players.length == 3 && players.last.playing);
      expect(players.last.createdStartMs, [1739]);
      expect(synths, hasLength(1));
    },
  );

  test(
    'pause cancels active prefetch and does not synthesize queued work',
    () async {
      blockText = '乙。';
      final playback = await launch();
      await until(() => pending != null && players.first.playing);
      await playback.pause();
      await until(() => pending!.isCompleted);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(synths.map((a) => a['text']), ['甲。', '乙。']);
      expect(players, hasLength(1));
      expect(calls.any((c) => c.method == 'cancelFileSynthesis'), isTrue);
      blockText = null;
      await playback.resume();
      await until(() => players.length == 2 && players.last.playing);
      expect(synths.where((a) => a['text'] == '甲。'), hasLength(1));
    },
  );

  for (final httpDefault in [false, true]) {
    test(
      'mixed file playback keeps providers separate, HTTP default=$httpDefault',
      () async {
        await launch(
          body: '甲。“你好。”乙。',
          httpDefault: httpDefault,
          dialogue: httpDefault
              ? const SystemTtsVoiceBinding(
                  engine: 'native.b',
                  voice: 'voice-b',
                ).encode()
              : const HttpTtsVoiceBinding('web').encode(),
        );
        await until(() => players.isNotEmpty && players.first.playing);
        players.first.emitCompleted();
        await until(() => players.length == 2 && players.last.playing);
        players.last.emitCompleted();
        await until(() => players.length == 3 && players.last.playing);
        expect(http.texts, httpDefault ? ['甲。', '乙。'] : ['“你好。”']);
        expect(
          synths.map((a) => a['text']),
          httpDefault ? ['“你好。”'] : ['甲。', '乙。'],
        );
        if (httpDefault) expect(synths.single['engine'], 'native.b');
        expect(calls.where((c) => c.method == 'speak'), isEmpty);
      },
    );
  }

  test(
    'pitch changes invalidate paused audio; decoder failures regenerate cache',
    () async {
      final playback = await launch(body: '甲。');
      await until(() => players.isNotEmpty && players.first.playing);
      await playback.pause();
      await const SystemTtsPreferences(
        engine: 'native.a',
        voice: 'voice-a',
        rate: 1.5,
        pitch: 1.2,
      ).save();
      await playback.applyPreferences(
        const SystemTtsPreferences(
          engine: 'native.a',
          voice: 'voice-a',
          rate: 1.5,
          pitch: 1.2,
        ),
      );
      await playback.resume();
      await until(() => players.length == 2 && players.last.playing);
      expect(synths, hasLength(2));
      expect(synths.last['pitch'], 1.2);
      players.last.errors.add(StateError('bad audio'));
      await until(() => !playback.wantPlay && players.last.disposed);
      await playback.resume();
      await until(() => players.length == 3 && players.last.playing);
      expect(synths, hasLength(3));
    },
  );

  test(
    'changing default engine while paused cannot reuse the old engine clip',
    () async {
      final playback = await launch(body: '甲。');
      await until(() => players.isNotEmpty && players.first.playing);
      await playback.pause();
      const prefs = SystemTtsPreferences(
        engine: 'native.b',
        voice: 'voice-b',
        rate: 1.5,
      );
      await prefs.save();
      await playback.applyPreferences(prefs);
      await playback.resume();
      await until(() => players.length == 2 && players.last.playing);
      expect(synths.map((a) => a['engine']), ['native.a', 'native.b']);
      expect(synths.last['voice'], 'voice-b');
    },
  );

  test(
    'next chapter system audio is prewarmed and reused on advance',
    () async {
      await launch(body: '甲。', nextBody: '乙。');
      final key = SystemTtsFileSynthesizer.key(
        text: '乙。',
        engine: 'native.a',
        voice: 'voice-a',
        rate: 1.5,
        pitch: 1,
      );
      await until(() => File('${directory.path}/cache/$key.wav').existsSync());
      players.first.emitCompleted();
      await until(() => players.length == 2 && players.last.playing);
      expect(synths.where((a) => a['text'] == '乙。'), hasLength(1));
    },
  );

  test(
    'system sample uses the same file provider and can be cancelled',
    () async {
      final playback = await launch(body: '甲。');
      await until(() => players.isNotEmpty && players.first.playing);
      final sampling = playback
          .sampleRole(
            const SystemTtsVoiceBinding(
              engine: 'native.b',
              voice: 'voice-b',
            ).encode(),
          )
          .catchError((Object _) {});
      await until(() => players.length == 2 && players.last.playing);
      expect(synths.last['text'], '你好，这是我的声音。');
      expect(synths.last['engine'], 'native.b');
      expect(players.last.rate, 1);
      await playback.stopRoleSample();
      await sampling.catchError((Object _) {});
      expect(players.last.disposed, isTrue);
      expect(playback.wantPlay, isFalse);
      expect(calls.where((c) => c.method == 'speak'), isEmpty);
    },
  );

  test(
    'failed system synthesis pauses and never falls back to HTTP or direct speak',
    () async {
      failSynthesis = true;
      final playback = await launch(body: '甲。');
      await until(() => playback.error != null);
      expect(playback.wantPlay, isFalse);
      expect(players, isEmpty);
      expect(http.texts, isEmpty);
      expect(calls.where((c) => c.method == 'speak'), isEmpty);
      failSynthesis = false;
      await playback.resume();
      await until(() => players.isNotEmpty && players.first.playing);
    },
  );

  test(
    'role delivery applies rate and pitch once and preserves playback volume',
    () async {
      final playback = await launch(
        body: '“你好。”',
        dialogue: const SystemTtsVoiceBinding(
          engine: 'native.a',
          voice: 'voice-a',
        ).encode(),
      );
      await until(() => players.isNotEmpty && players.first.playing);
      await playback.pause();
      final script = playback.roles!.draft();
      script.deliveries[NarrationRoles.fallback] = const RoleDelivery(
        speed: .8,
        pitch: 1.2,
        volume: .6,
      );
      await playback.applyRoles(script);
      await playback.resume();
      await until(() => players.length == 2 && players.last.playing);
      expect(synths.last['rate'], closeTo(1.2, .0001));
      expect(synths.last['pitch'], 1.2);
      expect(players.last.rate, 1);
      expect(players.last.calls, contains('volume:0.6'));
    },
  );

  test(
    'PCM file balance attenuates loud speech without boosting quiet or unknown data',
    () {
      Uint8List wave(int value) {
        final bytes = Uint8List(44 + 3200);
        final data = ByteData.sublistView(bytes);
        bytes.setRange(0, 4, 'RIFF'.codeUnits);
        bytes.setRange(8, 12, 'WAVE'.codeUnits);
        bytes.setRange(12, 16, 'fmt '.codeUnits);
        data.setUint32(16, 16, Endian.little);
        data.setUint16(20, 1, Endian.little);
        data.setUint16(34, 16, Endian.little);
        bytes.setRange(36, 40, 'data'.codeUnits);
        data.setUint32(40, 3200, Endian.little);
        for (var i = 44; i < bytes.length; i += 2) {
          data.setInt16(i, value, Endian.little);
        }
        return bytes;
      }

      expect(systemTtsWavGain(wave(32767)), .35);
      expect(systemTtsWavGain(wave(1000)), 1);
      expect(systemTtsWavGain(Uint8List(100)), 1);
      expect(systemTtsWavGain(wave(32767).sublist(0, 45)), 1);
    },
  );

  test('file cache keys isolate engine voice rate pitch and text', () {
    String key({
      String engine = 'a',
      String voice = 'v',
      double rate = 1,
      double pitch = 1,
      String text = '甲',
    }) => SystemTtsFileSynthesizer.key(
      text: text,
      engine: engine,
      voice: voice,
      rate: rate,
      pitch: pitch,
    );
    expect({
      key(),
      key(engine: 'b'),
      key(voice: 'w'),
      key(rate: 2),
      key(pitch: 2),
      key(text: '乙'),
    }, hasLength(6));
  });
}

class _Http extends LegadoHttpTtsSynthesizer {
  final texts = <String>[];
  @override
  Future<LegadoHttpTtsAudio> synthesize({
    required LegadoHttpTtsRule rule,
    required String text,
    required double rate,
    BackendRequest? cancellation,
  }) async {
    texts.add(text);
    return LegadoHttpTtsAudio(
      bytes: Uint8List.fromList([1, 2, 3]),
      contentType: 'audio/wav',
    );
  }
}
