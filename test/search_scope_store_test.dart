import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/search_scope.dart';
import 'package:fqapp/services/search_scope_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const first = SearchScope.selection(
    ids: {'legado:a', 'plugin:a'},
    label: 'A',
  );
  const same = SearchScope.selection(ids: {'plugin:a', 'legado:a'}, label: 'B');

  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('搜索范围按来源身份比较，顺序与显示名不改变身份', () {
    expect(first, same);
    expect(first.hashCode, same.hashCode);
    expect(first, isNot(const SearchScope.all()));
    expect(SearchScope.fromJson(first.toJson()), first);
    expect(first.includes('legado:a'), isTrue);
    expect(first.includes('legado:b'), isFalse);
    expect(const SearchScope.all().includes('plugin:official'), isTrue);
  });

  test('无选择记录返回空值，内置和插件身份分开', () async {
    final store = SearchScopeStore();
    expect(await store.load(), isNull);
    await store.remember(const SearchScope.fanqie());
    expect(await store.load(), const SearchScope.fanqie());
    expect((await store.load())!.includes('plugin:fanqie'), isFalse);
    await store.remember(const SearchScope.shuqi());
    expect(await store.load(), const SearchScope.shuqi());
    expect((await store.preferences()).recent, [
      const SearchScope.shuqi(),
      const SearchScope.fanqie(),
    ]);
  });

  test('重建 store 仍保留自选、置顶及组合，不写首页活动源', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'fq_legado_active_source_url_v1',
      'https://home.test',
    );
    final store = SearchScopeStore();
    await store.remember(first);
    await store.pin('plugin:a', true);
    await store.saveCombination(first);
    final reloaded = SearchScopeStore();
    expect(await reloaded.load(), first);
    final state = await reloaded.preferences();
    expect(state.pinnedIds, {'plugin:a'});
    expect(state.combinations, [first]);
    expect(
      prefs.getString('fq_legado_active_source_url_v1'),
      'https://home.test',
    );
  });

  test('并行修改写入串行化，最近范围去重并保留顺序', () async {
    final store = SearchScopeStore();
    await Future.wait([
      store.remember(first),
      store.pin('legado:a', true),
      store.pin('plugin:a', true),
      store.saveCombination(first),
      store.remember(same),
    ]);
    final state = await store.preferences();
    expect(state.pinnedIds, {'legado:a', 'plugin:a'});
    expect(state.recent.length, 1);
    expect(state.recent.single.label, 'B');
    expect(state.combinations.single.label, 'A');
  });

  test('同名组合更新，移除组合不会更改当前搜索范围', () async {
    final store = SearchScopeStore();
    await store.remember(first);
    await store.saveCombination(first);
    const replacement = SearchScope.selection(ids: {'legado:b'}, label: 'A');
    await store.saveCombination(replacement);
    expect((await store.preferences()).combinations, [replacement]);
    await store.removeCombination('A');
    expect((await store.preferences()).combinations, isEmpty);
    expect(await store.load(), first);
  });

  test('旧记录只在名称和来源同时匹配时恢复组合名，移除组合后当前名称不变', () async {
    final old = {
      'kind': 'selection',
      'ids': ['fanqie'],
      'label': '番茄',
    };
    final other = {
      'kind': 'selection',
      'ids': ['shuqi'],
      'label': '书旗',
    };
    SharedPreferences.setMockInitialValues({
      'search_scope_preferences_v1': jsonEncode({
        'current': old,
        'recent': [old, other],
        'combinations': [
          old,
          {...old, 'label': '书旗'},
          {...other, 'label': '其他组合'},
        ],
      }),
    });
    final store = SearchScopeStore();
    expect((await store.load())!.displayLabel, '番茄');
    final prefs = await store.preferences();
    expect(prefs.recent.map((scope) => scope.displayLabel), ['番茄', 'SQ']);
    expect(prefs.combinations.first.displayLabel, '番茄');
    await store.removeCombination('番茄');
    expect((await SearchScopeStore().load())!.displayLabel, '番茄');
  });

  test('禁用或删除后的选择保留标识，损坏列表也不扩大为全部', () async {
    final store = SearchScopeStore();
    await store.remember(first);
    expect((await store.load())!.ids, first.ids);
    final damaged = SearchScope.fromJson({
      'kind': 'selection',
      'ids': 'broken',
    });
    expect(damaged.kind, SearchScopeKind.selection);
    expect(damaged.ids, isEmpty);
    expect(damaged.includes('fanqie'), isFalse);
    expect(
      SearchScope.fromJson({
        'kind': 'selection',
        'ids': ['legado:a', 7, 'unknown:a'],
      }).ids,
      {'legado:a'},
    );
  });

  test('损坏偏好保留受限空范围，可通过明确操作恢复', () async {
    SharedPreferences.setMockInitialValues({
      'search_scope_preferences_v1': '{bad',
    });
    final store = SearchScopeStore();
    expect((await store.load())!.kind, SearchScopeKind.selection);
    expect((await store.load())!.ids, isEmpty);
    await store.remember(const SearchScope.all());
    expect(await store.load(), const SearchScope.all());
  });

  test('无效当前类型不扩大搜索，收藏数据只接受合法来源标识', () async {
    SharedPreferences.setMockInitialValues({
      'search_scope_preferences_v1': jsonEncode({
        'current': {'kind': 'unknown'},
        'pinned': ['legado:a', 'plugin:b', 'bogus'],
      }),
    });
    final store = SearchScopeStore();
    expect((await store.load())!.ids, isEmpty);
    expect((await store.preferences()).pinnedIds, {'legado:a', 'plugin:b'});
  });

  test('跨 Zone 的并发写仍按调用顺序保存，不丢失其他更新', () async {
    final store = SearchScopeStore();
    final firstWrite = store.remember(first);
    final secondWrite = runZoned(() => store.pin('legado:b', true));
    await Future.wait([firstWrite, secondWrite]);
    expect(await store.load(), first);
    expect((await store.preferences()).pinnedIds, {'legado:b'});
  });

  test('最近只留十二个范围，不限制保存组合的数量', () async {
    final store = SearchScopeStore();
    for (var i = 0; i < 15; i++) {
      final scope = SearchScope.selection(ids: {'legado:$i'}, label: '$i');
      await store.remember(scope);
      await store.saveCombination(scope);
    }
    final state = await store.preferences();
    expect(state.recent.length, 12);
    expect(state.recent.first.ids, {'legado:14'});
    expect(state.combinations.length, 15);
  });

  test('空自选范围可保存为当前状态，但不能保存为空组合', () async {
    final store = SearchScopeStore();
    const empty = SearchScope.selection(ids: {}, label: '空');
    await store.remember(empty);
    expect(await store.load(), empty);
    await expectLater(store.saveCombination(empty), throwsFormatException);
    await store.pin('legado:a', true);
    await store.pin('legado:a', false);
    expect((await store.preferences()).pinnedIds, isEmpty);
  });
}
