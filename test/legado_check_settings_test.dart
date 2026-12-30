import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_3_expressive/material_3_expressive.dart'
    show M3EDialog, M3ESwitch;
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'package:fqapp/services/app_theme.dart';
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/services/legado_source_probe.dart';
import 'package:fqapp/services/theme_package.dart';
import 'package:fqapp/widgets/expressive/expressive_feedback.dart';
import 'package:fqapp/widgets/legado_check_settings.dart';
import 'package:fqapp/widgets/settings/settings_widgets.dart';

const _options = LegadoCheckOptions(steps: {LegadoCheckStep.search});
const _keyword = ValueKey('legado-check-keyword');
const _concurrency = ValueKey('legado-check-concurrency');
const _timeout = ValueKey('legado-check-timeout');
const _save = ValueKey('legado-check-save');

class _ControlledPreferences extends InMemorySharedPreferencesStore {
  _ControlledPreferences() : super.withData({});

  final result = Completer<bool>();
  var writes = 0;

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (key.endsWith('fq_legado_check_options_v1')) {
      writes++;
      if (!await result.future) return false;
    }
    return super.setValue(valueType, key, value);
  }
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _enter(WidgetTester tester, Key key, String value) async {
  final finder = find.byKey(key);
  await tester.ensureVisible(finder);
  await tester.enterText(finder, value);
  await tester.pumpAndSettle();
}

bool _fieldHasFocus(WidgetTester tester, Key key) {
  final editable = find.descendant(
    of: find.byKey(key),
    matching: find.byType(EditableText),
  );
  return tester.widget<EditableText>(editable).focusNode.hasFocus;
}

Future<void> _open(
  WidgetTester tester, {
  ThemeData? theme,
  LegadoCheckOptions options = _options,
  double textScale = 1,
  double keyboardInset = 0,
  ValueChanged<LegadoCheckOptions>? onSaved,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: theme ?? AppTheme.createTheme(Brightness.light),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          textScaler: TextScaler.linear(textScale),
          viewInsets: EdgeInsets.only(bottom: keyboardInset),
        ),
        child: child!,
      ),
      home: Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: FilledButton(
              onPressed: () async {
                final next = await showDialog<LegadoCheckOptions>(
                  context: context,
                  builder: (_) => LegadoCheckSettings(options: options),
                );
                if (next != null) onSaved?.call(next);
              },
              child: const Text('打开校验设置'),
            ),
          ),
        ),
      ),
    ),
  );
  await _tap(tester, find.text('打开校验设置'));
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('并发和超时逐字段校验，首错聚焦并在修正后清除', (tester) async {
    await _options.save();
    await _open(tester);
    for (final invalid in ['', 'abc', '0', '65']) {
      await _enter(tester, _concurrency, invalid);
      await _tap(tester, find.byKey(_save));
      expect(
        tester
            .state<FormFieldState<String>>(find.byKey(_concurrency))
            .errorText,
        '并发书源数须为 1–64 的整数',
      );
      expect(_fieldHasFocus(tester, _concurrency), isTrue);
      expect(find.byType(LegadoCheckSettings), findsOneWidget);
    }
    await _enter(tester, _concurrency, '6');
    expect(
      tester.state<FormFieldState<String>>(find.byKey(_concurrency)).errorText,
      isNull,
    );
    await _enter(tester, _timeout, '601');
    await _tap(tester, find.byKey(_save));
    expect(
      tester.state<FormFieldState<String>>(find.byKey(_timeout)).errorText,
      '单源超时须为 1–600 秒的整数',
    );
    expect(_fieldHasFocus(tester, _timeout), isTrue);
    expect((await LegadoCheckOptions.load()).concurrency, _options.concurrency);
    expect(tester.takeException(), isNull);
  });

  testWidgets('空步骤优先定位步骤区域，并提供可播报的错误摘要', (tester) async {
    await _open(tester);
    await _enter(tester, _concurrency, '65');
    await _tap(tester, find.byKey(const ValueKey('legado-check-step-search')));
    await _tap(tester, find.byKey(_save));
    expect(find.text('至少选择一个校验步骤'), findsOneWidget);
    expect(
      tester
          .widget<FilterChip>(
            find.byKey(const ValueKey('legado-check-step-domain')),
          )
          .focusNode!
          .hasFocus,
      isTrue,
    );
    expect(
      find.ancestor(
        of: find.text('至少选择一个校验步骤'),
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is Semantics && widget.properties.liveRegion == true,
        ),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('标记分组整行只提供一个可切换的读屏节点', (tester) async {
    await _open(tester);
    await tester.ensureVisible(find.text('按失败阶段标记分组'));
    await tester.pumpAndSettle();
    final toggle = find.bySemanticsLabel('按失败阶段标记分组');
    expect(toggle, findsOneWidget);
    expect(
      tester.getSemantics(toggle),
      matchesSemantics(
        label: '按失败阶段标记分组',
        hint: '复测通过后清除对应标记，不自动禁用。',
        hasToggledState: true,
        isToggled: true,
        hasEnabledState: true,
        isEnabled: true,
        hasTapAction: true,
      ),
    );
    await _tap(tester, find.text('按失败阶段标记分组'));
    expect(
      tester.widget<SettingsSwitch>(find.byType(SettingsSwitch)).value,
      isFalse,
    );
    expect(toggle, findsOneWidget);
  });

  testWidgets('键盘下一项和完成可保存，调用者步骤保持独立', (tester) async {
    LegadoCheckOptions? saved;
    await _open(tester, onSaved: (value) => saved = value);
    await _enter(tester, _keyword, '  玄幻  ');
    await tester.testTextInput.receiveAction(TextInputAction.next);
    await tester.pumpAndSettle();
    expect(_fieldHasFocus(tester, _concurrency), isTrue);
    await _enter(tester, _concurrency, '6');
    await tester.testTextInput.receiveAction(TextInputAction.next);
    await tester.pumpAndSettle();
    expect(_fieldHasFocus(tester, _timeout), isTrue);
    await _enter(tester, _timeout, '75');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.byType(LegadoCheckSettings), findsNothing);
    expect(saved, isNotNull);
    expect(saved!.keyword, '玄幻');
    expect(saved!.concurrency, 6);
    expect(saved!.timeout, const Duration(seconds: 75));
    expect(saved!.steps, {LegadoCheckStep.search});
    expect(identical(saved!.steps, _options.steps), isFalse);
    final persisted = await LegadoCheckOptions.load();
    expect(persisted.keyword, '玄幻');
    expect(persisted.concurrency, 6);
    expect(persisted.timeout, const Duration(seconds: 75));
  });

  testWidgets('取消不改变调用者步骤或已保存的设置', (tester) async {
    await _options.save();
    await _open(tester);
    await _tap(tester, find.byKey(const ValueKey('legado-check-step-content')));
    await _enter(tester, _keyword, '未保存');
    await _tap(tester, find.text('取消'));
    expect(_options.steps, {LegadoCheckStep.search});
    final persisted = await LegadoCheckOptions.load();
    expect(persisted.steps, {LegadoCheckStep.search});
    expect(persisted.keyword, isEmpty);
  });

  testWidgets('保存中锁定编辑，持久化失败后恢复操作并显示错误', (tester) async {
    final previous = SharedPreferencesStorePlatform.instance;
    final controlled = _ControlledPreferences();
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = controlled;
    addTearDown(() {
      SharedPreferences.resetStatic();
      SharedPreferencesStorePlatform.instance = previous;
    });
    await _open(tester);
    await _tap(tester, find.byKey(_save));
    expect(controlled.writes, 1);
    expect(find.text('正在保存'), findsOneWidget);
    for (final field in tester.widgetList<TextFormField>(
      find.byType(TextFormField),
    )) {
      expect(field.enabled, isFalse);
    }
    for (final chip in tester.widgetList<FilterChip>(find.byType(FilterChip))) {
      expect(chip.onSelected, isNull);
    }
    expect(
      tester.widget<SettingsSwitch>(find.byType(SettingsSwitch)).onChanged,
      isNull,
    );
    controlled.result.complete(false);
    await tester.pumpAndSettle();
    expect(find.textContaining('无法保存校验设置'), findsOneWidget);
    expect(tester.widget<TextFormField>(find.byKey(_keyword)).enabled, isTrue);
    expect(tester.widget<FilledButton>(find.byKey(_save)).onPressed, isNotNull);
    expect(tester.takeException(), isNull);
  });

  for (final style in AppThemeStyle.values) {
    for (final brightness in Brightness.values) {
      testWidgets('$style $brightness 窄屏大字和键盘下可编辑保存', (tester) async {
        tester.view
          ..devicePixelRatio = 1
          ..physicalSize = const Size(320, 740);
        addTearDown(tester.view.reset);
        LegadoCheckOptions? saved;
        await _open(
          tester,
          theme: AppTheme.createTheme(brightness, style: style),
          textScale: 1.6,
          keyboardInset: 180,
          onSaved: (value) => saved = value,
        );
        expect(find.byType(AppConfirmDialog), findsOneWidget);
        expect(find.byType(SettingsSwitch), findsOneWidget);
        if (style == AppThemeStyle.expressive) {
          expect(find.byType(M3EDialog), findsOneWidget);
          expect(find.byType(M3ESwitch), findsOneWidget);
        }
        await _enter(tester, _concurrency, '64');
        await _enter(tester, _timeout, '600');
        await _tap(tester, find.byKey(_save));
        expect(saved?.concurrency, 64);
        expect(saved?.timeout, const Duration(seconds: 600));
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('墨水屏使用黑白步骤选择和统一开关', (tester) async {
    final previous = einkModeNotifier.value;
    einkModeNotifier.value = true;
    addTearDown(() => einkModeNotifier.value = previous);
    await _open(
      tester,
      theme: AppTheme.createTheme(
        Brightness.light,
        style: AppThemeStyle.expressive,
        einkMode: true,
      ),
    );
    expect(find.byType(M3EDialog), findsNothing);
    expect(find.byType(AlertDialog), findsOneWidget);
    final chip = tester.widget<FilterChip>(
      find.byKey(const ValueKey('legado-check-step-search')),
    );
    expect(chip.selectedColor, Colors.black);
    expect(chip.labelStyle!.color, Colors.white);
    final toggle = tester.widget<Switch>(find.byType(Switch));
    expect(toggle.trackColor!.resolve({WidgetState.selected}), Colors.black);
    expect(toggle.thumbColor!.resolve({WidgetState.selected}), Colors.white);
  });

  testWidgets('自定义主题沿用面板圆角颜色和开关强调色', (tester) async {
    const colors = ThemeColors(
      accent: Color(0xff356952),
      background: Color(0xffeef3ed),
      card: Color(0xfffafcf8),
      text: Color(0xff20372b),
      muted: Color(0xff526a5b),
    );
    final theme = colors.apply(
      AppTheme.createTheme(Brightness.light, style: AppThemeStyle.expressive),
      radius: 9,
    );
    await _open(tester, theme: theme);
    expect(find.byType(M3EDialog), findsNothing);
    final dialog = find.byType(AlertDialog);
    expect(dialog, findsOneWidget);
    final inherited = Theme.of(tester.element(dialog));
    expect(inherited.dialogTheme.backgroundColor, colors.card);
    expect(
      (inherited.dialogTheme.shape! as RoundedRectangleBorder).borderRadius,
      BorderRadius.circular(9),
    );
    final toggle = tester.widget<Switch>(find.byType(Switch));
    expect(toggle.trackColor!.resolve({WidgetState.selected}), colors.accent);
    expect(tester.takeException(), isNull);
  });
}
