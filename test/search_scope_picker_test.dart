import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/search_scope.dart';
import 'package:fqapp/services/search_scope_store.dart';
import 'package:fqapp/widgets/search/search_scope_picker.dart';

const _sources = [
  SearchScopeSource(id: 'fanqie', name: 'FQ', groups: ['内置']),
  SearchScopeSource(id: 'shuqi', name: 'SQ', groups: ['内置']),
  SearchScopeSource(
    id: 'legado:a',
    name: '甲书源',
    domain: 'alpha.test',
    groups: ['精品'],
  ),
  SearchScopeSource(
    id: 'legado:b',
    name: '乙书源',
    domain: 'beta.test',
    groups: ['精品'],
  ),
  SearchScopeSource(id: 'plugin:official', name: '官方 ZIP', groups: ['ZIP 插件']),
];

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<void> open(
    WidgetTester tester, {
    SearchScope current = const SearchScope.fanqie(),
    List<SearchScopeSource> sources = _sources,
    ValueChanged<SearchScope?>? onResult,
    SearchScopeStore? store,
    Brightness brightness = Brightness.light,
    double scale = 1,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(brightness: brightness),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                final result = await showSearchScopePicker(
                  context,
                  current: current,
                  sources: sources,
                  store: store ?? SearchScopeStore(),
                );
                onResult?.call(result);
              },
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
  }

  testWidgets('内置来源使用缩写，中文原名和小写缩写都能筛选到同一来源', (tester) async {
    await open(tester);
    for (final (id, name, code) in [
      ('fanqie', '番茄', 'FQ'),
      ('shuqi', '书旗', 'SQ'),
    ]) {
      expect(find.widgetWithText(ChoiceChip, code), findsOneWidget);
      for (final query in [name, code.toLowerCase()]) {
        await tester.enterText(
          find.byKey(const Key('search-scope-query')),
          query,
        );
        await tester.pumpAndSettle();
        final row = find.byKey(ValueKey('search-scope-source:$id'));
        expect(
          find.descendant(of: row, matching: find.text(code)),
          findsOneWidget,
        );
        expect(
          find.descendant(of: row, matching: find.text(name)),
          findsNothing,
        );
      }
    }
  });

  test('旧的单来源记录显示缩写，保留原 ID 和用户自定名称', () {
    for (final (id, name, code) in [
      ('fanqie', '番茄', 'FQ'),
      ('shuqi', '书旗', 'SQ'),
    ]) {
      final source = SearchScope.fromJson({'kind': id, 'label': name});
      expect(source.displayLabel, code);
      expect(source.ids, {id});
      final saved = SearchScope.fromJson({
        'kind': 'selection',
        'ids': [id],
        'label': name,
      });
      expect(saved.displayLabel, code);
      expect(saved.toJson()['label'], name);
      expect(SearchScope.selection(ids: {id}, label: '常用').displayLabel, '常用');
      expect(
        SearchScope.selection(ids: {'legado:test'}, label: name).displayLabel,
        name,
      );
    }
  });

  testWidgets('快捷范围直接返回，不额外要求确认也不写入默认源', (tester) async {
    SearchScope? result;
    await open(tester, onResult: (value) => result = value);
    await tester.tap(find.widgetWithText(ChoiceChip, '聚合搜索'));
    await tester.pumpAndSettle();
    expect(result, const SearchScope.all());
    expect(await SearchScopeStore.instance.load(), isNull);
  });

  testWidgets('查找域名后全选只选筛选结果，包含官方插件独立身份', (tester) async {
    SearchScope? result;
    await open(
      tester,
      current: const SearchScope.selection(ids: {}, label: '空'),
      onResult: (v) => result = v,
    );
    await tester.enterText(
      find.byKey(const Key('search-scope-query')),
      'alpha',
    );
    await tester.pumpAndSettle();
    expect(find.text('甲书源'), findsOneWidget);
    expect(find.text('乙书源'), findsNothing);
    await tester.tap(find.text('全选当前'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('search-scope-confirm')));
    await tester.pumpAndSettle();
    expect(result!.ids, {'legado:a'});
  });

  testWidgets('来源消失不扩大搜索范围，仍返回原 ID', (tester) async {
    SearchScope? result;
    await open(
      tester,
      current: const SearchScope.selection(ids: {'legado:removed'}, label: '旧'),
      onResult: (v) => result = v,
    );
    expect(find.textContaining('不会扩大范围'), findsOneWidget);
    await tester.tap(find.byKey(const Key('search-scope-confirm')));
    await tester.pumpAndSettle();
    expect(result!.kind, SearchScopeKind.selection);
    expect(result!.ids, {'legado:removed'});
  });

  testWidgets('搜索分组可多选，反选仅影响当前可见来源', (tester) async {
    SearchScope? result;
    await open(
      tester,
      current: const SearchScope.selection(ids: {}, label: '空'),
      onResult: (v) => result = v,
    );
    await tester.enterText(find.byKey(const Key('search-scope-query')), '精品');
    await tester.pumpAndSettle();
    await tester.tap(find.text('全选当前'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('search-scope-source:legado:b')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('search-scope-confirm')));
    await tester.pumpAndSettle();
    expect(result!.ids, {'legado:a'});
  });

  testWidgets('移除不可用选择只清理失效来源，不影响仍可用的选择', (tester) async {
    SearchScope? result;
    await open(
      tester,
      current: const SearchScope.selection(
        ids: {'legado:a', 'legado:removed'},
        label: '旧组合',
      ),
      onResult: (value) => result = value,
    );
    await tester.tap(find.text('移除不可用来源'));
    await tester.pumpAndSettle();
    expect(find.textContaining('不会扩大范围'), findsNothing);
    await tester.tap(find.byKey(const Key('search-scope-confirm')));
    await tester.pumpAndSettle();
    expect(result!.ids, {'legado:a'});
    expect(result!.label, '甲书源');
  });

  testWidgets('常用来源支持持久化与取消，不会改变当前搜索范围', (tester) async {
    final store = SearchScopeStore();
    await open(tester, store: store);
    await tester.enterText(
      find.byKey(const Key('search-scope-query')),
      'alpha',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('设为常用 甲书源'));
    await tester.pumpAndSettle();
    expect((await store.preferences()).pinnedIds, {'legado:a'});
    await tester.enterText(find.byKey(const Key('search-scope-query')), '');
    await tester.tap(find.text('常用来源'));
    await tester.pumpAndSettle();
    expect(find.text('甲书源'), findsOneWidget);
    expect(find.text('乙书源'), findsNothing);
    await tester.tap(find.byTooltip('取消常用 甲书源'));
    await tester.pumpAndSettle();
    expect((await SearchScopeStore().preferences()).pinnedIds, isEmpty);
    expect(await store.load(), isNull);
    expect(find.text('没有符合条件的可搜索来源'), findsOneWidget);
  });

  testWidgets('保存并选择组合保留名称，关闭弹窗后仍可继续确认范围', (tester) async {
    final store = SearchScopeStore();
    SearchScope? result;
    await open(
      tester,
      current: const SearchScope.selection(ids: {'legado:a'}, label: '甲书源'),
      store: store,
      onResult: (value) => result = value,
    );
    await tester.tap(find.text('保存组合'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, '常读书源');
    await tester.tap(find.widgetWithText(TextButton, '保存'));
    await tester.pumpAndSettle();
    expect(find.text('常读书源'), findsOneWidget);
    expect((await store.preferences()).combinations.single.label, '常读书源');
    await tester.tap(find.text('常读书源'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('search-scope-confirm')));
    await tester.pumpAndSettle();
    expect(result!.ids, {'legado:a'});
    expect(result!.label, '常读书源');
    expect(tester.takeException(), isNull);
  });

  testWidgets('上千来源虚拟化，不一次构建所有行', (tester) async {
    await open(
      tester,
      sources: [
        for (var i = 0; i < 4000; i++)
          SearchScopeSource(id: 'legado:$i', name: '书源$i'),
      ],
      onResult: (_) {},
    );
    expect(find.byType(ListTile).evaluate().length, lessThan(20));
    final lastRow = find.byKey(
      const ValueKey('search-scope-source:legado:3999'),
    );
    expect(lastRow, findsNothing);
    await tester.enterText(
      find.byKey(const Key('search-scope-query')),
      '书源3999',
    );
    await tester.pumpAndSettle();
    expect(lastRow, findsOneWidget);
    expect(
      find.descendant(of: lastRow, matching: find.text('书源3999')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  for (final brightness in Brightness.values) {
    testWidgets('320 窄屏与双倍字号 ${brightness.name} 无溢出', (tester) async {
      tester.view.physicalSize = const Size(320, 740);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await open(tester, brightness: brightness, scale: 2, onResult: (_) {});
      expect(find.byKey(const Key('search-scope-confirm')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.enterText(
        find.byKey(const Key('search-scope-query')),
        'alpha',
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }
}
