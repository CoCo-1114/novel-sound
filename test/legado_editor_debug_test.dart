import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/pages/legado_source_debug_page.dart';
import 'package:fqapp/services/app_theme.dart';
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/services/legado_source_probe.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:fqapp/services/theme_package.dart';
import 'package:fqapp/widgets/app_ui/app_ui_scope.dart';
import 'package:fqapp/widgets/legado_source_manager_ui.dart';

const _source = LegadoBookSource(
  bookSourceName: '山河书库',
  bookSourceUrl: 'https://debug.example.test',
  searchUrl: '/search?q={{key}}',
  ruleSearch: LegadoSearchRule(bookList: 'a', name: 'text', bookUrl: 'href'),
  ruleBookInfo: LegadoBookInfoRule(name: 'h1@text'),
  ruleContent: LegadoContentRule(content: 'p@text'),
);

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
  });
  tearDown(() {
    LegadoSourceStore.instance.resetForTest();
  });

  testWidgets('从编辑分区进入对应调试起点，页面加载不产生请求', (tester) async {
    var calls = 0;
    await http.runWithClient(
      () async {
        for (final step in LegadoCheckStep.values) {
          await tester.pumpWidget(
            MaterialApp(
              home: LegadoSourceDebugPage(
                key: ValueKey(step),
                source: _source,
                initialStep: step,
              ),
            ),
          );
          await tester.pumpAndSettle();
          final entry = find.byKey(ValueKey('legado-debug-entry-${step.name}'));
          expect(tester.widget<ChoiceChip>(entry).selected, isTrue);
          expect(find.text('开始调试').hitTestable(), findsOneWidget);
        }
      },
      () => MockClient((_) async {
        calls++;
        return http.Response('', 200);
      }),
    );
    expect(calls, 0);
  });

  testWidgets('地址起点空输入只展示字段错误，改输入后恢复', (tester) async {
    var calls = 0;
    await http.runWithClient(
      () async {
        await tester.pumpWidget(
          const MaterialApp(
            home: LegadoSourceDebugPage(
              source: _source,
              initialStep: LegadoCheckStep.content,
            ),
          ),
        );
        await _tap(tester, find.text('开始调试'));
        expect(
          tester
              .widget<TextField>(find.byType(TextField))
              .decoration!
              .errorText,
          '请输入正文地址',
        );
        await tester.enterText(
          find.byType(TextField),
          'https://debug.example.test/chapter',
        );
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<TextField>(find.byType(TextField))
              .decoration!
              .errorText,
          isNull,
        );
      },
      () => MockClient((_) async {
        calls++;
        return http.Response('', 200);
      }),
    );
    expect(calls, 0);
  });

  testWidgets('直接调试正文并返回编辑，不保存或修改安装的书源', (tester) async {
    await LegadoSourceStore.instance.upsertAll([_source]);
    final original = LegadoSourceStore.instance.sources.single;
    final edited = <LegadoCheckStep>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => LegadoSourceDebugPage(
                    source: _source,
                    initialStep: LegadoCheckStep.content,
                    onEditStep: edited.add,
                  ),
                ),
              ),
              child: const Text('打开调试'),
            ),
          ),
        ),
      ),
    );
    await _tap(tester, find.text('打开调试'));
    await tester.enterText(
      find.byType(TextField),
      'https://debug.example.test/chapter',
    );
    final paths = <String>[];
    await http.runWithClient(
      () => _tap(tester, find.text('开始调试')),
      () => MockClient((request) async {
        paths.add(request.url.path);
        return http.Response.bytes(utf8.encode('<p>山高水长。</p>'), 200);
      }),
    );
    expect(paths, ['/chapter']);
    expect(find.textContaining('通过 1 步'), findsOneWidget);
    expect(find.textContaining('山高水长。'), findsOneWidget);
    await _tap(tester, find.byKey(const Key('legado-debug-edit-result')));
    expect(edited, [LegadoCheckStep.content]);
    expect(find.byType(LegadoSourceDebugPage), findsNothing);
    expect(
      identical(LegadoSourceStore.instance.sources.single, original),
      isTrue,
    );
    expect(LegadoSourceStore.instance.checkResultOf(_source.sourceId), isNull);
  });

  testWidgets('后续目录报错时返回目录分区，保留逐步请求日志', (tester) async {
    LegadoCheckStep? edited;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => LegadoSourceDebugPage(
                    source: _source,
                    onEditStep: (step) => edited = step,
                  ),
                ),
              ),
              child: const Text('打开调试'),
            ),
          ),
        ),
      ),
    );
    await _tap(tester, find.text('打开调试'));
    await http.runWithClient(
      () => _tap(tester, find.text('开始调试')),
      () => MockClient(
        (request) async => http.Response.bytes(
          utf8.encode(
            request.url.path == '/search'
                ? '<a href="/book">山河</a>'
                : '<h1>山河</h1>',
          ),
          200,
        ),
      ),
    );
    expect(find.textContaining('搜索目录失败 ·'), findsOneWidget);
    expect(find.textContaining('通过 · 搜索详情'), findsOneWidget);
    await _tap(tester, find.byKey(const Key('legado-debug-edit-result')));
    expect(edited, LegadoCheckStep.toc);
    expect(find.text('打开调试'), findsOneWidget);
  });

  for (final (style, eink, custom) in [
    for (final style in AppThemeStyle.values) (style, false, false),
    (AppThemeStyle.expressive, true, false),
    (AppThemeStyle.classic, false, true),
  ]) {
    final label = eink
        ? '墨水屏'
        : custom
        ? '自定义'
        : style.label;
    testWidgets('$label 窄屏大字下入口、停止位置与规则编辑操作可达', (tester) async {
      tester.view
        ..physicalSize = const Size(320, 740)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final previous = einkModeNotifier.value;
      einkModeNotifier.value = eink;
      final holder = AppThemeStyleStore(missingStyle: style);
      addTearDown(() {
        einkModeNotifier.value = previous;
        holder.dispose();
      });
      const seed = Color(0xFF603A70);
      final package = custom
          ? ThemePackage(
              id: 'custom.editor.debug',
              name: '紫色',
              baseStyle: style,
              light: ThemeColors.fromSeed(
                seed: seed,
                brightness: Brightness.light,
              ),
              dark: ThemeColors.fromSeed(
                seed: seed,
                brightness: Brightness.dark,
              ),
              radius: 9,
            )
          : null;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.createTheme(
            style.index.isEven ? Brightness.light : Brightness.dark,
            style: style,
            einkMode: eink,
            package: package,
          ),
          builder: (context, child) => AppUiScope(
            store: holder,
            child: MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: const TextScaler.linear(1.6)),
              child: child!,
            ),
          ),
          home: const LegadoSourceDebugPage(source: _source),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('开始调试').hitTestable(), findsOneWidget);
      await _tap(
        tester,
        find.byKey(const ValueKey('legado-debug-entry-content')),
      );
      final input = find.byType(TextField);
      await tester.ensureVisible(input);
      await tester.enterText(input, 'https://debug.example.test/chapter');
      tester.view.viewInsets = const FakeViewPadding(bottom: 200);
      await tester.pumpAndSettle();
      final run = find.byKey(const Key('legado-debug-run'));
      expect(tester.getBottomRight(run).dy, lessThanOrEqualTo(540));

      await http.runWithClient(
        () => _tap(tester, find.text('开始调试')),
        () => MockClient(
          (_) async => http.Response.bytes(utf8.encode('<p>山高水长。</p>'), 200),
        ),
      );
      expect(find.text('开始调试').hitTestable(), findsOneWidget);
      expect(find.byType(LegadoSourceManagerSurface), findsWidgets);
      expect(find.textContaining('通过 1 步'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
