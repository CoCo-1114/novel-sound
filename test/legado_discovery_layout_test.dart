import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/homepage_page.dart';
import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/pages/drama_page.dart';
import 'package:fqapp/pages/home_provider.dart';
import 'package:fqapp/pages/legado_book_pages.dart';
import 'package:fqapp/pages/plugin_source_pages.dart';

import 'package:fqapp/services/app_theme.dart';
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:fqapp/services/plugin_manager.dart';
import 'package:fqapp/widgets/home/home_media_card.dart';
import 'package:fqapp/widgets/home/home_tab_bar.dart';

const discoverySource = LegadoBookSource(
  bookSourceUrl: 'https://discovery.test',
  bookSourceName: '松风书院',
  exploreUrl: '玄幻::/fantasy&&新书榜::/rank/new&&历史::/history&&人气排行::/rank/hot',
  searchUrl: '/search?q={{key}}',
  ruleSearch: LegadoSearchRule(bookList: 'a', name: 'text', bookUrl: 'href'),
);

List<LegadoBookItem> discoveryBooks(
  LegadoBookSource source,
  String url, {
  int count = 8,
}) => [
  for (var i = 0; i < count; i++)
    LegadoBookItem(
      sourceUrl: source.sourceId,
      sourceName: source.bookSourceName,
      bookUrl: '${source.sourceId}$url/$i',
      name: ['山河来信', '风入长安', '夜雨书声', '江南旧事'][i % 4],
      author: ['林一', '周生', '顾川', '南星'][i % 4],
      kind: '历史,连载',
      lastChapter: '第${100 + i}章 归途',
    ),
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    PluginManager.instance.resetForTest();
    await LegadoSourceStore.instance.upsertAll([discoverySource]);
  });
  tearDown(() {
    LegadoSourceStore.instance.resetForTest();
    PluginManager.instance.resetForTest();
  });

  Future<void> open(
    WidgetTester tester, {
    LegadoDiscoveryView view = LegadoDiscoveryView.home,
    LegadoBookSource source = discoverySource,
    bool hasHomeToolbar = false,
    Future<List<LegadoBookItem>> Function(LegadoBookSource, String)? loader,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.createTheme(
          Brightness.light,
          style: AppThemeStyle.classic,
        ),
        home: Scaffold(
          body: LegadoSourceHomeBody(
            source: source,
            hasHomeToolbar: hasHomeToolbar,
            view: view,
            exploreLoader:
                loader ?? (source, url) async => discoveryBooks(source, url),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('发现复用首页封面和频道组件，嵌入首页时不重复书源标题', (tester) async {
    await open(tester, hasHomeToolbar: true);
    expect(find.byType(HomeMediaCard), findsWidgets);
    expect(find.byType(HomeTabBar), findsOneWidget);
    expect(find.text(discoverySource.bookSourceName), findsNothing);
    expect(find.byTooltip('查看详情'), findsWidgets);
    expect(find.bySemanticsLabel('查看《山河来信》详情'), findsWidgets);
    expect(find.bySemanticsLabel('查看《风入长安》详情'), findsWidgets);
    expect(find.text('搜索本书源').hitTestable(), findsOneWidget);
    expect(find.text('聚合搜索').hitTestable(), findsOneWidget);
    await tester.tap(find.byTooltip('发现页操作'));
    await tester.pumpAndSettle();
    for (final action in ['WebView 验证', '书源管理', '切换书源']) {
      expect(find.text(action), findsOneWidget);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('分类和榜单分别请求书源原有频道，保留原始名称与顺序', (tester) async {
    final requests = <String>[];
    Future<List<LegadoBookItem>> load(
      LegadoBookSource source,
      String url,
    ) async {
      requests.add(url);
      return discoveryBooks(source, url);
    }

    await open(tester, view: LegadoDiscoveryView.categories, loader: load);
    expect(find.text('玄幻'), findsOneWidget);
    expect(find.text('历史'), findsOneWidget);
    expect(find.text('新书榜'), findsNothing);
    expect(find.text('人气排行'), findsNothing);
    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    expect(requests, ['/fantasy', '/history']);
    await open(tester, view: LegadoDiscoveryView.rankings, loader: load);
    expect(find.text('新书榜'), findsOneWidget);
    expect(find.text('人气排行'), findsOneWidget);
    expect(find.text('玄幻'), findsNothing);
    await tester.tap(find.text('人气排行'));
    await tester.pumpAndSettle();
    expect(requests, ['/fantasy', '/history', '/rank/new', '/rank/hot']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('没有明确榜单时不冒充排行，不请求其他频道，仍可打开全部发现', (tester) async {
    final source = discoverySource.copyWith(
      exploreUrl: '热门::/popular&&推荐::/choice&&琅琊榜::/book-channel',
    );
    final requests = <String>[];
    await open(
      tester,
      source: source,
      view: LegadoDiscoveryView.rankings,
      loader: (source, url) async {
        requests.add(url);
        return discoveryBooks(source, url);
      },
    );
    expect(find.text('该书源未提供独立榜单频道'), findsOneWidget);
    expect(find.byType(HomeMediaCard), findsNothing);
    expect(requests, isEmpty);
    await tester.tap(find.text('查看全部发现频道'));
    await tester.pumpAndSettle();
    expect(find.text('热门'), findsOneWidget);
    expect(requests, ['/popular']);
    expect(find.byType(HomeMediaCard), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('分类切源更新频道，嵌套榜单切回内置后不再残留旧书源', (tester) async {
    final store = LegadoSourceStore.instance;
    final other = discoverySource.copyWith(
      bookSourceUrl: 'https://other.test',
      bookSourceName: '远山',
      exploreUrl: '科幻::/sf&&总榜::/top',
    );
    await PluginManager.instance.init();
    await store.upsertAll([other]);
    await store.setActiveSource(discoverySource.sourceId);
    final requests = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => openSourceDiscovery(
                context,
                rankings: false,
                legadoExploreLoader: (source, url) async {
                  requests.add('${source.sourceId}$url');
                  return discoveryBooks(source, url);
                },
              ),
              child: const Text('进入分类'),
            ),
          ),
        ),
      ),
    );
    Future<void> tap(Finder finder) async {
      await tester.ensureVisible(finder);
      await tester.pumpAndSettle();
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    Future<void> menu(String label) async {
      await tap(find.byTooltip('发现页操作'));
      await tap(find.text(label));
    }

    await tap(find.text('进入分类'));
    expect(find.text('松风书院 · 分类'), findsOneWidget);
    await menu('切换书源');
    await tap(find.byKey(ValueKey('home-source-legado:${other.sourceId}')));
    expect(store.activeSource?.sourceId, other.sourceId);
    expect(find.text('远山 · 分类'), findsOneWidget);
    expect(find.text('科幻'), findsOneWidget);
    expect(requests.last, '${other.sourceId}/sf');
    await menu('书源榜单');
    expect(find.text('远山 · 榜单'), findsOneWidget);
    expect(requests.last, '${other.sourceId}/top');
    await menu('切换书源');
    await tap(find.byKey(const ValueKey('home-source-fanqie')));
    expect(store.activeSource, isNull);
    expect(
      find.byType(LegadoSourceDiscoveryPage, skipOffstage: false),
      findsNothing,
    );
    expect(find.text('进入分类').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('未配置发现时本源搜索只有一个入口', (tester) async {
    await open(tester, source: discoverySource.copyWith(exploreUrl: ''));
    expect(find.text('搜索本书源'), findsOneWidget);
    expect(find.text('当前 Legado 书源未配置「发现」频道'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('同名同地址频道也有独立的导航标识', (tester) async {
    await open(
      tester,
      source: discoverySource.copyWith(exploreUrl: '精选::/same&&精选::/same'),
    );
    final tabs = tester.widget<HomeTabBar>(find.byType(HomeTabBar));
    expect(tabs.categories, hasLength(2));
    expect(tabs.tabKeys!.toSet(), hasLength(2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('改变分类视图时，旧请求不得覆盖榜单结果', (tester) async {
    final pending = Completer<List<LegadoBookItem>>();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LegadoSourceHomeBody(
            source: discoverySource,
            view: LegadoDiscoveryView.categories,
            exploreLoader: (_, _) => pending.future,
          ),
        ),
      ),
    );
    await tester.pump();
    await open(tester, view: LegadoDiscoveryView.rankings);
    pending.complete(discoveryBooks(discoverySource, '/old'));
    await tester.pumpAndSettle();
    final tile = tester.widget<HomeMediaCard>(find.byType(HomeMediaCard).first);
    expect(
      tile.item.id,
      discoveryBooks(discoverySource, '/rank/new').first.scopedBookId,
    );
    expect(find.text('新书榜'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('短剧标签在 Legado 激活时选择视频页，保持首页书源不变', (tester) async {
    final store = LegadoSourceStore.instance;
    await store.setActiveSource(discoverySource.sourceId);
    final requests = <int>[];
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          dramaProvider.overrideWith(
            () => HomeNotifier(
              initialTabIndex: dramaTabIndex,
              usesLocalTabs: true,
              homepageLoader:
                  ({int tabType = 2, int offset = 0, String? sessionId}) async {
                    requests.add(tabType);
                    return HomepagePage(
                      items: const [],
                      nextOffset: null,
                      sessionId: null,
                    );
                  },
              searchLoader: (_, {int page = 1}) async => const [],
            ),
          ),
        ],
        child: const MaterialApp(home: PluginDramaTabPage()),
      ),
    );
    await tester.pump();
    expect(find.byType(DramaPage), findsOneWidget);
    expect(find.byType(LegadoSourceHomeBody), findsNothing);
    expect(requests, contains(16));
    await tester.pumpWidget(const SizedBox.shrink());
    expect(store.activeSource?.sourceId, discoverySource.sourceId);
    expect(tester.takeException(), isNull);
  });
}
