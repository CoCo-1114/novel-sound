import 'dart:collection';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/app_style_tokens.dart';
import 'package:fqapp/services/app_theme.dart';
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/services/theme_package.dart';
import 'package:fqapp/widgets/legado_check_progress.dart';
import 'package:fqapp/widgets/legado_source_manager_ui.dart';
import 'package:fqapp/widgets/theme_backdrop.dart';

LegadoBookSource _source(int id) => LegadoBookSource(
  bookSourceName: '书库$id',
  bookSourceUrl: 'https://source$id.example.test',
);

LegadoSourceCheckResult _result(
  int id, {
  bool ok = false,
  LegadoCheckIssue? issue,
  int? hits,
}) => LegadoSourceCheckResult(
  sourceUrl: _source(id).sourceId,
  ok: ok,
  elapsedMs: 20,
  issue: issue,
  searchHitCount: hits,
);

class _CountingResults
    extends MapBase<LegadoBookSource, LegadoSourceCheckResult> {
  final _data = <LegadoBookSource, LegadoSourceCheckResult>{};
  int reads = 0;

  @override
  LegadoSourceCheckResult? operator [](Object? key) => _data[key];
  @override
  void operator []=(LegadoBookSource key, LegadoSourceCheckResult value) =>
      _data[key] = value;
  @override
  void clear() => _data.clear();
  @override
  Iterable<LegadoBookSource> get keys => _data.keys;
  @override
  LegadoSourceCheckResult? remove(Object? key) => _data.remove(key);
  @override
  Iterable<LegadoSourceCheckResult> get values {
    ++reads;
    return _data.values;
  }
}

class _UnclassifiedResult extends LegadoSourceCheckResult {
  const _UnclassifiedResult()
    : super(sourceUrl: 'unknown', ok: false, elapsedMs: 20);

  @override
  LegadoCheckIssue? get issue => null;
}

Material _panelSurface(WidgetTester tester) => tester.widget<Material>(
  find
      .descendant(
        of: find.byType(LegadoSourceManagerSurface),
        matching: find.byType(Material),
      )
      .first,
);

Widget _panelPage(ThemeData theme, {bool paused = false, int completed = 3}) =>
    MaterialApp(
      theme: theme,
      home: Scaffold(
        body: LegadoCheckProgress(
          total: 10,
          completed: completed,
          running: 2,
          concurrency: 4,
          paused: paused,
          startedAt: DateTime.now(),
          results: const {},
          onTogglePause: () {},
          onFilter: (_) {},
        ),
      ),
    );

void main() {
  test('筛选区分未命中、规则失效、网络、验证、已跳过、检测中和待检测', () {
    expect(
      LegadoCheckFilter.passed.matches(_result(1, ok: true), false),
      isTrue,
    );
    expect(
      LegadoCheckFilter.missed.matches(_result(2, hits: 0), false),
      isTrue,
    );
    expect(
      LegadoCheckFilter.failed.matches(_result(2, hits: 0), false),
      isFalse,
    );
    expect(LegadoCheckFilter.failed.matches(_result(3), false), isTrue);
    expect(
      LegadoCheckFilter.network.matches(
        _result(4, issue: LegadoCheckIssue.network),
        false,
      ),
      isTrue,
    );
    expect(
      LegadoCheckFilter.failed.matches(
        _result(4, issue: LegadoCheckIssue.network),
        false,
      ),
      isFalse,
    );
    expect(
      LegadoCheckFilter.verification.matches(
        _result(5, issue: LegadoCheckIssue.verification),
        false,
      ),
      isTrue,
    );
    expect(LegadoCheckFilter.running.matches(null, true), isTrue);
    expect(LegadoCheckFilter.pending.matches(null, true), isFalse);
    expect(LegadoCheckFilter.pending.matches(null, false), isTrue);
    for (final issue in [
      LegadoCheckIssue.cancelled,
      LegadoCheckIssue.unsupported,
    ]) {
      expect(
        LegadoCheckFilter.failed.matches(_result(6, issue: issue), false),
        isFalse,
      );
      expect(
        LegadoCheckFilter.pending.matches(_result(6, issue: issue), false),
        isFalse,
      );
      expect(
        LegadoCheckFilter.skipped.matches(_result(6, issue: issue), false),
        isTrue,
      );
    }
    expect(
      LegadoCheckFilter.skipped.matches(const _UnclassifiedResult(), false),
      isTrue,
    );
    expect(LegadoCheckFilter.skipped.matches(null, false), isFalse);
    for (final result in [
      _result(1, ok: true),
      _result(2, hits: 0),
      _result(3),
      _result(4, issue: LegadoCheckIssue.network),
      _result(5, issue: LegadoCheckIssue.verification),
      _result(6, issue: LegadoCheckIssue.cancelled),
      _result(7, issue: LegadoCheckIssue.unsupported),
      const _UnclassifiedResult(),
    ]) {
      expect(
        LegadoCheckFilter.values.where(
          (filter) => filter.matches(result, false),
        ),
        hasLength(1),
      );
    }
  });

  testWidgets('实时分类计数准确，选择与清除筛选回调独立于暂停继续', (tester) async {
    final results = {
      _source(1): _result(1, ok: true),
      _source(2): _result(2),
      _source(3): _result(3, issue: LegadoCheckIssue.network),
      _source(4): _result(4, issue: LegadoCheckIssue.verification),
      _source(5): _result(5, hits: 0),
      _source(6): _result(6, issue: LegadoCheckIssue.unsupported),
      _source(7): _result(7, issue: LegadoCheckIssue.cancelled),
      _source(8): const _UnclassifiedResult(),
    };
    final filters = <LegadoCheckFilter?>[];
    var pause = 0;
    final startedAt = DateTime.now().subtract(const Duration(seconds: 65));
    Widget page({bool paused = false, LegadoCheckFilter? filter}) =>
        MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              slivers: [
                SliverToBoxAdapter(
                  child: LegadoCheckProgress(
                    total: 12,
                    completed: 8,
                    running: 2,
                    concurrency: 3,
                    paused: paused,
                    startedAt: startedAt,
                    results: results,
                    onTogglePause: () => pause++,
                    onFilter: filters.add,
                    filter: filter,
                  ),
                ),
              ],
            ),
          ),
        );
    await tester.pumpWidget(page());
    expect(find.text('已完成 8/12'), findsOneWidget);
    expect(find.text('检测中 2 · 并发上限 3'), findsOneWidget);
    expect(find.textContaining('耗时 1分'), findsOneWidget);
    for (final label in [
      '通过 1',
      '规则失效 1',
      '网络异常 1',
      '需验证 1',
      '未命中 1',
      '已跳过 3',
      '检测中 2',
      '待检测 2',
    ]) {
      expect(find.text(label), findsOneWidget);
    }
    final failed = find.byKey(const ValueKey('legado-check-filter-failed'));
    await tester.ensureVisible(failed);
    await tester.tap(failed);
    expect(filters, [LegadoCheckFilter.failed]);
    await tester.pumpWidget(page(filter: LegadoCheckFilter.failed));
    await tester.ensureVisible(failed);
    await tester.tap(failed);
    expect(filters, [LegadoCheckFilter.failed, null]);
    final skipped = find.byKey(const ValueKey('legado-check-filter-skipped'));
    await tester.ensureVisible(skipped);
    await tester.tap(skipped);
    expect(filters, [
      LegadoCheckFilter.failed,
      null,
      LegadoCheckFilter.skipped,
    ]);
    await tester.tap(find.text('暂停检测'));
    expect(pause, 1);
    await tester.pumpWidget(page(paused: true));
    expect(find.text('已暂停新任务，检测中的任务继续完成。'), findsOneWidget);
    expect(find.text('检测中 2 · 并发上限 3'), findsOneWidget);
    await tester.tap(find.text('继续检测'));
    expect(pause, 2);
    expect(find.text('停止检测'), findsNothing);
    expect(find.byKey(const Key('legado-check-stop')), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final style in AppThemeStyle.values) {
    for (final brightness in Brightness.values) {
      testWidgets('320 窄屏双倍字号 $style $brightness 保持紧凑且可操作', (tester) async {
        tester.view
          ..devicePixelRatio = 1
          ..physicalSize = const Size(320, 740);
        addTearDown(tester.view.reset);
        var resumed = false;
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.createTheme(brightness, style: style),
            home: Builder(
              builder: (context) => MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(textScaler: const TextScaler.linear(2)),
                child: Directionality(
                  textDirection: brightness == Brightness.dark
                      ? TextDirection.rtl
                      : TextDirection.ltr,
                  child: Scaffold(
                    body: CustomScrollView(
                      slivers: [
                        SliverToBoxAdapter(
                          child: LegadoCheckProgress(
                            total: 4000,
                            completed: 2500,
                            running: 6,
                            concurrency: 6,
                            paused: true,
                            startedAt: DateTime.now(),
                            results: const {},
                            onTogglePause: () => resumed = true,
                            onFilter: (_) {},
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          tester.getSize(find.byType(LegadoCheckProgress)).height,
          lessThan(600),
        );
        expect(tester.takeException(), isNull);
        await tester.tap(find.text('继续检测'));
        expect(resumed, isTrue);
        expect(find.text('停止检测'), findsNothing);
        expect(
          (_panelSurface(tester).shape! as RoundedRectangleBorder).borderRadius,
          BorderRadius.circular(AppStyleTokens.forStyle(style).panelRadius),
        );
        final pending = find.byKey(
          const ValueKey('legado-check-filter-pending'),
        );
        await tester.ensureVisible(pending);
        expect(pending.hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }
  }

  testWidgets('读屏状态仅播报暂停恢复，进度有独立的任务名称与数量', (tester) async {
    final semantics = tester.ensureSemantics();
    try {
      final theme = AppTheme.createTheme(Brightness.light);
      const statusKey = ValueKey('legado-check-run-status');
      const progressKey = ValueKey('legado-check-completion');
      await tester.pumpWidget(_panelPage(theme));
      expect(
        tester.getSemantics(find.byKey(statusKey)),
        matchesSemantics(label: '正在检测，持续派发新任务', isLiveRegion: true),
      );
      expect(
        tester.getSemantics(find.byKey(progressKey)),
        matchesSemantics(label: '书源检测进度', value: '已完成 3 个，共 10 个'),
      );
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpWidget(_panelPage(theme, completed: 4));
      expect(
        tester.getSemantics(find.byKey(statusKey)),
        matchesSemantics(label: '正在检测，持续派发新任务', isLiveRegion: true),
      );
      await tester.pumpWidget(_panelPage(theme, paused: true, completed: 4));
      expect(
        tester.getSemantics(find.byKey(statusKey)),
        matchesSemantics(label: '已暂停派发，检测中的任务继续完成', isLiveRegion: true),
      );
      expect(
        find.byWidgetPredicate(
          (widget) =>
              widget is Semantics && widget.properties.liveRegion == true,
        ),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('墨水屏面板与筛选选中态保持纯黑白', (tester) async {
    final previous = einkModeNotifier.value;
    einkModeNotifier.value = true;
    addTearDown(() => einkModeNotifier.value = previous);
    await tester.pumpWidget(
      _panelPage(
        AppTheme.createTheme(
          Brightness.light,
          style: AppThemeStyle.study,
          einkMode: true,
        ),
      ),
    );
    final chip = tester.widget<FilterChip>(
      find.byKey(const ValueKey('legado-check-filter-all')),
    );
    expect(chip.selectedColor, Colors.black);
    expect(chip.labelStyle!.color, Colors.white);
    expect(chip.side!.color, Colors.black);
    final material = _panelSurface(tester);
    expect(material.color, Colors.white);
    expect(
      (material.shape! as RoundedRectangleBorder).side.color,
      Colors.black,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('自定义主题保留面板颜色圆角和筛选强调色', (tester) async {
    const custom = ThemeColors(
      accent: Color(0xff356952),
      background: Color(0xffeef3ed),
      card: Color(0xfffafcf8),
      text: Color(0xff20372b),
      muted: Color(0xff526a5b),
    );
    final theme = custom.apply(
      AppTheme.createTheme(Brightness.light, style: AppThemeStyle.expressive),
      radius: 7,
    );
    await tester.pumpWidget(_panelPage(theme));
    final material = _panelSurface(tester);
    expect(material.color, custom.card);
    expect(
      (material.shape! as RoundedRectangleBorder).borderRadius,
      BorderRadius.circular(7),
    );
    expect(
      tester.widget<Text>(find.text('已完成 3/10')).style!.color,
      custom.accent,
    );
    expect(
      tester
          .widget<FilterChip>(
            find.byKey(const ValueKey('legado-check-filter-all')),
          )
          .selectedColor,
      custom.accent.withValues(alpha: .12),
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('检测面板读取自定义面板配置，高对比时恢复不透明底色', (tester) async {
    const presentation = ThemePresentation(
      containers: ThemeContainersSpec(
        panel: ThemeContainerBackgroundSpec(opacity: .85),
      ),
    );
    final base = AppTheme.createTheme(Brightness.light);
    final themed = base.copyWith(
      extensions: [
        ...base.extensions.values.where((e) => e is! ThemePresentation),
        presentation,
      ],
    );
    await tester.pumpWidget(_panelPage(themed));
    final surface = find.byWidgetPredicate(
      (w) => w is ThemeContainerSurface && w.slot == 'panel',
    );
    expect(surface, findsOneWidget);
    expect(_panelSurface(tester).color, Colors.transparent);
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(highContrast: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pumpAndSettle();
    expect(tester.widget<ThemeContainerSurface>(surface).enabled, isFalse);
    expect(_panelSurface(tester).color, isNot(Colors.transparent));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('四千结果每次只统计一遍，耗时刷新不重扫且同一映射更新可见', (tester) async {
    final results = _CountingResults();
    for (var index = 0; index < 4000; index++) {
      results[_source(index)] = _result(index, ok: true);
    }
    final startedAt = DateTime.now();
    Widget page() => MaterialApp(
      home: Scaffold(
        body: LegadoCheckProgress(
          total: 4001,
          completed: results.length,
          running: 0,
          concurrency: 6,
          paused: false,
          startedAt: startedAt,
          results: results,
          onTogglePause: () {},
          onFilter: (_) {},
        ),
      ),
    );
    await tester.pumpWidget(page());
    expect(results.reads, 1);
    expect(find.text('通过 4000'), findsOneWidget);
    expect(find.byType(FilterChip), findsNWidgets(9));
    await tester.pump(const Duration(seconds: 2));
    expect(results.reads, 1);
    results[_source(4000)] = _result(4000);
    await tester.pumpWidget(page());
    expect(results.reads, 2);
    expect(find.text('规则失效 1'), findsOneWidget);
    expect(find.text('待检测 0'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
