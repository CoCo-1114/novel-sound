import 'dart:convert';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart' show SystemChannels;
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/pages/legado_http_tts_page.dart';
import 'package:fqapp/services/audio_preferences.dart';
import 'package:fqapp/services/backend_transport.dart';
import 'package:fqapp/services/legado_http_tts_preview.dart';
import 'package:fqapp/services/legado_http_tts_rule.dart';
import 'package:fqapp/services/legado_http_tts_store.dart';
import 'package:fqapp/services/legado_http_tts_synthesizer.dart';

const _source = 'https://rules.example.test/catalog.json';
const _voiceName = '海风';
const _emotionName = '愉快';
String _catalog({
  String name = '在线语音',
  bool removeEmotion = false,
}) => jsonEncode([
  {
    'id': 1,
    'name': name,
    'url':
        'https://speech.example.test/?q={{speakTextEncoded}}&v={{currentToneID}}&m={{currentEmotionTag}}',
    'allowLocalTarget': true,
    'voices': [
      {'name': '默认音', 'value': 'standard'},
      {'name': _voiceName, 'value': 'breeze'},
    ],
    'emotionsJson': [
      if (!removeEmotion) {'name': _emotionName, 'tag': 'happy'},
    ],
  },
  {
    'id': 2,
    'name': '名称特别长的第二条朗读规则用于测试窄屏下的显示',
    'url': 'https://speech.example.test/second',
  },
]);

void main() {
  final store = LegadoHttpTtsStore.instance;
  final prefs = AudioPreferences.instance;
  late _Synth synth;
  late _Preview preview;

  Future<void> open(WidgetTester tester, {bool dark = false}) async {
    SharedPreferences.setMockInitialValues({});
    store.resetForTest();
    prefs.resetForTest();
    synth = _Synth();
    preview = _Preview();
    tester.view.physicalSize = const Size(340, 750);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: dark ? ThemeData.dark() : ThemeData.light(),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(dark ? 1.4 : 1)),
          child: child!,
        ),
        home: LegadoHttpTtsPage(
          synthesizer: synth,
          preview: preview,
          openRulesFile: () async =>
              XFile.fromData(utf8.encode(_catalog()), name: 'tts.json'),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> import(WidgetTester tester, String kind) async {
    await tester.tap(find.byKey(const ValueKey('http-tts-import')));
    await tester.pumpAndSettle();
    await tester.tap(find.text(kind));
    await tester.pumpAndSettle();
    if (kind != '从文件导入') {
      await tester.enterText(
        find.byKey(const ValueKey('http-tts-import-input')),
        kind == '粘贴 JSON' ? _catalog() : _source,
      );
      await tester.tap(find.text('预览'));
      await tester.pumpAndSettle();
    }
    expect(find.textContaining('新增 2 条'), findsOneWidget);
    expect(store.rules, isEmpty);
    await tester.tap(find.text('确认导入'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(store.rules, hasLength(2));
    expect(store.selectedRule, isNull);
    expect(store.rules.first.allowLocalTarget, isFalse);
  }

  Future<void> tap(WidgetTester tester, String key) async {
    final button = find.byKey(ValueKey('http-tts-$key'));
    await tester.scrollUntilVisible(
      button,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(button);
    await tester.pumpAndSettle();
  }

  testWidgets('管理菜单导出选中规则，批量删除需确认且撤销默认项', (tester) async {
    await open(tester);
    await import(tester, '从文件导入');
    await store.select('1');
    await tester.pumpAndSettle();
    String? copied;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.tap(find.byKey(const ValueKey('http-tts-manage')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('导出规则'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.widgetWithText(CheckboxListTile, store.rules.last.name),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('复制 JSON'));
    await tester.pumpAndSettle();
    expect(LegadoHttpTtsRule.importJson(copied!).single.id, '1');
    Future<void> deletion() async {
      await tester.tap(find.byKey(const ValueKey('http-tts-manage')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('批量删除'));
      await tester.pumpAndSettle();
    }

    await deletion();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(store.rules, hasLength(2));
    expect(store.selectedId, '1');
    await deletion();
    await tester.tap(find.text('确认删除'));
    await tester.pumpAndSettle();
    expect(store.rules, isEmpty);
    expect(store.selectedRule, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('全部来源刷新失败和取消不提交，确认后统一应用', (tester) async {
    await open(tester);
    await import(tester, '从 URL 导入');
    final before = store.rules;
    Future<void> refresh() async {
      await tester.tap(find.byKey(const ValueKey('http-tts-manage')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('刷新全部来源'));
      await tester.pumpAndSettle();
    }

    synth.failure = true;
    await refresh();
    expect(store.rules, same(before));
    synth.failure = false;
    await refresh();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(store.rules, same(before));
    await refresh();
    await tester.tap(find.text('确认刷新'));
    await tester.pumpAndSettle();
    expect(store.rules.first.name, '刷新语音');
    expect(tester.takeException(), isNull);
  });

  testWidgets('窄屏深色大字从文件导入并预览，无默认项', (tester) async {
    await open(tester, dark: true);
    await import(tester, '从文件导入');
    expect(store.rules.first.importUrl, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('粘贴批量规则、选择说话人和情绪，试听不保存草稿，手动保存后重启保留', (tester) async {
    await open(tester);
    await import(tester, '粘贴 JSON');
    for (final (key, label) in [
      ('speaker-1-standard', _voiceName),
      ('emotion-1-null', _emotionName),
    ]) {
      await tap(tester, key);
      await tester.tap(find.text(label).last);
      await tester.pumpAndSettle();
    }
    await tap(tester, 'test');
    expect(synth.text, '在线朗读规则测试。');
    expect(synth.draft?.activeSpeaker?.id, 'breeze');
    expect(synth.draft?.activeEmotion?.id, 'happy');
    expect(preview.played, isTrue);
    expect(store.rules.first.activeSpeaker?.id, 'standard');
    expect(store.rules.first.activeEmotion, isNull);
    expect(store.selectedRule, isNull);
    expect(prefs.listenEngine.value, ListenEngine.smart);
    await tap(tester, 'save');
    await tester.pumpWidget(const SizedBox.shrink());
    store.resetForTest();
    await store.load();
    expect(store.selectedRule?.activeSpeaker?.id, 'breeze');
    expect(store.selectedRule?.activeEmotion?.id, 'happy');
    expect(prefs.listenEngine.value, ListenEngine.http);
    expect(tester.takeException(), isNull);
  });

  testWidgets('刷新移除已选情绪时先提示，取消保留原值，确认后恢复默认情绪', (tester) async {
    await open(tester);
    await import(tester, '从 URL 导入');
    await store.saveRule(
      store.rules.first.copyWith(selectedEmotionTag: 'happy'),
    );
    synth.removeEmotion = true;
    await tap(tester, 'refresh');
    expect(find.textContaining('已选情绪已移除'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(store.selectedRule?.activeEmotion?.id, 'happy');
    await tap(tester, 'refresh');
    await tester.tap(find.text('确认刷新'));
    await tester.pumpAndSettle();
    expect(store.selectedRule?.id, '1');
    expect(store.selectedRule?.activeEmotion, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('URL 导入支持来源刷新，失败和取消保持存储不变', (tester) async {
    await open(tester);
    await import(tester, '从 URL 导入');
    final original = store.rules;
    expect(original.first.importUrl, _source);
    synth.failure = true;
    await tap(tester, 'refresh');
    expect(store.rules, same(original));
    expect(find.textContaining('来源不可用'), findsWidgets);
    synth.failure = false;
    await tap(tester, 'refresh');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(store.rules, same(original));
    await tap(tester, 'refresh');
    await tester.tap(find.text('确认刷新'));
    await tester.pumpAndSettle();
    expect(store.rules.first.name, '刷新语音');
    expect(store.selectedRule, isNull);
    expect(tester.takeException(), isNull);
  });
}

class _Synth extends LegadoHttpTtsSynthesizer {
  String? text;
  LegadoHttpTtsRule? draft;
  bool failure = false;
  bool refreshing = false;
  bool removeEmotion = false;

  @override
  Future<List<LegadoHttpTtsRule>> fetchRules(
    String source, {
    BackendRequest? cancellation,
  }) async {
    expect(source, _source);
    if (failure) throw const LegadoHttpTtsException('来源不可用');
    final payload = refreshing
        ? _catalog(name: '刷新语音', removeEmotion: removeEmotion)
        : _catalog();
    refreshing = true;
    return [
      for (final rule in LegadoHttpTtsRule.importJson(payload))
        rule.copyWith(importUrl: source, allowLocalTarget: false),
    ];
  }

  @override
  Future<LegadoHttpTtsAudio> synthesize({
    required LegadoHttpTtsRule rule,
    required String text,
    required double rate,
    BackendRequest? cancellation,
  }) async {
    draft = rule;
    this.text = text;
    return LegadoHttpTtsAudio(bytes: Uint8List(1), contentType: 'audio/wav');
  }
}

class _Preview extends LegadoHttpTtsPreview {
  bool played = false;
  @override
  Future<void> play(
    LegadoHttpTtsAudio audio, {
    required BackendRequest cancellation,
    required void Function() onPlaying,
    double rate = 1,
  }) async {
    played = true;
    onPlaying();
  }
}
