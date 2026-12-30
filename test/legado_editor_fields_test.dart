import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:fqapp/services/app_theme.dart';
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/services/legado_source_editor.dart';
import 'package:fqapp/services/theme_package.dart';
import 'package:fqapp/widgets/app_ui/app_ui_scope.dart';
import 'package:fqapp/widgets/legado_editor_fields.dart';
import 'package:fqapp/widgets/legado_source_manager_ui.dart';

Future<void> _host(
  WidgetTester tester,
  LegadoSourceDraft draft, {
  String section = '基本',
  bool enabled = true,
  VoidCallback? onChanged,
  GlobalKey<LegadoEditorFieldsState>? fieldsKey,
  AppThemeStyle style = AppThemeStyle.archive,
  Brightness brightness = Brightness.light,
  double scale = 1,
  bool eink = false,
  ThemePackage? package,
}) async {
  final store = AppThemeStyleStore(missingStyle: style);
  addTearDown(store.dispose);
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.createTheme(
        brightness,
        style: style,
        einkMode: eink,
        package: package,
      ),
      builder: (context, child) => AppUiScope(
        store: store,
        child: MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
      ),
      home: Scaffold(
        body: SafeArea(
          child: LegadoEditorFields(
            key: fieldsKey,
            draft: draft,
            section: section,
            enabled: enabled,
            onChanged: onChanged ?? () {},
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('基本字段直接可编辑，草稿保留扩展字段，折叠后再展开不丢值', (tester) async {
    final draft = LegadoSourceDraft({
      'bookSourceName': '原站',
      'bookSourceUrl': 'https://source.test',
      'extension': {'custom': 9},
    });
    var changed = 0;
    await _host(tester, draft, onChanged: () => changed++);
    final name = find.byKey(const ValueKey('source-基本-bookSourceName'));
    expect(name.hitTestable(), findsOneWidget);
    expect(
      find.byKey(const ValueKey('source-基本-bookSourceUrl')).hitTestable(),
      findsOneWidget,
    );
    await tester.enterText(name, '编辑中的站点');
    final group = find.byKey(const ValueKey('source-group-基本-书源信息'));
    await _tap(tester, group);
    expect(name, findsNothing);
    await _tap(tester, group);
    expect(tester.widget<TextFormField>(name).controller!.text, '编辑中的站点');
    expect(draft.data['bookSourceName'], '编辑中的站点');
    expect(draft.data['extension'], {'custom': 9});
    expect(changed, 1);
    expect(tester.takeException(), isNull);
  });

  for (final section in sourceEditorSections.keys) {
    testWidgets('$section 的全部既有字段保留稳定标识', (tester) async {
      await _host(tester, LegadoSourceDraft({}), section: section);
      for (final field in sourceEditorSections[section]!.keys) {
        expect(find.byKey(ValueKey('source-$section-$field')), findsOneWidget);
      }
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('字段定位自动展开远处组并聚焦输入，不改其他折叠组', (tester) async {
    final key = GlobalKey<LegadoEditorFieldsState>();
    await _host(tester, LegadoSourceDraft({}), fieldsKey: key);
    await _tap(tester, find.byKey(const ValueKey('source-group-基本-时间信息')));
    final field = find.byKey(const ValueKey('source-基本-respondTime'));
    expect(field, findsNothing);
    final reveal = key.currentState!.reveal('respondTime');
    await tester.pumpAndSettle();
    await reveal;
    await tester.pumpAndSettle();
    expect(field.hitTestable(), findsOneWidget);
    final editable = find.descendant(
      of: field,
      matching: find.byType(EditableText),
    );
    expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('搜索、发现和详情同名字段切换互不覆盖，再次进入保留草稿', (tester) async {
    final draft = LegadoSourceDraft({
      'ruleSearch': {'name': '搜索书名'},
      'ruleExplore': {'name': '发现书名'},
      'ruleBookInfo': {'name': '详情书名'},
    });
    final key = GlobalKey<LegadoEditorFieldsState>();
    for (final (section, text) in [
      ('搜索', '搜索书名'),
      ('发现', '发现书名'),
      ('详情', '详情书名'),
      ('搜索', '修改后的搜索书名'),
    ]) {
      await _host(tester, draft, section: section, fieldsKey: key);
      final field = find.byKey(ValueKey('source-$section-name'));
      expect(tester.widget<TextFormField>(field).controller!.text, text);
      if (section == '搜索' && text == '搜索书名') {
        await tester.ensureVisible(field);
        await tester.enterText(field, '修改后的搜索书名');
      }
      expect(tester.takeException(), isNull);
    }
    expect(draft.get('发现', 'name'), '发现书名');
    expect(draft.get('详情', 'name'), '详情书名');
  });

  testWidgets('清空输入立即更新分组数量，完整长标签以辅助文本换行显示', (tester) async {
    final draft = LegadoSourceDraft({
      'ruleContent': {'content': '正文规则'},
    });
    await _host(tester, draft, section: '正文');
    final count = find.descendant(
      of: find.byKey(const ValueKey('source-group-正文-正文与分页')),
      matching: find.text('1/4'),
    );
    expect(count, findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('source-正文-content')), '');
    await tester.pump();
    expect(count, findsNothing);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('source-group-正文-正文与分页')),
        matching: find.text('0/4'),
      ),
      findsOneWidget,
    );
    final image = tester.widget<TextField>(
      find.descendant(
        of: find.byKey(const ValueKey('source-正文-imageStyle')),
        matching: find.byType(TextField),
      ),
    );
    expect(image.decoration!.labelText, '图片样式');
    expect(image.decoration!.helperText, contains('FULL 等宽、SINGLE 单页、TEXT 行高'));
    expect(image.decoration!.helperMaxLines, greaterThan(2));
  });

  testWidgets('长规则取消与应用有明确边界，不修改原始对象与扩展规则', (tester) async {
    final original = {
      'ruleContent': {'content': 'div@text', 'customRule': '保留'},
    };
    final draft = LegadoSourceDraft(original);
    var changed = 0;
    await _host(tester, draft, section: '正文', onChanged: () => changed++);
    await _tap(tester, find.byTooltip('展开编辑正文'));
    final expanded = find.byKey(const ValueKey('source-rule-expanded'));
    await tester.enterText(expanded, '@js:\nresult = "正文";');
    await _tap(tester, find.byTooltip('取消规则编辑'));
    expect(find.text('应用规则修改？'), findsOneWidget);
    await _tap(tester, find.text('放弃修改'));
    expect(expanded, findsNothing);
    expect(draft.get('正文', 'content'), 'div@text');
    expect(changed, 0);
    await _tap(tester, find.byTooltip('展开编辑正文'));
    const replacement = '@js:\nresult = "新的正文";\n';
    await tester.enterText(expanded, replacement);
    await _tap(tester, find.text('应用'));
    expect(draft.get('正文', 'content'), replacement);
    expect(draft.get('正文', 'customRule'), '保留');
    expect(original['ruleContent']!['content'], 'div@text');
    expect(changed, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('全屏规则系统返回可继续、应用或在还原后直接退出', (tester) async {
    final draft = LegadoSourceDraft({
      'ruleContent': {'content': 'article@text'},
    });
    var changes = 0;
    await _host(tester, draft, section: '正文', onChanged: () => changes++);
    final expanded = find.byKey(const ValueKey('source-rule-expanded'));
    final open = find.byTooltip('展开编辑正文');
    Future<void> back() async {
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
    }

    await _tap(tester, open);
    await tester.enterText(expanded, 'div@html');
    // Back before the next frame must see the edit too.
    await back();
    await _tap(tester, find.text('继续编辑'));
    expect(tester.widget<TextField>(expanded).controller!.text, 'div@html');
    expect(draft.get('正文', 'content'), 'article@text');
    expect(changes, 0);
    await back();
    await back(); // Dismissing the dialog must keep the full-screen draft.
    expect(tester.widget<TextField>(expanded).controller!.text, 'div@html');
    await back();
    await _tap(tester, find.widgetWithText(FilledButton, '应用'));
    expect(expanded, findsNothing);
    expect(draft.get('正文', 'content'), 'div@html');
    expect(changes, 1);
    await _tap(tester, open);
    await tester.enterText(expanded, '');
    await tester.pump();
    await tester.enterText(expanded, 'div@html');
    await tester.pump();
    await back();
    expect(expanded, findsNothing);
    expect(find.text('应用规则修改？'), findsNothing);
    expect(changes, 1);
  });

  testWidgets('禁用表单不允许输入、开关和全屏编辑', (tester) async {
    final draft = LegadoSourceDraft({'bookSourceName': '锁定'});
    await _host(tester, draft, enabled: false);
    for (final field in tester.widgetList<TextFormField>(
      find.byType(TextFormField),
    )) {
      expect(field.enabled, isFalse);
    }
    for (final row in tester.widgetList<LegadoSwitchRow>(
      find.byType(LegadoSwitchRow),
    )) {
      expect(row.onChanged, isNull);
    }
    expect(
      tester
          .widget<IconButton>(
            find.byWidgetPredicate(
              (w) => w is IconButton && w.tooltip == '展开编辑书源名称',
            ),
          )
          .onPressed,
      isNull,
    );
  });

  for (final style in AppThemeStyle.values) {
    for (final brightness in Brightness.values) {
      testWidgets('$style $brightness 窄屏大字下可折叠并编辑长规则', (tester) async {
        tester.view
          ..devicePixelRatio = 1
          ..physicalSize = const Size(320, 740);
        addTearDown(tester.view.reset);
        await _host(
          tester,
          LegadoSourceDraft({
            'ruleContent': {'content': 'div@text'},
          }),
          section: '正文',
          style: style,
          brightness: brightness,
          scale: 1.6,
        );
        await _tap(tester, find.byTooltip('展开编辑正文'));
        tester.view.viewInsets = const FakeViewPadding(bottom: 240);
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('source-rule-expanded')),
          'article@text',
        );
        expect(find.text('应用').hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
        tester.view.resetViewInsets();
        await _tap(tester, find.text('应用'));
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('墨水屏和自定义主题使用共用表面及圆角', (tester) async {
    final previous = einkModeNotifier.value;
    addTearDown(() => einkModeNotifier.value = previous);
    const seed = Color(0xff286a52);
    final package = ThemePackage(
      id: 'editor.custom',
      name: '自定义',
      baseStyle: AppThemeStyle.classic,
      light: ThemeColors.fromSeed(seed: seed, brightness: Brightness.light),
      dark: ThemeColors.fromSeed(seed: seed, brightness: Brightness.dark),
      radius: 9,
    );
    await _host(
      tester,
      LegadoSourceDraft({}),
      package: package,
      style: AppThemeStyle.classic,
    );
    final surface = find.byType(LegadoSourceManagerSurface).first;
    Material material() => tester.widget<Material>(
      find.descendant(of: surface, matching: find.byType(Material)).first,
    );
    expect(
      (material().shape! as RoundedRectangleBorder).borderRadius,
      BorderRadius.circular(9),
    );
    einkModeNotifier.value = true;
    await _host(tester, LegadoSourceDraft({}), eink: true);
    expect(material().color, Colors.white);
    expect(
      (material().shape! as RoundedRectangleBorder).side.color,
      Colors.black,
    );
  });
}
