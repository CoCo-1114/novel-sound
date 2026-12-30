import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/pages/legado_source_manager_page.dart';
import 'package:fqapp/services/app_theme.dart';
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/services/legado_source_probe.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:fqapp/services/theme_package.dart';
import 'package:fqapp/widgets/app_ui/app_ui_scope.dart';
import 'package:fqapp/widgets/legado_source_manager_ui.dart';

LegadoBookSource _source(String name, {String group = '测试'}) =>
    LegadoBookSource(
      bookSourceName: '书库$name',
      bookSourceUrl: 'https://$name.example.test',
      bookSourceGroup: group,
      searchUrl: '/search?q={{key}}',
      ruleSearch: const LegadoSearchRule(
        bookList: 'li',
        name: 'a@text',
        bookUrl: 'a@href',
      ),
    );

LegadoSourceCheckResult _result(
  LegadoBookSource source, [
  LegadoCheckIssue? issue,
]) => LegadoSourceCheckResult(
  sourceUrl: source.sourceId,
  ok: issue == null,
  issue: issue,
  elapsedMs: 42,
  stage: '目录',
  message: issue?.label ?? '',
);

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  final store = LegadoSourceStore.instance;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    store.resetForTest();
  });
  tearDown(store.resetForTest);

  testWidgets('暂停后只完成在途检测，可按待检测筛选和恢复，停止后可处理已完成项', (tester) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(supportsAnnounce: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await const LegadoCheckOptions(concurrency: 1).save();
    await store.upsertAll([_source('a'), _source('b'), _source('c')]);
    final pending = <Completer<LegadoSourceCheckResult>>[];
    await tester.pumpWidget(
      MaterialApp(
        home: LegadoSourceManagerPage(
          validator: (source) {
            pending.add(Completer<LegadoSourceCheckResult>());
            return pending.last.future;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _tap(tester, find.text('书源检测'));
    await tester.ensureVisible(find.text('按设置校验'));
    await tester.tap(find.text('按设置校验'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('停止').hitTestable(), findsOneWidget);
    expect(find.byTooltip('停止校验'), findsNothing);
    expect(find.text('停止检测'), findsNothing);
    final progress = find.byType(LinearProgressIndicator);
    final initial = tester.getSemantics(progress);
    expect(initial.label, contains('按设置校验进行中'));
    expect(initial.label, contains('已完成 0 个，共 3 个书源'));
    expect(initial.value, '0');
    await tester.tap(find.text('暂停检测'));
    pending.single.complete(
      _result(store.sources.first, LegadoCheckIssue.rule),
    );
    await tester.pumpAndSettle();
    expect(pending, hasLength(1));
    final paused = tester.getSemantics(progress);
    expect(paused.label, contains('按设置校验，已暂停派发'));
    expect(paused.label, contains('已完成 1 个，共 3 个书源'));
    expect(paused.value, '33');
    await _tap(tester, find.text('待检测 2'));
    expect(find.text('书库a'), findsNothing);
    expect(find.text('书库b'), findsOneWidget);
    await tester.tap(find.text('继续检测'));
    await tester.pump();
    expect(pending, hasLength(2));
    tester.takeAnnouncements();
    await _tap(tester, find.text('停止'));
    expect(tester.takeAnnouncements(), [
      isAccessibilityAnnouncement('按设置校验，校验已停止，保留 1 个结果'),
    ]);
    pending.last.complete(_result(store.sources[1]));
    await tester.pumpAndSettle();
    expect(store.checkResultOf(store.sources[1].sourceId), isNull);
    await _tap(tester, find.text('处理本次结果'));
    await _tap(tester, find.text('规则失效 1'));
    expect(find.text('已选 1 个'), findsOneWidget);
    expect(find.text('书库b'), findsNothing);
    await _tap(tester, find.text('禁用'));
    expect(store.enabledSources.map((s) => s.bookSourceName), ['书库b', '书库c']);
  });

  testWidgets('清理只复检当前分组规则失效项，排除网络、验证、恢复项并允许取消勾选', (tester) async {
    await store.upsertAll([
      for (final name in ['a', 'b', 'c', 'd', 'e']) _source(name),
      _source('other', group: '保留'),
    ]);
    await store.recordCheckResults({
      for (final source in store.sources)
        source: _result(source, switch (source.bookSourceName) {
          '书库d' => LegadoCheckIssue.network,
          '书库e' => LegadoCheckIssue.verification,
          _ => LegadoCheckIssue.rule,
        }),
    });
    final calls = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: LegadoSourceManagerPage(
          validator: (s) async {
            calls.add(s.bookSourceName);
            return _result(
              s,
              s.bookSourceName == '书库c' ? null : LegadoCheckIssue.rule,
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _tap(tester, find.text('测试').first);
    await _tap(tester, find.text('书源处理'));
    expect(find.text('网络或站点异常 1'), findsOneWidget);
    expect(find.text('需要登录或验证 1'), findsOneWidget);
    await _tap(tester, find.text('复检并删除失效书源'));
    expect(calls, unorderedEquals(['书库a', '书库b', '书库c']));
    expect(find.text('已选 2 / 2'), findsOneWidget);
    expect(find.byTooltip('导出所选'), findsOneWidget);
    await _tap(tester, find.widgetWithText(CheckboxListTile, '书库b'));
    expect(find.text('已选 1 / 2'), findsOneWidget);
    await _tap(tester, find.text('删除 1 个'));
    expect(store.sources.map((s) => s.bookSourceName), [
      '书库b',
      '书库c',
      '书库d',
      '书库e',
      '书库other',
    ]);
    store.resetForTest();
    await store.init();
    expect(store.sources, hasLength(5));
    expect(store.findByUrl(_source('a').sourceId), isNull);
  });

  testWidgets('深度复检期间停止，不展示删除确认也不删除已完成的失效项', (tester) async {
    await store.upsertAll([_source('a'), _source('b')]);
    await store.recordCheckResults({
      for (final source in store.sources)
        source: _result(source, LegadoCheckIssue.rule),
    });
    final late = Completer<LegadoSourceCheckResult>();
    await tester.pumpWidget(
      MaterialApp(
        home: LegadoSourceManagerPage(
          validator: (s) async => s.bookSourceName == '书库b'
              ? late.future
              : _result(s, LegadoCheckIssue.rule),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _tap(tester, find.text('书源处理'));
    await tester.ensureVisible(find.text('复检并删除失效书源'));
    await tester.tap(find.text('复检并删除失效书源'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await _tap(tester, find.text('停止'));
    late.complete(_result(store.sources.last, LegadoCheckIssue.rule));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('legado-removal-confirm')), findsNothing);
    expect(store.sources, hasLength(2));
  });

  testWidgets('重复副本可取消删除，确认后保留原站和同址不同规则', (tester) async {
    final original = _source('one');
    await store.upsertAll([
      original,
      original.copyWith(bookSourceName: '副本'),
      original.copyWith(
        bookSourceName: '同址不同规则',
        searchUrl: '/other?q={{key}}',
      ),
    ], matchByName: true);
    await tester.pumpWidget(const MaterialApp(home: LegadoSourceManagerPage()));
    await tester.pumpAndSettle();
    for (final cancel in [true, false]) {
      await _tap(tester, find.text('书源处理'));
      await _tap(tester, find.text('删除重复书源'));
      expect(find.text('已选 1 / 1'), findsOneWidget);
      expect(find.widgetWithText(CheckboxListTile, '副本'), findsOneWidget);
      await _tap(tester, cancel ? find.byTooltip('取消删除') : find.text('删除 1 个'));
      expect(store.sources, hasLength(cancel ? 3 : 2));
    }
    expect(store.sources.map((source) => source.bookSourceName), [
      '书库one',
      '同址不同规则',
    ]);
  });

  for (final (style, eink, custom) in [
    for (final style in AppThemeStyle.values) (style, false, false),
    (AppThemeStyle.expressive, true, false),
    (AppThemeStyle.classic, false, true),
  ]) {
    final name = eink
        ? '墨水屏'
        : custom
        ? '自定义'
        : style.label;
    testWidgets('$name 窄屏大字下检测与处理面板可操作', (tester) async {
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(320, 760);
      addTearDown(tester.view.reset);
      final holder = AppThemeStyleStore(missingStyle: style);
      final previous = einkModeNotifier.value;
      einkModeNotifier.value = eink;
      addTearDown(() {
        einkModeNotifier.value = previous;
        holder.dispose();
      });
      const seed = Color(0xFF9C272D);
      final package = custom
          ? ThemePackage(
              id: 'custom.check',
              name: '绯红',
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
      await store.upsertAll([_source('one'), _source('two'), _source('three')]);
      await store.recordCheckResults({
        store.sources.first: _result(store.sources.first),
        store.sources[1]: _result(store.sources[1], LegadoCheckIssue.rule),
      });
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
          home: const LegadoSourceManagerPage(),
        ),
      );
      await tester.pumpAndSettle();
      final statuses = find.byType(LegadoSourceCheckStatus);
      for (final icon in [Icons.check_circle_outline, Icons.error_outline]) {
        final symbol = find.descendant(
          of: statuses,
          matching: find.byIcon(icon),
        );
        expect(symbol, findsOneWidget);
        if (eink) expect(tester.widget<Icon>(symbol).color, Colors.black);
      }
      final surface = find.ancestor(
        of: find.text('书库one'),
        matching: find.byType(LegadoSourceManagerSurface),
      );
      final material = tester.widget<Material>(
        find.descendant(of: surface, matching: find.byType(Material)).first,
      );
      final shape = material.shape! as RoundedRectangleBorder;
      final radius = shape.borderRadius.resolve(TextDirection.ltr);
      if (custom) {
        expect(radius, BorderRadius.circular(package!.radius));
      } else if (style == AppThemeStyle.expressive && !eink) {
        expect(radius.topLeft.x, greaterThan(radius.bottomLeft.x));
      } else {
        final tokens = AppUiScope.presentationOf(
          tester.element(surface),
        ).tokens;
        expect(radius, BorderRadius.circular(tokens.panelRadius));
      }
      expect(find.byTooltip('批量校验失效源'), findsNothing);
      await _tap(tester, find.text('书源检测'));
      expect(find.text('快速检测'), findsOneWidget);
      expect(find.text('标准检测'), findsOneWidget);
      expect(find.text('深度检测'), findsOneWidget);
      Navigator.of(tester.element(find.text('快速检测'))).pop();
      await tester.pumpAndSettle();
      await _tap(tester, find.text('书源处理'));
      await _tap(tester, find.text('暂无检测记录 1'));
      expect(find.text('已选 1 个'), findsOneWidget);
      expect(find.text('书库three'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
