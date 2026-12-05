import 'dart:async';
import 'dart:convert';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/models/category_front.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/pages/category_page.dart';
import 'package:fqapp/pages/category_results_page.dart';
import 'package:fqapp/pages/plugin_home_page.dart';
import 'package:fqapp/pages/search_page.dart';
import 'package:fqapp/services/novel_plugins.dart';
import 'package:fqapp/services/app_theme.dart' show einkModeNotifier;
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/widgets/home/home_design.dart';
import 'package:fqapp/widgets/home/home_feed_states.dart';
import 'package:fqapp/widgets/home/novel_source_selector.dart';
import 'package:fqapp/widgets/search/classic_search_result_row.dart';
import 'package:fqapp/widgets/search/novel_filter_bar.dart';
import 'package:fqapp/widgets/wenku/book_collection_layout.dart';

import 'package:shared_preferences/shared_preferences.dart';
import 'novel_plugins_test.dart' show frame, metadata;
import 'support/app_ui_host.dart';

/// 官方 7.0.9.32 分类页形态：顶部频道 tab + 左侧维度栏 + 右侧分组堆叠的
/// 等宽 chip 网格（手机三列，桌面按宽度加列）。左栏点击滚动定位分组，滚动
/// 反向同步高亮；>30 的组组头右端出「展开/收起」；频道切换重新请求。
void main() {
  testWidgets('category cards grow independently in each column', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(350, 850));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final registry = NovelPluginRegistry(supportsZipPackages: false);
    addTearDown(registry.dispose);

    await tester.pumpWidget(
      AppUiHost(
        store: AppThemeStyleStore()..value = AppThemeStyle.classic,
        home: CategoryResultsPage(
          title: '玄幻',
          registry: registry,
          loader: ({cursor, filters = const {}}) async => (
            items: [
              for (var index = 1; index <= 3; index++)
                MediaItem(
                  id: '$index',
                  title: '分类作品 $index',
                  cover: '',
                  author: index == 1 ? '作者名' : '',
                  intro: index == 1 ? '带有更长简介的分类作品' : '',
                  badge: '',
                  ep: '',
                  kind: 'book',
                ),
            ],
            nextCursor: null,
            filters: null,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(NovelFilterBar), findsNothing);
    expect(
      tester.getTopLeft(find.byType(CustomScrollView)).dy,
      tester.getBottomLeft(find.byType(AppBar)).dy,
    );
    final layoutToggle = find.byKey(const Key('search-layout-toggle'));
    final firstRow = find.byType(ClassicSearchResultRow).first;
    expect(
      tester.getRect(firstRow).contains(tester.getCenter(layoutToggle)),
      isTrue,
    );
    expect(
      tester
          .widget<Material>(
            find
                .ancestor(of: layoutToggle, matching: find.byType(Material))
                .first,
          )
          .type,
      MaterialType.transparency,
    );
    await tester.tap(layoutToggle);
    await tester.pumpAndSettle();

    final cards = find.byType(ClassicSearchResultCard);
    final first = tester.getRect(cards.at(0));
    final second = tester.getRect(cards.at(1));
    final third = tester.getRect(cards.at(2));
    expect(first.top, second.top);
    expect(first.bottom, greaterThan(second.bottom));
    expect(third.left, second.left);
    expect(
      third.top,
      closeTo(second.bottom + BookCollectionLayout.gridGap, .01),
    );
  });

  testWidgets('renders supplied groups and opens the selected filter', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await tester.binding.setSurfaceSize(const Size(400, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    var resultRequests = 0;
    final registry = NovelPluginRegistry(
      supportsZipPackages: true,
      bridge: (action, args, _) async {
        if (action == 'list') {
          return metadata([
            {
              'sourceId': 'tags',
              'name': '标签书源',
              'version': '1.0.0',
              'publisher': 'sample',
              'protocol': 'json-v1',
              'capabilities': {'categories': 1},
            },
          ]);
        }
        expect(args['sourceId'], 'tags');
        if (args['path'] == '/v1/categories') {
          return frame({
            'tiles': [
              {'name': '穿越'},
              {'name': '完结'},
            ],
            'groups': [
              {
                'name': '热门',
                'tiles': [
                  {'name': '穿越'},
                ],
              },
              {
                'name': '状态',
                'tiles': [
                  {
                    'name': '完结',
                    'selection': 'selected_items=creation_status_end',
                  },
                ],
              },
            ],
          });
        }
        expect(args['path'], '/v1/category-results');
        final query = Uri.splitQueryString(args['query'] as String);
        expect(query['selection'], 'selected_items=creation_status_end');
        resultRequests++;
        expect(query['cursor'], [null, '20', '40'][resultRequests - 1]);
        return frame(switch (resultRequests) {
          1 => {
            'items': [
              for (var index = 1; index <= 24; index++)
                {'bookId': '$index', 'title': '完结作品 $index'},
            ],
            'nextCursor': '20',
          },
          2 => {'items': [], 'nextCursor': '40'},
          _ => {
            'items': [
              {'bookId': '25', 'title': '完结作品 25'},
            ],
          },
        });
      },
    );
    addTearDown(registry.dispose);
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    await tester.pumpWidget(
      MaterialApp(home: CategoryDestination(registry: registry)),
    );
    await tester.pumpAndSettle();
    expect(find.text('热门标签'), findsNothing);
    expect(find.text('穿越'), findsOneWidget);
    expect(find.text('完结'), findsOneWidget);

    await tester.tap(find.text('完结'));
    await tester.pumpAndSettle();
    expect(find.text('完结作品 1'), findsOneWidget);
    expect(resultRequests, 1);
    expect(find.text('加载更多'), findsNothing);

    final layoutToggle = find.byKey(const Key('search-layout-toggle'));
    final layoutPosition = tester.getCenter(layoutToggle);
    final results = find.descendant(
      of: find.byType(CategoryResultsPage),
      matching: find.byType(Scrollable),
    );
    await tester.scrollUntilVisible(
      find.text('完结作品 25'),
      350,
      scrollable: results,
    );
    await tester.pumpAndSettle();
    expect(find.text('完结作品 25'), findsOneWidget);
    expect(resultRequests, 3);
    expect(tester.getCenter(layoutToggle), layoutPosition);
    expect(layoutToggle.hitTestable(), findsOneWidget);
  });

  testWidgets(
    'category destination uses the selected plugin and supports genre search',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      await tester.binding.setSurfaceSize(const Size(400, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final registry = NovelPluginRegistry(
        supportsZipPackages: true,
        bridge: (action, args, _) async {
          if (action == 'list') {
            return metadata([
              {
                'sourceId': 'tags',
                'name': '标签书源',
                'version': '1.0.0',
                'publisher': 'sample',
                'protocol': 'json-v1',
                'capabilities': {'categories': 1},
              },
              {
                'sourceId': 'novels',
                'name': '小说书源',
                'version': '1.0.0',
                'publisher': 'sample',
                'protocol': 'json-v1',
              },
            ]);
          }
          expect(args['sourceId'], 'tags');
          expect(args['path'], '/v1/categories');
          return frame({
            'tabs': [
              for (var index = 1; index <= 8; index++)
                {'name': '分类频道$index', 'value': '$index'},
            ],
            'tiles': [
              {'name': '书源专属题材', 'id': 'sample'},
            ],
          });
        },
      );
      addTearDown(registry.dispose);
      addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
      await tester.pumpWidget(
        MaterialApp(home: CategoryDestination(registry: registry)),
      );
      await tester.pumpAndSettle();
      expect(find.text('书源专属题材'), findsOneWidget);
      expect(find.byKey(const Key('category_back')), findsNothing);

      final selector = find.byKey(const Key('category_plugin_source'));
      final selectorInk = find.descendant(
        of: selector,
        matching: find.byType(Ink),
      );
      expect(tester.widget<Ink>(selectorInk).decoration, isNull);
      final selectorFeedback = tester.widget<InkWell>(
        find.descendant(of: selector, matching: find.byType(InkWell)),
      );
      expect(selectorFeedback.splashFactory, NoSplash.splashFactory);
      expect(
        selectorFeedback.overlayColor?.resolve({WidgetState.pressed}),
        Colors.transparent,
      );
      final endFade = find.byKey(const Key('category_channel_end_fade'));
      expect(endFade, findsOneWidget);
      expect(tester.getRect(endFade).right, tester.getRect(selector).left);
      final strip = find.byKey(const Key('category_channel_tabs'));
      final scroll = tester.state<ScrollableState>(
        find.descendant(of: strip, matching: find.byType(Scrollable)),
      );
      scroll.position.jumpTo(scroll.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(endFade, findsNothing);
      expect(find.text('分类频道8').hitTestable(), findsOneWidget);

      await tester.binding.setSurfaceSize(const Size(1400, 800));
      await tester.pumpAndSettle();
      expect(scroll.position.maxScrollExtent, 0);
      expect(endFade, findsNothing);
      await tester.binding.setSurfaceSize(const Size(400, 800));
      await tester.pumpAndSettle();
      expect(endFade, findsOneWidget);

      await tester.tap(selector);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(PopupMenuItem<String>, '小说书源'));
      await tester.pumpAndSettle();
      expect(find.text('书源专属题材'), findsNothing);
      expect(find.text('都市'), findsOneWidget);
      expect(
        tester.widget<CategoryPage>(find.byType(CategoryPage)).sourceId,
        'novels',
      );
    },
  );

  testWidgets(
    'category destination shows NovelSourceSelector and syncs with home and search',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(400, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      SharedPreferences.setMockInitialValues({});
      final registry = NovelPluginRegistry(
        supportsZipPackages: true,
        bridge: (action, args, _) async {
          if (action == 'list') {
            return metadata([
              {
                'sourceId': 'alpha',
                'name': '甲书源',
                'version': '1.0.0',
                'publisher': 'sample',
                'protocol': 'json-v1',
                'capabilities': {'home': 1, 'categories': 1},
                'channels': [
                  {'id': 'main', 'title': '精选'},
                ],
              },
              {
                'sourceId': 'beta',
                'name': '乙书源',
                'version': '1.0.0',
                'publisher': 'sample',
                'protocol': 'json-v1',
                'capabilities': {'home': 1, 'categories': 1},
                'channels': [
                  {'id': 'main', 'title': '精选'},
                ],
              },
            ]);
          }
          final sourceId = args['sourceId'];
          final path = args['path'];
          final tag = sourceId == 'alpha' ? '甲类' : '乙类';
          if (path == '/v1/categories') {
            return frame({
              'tiles': [
                {'name': tag},
              ],
            });
          }
          if (path == '/v1/home/main') {
            return frame({
              'items': [
                {'bookId': '$sourceId-1', 'title': '$sourceId 首页作品'},
              ],
            });
          }
          return frame({'items': []});
        },
      );
      addTearDown(registry.dispose);
      addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));

      final tabIndex = ValueNotifier<int>(0);
      addTearDown(tabIndex.dispose);
      await tester.pumpWidget(
        AppUiHost(
          store: AppThemeStyleStore()..value = AppThemeStyle.classic,
          home: ValueListenableBuilder<int>(
            valueListenable: tabIndex,
            builder: (_, index, _) => IndexedStack(
              index: index,
              children: [
                PluginHomePage(registry: registry),
                CategoryDestination(registry: registry),
                SearchPage(novelRegistry: registry),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final homeSelector = find.byKey(const Key('home_plugin_source'));
      final categorySelector = find.byKey(const Key('category_plugin_source'));
      final searchSelector = find.byKey(const Key('search-plugin-source'));
      String? selectedPluginId(Finder trigger) => tester
          .widget<NovelSourceSelector>(
            find.ancestor(
              of: trigger,
              matching: find.byType(NovelSourceSelector),
            ),
          )
          .plugin
          ?.id;
      expect(selectedPluginId(homeSelector), 'alpha');
      expect(find.text('alpha 首页作品'), findsOneWidget);

      // 1. Switch on Home -> Category and Search follow.
      await tester.tap(homeSelector);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(PopupMenuItem<String>, '乙书源'));
      await tester.pumpAndSettle();
      expect(find.text('beta 首页作品'), findsOneWidget);

      tabIndex.value = 1;
      await tester.pumpAndSettle();
      expect(selectedPluginId(categorySelector), 'beta');
      expect(find.text('乙类'), findsOneWidget);

      tabIndex.value = 2;
      await tester.pumpAndSettle();
      expect(selectedPluginId(searchSelector), 'beta');

      // 2. Switch on Category -> Home and Search follow.
      tabIndex.value = 1;
      await tester.pumpAndSettle();
      await tester.tap(categorySelector);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(PopupMenuItem<String>, '甲书源'));
      await tester.pumpAndSettle();
      expect(selectedPluginId(categorySelector), 'alpha');
      expect(find.text('甲类'), findsOneWidget);

      tabIndex.value = 0;
      await tester.pumpAndSettle();
      expect(selectedPluginId(homeSelector), 'alpha');
      expect(find.text('alpha 首页作品'), findsOneWidget);

      tabIndex.value = 2;
      await tester.pumpAndSettle();
      expect(selectedPluginId(searchSelector), 'alpha');

      // 3. Switch on Search -> Home and Category follow.
      await tester.tap(searchSelector);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(PopupMenuItem<String>, '乙书源'));
      await tester.pumpAndSettle();
      expect(selectedPluginId(searchSelector), 'beta');

      tabIndex.value = 0;
      await tester.pumpAndSettle();
      expect(selectedPluginId(homeSelector), 'beta');

      tabIndex.value = 1;
      await tester.pumpAndSettle();
      expect(selectedPluginId(categorySelector), 'beta');
      expect(find.text('乙类'), findsOneWidget);
    },
  );

  CategoryFront front() => CategoryFront.fromPayload({
    'code': 0,
    'data': {
      'rule': {
        'tab': [
          {'name': '出版', 'value': '4'},
          {'name': '男生', 'value': '1'},
          {'name': '女生', 'value': '2'},
        ],
        'dim': [
          {'name': '全部', 'value': '0'},
          {'name': '主题', 'value': '1048576'},
          {'name': '角色', 'value': '3145728'},
        ],
      },
      'down_category': [
        {'name': '都市', 'dim': '1048576', 'id': '1', 'tag': 1},
        {'name': '玄幻', 'dim': '1048576', 'id': '2'},
        {'name': '女帝', 'dim': '3145728', 'id': '3'},
      ],
    },
  });

  Future<void> pump(WidgetTester tester, CategoryFront f) async {
    await tester.binding.setSurfaceSize(const Size(400, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    await tester.pumpWidget(
      MaterialApp(home: CategoryPage(loader: ({int tab = 1}) async => f)),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('renders top tabs, dim rail and stacked sections', (
    tester,
  ) async {
    await pump(tester, front());

    // 顶部频道按 value 排序：男生(1)/女生(2)/出版(4)。
    expect(find.byKey(const ValueKey('category_tab_1')), findsOneWidget);
    expect(find.text('男生'), findsOneWidget);
    expect(find.text('出版'), findsOneWidget);
    // 左栏三组：热门标签/主题/角色。
    expect(find.byKey(const ValueKey('category_dim_0')), findsOneWidget);
    expect(find.byKey(const ValueKey('category_dim_1')), findsOneWidget);
    // 右侧分组堆叠：首组=全量瓦片，其余 dim 各一组，「都市」在
    // 热门标签组和主题组各出现一次。
    expect(find.text('热门标签'), findsWidgets);
    expect(find.byKey(const ValueKey('category_tile_1_都市')), findsNWidgets(2));
    expect(find.byKey(const ValueKey('category_tile_3_女帝')), findsNWidgets(2));
  });

  testWidgets('chips form a 3-column equal-width grid', (tester) async {
    await pump(tester, front());

    // 首组 3 颗 chip 在同一行（同一 top）、等宽、列距 7。
    final rects = [
      for (final id in const ['1_都市', '2_玄幻', '3_女帝'])
        tester.getRect(find.byKey(ValueKey('category_tile_$id')).first),
    ];
    expect(rects[0].top, closeTo(rects[1].top, 0.5));
    expect(rects[1].top, closeTo(rects[2].top, 0.5));
    expect(rects[0].width, closeTo(rects[1].width, 0.5));
    expect(rects[1].width, closeTo(rects[2].width, 0.5));
    expect(rects[1].left - rects[0].right, closeTo(7, 0.5));
    expect(rects[2].left - rects[1].right, closeTo(7, 0.5));
    // 官方 chip 定高 30dp（上6下4 边距在 Padding 上，不含在 rect 内）。
    expect(rects[0].height, 30);
  });

  testWidgets('a desktop-width viewport adds columns instead of stretching', (
    tester,
  ) async {
    // 1280 窗口：内容区 1280 − 88(维度栏) − 32(padding) = 1160dp，
    // 按每颗 170dp 目标是 6 列、每颗约 187dp。死守三列会拉到约 380dp。
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    await tester.pumpWidget(
      MaterialApp(home: CategoryPage(loader: ({int tab = 1}) async => front())),
    );
    await tester.pumpAndSettle();

    final rects = [
      for (final id in const ['1_都市', '2_玄幻', '3_女帝'])
        tester.getRect(find.byKey(ValueKey('category_tile_$id')).first),
    ];
    // 前三颗仍在同一行、等宽。
    expect(rects[0].top, closeTo(rects[1].top, 0.5));
    expect(rects[1].top, closeTo(rects[2].top, 0.5));
    expect(rects[1].width, closeTo(rects[0].width, 0.5));
    // 每颗是对半切（约 187dp），不是铺满整宽（那会是 ~380dp）。
    expect(rects[0].width, lessThan(220));
    expect(rects[0].width, greaterThan(160));
  });

  testWidgets('rail tap scrolls to the section and highlights it', (
    tester,
  ) async {
    // 两组各 35 颗 → 收起态每组 440dp，总高 880 > 800 视口，可滚动。
    final f = CategoryFront.fromPayload({
      'code': 0,
      'data': {
        'rule': {
          'tab': [
            {'name': '男生', 'value': '1'},
          ],
          'dim': [
            {'name': '全部', 'value': '0'},
            {'name': '主题', 'value': '1048576'},
          ],
        },
        'down_category': [
          for (var i = 0; i < 35; i++) {'name': '甲$i', 'dim': '0', 'id': 'a$i'},
          for (var i = 0; i < 35; i++)
            {'name': '乙$i', 'dim': '1048576', 'id': 'b$i'},
        ],
      },
    });
    await pump(tester, f);

    Text railText(String key) => tester.widget<Text>(
      find.descendant(
        of: find.byKey(ValueKey(key)),
        matching: find.byType(Text),
      ),
    );
    // 初始：首项选中橙、次项黑。
    expect(railText('category_dim_0').style?.color, HomePalette.accent);
    expect(railText('category_dim_1').style?.color, isNot(HomePalette.accent));

    await tester.tap(find.byKey(const ValueKey('category_dim_1')));
    await tester.pumpAndSettle();

    // 点击后：高亮切换 + 滚动定位到第二组（内容超出视口才有偏移）。
    expect(railText('category_dim_1').style?.color, HomePalette.accent);
    final list = tester.widget<ListView>(
      find.byKey(const ValueKey('category_tile_list')),
    );
    expect(list.controller!.offset, greaterThan(0));
  });

  testWidgets('switching the channel refetches', (tester) async {
    var requestedTab = 1;
    final f = front();
    await tester.binding.setSurfaceSize(const Size(400, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    await tester.pumpWidget(
      MaterialApp(
        home: CategoryPage(
          loader: ({int tab = 1}) async {
            requestedTab = tab;
            return f;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('category_tab_2')));
    await tester.pumpAndSettle();

    expect(requestedTab, 2);
  });

  testWidgets('a channel switch during an in-flight load is not dropped', (
    tester,
  ) async {
    final pending = <int, Completer<CategoryFront>>{};
    final requested = <int>[];
    CategoryFront named(String tile) => CategoryFront.fromPayload({
      'code': 0,
      'data': {
        'rule': {
          'tab': [
            {'name': '男生', 'value': '1'},
            {'name': '女生', 'value': '2'},
            {'name': '出版', 'value': '4'},
          ],
          'dim': [
            {'name': '全部', 'value': '0'},
          ],
        },
        'down_category': [
          {'name': tile, 'dim': '0', 'id': '1'},
        ],
      },
    });

    await tester.binding.setSurfaceSize(const Size(400, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    await tester.pumpWidget(
      MaterialApp(
        home: CategoryPage(
          loader: ({int tab = 1}) {
            requested.add(tab);
            return (pending[tab] = Completer<CategoryFront>()).future;
          },
        ),
      ),
    );
    pending[1]!.complete(named('tab1'));
    await tester.pump();

    // 上一个请求还挂着时连切两个频道：旧实现会静默丢掉第二次点击。
    await tester.tap(find.byKey(const ValueKey('category_tab_2')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('category_tab_4')));
    await tester.pump();
    expect(requested, [1, 2, 4]);

    // 新频道先回、旧频道后回：旧结果不能覆盖新频道的内容。
    pending[4]!.complete(named('tab4'));
    await tester.pump();
    pending[2]!.complete(named('tab2'));
    await tester.pump();

    expect(find.text('tab4'), findsOneWidget);
    expect(find.text('tab2'), findsNothing);
  });

  testWidgets('a failed load clears the spinner so retry refetches', (
    tester,
  ) async {
    var attempts = 0;
    await tester.binding.setSurfaceSize(const Size(400, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    await tester.pumpWidget(
      MaterialApp(
        home: CategoryPage(
          loader: ({int tab = 1}) async {
            attempts++;
            if (attempts == 1) throw StateError('offline');
            return front();
          },
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    // 失败后不能卡在 loading：旧实现里重试会被 `_loading` 直接吞掉。
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('加载失败，请稍后重试'), findsOneWidget);

    await tester.tap(find.text('重试'));
    await tester.pump();
    await tester.pump();

    expect(attempts, 2);
    expect(find.byKey(const ValueKey('category_tile_1_都市')), findsWidgets);
  });

  testWidgets('超过 30 个标签折叠，组头展开键切全量', (tester) async {
    final f = CategoryFront.fromPayload({
      'code': 0,
      'data': {
        'rule': {
          'tab': [
            {'name': '男生', 'value': '1'},
          ],
          'dim': [
            {'name': '全部', 'value': '0'},
          ],
        },
        'down_category': [
          for (var i = 0; i < 42; i++) {'name': '标签$i', 'dim': '0', 'id': '$i'},
        ],
      },
    });
    await pump(tester, f);

    // 收起：显示 30 个，组头右端有展开键（无需滚动）。
    expect(find.byKey(const ValueKey('category_tile_30_标签30')), findsNothing);
    expect(find.text('展开'), findsOneWidget);
    expect(find.text('标签29'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey('category_expand_toggle_0')).hitTestable(),
    );
    await tester.pumpAndSettle();

    // 展开：全量 42 个 + 收起键。
    expect(find.text('标签41'), findsOneWidget);
    expect(find.text('收起'), findsOneWidget);
  });

  testWidgets('热门标签(tag=1)的 chip 带火苗图标', (tester) async {
    await pump(tester, front());
    // 「都市」出现两组各一次，两处都带图标。
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('category_tile_1_都市')),
        matching: find.byType(Icon),
      ),
      findsNWidgets(2),
    );
    // 玄幻(tag=0) 无图标。
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('category_tile_2_玄幻')),
        matching: find.byType(Icon),
      ),
      findsNothing,
    );
  });

  testWidgets('an empty payload shows the error view with retry', (
    tester,
  ) async {
    await pump(tester, CategoryFront.empty);

    expect(find.textContaining('分类暂时没有内容'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(find.byType(HomeStateView), findsOneWidget);
  });

  testWidgets('墨水屏：官方灰橙退化为纯黑白', (tester) async {
    einkModeNotifier.value = true;
    addTearDown(() => einkModeNotifier.value = false);
    await pump(tester, front());

    Text tabText(String value) => tester.widget<Text>(
      find.descendant(
        of: find.byKey(ValueKey('category_tab_$value')),
        matching: find.byType(Text),
      ),
    );
    // 顶部频道：选中/未选都退化为纯黑，层级只靠字重。
    expect(tabText('1').style?.color, Colors.black);
    expect(tabText('2').style?.color, Colors.black);
    // 左栏选中/未选都退化为黑字；选中必须另有可见差异：加粗 + 左侧黑指示条。
    Text railText(String key) => tester.widget<Text>(
      find.descendant(
        of: find.byKey(ValueKey(key)),
        matching: find.byType(Text),
      ),
    );
    final selectedRail = railText('category_dim_0');
    final plainRail = railText('category_dim_1');
    expect(selectedRail.style?.color, Colors.black);
    expect(plainRail.style?.color, Colors.black);
    expect(selectedRail.style?.fontWeight, FontWeight.w700);
    expect(plainRail.style?.fontWeight, isNot(FontWeight.w700));
    final selectedBox = tester.widget<Container>(
      find
          .descendant(
            of: find.byKey(const ValueKey('category_dim_0')),
            matching: find.byType(Container),
          )
          .first,
    );
    final selectedBorder =
        (selectedBox.decoration! as BoxDecoration).border! as Border;
    expect(selectedBorder.left.color, Colors.black);
    expect(selectedBorder.left.width, 2);
    final plainBox = tester.widget<Container>(
      find
          .descendant(
            of: find.byKey(const ValueKey('category_dim_1')),
            matching: find.byType(Container),
          )
          .first,
    );
    expect(plainBox.decoration, isNull);
    // 组头灰字也变黑。
    final header = tester
        .widgetList<Text>(find.text('热门标签'))
        .firstWhere((text) => text.style?.fontSize == 12);
    expect(header.style?.color, Colors.black);
    // chip 灰底变白底 + 黑描边。
    final chip = tester.widget<Container>(
      find.byKey(const ValueKey('category_tile_1_都市')).first,
    );
    final decoration = chip.decoration! as BoxDecoration;
    expect(decoration.color, Colors.white);
    expect((decoration.border! as Border).top.color, Colors.black);
  });

  testWidgets('底部安全区计入内容列表与维度栏', (tester) async {
    await tester.binding.setSurfaceSize(const Size(400, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(padding: EdgeInsets.only(bottom: 24)),
          child: CategoryPage(loader: ({int tab = 1}) async => front()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final list = tester.widget<ListView>(
      find.byKey(const ValueKey('category_tile_list')),
    );
    expect(list.padding, const EdgeInsets.fromLTRB(16, 0, 16, 40));
    // 左栏也有 24 的底部留白，最后一项不会被手势条压住。
    final railPadding = tester
        .widgetList<ListView>(find.byType(ListView))
        .map((view) => view.padding)
        .whereType<EdgeInsets>()
        .any((padding) => padding.bottom == 24);
    expect(railPadding, isTrue);
  });

  test('payload parser keeps the legacy shapes', () {
    final f = front();
    // rule.tab 的 4 频道 + 官方尾部静态补的 短剧/漫画。
    expect(f.tabs.map((t) => t.name), ['男生', '女生', '出版', '短剧', '漫画']);
    expect(f.tabs.map((t) => t.value), ['1', '2', '4', '6', '5']);
    expect(f.dims.map((d) => d.name), ['全部', '主题', '角色']);
    expect(f.tiles, hasLength(3));
    expect(f.tiles.last.dim, '3145728');
  });

  testWidgets('a later category page can change the selected threshold', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await tester.binding.setSurfaceSize(const Size(360, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final registry = NovelPluginRegistry(supportsZipPackages: false);
    addTearDown(registry.dispose);
    final nextPage = Completer<NovelCategoryResultsPage>();
    final requestedCursors = <String?>[];

    List<NovelSearchFilter> scoreFilters(num min) => [
      NovelSearchFilter('score', '按评分筛选', 'score', [
        NovelSearchFilterOption('high', '高评分', min, null),
      ]),
    ];
    MediaItem book(int index, double score) => MediaItem(
      id: '$index',
      title: '作品 $index',
      author: '',
      cover: '',
      kind: 'book',
      badge: '',
      ep: '',
      score: score,
    );

    await tester.pumpWidget(
      AppUiHost(
        store: AppThemeStyleStore()..value = AppThemeStyle.classic,
        home: CategoryResultsPage(
          title: '玄幻',
          registry: registry,
          loader: ({cursor, filters = const {}}) async {
            expect(filters, isEmpty);
            requestedCursors.add(cursor);
            if (cursor != null) return nextPage.future;
            return (
              items: [book(0, 8.5), for (var i = 1; i < 30; i++) book(i, 9.4)],
              filters: scoreFilters(9),
              nextCursor: 'next',
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('search-layout-toggle')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('按评分筛选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('高评分'));
    await tester.pumpAndSettle();

    final grid = find.byType(BookCollectionSliver);
    BookCollectionSliver collection() => tester.widget(grid);
    String firstBook() =>
        (collection().itemBuilder(tester.element(grid), 0)
                as ClassicSearchResultCard)
            .item
            .id;
    final layoutKey = collection().masonryLayoutKey;
    expect(firstBook(), '1');

    final scrollable = tester.state<ScrollableState>(
      find
          .descendant(
            of: find.byType(CustomScrollView),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    scrollable.position.jumpTo(scrollable.position.maxScrollExtent);
    await tester.pump();
    expect(requestedCursors, [null, 'next']);
    expect(collection().masonryLayoutKey, layoutKey);

    nextPage.complete((
      items: [book(30, 8.2)],
      filters: scoreFilters(8),
      nextCursor: null,
    ));
    await tester.pumpAndSettle();
    expect(collection().itemCount, 31);
    expect(collection().masonryLayoutKey, isNot(layoutKey));
    expect(firstBook(), '0');
  });

  testWidgets(
    'category results page shows dynamic and local filters and reloads',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      await tester.binding.setSurfaceSize(const Size(360, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      const highScore = '仅显示评分九分及以上的高分小说作品';
      final requestedFilters = <String?>[];
      final registry = NovelPluginRegistry(
        supportsZipPackages: true,
        bridge: (action, args, _) async {
          if (action == 'list') {
            return metadata([
              {
                'sourceId': 'tags',
                'name': '标签书源',
                'version': '1.0.0',
                'publisher': 'sample',
                'protocol': 'json-v1',
                'capabilities': {'categories': 1},
              },
            ]);
          }
          if (args['path'] == '/v1/categories') {
            return frame({
              'groups': [
                {
                  'name': '主题',
                  'tiles': [
                    {
                      'name': '玄幻',
                      'selection': 'category_type=7&selected_items=101',
                    },
                  ],
                },
              ],
              'filters': [
                {
                  'id': 'score',
                  'title': '评分不限',
                  'field': 'score',
                  'options': [
                    {'id': 'nine', 'title': highScore, 'min': 9},
                  ],
                },
              ],
            });
          }
          expect(args['path'], '/v1/category-results');
          final query = Uri.splitQueryString(args['query'] as String);
          requestedFilters.add(query['filters']);
          final filterMap = query['filters'] == null
              ? const <String, dynamic>{}
              : jsonDecode(query['filters']!) as Map<String, dynamic>;
          final isCompleted = filterMap['status'] == 'complete';
          return frame({
            'filters': [
              {
                'id': 'status',
                'title': '状态不限',
                'options': [
                  {'id': 'complete', 'title': '已完结'},
                ],
              },
              {
                'id': 'score',
                'title': '评分不限',
                'field': 'score',
                'options': [
                  {'id': 'nine', 'title': highScore, 'min': 9},
                  {
                    'id': 'sort',
                    'title': '排序方式',
                    'options': [
                      {'id': 'popular', 'title': '热门'},
                    ],
                  },
                ],
              },
              {
                'id': 'sort',
                'title': '排序方式',
                'options': [
                  {'id': 'popular', 'title': '热门'},
                ],
              },
            ],
            'items': [
              if (!isCompleted) {'bookId': '1', 'title': '连载低分书', 'score': 7.5},
              {
                'bookId': '2',
                'title': '完结高分书',
                'author': '作者名',
                'intro': '分类结果简介',
                'score': 9.4,
                'wordNumber': 500000,
                'readCount': '20000',
              },
            ],
          });
        },
      );
      addTearDown(registry.dispose);
      addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
      await tester.pumpWidget(
        AppUiHost(
          store: AppThemeStyleStore()..value = AppThemeStyle.classic,
          home: CategoryDestination(registry: registry),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('玄幻'));
      await tester.pumpAndSettle();

      expect(find.text('状态不限'), findsOneWidget);
      expect(find.text('评分不限'), findsOneWidget);
      expect(find.text('连载低分书'), findsOneWidget);
      expect(find.text('完结高分书'), findsOneWidget);
      expect(find.byType(ClassicSearchResultSliver), findsOneWidget);
      expect(find.byType(ClassicSearchResultRow), findsNWidgets(2));
      expect(find.text('作者 作者名 · 分类结果简介'), findsOneWidget);
      expect(find.text('50万字'), findsOneWidget);
      expect(find.text('2万人在读'), findsOneWidget);
      expect(find.text('9.4分'), findsOneWidget);

      final layoutToggle = find.byKey(const Key('search-layout-toggle'));
      await tester.tap(layoutToggle);
      await tester.pumpAndSettle();
      expect(find.byType(ClassicSearchResultCard), findsNWidgets(2));
      for (final label in ['作者 作者名 · 分类结果简介', '50万字', '2万人在读', '9.4分']) {
        expect(find.text(label), findsOneWidget);
      }
      expect(requestedFilters, [null]);
      await tester.tap(layoutToggle);
      await tester.pumpAndSettle();
      expect(find.byType(ClassicSearchResultRow), findsNWidgets(2));

      final bar = find.byType(NovelFilterBar);
      expect(tester.getCenter(layoutToggle).dy, tester.getCenter(bar).dy);
      expect(tester.getRect(layoutToggle).left, tester.getRect(bar).right);
      final barHeight = tester.getSize(bar).height;
      // Local field filter narrows visible rows without a new network request.
      await tester.tap(find.text('评分不限'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(highScore));
      await tester.pumpAndSettle();
      expect(find.text('连载低分书'), findsNothing);
      expect(find.text('完结高分书'), findsOneWidget);
      expect(requestedFilters, [null]);

      // Remote filter sends `filters` query param and reloads from start.
      await tester.tap(find.text('状态不限'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('已完结'));
      await tester.pumpAndSettle();
      expect(requestedFilters, [null, '{"status":"complete"}']);
      expect(find.text('完结高分书'), findsOneWidget);

      final strip = find.byKey(const Key('novel-filter-scroll'));
      final sort = find.text('排序方式');
      final scrollable = tester.state<ScrollableState>(
        find.descendant(of: strip, matching: find.byType(Scrollable)),
      );
      expect(tester.getSize(bar).height, barHeight);
      final startFade = find.byKey(const ValueKey('novel-filter-start-fade'));
      final endFade = find.byKey(const ValueKey('novel-filter-end-fade'));
      expect(startFade, findsNothing);
      expect(endFade, findsOneWidget);
      expect(scrollable.position.maxScrollExtent, greaterThan(0));
      expect(
        tester.getCenter(sort).dy,
        tester.getCenter(find.text(highScore)).dy,
      );
      await tester.drag(strip, const Offset(-240, 0));
      await tester.pumpAndSettle();
      expect(sort.hitTestable(), findsOneWidget);
      expect(scrollable.position.pixels, greaterThan(0));
      expect(startFade, findsOneWidget);
      scrollable.position.jumpTo(scrollable.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(endFade, findsNothing);

      // The reset stays reachable while the filters move horizontally.
      final reset = find.byTooltip('清除筛选');
      expect(
        find.descendant(
          of: reset,
          matching: find.byIcon(CupertinoIcons.arrow_counterclockwise),
        ),
        findsOneWidget,
      );
      await tester.tap(reset.hitTestable());
      await tester.pumpAndSettle();
      expect(requestedFilters, [null, '{"status":"complete"}', null]);
      expect(find.text('连载低分书'), findsOneWidget);
      expect(find.text('完结高分书'), findsOneWidget);
    },
  );
}
