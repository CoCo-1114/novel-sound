import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_3_expressive/material_3_expressive.dart';
import 'package:material_ui/material_ui.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/app_theme.dart';
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/services/legado_source_probe.dart';
import 'package:fqapp/services/theme_package.dart';
import 'package:fqapp/widgets/app_ui/app_ui_scope.dart';
import 'package:fqapp/widgets/home/home_sheet.dart';
import 'package:fqapp/widgets/legado_source_actions.dart';
import 'package:fqapp/widgets/theme_backdrop.dart';

LegadoBookSource _source(
  int index, {
  bool enabled = true,
  bool searchable = true,
}) => LegadoBookSource(
  bookSourceName: '书库$index',
  bookSourceUrl: 'https://source$index.example.test',
  enabled: enabled,
  searchUrl: searchable ? '/search?q={{key}}' : '',
  ruleSearch: searchable
      ? const LegadoSearchRule(
          bookList: 'li',
          name: 'a@text',
          bookUrl: 'a@href',
        )
      : const LegadoSearchRule(),
);

Map<LegadoProcessAction, List<LegadoBookSource>> _groups(
  List<LegadoBookSource> sources,
) => {for (final action in LegadoProcessAction.values) action: sources};

Future<void> _mount(
  WidgetTester tester, {
  AppThemeStyle style = AppThemeStyle.archive,
  Brightness brightness = Brightness.light,
  Size size = const Size(400, 800),
  double textScale = 1,
  bool eink = false,
  ThemePackage? package,
  List<LegadoBookSource>? sources,
  LegadoCheckOptions saved = const LegadoCheckOptions(),
  bool batch = false,
  ValueChanged<LegadoCheckMode?>? onMode,
  ValueChanged<LegadoProcessAction?>? onProcess,
  ValueChanged<List<LegadoBookSource>?>? onRemoval,
  Future<void> Function(List<LegadoBookSource>)? export,
  String Function(LegadoBookSource)? description,
}) async {
  tester.view
    ..devicePixelRatio = 1
    ..physicalSize = size;
  addTearDown(tester.view.reset);
  final selected = sources ?? [_source(1), _source(2)];
  final store = AppThemeStyleStore(missingStyle: style);
  addTearDown(store.dispose);
  einkModeNotifier.value = eink;
  await tester.pumpWidget(
    AppUiScope(
      store: store,
      child: MaterialApp(
        theme: AppTheme.createTheme(
          brightness,
          style: style,
          einkMode: eink,
          package: package,
        ),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: Scaffold(
          body: Builder(
            builder: (context) => Column(
              children: [
                TextButton(
                  key: const Key('open-modes'),
                  onPressed: () async {
                    final picked = await showLegadoCheckModes(
                      context,
                      selected,
                      saved,
                    );
                    onMode?.call(picked);
                  },
                  child: const Text('检测'),
                ),
                TextButton(
                  key: const Key('open-process'),
                  onPressed: () async {
                    final picked = await showLegadoSourceActions(
                      context,
                      groups: _groups(selected),
                      batch: batch,
                    );
                    onProcess?.call(picked);
                  },
                  child: const Text('处理'),
                ),
                TextButton(
                  key: const Key('open-removal'),
                  onPressed: () async {
                    final picked = await reviewLegadoRemoval(
                      context,
                      title: '确认重复副本',
                      sources: selected,
                      description:
                          description ?? (source) => source.bookSourceUrl,
                      export: export ?? (_) async {},
                    );
                    onRemoval?.call(picked);
                  },
                  child: const Text('审阅'),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

Future<void> _open(WidgetTester tester, String key) async {
  await tester.tap(find.byKey(Key(key)));
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  setUp(() {
    einkModeNotifier.value = false;
    oledModeNotifier.value = false;
  });
  tearDown(() {
    einkModeNotifier.value = false;
    oledModeNotifier.value = false;
  });

  testWidgets('检测面板展示实际自定义步骤与含禁用范围，选择结果保持不变', (tester) async {
    final picked = <LegadoCheckMode?>[];
    await _mount(
      tester,
      size: const Size(480, 1000),
      sources: [
        _source(1),
        _source(2, enabled: false),
        _source(3, searchable: false),
      ],
      saved: const LegadoCheckOptions(
        steps: {LegadoCheckStep.domain, LegadoCheckStep.content},
        concurrency: 3,
        timeout: Duration(seconds: 42),
      ),
      onMode: picked.add,
    );
    await _open(tester, 'open-modes');
    expect(find.byType(HomeSheetFrame), findsOneWidget);
    expect(find.byTooltip('关闭书源检测'), findsOneWidget);
    expect(find.textContaining('同一主机最多同时检测 2 个'), findsOneWidget);
    final quick = tester.widget<ListTile>(
      find.byKey(const ValueKey('legado-check-mode-quick')),
    );
    final standard = tester.widget<ListTile>(
      find.byKey(const ValueKey('legado-check-mode-standard')),
    );
    final deep = tester.widget<ListTile>(
      find.byKey(const ValueKey('legado-check-mode-deep')),
    );
    final custom = tester.widget<ListTile>(
      find.byKey(const ValueKey('legado-check-mode-custom')),
    );
    expect((quick.subtitle! as Text).data, contains('仅已启用'));
    expect((quick.subtitle! as Text).data, contains('符合范围 1 个'));
    expect((standard.subtitle! as Text).data, contains('包含已禁用'));
    expect((standard.subtitle! as Text).data, contains('符合范围 2 个'));
    expect((deep.subtitle! as Text).data, contains('符合范围 3 个'));
    expect((custom.subtitle! as Text).data, contains('检测步骤 域名、正文'));
    expect((custom.subtitle! as Text).data, contains('并发 3'));
    expect((custom.subtitle! as Text).data, contains('单源超时 42 秒'));
    await _tap(tester, find.byKey(const ValueKey('legado-check-mode-custom')));
    expect(picked, [LegadoCheckMode.custom]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('处理面板只强调危险动作，正文保持正常颜色，状态选择回传原枚举', (tester) async {
    final picked = <LegadoProcessAction?>[];
    await _mount(tester, onProcess: picked.add);
    await _open(tester, 'open-process');
    final row = tester.widget<ListTile>(
      find.byKey(const ValueKey('legado-process-remove')),
    );
    final colors = Theme.of(
      tester.element(find.byType(HomeSheetFrame)),
    ).colorScheme;
    expect(row.textColor, isNull);
    expect((row.title! as Text).style?.color, colors.error);
    expect((row.subtitle! as Text).style?.color, isNull);
    expect((row.trailing! as Text).style?.color, isNull);
    await _tap(tester, find.byKey(const ValueKey('legado-process-network')));
    expect(picked, [LegadoProcessAction.network]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('处理本次结果不显示重复清理，关闭面板不返回操作', (tester) async {
    final picked = <LegadoProcessAction?>[];
    await _mount(tester, batch: true, onProcess: picked.add);
    await _open(tester, 'open-process');
    expect(find.text('删除重复书源'), findsNothing);
    expect(find.textContaining('本次已检测 2 个'), findsOneWidget);
    await tester.tap(find.byTooltip('关闭书源处理'));
    await tester.pumpAndSettle();
    expect(picked, [null]);
  });

  testWidgets('删除确认固定数量与操作区，选择和导出不会误触删除', (tester) async {
    final sources = [_source(1), _source(2)];
    final picked = <List<LegadoBookSource>?>[];
    final exports = <List<LegadoBookSource>>[];
    final exporting = Completer<void>();
    await _mount(
      tester,
      sources: sources,
      onRemoval: picked.add,
      export: (selected) {
        exports.add(selected);
        return exporting.future;
      },
    );
    await _open(tester, 'open-removal');
    expect(find.text('已选 2 / 2'), findsOneWidget);
    await _tap(tester, find.widgetWithText(CheckboxListTile, '书库2'));
    expect(find.text('已选 1 / 2'), findsOneWidget);
    expect(find.text('删除 1 个'), findsOneWidget);
    final count = find
        .ancestor(
          of: find.byKey(const Key('legado-removal-count')),
          matching: find.byType(Semantics),
        )
        .first;
    expect(tester.widget<Semantics>(count).properties.liveRegion, isTrue);
    await tester.tap(find.byTooltip('导出所选'));
    await tester.pump();
    expect(exports.single, [sources.first]);
    expect(picked, isEmpty);
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('legado-removal-confirm')))
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<IconButton>(
            find.byKey(const Key('legado-removal-toggle-all')),
          )
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<CheckboxListTile>(
            find.widgetWithText(CheckboxListTile, '书库1'),
          )
          .onChanged,
      isNull,
    );
    exporting.complete();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('legado-removal-confirm')));
    await tester.pumpAndSettle();
    expect(picked.single, [sources.first]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('全选清空与取消保留明确边界，空选择不能导出或删除', (tester) async {
    final picked = <List<LegadoBookSource>?>[];
    await _mount(tester, onRemoval: picked.add);
    await _open(tester, 'open-removal');
    await tester.tap(find.byTooltip('清空选择'));
    await tester.pump();
    expect(find.text('已选 0 / 2'), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('legado-removal-confirm')))
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<IconButton>(find.byKey(const Key('legado-removal-export')))
          .onPressed,
      isNull,
    );
    await tester.tap(find.byTooltip('全选'));
    await tester.pump();
    expect(find.text('删除 2 个'), findsOneWidget);
    await tester.tap(find.byTooltip('取消删除'));
    await tester.pumpAndSettle();
    expect(picked, [null]);
  });

  testWidgets('四千候选懒加载，滚动后计数、取消和删除仍固定可操作', (tester) async {
    var descriptions = 0;
    await _mount(
      tester,
      sources: List.generate(4000, _source),
      description: (source) {
        descriptions++;
        return source.bookSourceUrl;
      },
      onRemoval: (_) {},
    );
    await _open(tester, 'open-removal');
    expect(descriptions, lessThan(50));
    expect(find.byType(CheckboxListTile).evaluate().length, lessThan(50));
    final before = tester.getRect(
      find.byKey(const Key('legado-removal-confirm')),
    );
    await tester.drag(
      find.byKey(const Key('legado-removal-list')),
      const Offset(0, -1600),
    );
    await tester.pumpAndSettle();
    expect(
      tester.getRect(find.byKey(const Key('legado-removal-confirm'))),
      before,
    );
    expect(find.text('已选 4000 / 4000').hitTestable(), findsOneWidget);
    expect(find.byTooltip('取消删除').hitTestable(), findsOneWidget);
    expect(
      find.byKey(const Key('legado-removal-confirm')).hitTestable(),
      findsOneWidget,
    );
    expect(descriptions, lessThan(100));
    expect(tester.takeException(), isNull);
  });

  for (final style in AppThemeStyle.values) {
    testWidgets('${style.label} 窄屏大字下三个弹层均复用主题与关闭语义', (tester) async {
      await _mount(
        tester,
        style: style,
        brightness: style.index.isEven ? Brightness.light : Brightness.dark,
        size: const Size(320, 740),
        textScale: 2,
        onMode: (_) {},
        onProcess: (_) {},
        onRemoval: (_) {},
      );
      final semantics = tester.ensureSemantics();
      try {
        for (final panel in ['modes', 'process', 'removal']) {
          await _open(tester, 'open-$panel');
          expect(find.byType(HomeSheetFrame), findsOneWidget);
          final frame = tester.widget<HomeSheetFrame>(
            find.byType(HomeSheetFrame),
          );
          final title = tester.getSemantics(find.text(frame.title));
          expect(title.flagsCollection.isHeader, isTrue);
          expect(title.flagsCollection.namesRoute, isTrue);
          expect(
            find.byTooltip(frame.closeTooltip).hitTestable(),
            findsOneWidget,
          );
          expect(tester.takeException(), isNull);
          await tester.tap(find.byTooltip(frame.closeTooltip));
          await tester.pumpAndSettle();
        }
      } finally {
        semantics.dispose();
      }
    });
  }

  testWidgets('Expressive 宽屏的三个弹层均使用侧栏', (tester) async {
    await _mount(
      tester,
      style: AppThemeStyle.expressive,
      size: const Size(1024, 800),
      textScale: 1.6,
      onMode: (_) {},
      onProcess: (_) {},
      onRemoval: (_) {},
    );
    for (final panel in ['modes', 'process', 'removal']) {
      await _open(tester, 'open-$panel');
      expect(find.byType(M3ESideSheet), findsOneWidget);
      expect(find.byType(BottomSheet), findsNothing);
      final close = panel == 'modes'
          ? '关闭书源检测'
          : panel == 'process'
          ? '关闭书源处理'
          : '取消删除';
      final closeButton = find.byWidgetPredicate(
        (widget) => widget is M3EIconButton && widget.semanticLabel == close,
      );
      expect(closeButton.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(closeButton);
      await tester.pumpAndSettle();
    }
  });

  testWidgets('自定义 panel 配置与圆角贯穿三个面板', (tester) async {
    final presentation = const ThemePresentation(
      containers: ThemeContainersSpec(
        panel: ThemeContainerBackgroundSpec(opacity: .7),
      ),
    );
    final package = ThemePackage(
      id: 'test.legado.panels',
      name: '自定义面板',
      baseStyle: AppThemeStyle.expressive,
      light: ThemeColors.fromSeed(
        seed: const Color(0xFF3E6A72),
        brightness: Brightness.light,
      ),
      dark: ThemeColors.fromSeed(
        seed: const Color(0xFF3E6A72),
        brightness: Brightness.dark,
      ),
      radius: 14,
      extensions: presentation.mergeExtensions({}),
    );
    await _mount(
      tester,
      style: AppThemeStyle.expressive,
      package: package,
      size: const Size(1024, 800),
      onMode: (_) {},
      onProcess: (_) {},
      onRemoval: (_) {},
    );
    for (final panel in ['modes', 'process', 'removal']) {
      await _open(tester, 'open-$panel');
      final surface = find.byWidgetPredicate(
        (widget) => widget is ThemeContainerSurface && widget.slot == 'panel',
      );
      expect(surface, findsOneWidget);
      expect(
        ThemeContainerSurface.activeSpecOf(
          tester.element(surface),
          'panel',
        )?.opacity,
        .7,
      );
      final sheet = tester.widget<BottomSheet>(find.byType(BottomSheet));
      expect(sheet.backgroundColor, Colors.transparent);
      expect(
        (sheet.shape! as RoundedRectangleBorder).borderRadius,
        const BorderRadius.vertical(top: Radius.circular(14)),
      );
      final frame = tester.widget<HomeSheetFrame>(find.byType(HomeSheetFrame));
      await tester.tap(find.byTooltip(frame.closeTooltip));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('墨水屏删除按钮与选中控件使用黑白配色', (tester) async {
    await _mount(tester, eink: true, onRemoval: (_) {});
    await _open(tester, 'open-removal');
    final button = tester.widget<FilledButton>(
      find.byKey(const Key('legado-removal-confirm')),
    );
    expect(button.style!.backgroundColor!.resolve({}), Colors.black);
    expect(button.style!.foregroundColor!.resolve({}), Colors.white);
    final colors = Theme.of(
      tester.element(find.byType(CheckboxListTile).first),
    ).colorScheme;
    expect(colors.primary, Colors.black);
    expect(colors.onPrimary, Colors.white);
    expect(find.byType(M3ESideSheet), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('窄矮窗口三倍字号和四位数数量下仍可滚动并操作', (tester) async {
    await _mount(
      tester,
      size: const Size(320, 240),
      textScale: 3,
      sources: List.generate(4000, _source),
    );
    await _open(tester, 'open-removal');
    expect(find.byTooltip('取消删除').hitTestable(), findsOneWidget);
    expect(find.text('删除 4000 个').hitTestable(), findsOneWidget);
    final list = find.byKey(const Key('legado-removal-list'));
    expect(tester.getSize(list).height, greaterThan(40));
    await tester.drag(list, const Offset(0, -250));
    await tester.pumpAndSettle();
    expect(find.text('删除 4000 个').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('超矮横屏双倍字号保留固定取消与确认，数量可播报', (tester) async {
    await _mount(
      tester,
      size: const Size(568, 240),
      textScale: 2,
      onRemoval: (_) {},
    );
    final semantics = tester.ensureSemantics();
    try {
      await _open(tester, 'open-removal');
      expect(find.byTooltip('取消删除').hitTestable(), findsOneWidget);
      final confirm = find.byKey(const Key('legado-removal-confirm'));
      expect(confirm.hitTestable(), findsOneWidget);
      expect(find.text('删除 2 个'), findsOneWidget);
      final status = tester.getSemantics(
        find.byKey(const Key('legado-removal-confirm-status')),
      );
      expect(status.value, '已选 2 / 2');
      expect(status.flagsCollection.isLiveRegion, isTrue);
      expect(tester.takeException(), isNull);
    } finally {
      semantics.dispose();
    }
  });
}
