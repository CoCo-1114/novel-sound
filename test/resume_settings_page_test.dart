import 'dart:async';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:fqapp/pages/resume_settings_page.dart';
import 'package:fqapp/services/resume_settings.dart';
import 'package:fqapp/services/shell_layout.dart';
import 'package:fqapp/widgets/home/resume_card.dart';

class _PendingStore extends InMemorySharedPreferencesStore {
  _PendingStore() : super.empty();
  bool fail = false;
  final wait = Completer<void>();
  @override
  Future<bool> setValue(String type, String key, Object value) async {
    if (key.endsWith(ResumeSettings.key)) await wait.future;
    if (fail) return false;
    return super.setValue(type, key, value);
  }
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    ShellLayoutStore.instance.value = const ShellLayout();
    await ResumeSettings.instance.update(const ResumeOptions());
  });

  Future<void> mount(WidgetTester tester) async {
    await tester.pumpWidget(const MaterialApp(home: ResumeSettingsPage()));
    await tester.pumpAndSettle();
  }

  Future<void> choose(WidgetTester tester, ResumeStyle style) async {
    final row = find.byKey(ValueKey('resume-style-${style.name}'));
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    await tester.tap(row);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('resume-preview')),
      -250,
    );
    await tester.pumpAndSettle();
  }

  testWidgets('last style choice should persist across page instances', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final backend = _PendingStore();
    SharedPreferencesStorePlatform.instance = backend;
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.binding.setSurfaceSize(const Size(480, 1200));
    await tester.pumpWidget(
      const MaterialApp(home: ResumeSettingsPage(key: ValueKey(1))),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('resume-style-player')));
    await tester.pumpAndSettle();
    await tester.pumpWidget(
      const MaterialApp(home: ResumeSettingsPage(key: ValueKey(2))),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('resume-style-off')));
    await tester.pumpAndSettle();
    expect(ShellLayoutStore.instance.value.continueReading, isFalse);
    backend.wait.complete();
    await tester.pumpAndSettle();
    expect(ShellLayoutStore.instance.value.continueReading, isFalse);
  });

  test('failed writes restore the saved options and cache', () async {
    SharedPreferences.setMockInitialValues({});
    final backend = _PendingStore();
    SharedPreferencesStorePlatform.instance = backend;
    backend.wait.complete();
    final store = ResumeSettings();
    const saved = ResumeOptions(seconds: 8);
    await store.update(saved);
    backend.fail = true;
    await expectLater(
      store.update(const ResumeOptions(seconds: 0)),
      throwsStateError,
    );
    expect(store.value.seconds, 8);
    final restored = ResumeSettings();
    await restored.load();
    expect(restored.value.seconds, 8);
  });

  testWidgets('style selection updates the live preview and persists', (
    tester,
  ) async {
    await mount(tester);
    await choose(tester, ResumeStyle.capsule);
    expect(ResumeSettings.instance.value.style, ResumeStyle.capsule);
    expect(
      tester.widget<ResumeCard>(find.byType(ResumeCard)).style,
      ResumeStyle.capsule,
    );
    await choose(tester, ResumeStyle.banner);
    expect(ResumeSettings.instance.value.style, ResumeStyle.banner);
    expect(find.byType(ResumeCard), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('off uses the legacy switch and preserves the previous style', (
    tester,
  ) async {
    await mount(tester);
    await choose(tester, ResumeStyle.bookmark);
    await choose(tester, ResumeStyle.off);
    expect(ShellLayoutStore.instance.value.continueReading, isFalse);
    expect(ResumeSettings.instance.value.style, ResumeStyle.bookmark);
    expect(find.text('已关闭续读卡片'), findsOneWidget);
    await ShellLayoutStore.instance.save(
      ShellLayoutStore.instance.value.copyWith(continueReading: true),
    );
    await tester.pumpAndSettle();
    expect(
      tester.widget<ResumeCard>(find.byType(ResumeCard)).style,
      ResumeStyle.bookmark,
    );
  });

  testWidgets('rapid style changes keep the last selection at narrow width', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 740));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await mount(tester);
    final off = find.byKey(const ValueKey('resume-style-off'));
    await tester.ensureVisible(off);
    await tester.pumpAndSettle();
    await tester.tap(off);
    await tester.pump();
    final banner = find.byKey(const ValueKey('resume-style-banner'));
    await tester.tap(banner);
    await tester.pumpAndSettle();
    expect(ShellLayoutStore.instance.value.continueReading, isTrue);
    expect(ResumeSettings.instance.value.style, ResumeStyle.banner);
    expect(tester.takeException(), isNull);
  });

  testWidgets('duration supports never and behavioral switches save', (
    tester,
  ) async {
    await mount(tester);
    await tester.scrollUntilVisible(find.text('自动收起时间'), 200);
    await tester.pumpAndSettle();
    await tester.tap(find.text('自动收起时间'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('resume-seconds-0')));
    await tester.pumpAndSettle();
    expect(ResumeSettings.instance.value.seconds, 0);
    await tester.ensureVisible(find.text('收起后保留书签'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('收起后保留书签'));
    await tester.pumpAndSettle();
    expect(ResumeSettings.instance.value.keepBookmark, isTrue);
  });
}
