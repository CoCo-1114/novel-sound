import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/pages/legado_source_debug_page.dart';
import 'package:fqapp/pages/legado_source_editor_page.dart';
import 'package:fqapp/services/app_theme.dart';
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/services/legado_source_probe.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:fqapp/widgets/app_ui/app_ui_scope.dart';

final _source = LegadoBookSource.fromJson({
  'bookSourceName': '山海书屋',
  'bookSourceUrl': 'https://shanhai.test',
  'searchUrl': '/search?q={{key}}',
  'ruleSearch': {
    'bookList': 'li',
    'bookUrl': 'a@href',
    'name': 'h1',
    'extra': 3,
  },
  'ruleExplore': {'name': 'h2'},
  'ruleBookInfo': {'name': 'h3'},
  'ruleToc': {'chapterUrl': 'a@href'},
  'ruleContent': {'content': 'article@text'},
  'extra': {'keep': true},
});

Finder _key(String key) => find.byKey(ValueKey(key));
Finder _tab(String label) => find.text(label);
Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<void> _open(
  WidgetTester tester, {
  LegadoBookSource? source,
  Size size = const Size(390, 844),
  double scale = 1,
  AppThemeStyle style = AppThemeStyle.archive,
}) async {
  tester.view
    ..devicePixelRatio = 1
    ..physicalSize = size;
  addTearDown(tester.view.reset);
  final holder = AppThemeStyleStore(missingStyle: style);
  addTearDown(holder.dispose);
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.createTheme(Brightness.light, style: style),
      builder: (context, child) => AppUiScope(
        store: holder,
        child: MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
      ),
      initialRoute: '/edit',
      routes: {
        '/': (_) => const Scaffold(body: Text('管理页')),
        '/edit': (_) => LegadoSourceEditorPage(source: source),
      },
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _lookup(
  WidgetTester tester,
  String query,
  String section,
  String field,
) async {
  await _tap(tester, find.byTooltip('查找字段'));
  await tester.enterText(_key('editor-field-query'), query);
  await tester.pumpAndSettle();
  await _tap(tester, _key('editor-hit-$section-$field'));
  expect(_key('source-$section-$field').hitTestable(), findsOneWidget);
}

void main() {
  final store = LegadoSourceStore.instance;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    store.resetForTest();
  });
  tearDown(store.resetForTest);

  testWidgets('跨分区查找中文和路径，调试使用草稿，改过的规则与扩展字段保存后可重载', (tester) async {
    await store.upsertAll([_source]);
    await _open(tester, source: store.sources.single);
    await _lookup(tester, 'ruleToc.chapterUrl', '目录', 'chapterUrl');
    await tester.enterText(_key('source-目录-chapterUrl'), 'a.link@href');
    await _tap(tester, find.byTooltip('调试书源'));
    final debug = tester.widget<LegadoSourceDebugPage>(
      find.byType(LegadoSourceDebugPage),
    );
    expect(debug.initialStep, LegadoCheckStep.toc);
    expect(debug.source.ruleToc!.chapterUrl, 'a.link@href');
    expect(store.sources.single.ruleToc!.chapterUrl, 'a@href');
    await _tap(tester, _key('legado-debug-entry-content'));
    await tester.enterText(find.byType(TextField), 'https://shanhai.test/1');
    await http.runWithClient(
      () => _tap(tester, find.text('开始调试')),
      () => MockClient(
        (_) async =>
            http.Response.bytes(utf8.encode('<article>山海正文。</article>'), 200),
      ),
    );
    expect(find.textContaining('山海正文。'), findsOneWidget);
    await _tap(tester, _key('legado-debug-edit-result'));
    expect(_key('source-正文-content'), findsOneWidget);
    await _lookup(tester, '搜索 书名', '搜索', 'name');
    await tester.enterText(_key('source-搜索-name'), 'h4');
    for (final (section, name) in [('发现', 'h2'), ('详情', 'h3'), ('搜索', 'h4')]) {
      await _tap(tester, _tab(section));
      expect(find.text(name), findsOneWidget);
    }
    await _tap(tester, _tab('JSON'));
    final controller = tester
        .widget<TextField>(_key('source-json'))
        .controller!;
    final draft = jsonDecode(controller.text) as Map<String, dynamic>;
    expect(draft['ruleSearch']['name'], 'h4');
    draft['bookSourceName'] = '山海书屋 · 新';
    await tester.enterText(_key('source-json'), jsonEncode(draft));
    await _tap(tester, _tab('基本'));
    expect(find.text('山海书屋 · 新'), findsOneWidget);
    await _tap(tester, find.text('保存'));
    expect(find.text('管理页'), findsOneWidget);
    store.resetForTest();
    await store.init();
    final saved = store.sources.single;
    expect(saved.bookSourceName, '山海书屋 · 新');
    expect(saved.ruleToc!.chapterUrl, 'a.link@href');
    expect(saved.toJson()['ruleSearch']['extra'], 3);
    expect(saved.toJson()['extra'], {'keep': true});
  });

  testWidgets('有误的 JSON 不能被切换覆盖，退出可保留或放弃草稿', (tester) async {
    await _open(tester);
    await _tap(tester, _tab('JSON'));
    const invalid = '{\n  "bookSourceName": ';
    await tester.enterText(_key('source-json'), invalid);
    await _tap(tester, _tab('搜索'));
    expect(find.textContaining('第 2 行格式错误'), findsOneWidget);
    await _tap(tester, find.byTooltip('跳至 JSON 错误'));
    final controller = tester
        .widget<TextField>(_key('source-json'))
        .controller!;
    expect(controller.selection.baseOffset, invalid.length);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await _tap(tester, find.text('继续编辑'));
    expect(controller.text, invalid);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await _tap(tester, find.text('放弃修改'));
    expect(find.text('管理页'), findsOneWidget);
    expect(store.sources, isEmpty);
  });

  testWidgets('异区校验失败定位到缺失字段，原值恢复后不提示放弃', (tester) async {
    await _open(tester, source: _source);
    final name = _key('source-基本-bookSourceName');
    await tester.enterText(name, '');
    await _tap(tester, _tab('目录'));
    await _tap(tester, find.text('保存'));
    expect(find.text('请填写书源名称'), findsOneWidget);
    expect(name.hitTestable(), findsOneWidget);
    final input = find.descendant(
      of: name,
      matching: find.byType(EditableText),
    );
    expect(tester.widget<EditableText>(input).focusNode.hasFocus, isTrue);
    await tester.enterText(name, _source.bookSourceName);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('管理页'), findsOneWidget);
    expect(store.sources, isEmpty);
  });

  testWidgets('宽屏修改地址先确认，返回编辑不写入，另存后保留原件', (tester) async {
    await store.upsertAll([_source]);
    await _open(
      tester,
      source: store.sources.single,
      size: const Size(1050, 700),
      style: AppThemeStyle.expressive,
    );
    final url = _key('source-基本-bookSourceUrl');
    await tester.enterText(url, 'https://other.test');
    await _tap(tester, find.text('保存'));
    await _tap(tester, find.text('返回编辑'));
    expect(store.sources.single.bookSourceUrl, _source.bookSourceUrl);
    await _tap(tester, find.text('保存'));
    await _tap(tester, find.text('另存'));
    expect(store.sources.map((s) => s.bookSourceUrl), [
      _source.bookSourceUrl,
      'https://other.test',
    ]);
  });

  testWidgets('超出范围的 JSON 数值保留原文，修正后可正常格式化及保存', (tester) async {
    await _open(tester);
    await _tap(tester, _tab('JSON'));
    final json = _key('source-json');
    const raw =
        '{"bookSourceName":"山海","bookSourceUrl":"https://shanhai.test",'
        '"extra":{"coefficients":[-1e400,1e400]}}';
    await tester.enterText(json, raw);
    for (final action in [
      find.text('校验并格式化'),
      _tab('基本'),
      find.byTooltip('调试书源'),
      find.text('保存'),
    ]) {
      await _tap(tester, action);
      expect(find.textContaining('JSON 数值超出'), findsOneWidget);
      expect(tester.widget<TextField>(json).controller!.text, raw);
      expect(store.sources, isEmpty);
      expect(tester.takeException(), isNull);
    }
    await tester.enterText(json, raw.replaceAll('1e400', '1e20'));
    await _tap(tester, find.text('校验并格式化'));
    expect(find.textContaining('JSON 数值超出'), findsNothing);
    await _tap(tester, find.text('保存'));
    expect(store.sources.single.toJson()['extra'], {
      'coefficients': [-1e20, 1e20],
    });
  });

  testWidgets('横屏弹出键盘时表单和 JSON 输入可见，收起后保留焦点与草稿', (tester) async {
    await _open(tester, source: _source, size: const Size(740, 360));
    final name = _key('source-基本-bookSourceName');
    await tester.enterText(name, '横屏书源');
    for (final input in [name, _key('source-json')]) {
      if (input != name) {
        await _tap(tester, _tab('JSON'));
        expect(
          tester.widget<TextField>(input).controller!.text,
          contains('横屏书源'),
        );
        await tester.enterText(input, '{"bookSourceName":"编辑中"}');
      }
      final editable = find.descendant(
        of: input,
        matching: find.byType(EditableText),
      );
      for (final inset in [200.0, 235.0, 250.0, 0.0]) {
        tester.view.viewInsets = FakeViewPadding(bottom: inset);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(
          tester.widget<EditableText>(editable).focusNode.hasFocus,
          isTrue,
        );
        expect(input.hitTestable(), findsOneWidget);
        if (input != name) {
          expect(tester.getSize(input).height, greaterThanOrEqualTo(48));
          expect(
            tester.widget<TextField>(input).controller!.text,
            contains('编辑中'),
          );
        }
      }
    }
    expect(find.text('校验并格式化').hitTestable(), findsOneWidget);
  });

  testWidgets('大字窄屏切换手写 JSON、查找和键盘输入不会遮挡操作', (tester) async {
    await _open(
      tester,
      source: _source,
      size: const Size(320, 680),
      scale: 1.8,
    );
    await _lookup(tester, '替换规则', '正文', 'replaceRegex');
    tester.view.viewInsets = const FakeViewPadding(bottom: 260);
    await tester.pumpAndSettle();
    await tester.enterText(_key('source-正文-replaceRegex'), 'a##b');
    await _tap(tester, _tab('JSON'));
    expect(
      tester.widget<TextField>(_key('source-json')).controller!.text,
      contains('a##b'),
    );
    expect(find.text('保存').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
