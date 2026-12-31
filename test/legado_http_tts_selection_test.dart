import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/pages/legado_http_tts_page.dart';
import 'package:fqapp/services/audio_preferences.dart';
import 'package:fqapp/services/backend_transport.dart';
import 'package:fqapp/services/chapter_text_formatter.dart';
import 'package:fqapp/services/legado_http_tts_rule.dart';
import 'package:fqapp/services/legado_http_tts_cache.dart';
import 'package:fqapp/services/legado_http_tts_store.dart';
import 'package:fqapp/services/legado_http_tts_synthesizer.dart';
import 'package:fqapp/services/system_tts.dart';

import 'support/fakes.dart' show MemoryReaderStore;

const _a = LegadoHttpTtsRule(
  id: 'a',
  name: '甲',
  urlRule: 'https://a.example.test/tts',
);
const _b = LegadoHttpTtsRule(
  id: 'b',
  name: '乙',
  urlRule: 'https://b.example.test/tts',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final store = LegadoHttpTtsStore.instance;
  final prefs = AudioPreferences.instance;

  Future<void> restart() async {
    store.resetForTest();
    prefs.resetForTest();
    await prefs.load();
    await store.load();
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await restart();
    await store.importRules([_a, _b]);
    await store.select(_a.id);
    await prefs.setListenEngine(ListenEngine.http);
  });

  test('删除非默认规则不改变引擎，删到零条后重启和再导入仍须手动选定', () async {
    await store.delete(_b.id);
    await restart();
    expect(store.selectedId, _a.id);
    expect(prefs.listenEngine.value, ListenEngine.http);
    await store.delete(_a.id);
    await restart();
    expect(store.rules, isEmpty);
    expect(store.selectedId, isNull);
    expect(prefs.listenEngine.value, ListenEngine.system);
    await store.importRules([_b]);
    await restart();
    expect(store.selectedRule, isNull);
    expect(prefs.listenEngine.value, ListenEngine.system);
  });

  test('删除默认规则不自动选择剩余服务，重启保留回退', () async {
    await store.delete(_a.id);
    expect(store.rules.single.id, _b.id);
    expect(store.selectedId, isNull);
    expect(prefs.listenEngine.value, ListenEngine.system);
    await restart();
    expect(store.selectedRule, isNull);
    expect(prefs.listenEngine.value, ListenEngine.system);
  });

  test('Windows 不支持系统朗读，保持未配置状态直到用户明确选择', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await store.delete(_a.id);
    await restart();
    expect(store.selectedRule, isNull);
    expect(prefs.listenEngine.value, ListenEngine.http);
    await store.select(_b.id);
    expect(store.selectedRule?.id, _b.id);
  });

  test('偏好为智能朗读时删除默认 HTTP 服务不影响原引擎', () async {
    await prefs.setListenEngine(ListenEngine.smart);
    await store.delete(_a.id);
    await restart();
    expect(store.selectedRule, isNull);
    expect(prefs.listenEngine.value, ListenEngine.smart);
  });

  test('无效旧选择或同时导入新规则不会重新启用已删除服务', () async {
    final sp = await SharedPreferences.getInstance();
    await sp.setString('legado_http_tts_selected_v1', 'missing');
    await restart();
    expect(store.selectedRule, isNull);
    await store.select(_a.id);
    await Future.wait([
      store.delete(_a.id),
      store.importRules([_b]),
    ]);
    await restart();
    expect(store.rules.single.id, _b.id);
    expect(store.selectedRule, isNull);
  });

  test('批量导入不能借相同 ID 替换默认服务地址', () async {
    await expectLater(
      store.importRules([_a.copyWith(urlRule: _b.urlRule)]),
      throwsFormatException,
    );
    await restart();
    expect(store.selectedRule?.urlRule, _a.urlRule);
    expect(prefs.listenEngine.value, ListenEngine.http);
  });

  test('删除播放中的规则取消正在合成的正文，其他规则不接管会话', () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in ['fqapp/system_tts', 'fqapp/native_player']) {
      final channel = MethodChannel(name);
      messenger.setMockMethodCallHandler(channel, (_) async => null);
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    }
    final directory = await Directory.systemTemp.createTemp('http-selection-');
    final cache = LegadoHttpTtsCache(directory: () async => directory);
    addTearDown(() async {
      await cache.trim();
      await directory.delete(recursive: true);
    });
    final synth = _PendingSpeech();
    var stops = 0;
    final playback = SystemTtsPlayback(
      SystemTtsBook(
        bookId: 'active-http',
        title: '听书',
        startIndex: 0,
        chapters: [Chapter(itemId: '1', title: '第一章', volumeName: '')],
        initialContent: ChapterContent.fromCacheText('甲。乙。'),
        historyStore: MemoryReaderStore(),
      ),
      beforePlay: () async {},
      onStop: () => stops++,
      httpRule: store.selectedRule,
      httpSynthesizer: synth,
      httpCache: cache,
    );
    addTearDown(playback.close);
    playback.start();
    final request = await synth.pending.future.timeout(
      const Duration(seconds: 5),
    );
    await store.delete(_b.id);
    expect(request.isCancelled, isFalse);
    expect(playback.closed, isFalse);
    await store.importRules([_b]);
    await store.delete(_a.id);
    expect(request.isCancelled, isTrue);
    expect(playback.closed, isTrue);
    expect(stops, 1);
    await playback.close();
    expect(synth.requests, [_a.id]);
  });

  testWidgets('删除前解释回退，取消保持原配置，确认后清空默认项', (tester) async {
    // Load the persisted fixture inside the widget's clock. Futures created
    // by setUp run outside the scheduler driven by pumpAndSettle.
    await restart();
    await tester.pumpWidget(const MaterialApp(home: LegadoHttpTtsPage()));
    await tester.pumpAndSettle();
    final delete = find.byKey(const ValueKey('http-tts-delete'));
    await tester.scrollUntilVisible(
      delete,
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(delete);
    await tester.pumpAndSettle();
    expect(find.textContaining('系统朗读'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(store.selectedId, _a.id);
    expect(prefs.listenEngine.value, ListenEngine.http);
    await tester.tap(delete);
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认删除'));
    await tester.pumpAndSettle();
    expect(find.textContaining('规则已删除。'), findsOneWidget);
    expect(store.selectedId, isNull);
    expect(prefs.listenEngine.value, ListenEngine.system);
    expect(store.rules.single.id, _b.id);
  });
}

class _PendingSpeech extends LegadoHttpTtsSynthesizer {
  final pending = Completer<BackendRequest>();
  final requests = <String>[];

  @override
  Future<LegadoHttpTtsAudio> synthesize({
    required LegadoHttpTtsRule rule,
    required String text,
    required double rate,
    BackendRequest? cancellation,
  }) async {
    requests.add(rule.id);
    pending.complete(cancellation!);
    await cancellation.whenCancelled;
    throw BackendRequestAborted('取消');
  }
}
