import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_login_store.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:fqapp/services/secure_key_storage.dart';

const _source = LegadoBookSource(
  bookSourceUrl: 'https://books.test/path#one',
  bookSourceName: '原件',
  searchUrl: '/search?q={{key}}',
  ruleSearch: LegadoSearchRule(bookList: 'a', name: 'text', bookUrl: 'href'),
  ruleContent: LegadoContentRule(content: 'main@html'),
);

LegadoSourceCheckResult _result(
  LegadoBookSource source, {
  LegadoCheckIssue issue = LegadoCheckIssue.rule,
  bool ok = false,
  int? hits,
}) => LegadoSourceCheckResult(
  sourceUrl: source.sourceId,
  ok: ok,
  elapsedMs: 10,
  issue: issue,
  searchHitCount: hits,
  stage: '正文',
  message: '检测结果',
);

class _CountingSource extends LegadoBookSource {
  _CountingSource({
    required super.bookSourceUrl,
    required super.bookSourceName,
    super.variantName,
  });

  int encodings = 0;
  int identityReads = 0;

  @override
  String get sourceId {
    identityReads++;
    return super.sourceId;
  }

  @override
  Map<String, dynamic> toJson() {
    encodings++;
    return super.toJson();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final store = LegadoSourceStore.instance;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    store.resetForTest();
    store.testLoginForms = LegadoLoginStore(
      storage: InMemorySecureKeyStorage(),
    );
  });
  tearDown(store.resetForTest);

  Future<T> cleanupAfterQueuedWrite<T>(
    Future<void> Function() change,
    Future<T> Function() cleanup,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final entered = Completer<void>();
    final release = Completer<SharedPreferences>();
    store.preferencesProviderForTest = () {
      if (!entered.isCompleted) entered.complete();
      return release.future;
    };
    try {
      final changing = change();
      await entered.future;
      final cleaning = cleanup();
      release.complete(prefs);
      await changing;
      return await cleaning;
    } finally {
      store.preferencesProviderForTest = null;
    }
  }

  Future<List<LegadoBookSource>> installCopies() async {
    await store.upsertAll([
      _source,
      _source.copyWith(bookSourceName: '副本'),
    ], matchByName: true);
    return store.sources;
  }

  test('普通删除复用批量清理，隔离会话和活动源落盘，其他来源不受影响', () async {
    final other = _source.copyWith(
      bookSourceUrl: 'https://other.test',
      bookSourceName: '其他来源',
    );
    await store.upsertAll([_source, other]);
    await store.setActiveSource(_source.sourceId);
    await store.mergeCookiesFromHeader(_source.sourceKey, 'sid=private');
    await store.putLoginHeader(_source.sourceKey, '{"token":"private"}');
    await store.setSourceVariable(_source.sourceKey, 'private');
    await store.setSourceVariable(other.sourceKey, 'keep');
    await store.loginForms.save(_source, {'username': 'user'}, remember: true);
    await store.tocSession(_source.sourceKey);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('host_account_token', 'untouched');
    var notifications = 0;
    void changed() => notifications++;
    store.addListener(changed);
    addTearDown(() => store.removeListener(changed));

    expect(await store.removeUnchangedSources([_source, _source]), 1);
    expect(notifications, 1);
    expect(store.activeSourceUrl, isNull);
    expect(await store.getCookieHeader(_source.sourceKey), isEmpty);
    expect(await store.getLoginHeader(_source.sourceKey), isEmpty);
    expect(await store.getSourceVariable(_source.sourceKey), isEmpty);
    expect(await store.loginForms.read(_source), isNull);
    expect(await store.getSourceVariable(other.sourceKey), 'keep');
    expect(prefs.getString('host_account_token'), 'untouched');
    expect(
      prefs.containsKey('fq_legado_toc_session_v1_${_source.sourceKey}'),
      isFalse,
    );
    store.resetForTest();
    await store.init();
    expect(store.sources.single.sourceId, other.sourceId);
    expect(store.activeSourceUrl, isNull);
    expect(await store.getSourceVariable(other.sourceKey), 'keep');
  });

  test('普通删除在写队列内复核，排队中的编辑使旧选择失效', () async {
    await store.upsertAll([_source]);
    final snapshot = store.sources;
    final removed = await cleanupAfterQueuedWrite(
      () => store.setGroups([_source.sourceId], '刚修改'),
      () => store.removeUnchangedSources(snapshot),
    );
    expect(removed, 0);
    expect(store.sources.single.bookSourceGroup, '刚修改');
  });

  test('普通删除跳过删除后重新导入的同 ID 新对象', () async {
    await store.upsertAll([_source]);
    final snapshot = store.sources;
    await store.remove(_source.sourceId);
    await store.upsertAll([_source.copyWith()]);
    expect(await store.removeUnchangedSources(snapshot), 0);
    expect(store.sources, hasLength(1));
  });

  test('失败清理只删除已发布的规则失效，保留网络验证空结果及成功来源', () async {
    final sources = [
      for (var i = 0; i < 7; i++)
        _source.copyWith(bookSourceUrl: 'https://source$i.test'),
    ];
    await store.upsertAll(sources);
    final results = [
      _result(sources[0]),
      _result(sources[1], issue: LegadoCheckIssue.network),
      _result(sources[2], issue: LegadoCheckIssue.verification),
      _result(sources[3], issue: LegadoCheckIssue.unsupported),
      _result(sources[4], issue: LegadoCheckIssue.cancelled),
      _result(sources[5], hits: 0),
      _result(sources[6], ok: true),
    ];
    await store.recordCheckResults({
      for (var i = 0; i < sources.length; i++) sources[i]: results[i],
    });
    expect(await store.removeFailedSources(results), 1);
    expect(store.findByUrl(sources[0].sourceId), isNull);
    expect(
      store.sources.map((s) => s.sourceId),
      sources.skip(1).map((s) => s.sourceId),
    );
    expect(store.checkResultOf(sources[0].sourceId), isNull);
  });

  test('旧检测、同值伪造结果、编辑后的检测及删除重导均不能授权失败清理', () async {
    await store.upsertAll([_source]);
    final first = _result(_source);
    await store.recordCheckResult(first, checked: _source);
    expect(await store.removeFailedSources([_result(_source)]), 0);
    final latest = _result(_source);
    final removed = await cleanupAfterQueuedWrite(() async {
      await store.recordCheckResult(latest, checked: store.sources.single);
    }, () => store.removeFailedSources([first]));
    expect(removed, 0);
    expect(identical(store.checkResultOf(_source.sourceId), latest), isTrue);
    await store.setDetails(
      _source.sourceId,
      name: '编辑后',
      group: '',
      comment: '',
    );
    expect(await store.removeFailedSources([latest]), 0);
    await store.remove(_source.sourceId);
    await store.upsertAll([_source.copyWith()]);
    expect(await store.removeFailedSources([latest]), 0);
    expect(store.sources, hasLength(1));
  });

  test('同 ID 普通导入已去重，历史异名同地址同规则才提供副本', () async {
    await store.upsertAll([
      _source,
      _source.copyWith(bookSourceName: '普通同址导入'),
    ]);
    expect(store.sources, hasLength(1));
    expect(store.duplicateSources(store.sources), isEmpty);
    await store.upsertAll([
      _source.copyWith(bookSourceName: '历史副本'),
    ], matchByName: true);
    final snapshot = store.sources;
    expect(snapshot, hasLength(2));
    expect(snapshot.last.variantName, '历史副本');
    expect(store.duplicateSources(snapshot), [snapshot.last]);
    expect(store.duplicateSources([snapshot.last, snapshot.first]), [
      snapshot.last,
    ]);
    expect(store.duplicateSources([snapshot.last]), isEmpty);
    expect(store.duplicateSources([snapshot.first, snapshot.first]), isEmpty);
  });

  test('大批书源只编码同址组，已安装对象复核保持线性访问', () async {
    final unique = [
      for (var i = 0; i < 2000; i++)
        _CountingSource(
          bookSourceUrl: 'https://unique$i.test',
          bookSourceName: '唯一$i',
        ),
    ];
    final shared = [
      for (var i = 0; i < 100; i++)
        _CountingSource(
          bookSourceUrl: 'https://shared.test/path#full',
          bookSourceName: '同址$i',
          variantName: i == 0 ? null : '副本$i',
        ),
    ];
    final all = [...unique, ...shared];
    await store.upsertAll(all);
    for (final source in all) {
      source.encodings = 0;
      source.identityReads = 0;
    }

    expect(store.duplicateSources(store.sources), shared.skip(1));
    expect(unique.every((source) => source.encodings == 0), isTrue);
    expect(shared.every((source) => source.encodings == 1), isTrue);
    expect(
      all.fold<int>(0, (sum, source) => sum + source.identityReads),
      lessThan(all.length * 5),
    );
  });

  test('只有历史变体的范围仍保留首条，选中全部也只清理其余副本', () async {
    await store.upsertAll([
      _source.copyWith(variantName: '一', bookSourceName: '变体一'),
      _source.copyWith(variantName: '二', bookSourceName: '变体二'),
      _source.copyWith(variantName: '三', bookSourceName: '变体三'),
    ]);
    final snapshot = store.sources.reversed.toList();
    expect(store.duplicateSources(snapshot), snapshot.skip(1));
    expect(await store.removeDuplicateSources(snapshot, scope: snapshot), 2);
    expect(identical(store.sources.single, snapshot.first), isTrue);
  });

  test('重复判定比较完整地址与规则配置，保留同域不同源和鉴权差异', () async {
    final same = _source.copyWith(
      bookSourceName: '真正副本',
      bookSourceGroup: '其他分组',
      bookSourceComment: '本地注释',
      respondTime: 1,
      customOrder: 12,
      weight: 7,
      lastUpdateTime: 123,
    );
    await store.upsertAll([
      _source,
      same,
      _source.copyWith(bookSourceName: '搜索不同', searchUrl: '/other'),
      _source.copyWith(
        bookSourceName: '搜索解析不同',
        ruleSearch: const LegadoSearchRule(
          bookList: 'article',
          name: 'text',
          bookUrl: 'href',
        ),
      ),
      _source.copyWith(
        bookSourceName: '正文不同',
        ruleContent: const LegadoContentRule(content: '#content@html'),
      ),
      _source.copyWith(bookSourceName: '鉴权不同', header: '{"key":"value"}'),
      _source.copyWith(bookSourceName: '开关不同', enabledCookieJar: false),
      _source.copyWith(bookSourceName: '未知字段不同', extraFields: {'custom': true}),
      _source.copyWith(
        bookSourceUrl: 'https://books.test/path#two',
        bookSourceName: '其他片段',
      ),
      _source.copyWith(
        bookSourceUrl: 'https://books.test/other#one',
        bookSourceName: '其他路径',
      ),
      _source.copyWith(
        bookSourceUrl: 'https://books.test/path?edition=two#one',
        bookSourceName: '其他查询参数',
      ),
    ], matchByName: true);
    expect(store.sources, hasLength(11));
    expect(store.duplicateSources(store.sources).single.bookSourceName, '真正副本');
  });

  test('嵌套 JSON 字段顺序不制造规则差异，未知字段值仍参加比较', () async {
    final original = _source.copyWith(
      extraFields: {
        'a': 1,
        'nested': {'x': true, 'y': 2},
      },
    );
    final copy = original.copyWith(
      bookSourceName: '重排字段',
      extraFields: {
        'nested': {'y': 2, 'x': true},
        'a': 1,
      },
    );
    await store.upsertAll([original, copy], matchByName: true);
    expect(store.duplicateSources(store.sources), [store.sources.last]);
  });

  test('重复清理只删除副本，保留原件和原件会话且一次通知', () async {
    final snapshot = await installCopies();
    await store.setSourceVariable(snapshot.first.sourceKey, '原件设置');
    await store.setSourceVariable(snapshot.last.sourceKey, '副本设置');
    var notifications = 0;
    void changed() => notifications++;
    store.addListener(changed);
    addTearDown(() => store.removeListener(changed));
    expect(await store.removeDuplicateSources(snapshot, scope: snapshot), 1);
    expect(notifications, 1);
    expect(identical(store.sources.single, snapshot.first), isTrue);
    expect(await store.getSourceVariable(snapshot.first.sourceKey), '原件设置');
    expect(await store.getSourceVariable(snapshot.last.sourceKey), isEmpty);
    expect(await store.removeDuplicateSources(snapshot, scope: snapshot), 0);
    store.resetForTest();
    await store.init();
    expect(store.sources.single.sourceId, snapshot.first.sourceId);
  });

  for (final side in ['原件', '副本']) {
    for (final change in ['编辑', '删除重导', '删除']) {
      test('重复确认后$side$change，保留仍安装的副本', () async {
        final snapshot = await installCopies();
        final target = side == '原件' ? snapshot.first : snapshot.last;
        final removed = await cleanupAfterQueuedWrite(
          () async {
            if (change == '编辑') {
              await store.setGroups([target.sourceId], '新分组');
            } else {
              await store.remove(target.sourceId);
              if (change == '删除重导') {
                await store.upsertAll([target.copyWith()]);
              }
            }
          },
          () => store.removeDuplicateSources([snapshot.last], scope: snapshot),
        );
        expect(removed, 0);
        if (!(side == '副本' && change == '删除')) {
          expect(store.findByUrl(snapshot.last.sourceId), isNotNull);
        }
      });
    }
  }
}
