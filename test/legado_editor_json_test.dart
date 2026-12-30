import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:fqapp/services/app_theme.dart';
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/services/theme_package.dart';
import 'package:fqapp/widgets/app_ui/app_ui_scope.dart';
import 'package:fqapp/widgets/legado_editor_json.dart';

const _editor = ValueKey('source-json');
const _findField = ValueKey('source-json-find');

Future<void> _mount(
  WidgetTester tester,
  TextEditingController controller, {
  VoidCallback? onChanged,
  VoidCallback? onFormat,
  String? error,
  int? errorOffset,
  bool enabled = true,
  AppThemeStyle style = AppThemeStyle.archive,
  Brightness brightness = Brightness.light,
  double scale = 1,
  double keyboard = 0,
  bool eink = false,
  ThemeData? theme,
  Size size = const Size(390, 760),
}) async {
  tester.view
    ..devicePixelRatio = 1
    ..physicalSize = size;
  addTearDown(tester.view.reset);
  final holder = AppThemeStyleStore(missingStyle: style);
  addTearDown(holder.dispose);
  await tester.pumpWidget(
    MaterialApp(
      theme:
          theme ??
          AppTheme.createTheme(brightness, style: style, einkMode: eink),
      builder: (context, child) => AppUiScope(
        store: holder,
        child: MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(scale),
            viewInsets: EdgeInsets.only(bottom: keyboard),
          ),
          child: child!,
        ),
      ),
      home: Scaffold(
        body: LegadoEditorJson(
          controller: controller,
          enabled: enabled,
          onChanged: onChanged ?? () {},
          onFormat: onFormat ?? () {},
          error: error,
          errorOffset: errorOffset,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _search(
  WidgetTester tester,
  String value, {
  bool previous = false,
}) async {
  await tester.tap(find.byTooltip('查找 JSON 内容'));
  await tester.pumpAndSettle();
  await tester.enterText(find.byKey(_findField), value);
  await tester.pumpAndSettle();
  await tester.tap(find.text(previous ? '上一个' : '下一个'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('复用调用方控制器，编辑与格式化分别通知且不暗改文本', (tester) async {
    final controller = TextEditingController(text: '{"name":"草稿"}');
    addTearDown(controller.dispose);
    var changed = 0;
    var formatted = 0;
    await _mount(
      tester,
      controller,
      onChanged: () => changed++,
      onFormat: () => formatted++,
    );
    expect(
      tester.widget<TextField>(find.byKey(_editor)).controller,
      controller,
    );
    await tester.enterText(find.byKey(_editor), '{"name":"新草稿"}');
    expect(changed, 1);
    await tester.tap(find.text('校验并格式化'));
    await tester.pumpAndSettle();
    expect(formatted, 1);
    expect(controller.text, '{"name":"新草稿"}');
    expect(changed, 1);
  });

  testWidgets('外部改文与移动光标更新行列，CRLF 保持真实文本偏移', (tester) async {
    final controller = TextEditingController(text: '{\r\n  "a": 1\r\n}');
    addTearDown(controller.dispose);
    await _mount(tester, controller);
    controller.selection = const TextSelection.collapsed(offset: 5);
    await tester.pump();
    expect(find.text('第 2 行 · 第 3 列'), findsOneWidget);
    controller.value = const TextEditingValue(
      text: 'a\nb\nc',
      selection: TextSelection.collapsed(offset: 4),
    );
    await tester.pump();
    expect(find.text('第 3 行 · 第 1 列'), findsOneWidget);
  });

  testWidgets('查找可前后循环定位，仅更新选区而不通知草稿变更', (tester) async {
    const raw = 'first value first';
    final controller = TextEditingController(text: raw)
      ..selection = const TextSelection.collapsed(offset: 0);
    addTearDown(controller.dispose);
    var changed = 0;
    await _mount(tester, controller, onChanged: () => changed++);
    await _search(tester, 'first');
    expect(
      controller.selection,
      const TextSelection(baseOffset: 0, extentOffset: 5),
    );
    await _search(tester, 'first');
    expect(
      controller.selection,
      const TextSelection(baseOffset: 12, extentOffset: 17),
    );
    await _search(tester, 'first');
    expect(controller.selection.start, 0);
    await _search(tester, 'first', previous: true);
    expect(controller.selection.start, 12);
    expect(controller.text, raw);
    expect(changed, 0);
    expect(find.text('已定位，第 1 行 · 第 13 列'), findsOneWidget);
    controller.selection = const TextSelection.collapsed(offset: 2);
    await tester.pump();
    expect(find.text('第 1 行 · 第 3 列'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('未找到和取消查找均保留文本及原选区', (tester) async {
    final controller = TextEditingController(text: '{"a":1}')
      ..selection = const TextSelection.collapsed(offset: 3);
    addTearDown(controller.dispose);
    await _mount(tester, controller);
    await _search(tester, 'nothing');
    expect(find.text('未找到匹配内容'), findsOneWidget);
    expect(controller.selection.extentOffset, 3);
    await tester.tap(find.byTooltip('查找 JSON 内容'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(_findField), 'a');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(controller.text, '{"a":1}');
    expect(controller.selection.extentOffset, 3);
  });

  testWidgets('错误跳转选择实际字符并滚动长 JSON，完整错误可展开', (tester) async {
    final text = List.generate(300, (index) => 'line $index').join('\n');
    final offset = text.indexOf('line 280');
    final controller = TextEditingController(text: text);
    addTearDown(controller.dispose);
    const message = 'JSON 第 281 行格式错误，请检查多余的逗号';
    await _mount(tester, controller, error: message, errorOffset: offset);
    await tester.tap(find.byTooltip('跳至 JSON 错误'));
    await tester.pumpAndSettle();
    expect(controller.selection.start, offset);
    expect(controller.selection.end, offset + 1);
    expect(find.text('第 281 行 · 第 2 列'), findsOneWidget);
    final field = tester.widget<TextField>(find.byKey(_editor));
    expect(field.scrollController!.offset, greaterThan(0));
    await tester.tap(find.text(message));
    await tester.pumpAndSettle();
    expect(find.text('JSON 校验错误'), findsOneWidget);
    expect(find.widgetWithText(SelectableText, message), findsOneWidget);
    expect(controller.text, text);
    expect(tester.takeException(), isNull);
  });

  testWidgets('保存期间禁用输入、查找、格式化和错误跳转', (tester) async {
    final controller = TextEditingController(text: '{}');
    addTearDown(controller.dispose);
    var formatted = 0;
    await _mount(
      tester,
      controller,
      enabled: false,
      error: 'JSON 无效',
      errorOffset: 100,
      onFormat: () => formatted++,
    );
    expect(tester.widget<TextField>(find.byKey(_editor)).enabled, isFalse);
    expect(
      tester
          .widget<IconButton>(
            find.byWidgetPredicate(
              (w) => w is IconButton && w.tooltip == '查找 JSON 内容',
            ),
          )
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<IconButton>(
            find.byWidgetPredicate(
              (w) => w is IconButton && w.tooltip == '跳至 JSON 错误',
            ),
          )
          .onPressed,
      isNull,
    );
    await tester.tap(find.text('校验并格式化'));
    await tester.pump();
    expect(formatted, 0);
    expect(controller.text, '{}');
  });

  testWidgets('Control F 打开查找，空查询不能提交', (tester) async {
    final controller = TextEditingController(text: '{}');
    addTearDown(controller.dispose);
    await _mount(tester, controller);
    await tester.tap(find.byKey(_editor));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(find.byKey(_findField), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '下一个'))
          .onPressed,
      isNull,
    );
  });

  for (final style in AppThemeStyle.values) {
    for (final brightness in Brightness.values) {
      testWidgets('$style $brightness 窄屏大字与键盘下可编辑并定位错误', (tester) async {
        final controller = TextEditingController(text: '{\n  "a": 1\n}');
        addTearDown(controller.dispose);
        await _mount(
          tester,
          controller,
          style: style,
          brightness: brightness,
          scale: 1.6,
          size: const Size(320, 740),
          keyboard: 260,
          error: 'JSON 第 2 行格式错误',
          errorOffset: 4,
        );
        expect(find.byKey(_editor).hitTestable(), findsOneWidget);
        await tester.tap(find.byTooltip('跳至 JSON 错误'));
        await tester.pumpAndSettle();
        expect(controller.selection.start, 4);
        expect(find.text('校验并格式化').hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('墨水屏编辑与错误文字采用黑白主题', (tester) async {
    final previous = einkModeNotifier.value;
    einkModeNotifier.value = true;
    addTearDown(() => einkModeNotifier.value = previous);
    final controller = TextEditingController(text: '{}');
    addTearDown(controller.dispose);
    await _mount(tester, controller, eink: true, error: '缺少书源名称');
    final field = tester.widget<TextField>(find.byKey(_editor));
    expect(field.style!.color, Colors.black);
    expect(field.decoration!.fillColor, Colors.white);
    final errorButton = tester.widget<TextButton>(
      find.widgetWithText(TextButton, '缺少书源名称'),
    );
    expect(errorButton.style!.foregroundColor!.resolve({}), Colors.black);
    expect(tester.takeException(), isNull);
  });

  testWidgets('自定义包保持自己的编辑面板颜色与圆角', (tester) async {
    const custom = ThemeColors(
      accent: Color(0xff356952),
      background: Color(0xffeef3ed),
      card: Color(0xfffafcf8),
      text: Color(0xff20372b),
      muted: Color(0xff526a5b),
    );
    final controller = TextEditingController(text: '{}');
    addTearDown(controller.dispose);
    await _mount(
      tester,
      controller,
      theme: custom.apply(AppTheme.createTheme(Brightness.light), radius: 7),
    );
    final field = tester.widget<TextField>(find.byKey(_editor));
    expect(field.decoration!.fillColor, custom.card);
    expect(
      (field.decoration!.border! as OutlineInputBorder).borderRadius,
      BorderRadius.circular(7),
    );
    expect(field.style!.color, custom.text);
    expect(tester.takeException(), isNull);
  });
}
