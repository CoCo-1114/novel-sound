import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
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
import 'package:fqapp/widgets/audio/tts_live_control_sheet.dart';
import 'support/controlled_player.dart';
import 'support/fakes.dart' show MemoryReaderStore;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final backend in ['http', 'system', 'system-default']) {
    testWidgets('HTTP 控制面板保存混合角色音源 $backend', (tester) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({});
      final store = LegadoHttpTtsStore.instance;
      var failSample = false;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      for (final name in [
        'fqapp/system_tts',
        'fqapp/system_tts_events',
        'fqapp/native_player',
      ]) {
        final channel = MethodChannel(name);
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'initialize' && failSample) {
            throw PlatformException(code: 'engine_unavailable');
          }
          if (call.method == 'engines') {
            return {
              'defaultEngine': 'native.os',
              'engines': [
                {'package': 'native.a', 'label': '系统引擎 A'},
                {'package': 'native.b', 'label': '系统引擎 B'},
              ],
            };
          }
          if (call.method == 'voices') {
            if ((call.arguments as Map?)?['engine'] == 'native.a') {
              return [
                {'name': 'voice-a', 'locale': 'zh-CN', 'label': '引擎 A 音色'},
              ];
            }
            return [
              {'name': 'female', 'locale': 'zh-CN', 'label': '系统女声'},
            ];
          }
          return null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      }
      late SystemTtsPlayback playback;
      late Directory directory;
      late ControlledNativePlayer player;
      await tester.runAsync(() async {
        store.resetForTest();
        AudioPreferences.instance.resetForTest();
        player = ControlledNativePlayer();
        directory = await Directory.systemTemp.createTemp('http-role-ui-');
        await store.load().timeout(const Duration(seconds: 5));
        await AudioPreferences.instance.load().timeout(
          const Duration(seconds: 5),
        );
        if (backend == 'system-default') {
          await const SystemTtsPreferences(engine: 'native.a').save();
        }
        for (final id in ['1', '2']) {
          await store.saveRule(
            LegadoHttpTtsRule.fromJson({
              'id': id,
              'name': id == '1' ? '甲服务' : '乙服务',
              'url': 'https://8.8.8.8/?t={{speakTextEncoded}}',
              'speakers': [
                {'id': 'a', 'name': '甲音色'},
                {'id': 'b', 'name': '乙音色'},
              ],
              'emotions': [
                {'tag': 'happy', 'name': '高兴'},
              ],
            }),
            select: id == '1',
          );
        }
        playback = SystemTtsPlayback(
          SystemTtsBook(
            bookId: 'role-ui',
            title: '书',
            startIndex: 0,
            chapters: [Chapter(itemId: '1', title: '', volumeName: '')],
            initialContent: ChapterContent.fromPlainText('“你好。”'),
            historyStore: MemoryReaderStore(),
          ),
          beforePlay: () async {},
          onStop: () {},
          httpRule: store.selectedRule,
          httpSynthesizer: _Speech(),
          httpPlayerFactory: () => player,
          httpCache: LegadoHttpTtsCache(directory: () async => directory),
        );
        final started = player.playingStream.firstWhere((value) => value);
        playback.start();
        await started.timeout(const Duration(seconds: 5));
        await playback.pause().timeout(const Duration(seconds: 5));
      });
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () => showTtsLiveControlSheet(context, playback),
                  child: const Text('打开'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('打开'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(
          find.byKey(const ValueKey('tts-live-roles')),
        );
        await tester.tap(find.byKey(const ValueKey('tts-live-roles')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('本书启用'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('默认对话'));
        await tester.tap(find.text('默认对话'));
        await tester.pumpAndSettle();
        if (backend == 'http') {
          await tester.tap(find.text('HTTP 朗读'));
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const ValueKey('http-role-source')));
          await tester.pumpAndSettle();
          await tester.tap(find.text('乙服务').last);
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const ValueKey('http-role-tone-2')));
          await tester.pumpAndSettle();
          await tester.tap(find.text('乙音色').last);
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const ValueKey('http-role-emotion-2')));
          await tester.pumpAndSettle();
          await tester.tap(find.text('高兴').last);
          await tester.pumpAndSettle();
          await tester.tap(find.text('确定'));
          await tester.pumpAndSettle();
        } else {
          await tester.tap(find.text('系统 TTS'));
          await tester.pumpAndSettle();
          await tester.tap(
            find.text(backend == 'system-default' ? '系统默认引擎' : '系统引擎 B'),
          );
          await tester.pumpAndSettle();
          if (backend == 'system-default') {
            await tester.tap(find.textContaining('引擎 A 音色').first);
            await tester.pumpAndSettle();
          } else {
            failSample = true;
            await tester.tap(find.byTooltip('试听 系统女声'));
            for (
              var attempt = 0;
              attempt < 100 && find.text('试听失败，请检查语音引擎和音色').evaluate().isEmpty;
              attempt++
            ) {
              await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 10)),
              );
              await tester.pump();
            }
            await tester.pumpAndSettle();
            expect(find.text('试听失败，请检查语音引擎和音色'), findsOneWidget);
            failSample = false;
            await tester.tap(find.textContaining('系统女声').first);
            await tester.pumpAndSettle();
          }
        }
        await tester.tap(find.text('应用'));
        await tester.pumpAndSettle();
        expect(playback.roles!.enabled, isTrue);
        if (backend == 'http') {
          final binding = HttpTtsVoiceBinding.decode(
            playback.roles!.voices[NarrationRoles.fallback]!,
          );
          expect(binding.sourceId, '2');
          expect(binding.toneId, 'b');
          expect(binding.emotionTag, 'happy');
        } else {
          final binding = SystemTtsVoiceBinding.decode(
            playback.roles!.voices[NarrationRoles.fallback]!,
          );
          expect(
            binding.engine,
            backend == 'system-default' ? 'native.a' : 'native.b',
          );
          expect(
            binding.voice,
            backend == 'system-default' ? 'voice-a' : 'female',
          );
        }
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox());
        // Playback starts in runAsync for file IO; drain both real IO and
        // widget microtasks when closing a session edited in the widget zone.
        var closed = false;
        final closing = playback.close().whenComplete(() => closed = true);
        for (var attempt = 0; attempt < 100 && !closed; attempt++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
        }
        expect(
          closed,
          isTrue,
          reason: 'playback close must drain real IO and widget microtasks',
        );
        await closing;
        await tester.runAsync(() => directory.delete(recursive: true));
      }
    });
  }
}

class _Speech extends LegadoHttpTtsSynthesizer {
  @override
  Future<LegadoHttpTtsAudio> synthesize({
    required LegadoHttpTtsRule rule,
    required String text,
    required double rate,
    BackendRequest? cancellation,
  }) async => LegadoHttpTtsAudio(
    bytes: Uint8List.fromList([1, 2, 3]),
    contentType: 'audio/wav',
  );
}
