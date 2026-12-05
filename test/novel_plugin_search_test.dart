import 'dart:convert';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/pages/plugin_home_page.dart';
import 'package:fqapp/pages/search_page.dart';
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/services/novel_plugins.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:fqapp/widgets/search/novel_filter_bar.dart';

import 'novel_plugins_test.dart' show frame, metadata, package;
import 'support/app_ui_host.dart';
import 'support/search_finders.dart';

void main() {
  for (final source in ['fanqie', 'shuqi']) {
    testWidgets(
      '$source search does not switch sources on failure or uninstall',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        final installed = {'fanqie', 'shuqi'};
        final requests = <String>[];
        final registry = NovelPluginRegistry(
          supportsZipPackages: true,
          bridge: (action, args, _) async {
            if (action == 'list') {
              return metadata([
                for (final id in installed) package(id, '1.0.0'),
              ]);
            }
            if (action == 'uninstall') {
              installed.remove(args['sourceId']);
              return metadata(true);
            }
            requests.add(args['sourceId']!);
            return frame({'error': '插件出错'}, status: 502);
          },
        );
        addTearDown(registry.dispose);
        await registry.load();
        await tester.pumpWidget(
          MaterialApp(
            home: SearchPage(
              initialCategory: SearchCategory.book,
              initialQuery: '测试关键词',
              novelSourceId: source,
              novelRegistry: registry,
            ),
          ),
        );
        await tester.pumpAndSettle();
        // The Fanqie source also provides search discovery, so record just the
        // source identities and check none of those calls crossed into Shuqi.
        expect(requests, isNotEmpty);
        expect(requests, everyElement(source));
        requests.clear();
        await registry.uninstall(source);
        await tester.pumpAndSettle();
        expect(requests, isEmpty);
        expect(find.text('导入书源插件'), findsOneWidget);
      },
    );
  }

  testWidgets('comprehensive and media tabs search the active plugin', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final requests = <(String?, String?, String?)>[];
    final registry = NovelPluginRegistry(
      supportsZipPackages: true,
      bridge: (action, args, _) async {
        if (action == 'list') {
          return metadata([
            {
              ...package('fanqie', '1.0.0'),
              'protocol': 'json-v1',
              'capabilities': {'mediaCatalog': 1, 'audioProvider': 1},
            },
            package('example', '1.0.0'),
          ]);
        }
        final query = Uri.splitQueryString(args['query']!);
        final type = query['tab_type'];
        requests.add((args['sourceId'], args['path'], type));
        if (args['path'] == '/v1/search') {
          return frame({
            'items': [
              {'bookId': 'book-id', 'title': '书源小说'},
            ],
          });
        }
        return frame({
          'search_tabs': [
            {
              'tab_type': int.parse(type!),
              'data': [
                if (type == '11')
                  {'series_id': '1', 'title': '书源短剧', 'kind': 'video'},
                if (type == '11')
                  {'series_id': '2', 'title': '书源漫剧', 'kind': 'manju'},
              ],
            },
          ],
        });
      },
    );
    addTearDown(registry.dispose);
    await registry.load();
    await tester.pumpWidget(
      AppUiHost(
        store: AppThemeStyleStore()..value = AppThemeStyle.classic,
        home: SearchPage(
          novelRegistry: registry,
          novelSourceId: 'fanqie',
          initialQuery: '测试关键词',
        ),
      ),
    );

    Future<void> waitForResult(String title) async {
      final result = find.text(title);
      for (
        var attempt = 0;
        attempt < 200 && result.evaluate().isEmpty;
        attempt++
      ) {
        // Media responses are parsed in a background isolate.
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(result, findsOneWidget);
    }

    await waitForResult('书源漫剧');
    expect(find.text('书源短剧'), findsOneWidget);
    expect(find.text('书源小说'), findsOneWidget);
    expect(
      requests,
      unorderedEquals([
        ('fanqie', '/v1/search', null),
        for (final type in ['11', '8', '2'])
          ('fanqie', '/api/v1/search/media', type),
      ]),
    );

    requests.clear();
    await tester.tap(searchSegment('漫剧'));
    await tester.pump();
    await waitForResult('书源漫剧');
    expect(find.text('书源短剧'), findsNothing);
    expect(find.text('书源小说'), findsNothing);
    expect(requests, [('fanqie', '/api/v1/search/media', '11')]);
  });

  for (final style in AppThemeStyle.values) {
    testWidgets('${style.name} home and search share the plugin selection', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({'home.novelSource': 'fanqie'});
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final registry = NovelPluginRegistry(
        supportsZipPackages: true,
        bridge: (action, args, _) async {
          if (action == 'list') {
            return metadata([
              {
                'sourceId': 'other',
                'name': '书旗',
                'publisher': 'test-other',
                'version': '1.0.0',
                'protocol': 'json-v1',
              },
              {
                'sourceId': 'fanqie',
                'name': '番茄',
                'publisher': 'test-fanqie',
                'version': '1.0.0',
                'protocol': 'json-v1',
                'capabilities': {
                  'home': 1,
                  'mediaCatalog': 1,
                  'audioProvider': 1,
                },
                'channels': [
                  {'id': 'recommended', 'title': '推荐'},
                ],
                'searchFilters': [
                  {
                    'id': 'rating',
                    'title': '评分不限',
                    'field': 'score',
                    'options': [
                      {'id': 'high', 'title': '高评分', 'min': 9},
                    ],
                  },
                  {
                    'id': 'genre',
                    'title': '漫画题材',
                    'categories': ['manga'],
                    'options': [
                      {'id': 'adventure', 'title': '冒险'},
                    ],
                  },
                ],
              },
            ]);
          }
          expect(args['path'], '/v1/home/recommended');
          return frame({'items': []});
        },
      );
      addTearDown(registry.dispose);
      final navigator = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        AppUiHost(
          navigatorKey: navigator,
          store: AppThemeStyleStore()..value = style,
          home: PluginHomePage(registry: registry),
        ),
      );
      await tester.pumpAndSettle();

      final homeSelector = find.byKey(const Key('home_plugin_source'));
      final width = tester.getSize(homeSelector).width;
      expect(
        find.descendant(of: homeSelector, matching: find.text('番茄')),
        findsOneWidget,
      );
      final homeSearch = find.byKey(const Key('home_search_button'));
      final homeSearchRect = tester.getRect(homeSearch);
      await tester.tap(homeSearch);
      await tester.pumpAndSettle();

      if (style == AppThemeStyle.classic) {
        final searchBar = find.byKey(const ValueKey('expanded-search-bar'));
        expect(tester.getRect(searchBar).top, homeSearchRect.top);
        expect(tester.getRect(searchBar).height, homeSearchRect.height);
        await tester.enterText(find.byKey(const Key('search-input')), '作品');
        await tester.pump();
        expect(tester.getRect(searchBar).top, homeSearchRect.top);
        expect(tester.getRect(searchBar).height, homeSearchRect.height);
        await tester.tap(find.byTooltip('清空'));
        await tester.pumpAndSettle();
      }

      final searchSelector = find.byKey(const Key('search-plugin-source'));
      final categoryRow = find.byKey(const Key('search-category-tabs'));
      expect(tester.getSize(searchSelector).width, width);
      expect(
        tester.getRect(searchSelector).left,
        greaterThanOrEqualTo(tester.getRect(categoryRow).right),
      );
      expect(find.byTooltip('书源插件'), findsNothing);
      expect(searchSegment('综合'), findsOneWidget);
      expect(searchSegment('小说'), findsOneWidget);
      expect(searchSegment('短剧'), findsOneWidget);
      if (style == AppThemeStyle.classic) {
        final selectorPill = find.descendant(
          of: searchSelector,
          matching: find.byType(Ink),
        );
        final categoryChip = find.ancestor(
          of: searchSegment('短剧'),
          matching: find.byType(ChoiceChip),
        );
        expect(
          tester.getSize(selectorPill).height,
          tester.getSize(categoryChip).height,
        );
        expect(
          tester.getCenter(selectorPill).dy,
          tester.getCenter(categoryChip).dy,
        );
        final feedback = find.descendant(
          of: searchSelector,
          matching: find.byType(InkWell),
        );
        expect(tester.getRect(feedback), tester.getRect(selectorPill));
        expect(
          tester.getSize(searchSelector).height,
          greaterThan(tester.getSize(feedback).height),
        );
        final inkWell = tester.widget<InkWell>(feedback);
        expect(inkWell.customBorder, isA<StadiumBorder>());
        expect(
          inkWell.overlayColor?.resolve({WidgetState.pressed})?.a,
          greaterThan(0),
        );
      }
      expect(find.text('评分不限'), findsOneWidget);
      expect(find.text('漫画题材'), findsNothing);

      await tester.tap(searchSegment('短剧'));
      await tester.pumpAndSettle();
      expect(find.text('评分不限'), findsNothing);
      expect(find.text('漫画题材'), findsNothing);
      if (searchSegment('听书').hitTestable().evaluate().isEmpty) {
        await tester.drag(categoryRow, const Offset(-250, 0));
        await tester.pumpAndSettle();
      }
      for (final title in ['漫剧', '漫画', '听书']) {
        expect(searchSegment(title).hitTestable(), findsOneWidget);
      }
      await tester.tap(searchSegment('漫画').hitTestable());
      await tester.pumpAndSettle();
      expect(find.text('漫画题材'), findsOneWidget);
      expect(find.text('评分不限'), findsNothing);

      final selectorRect = tester.getRect(searchSelector);
      await tester.tapAt(Offset(selectorRect.center.dx, selectorRect.top + 2));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(PopupMenuItem<String>, '书旗'));
      await tester.pumpAndSettle();
      expect(searchSegment('小说'), findsOneWidget);
      expect(searchSegment('综合'), findsNothing);
      expect(searchSegment('听书'), findsNothing);
      expect(find.text('漫画题材'), findsNothing);
      navigator.currentState!.pop();
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: homeSelector, matching: find.text('书旗')),
        findsOneWidget,
      );
      expect(tester.getSize(homeSelector).width, width);
      expect(
        (await SharedPreferences.getInstance()).getString('home.novelSource'),
        'other',
      );
    });

    testWidgets('${style.name} search uses only the selected plugin filters', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      await tester.binding.setSurfaceSize(const Size(340, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      const recentTitle = '最近录入并完成编辑校对的作品合集';
      final requests = <({String? source, Map<String, String> query})>[];
      final registry = NovelPluginRegistry(
        supportsZipPackages: true,
        bridge: (action, args, _) async {
          if (action == 'list') {
            return metadata([
              {
                'sourceId': 'alpha',
                'name': '甲书源',
                'publisher': 'test-alpha',
                'version': '1.0.0',
                'protocol': 'json-v1',
                'searchFilters': [
                  {
                    'id': 'quality',
                    'title': '插件评分',
                    'field': 'score',
                    'options': [
                      {'id': 'high', 'title': '高评分', 'min': 9},
                    ],
                  },
                  {
                    'id': 'period',
                    'title': '录入时间',
                    'options': [
                      {'id': 'recent', 'title': recentTitle},
                    ],
                  },
                  {
                    'id': 'sort',
                    'title': '搜索排序',
                    'options': [
                      {'id': 'popular', 'title': '热门'},
                    ],
                  },
                ],
              },
              {
                'sourceId': 'beta',
                'name': '乙书源',
                'publisher': 'test-beta',
                'version': '1.0.0',
                'protocol': 'json-v1',
              },
            ]);
          }
          expect(args['path'], '/v1/search');
          final query = Uri.splitQueryString(args['query']!);
          requests.add((source: args['sourceId'], query: query));
          if (args['sourceId'] == 'beta') {
            return frame({
              'items': [
                {'bookId': '1', 'title': '乙书源结果'},
              ],
            });
          }
          if (query.containsKey('filters')) {
            expect(jsonDecode(query['filters']!), {'period': 'recent'});
            return frame({
              'items': [
                {'bookId': '3', 'title': '近期高分作品', 'score': 9.6},
              ],
            });
          }
          return frame({
            'items': [
              {'bookId': '1', 'title': '普通作品', 'score': 8.2},
              {
                'bookId': '2',
                'title': '高分作品',
                'score': 9.4,
                'readCount': '100000',
              },
            ],
          });
        },
      );
      addTearDown(registry.dispose);
      await tester.pumpWidget(
        AppUiHost(
          store: AppThemeStyleStore()..value = style,
          home: SearchPage(
            initialCategory: SearchCategory.book,
            initialQuery: '测试关键词',
            novelSourceId: 'alpha',
            novelRegistry: registry,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('search-input')), findsOneWidget);
      expect(find.text('普通作品'), findsOneWidget);
      expect(find.text('高分作品'), findsOneWidget);
      if (style == AppThemeStyle.classic) {
        expect(find.text('10万人在读'), findsOneWidget);
      }
      expect(find.text('状态不限'), findsNothing);
      expect(requests.single.query, {'q': '测试关键词'});

      final bar = find.byType(NovelFilterBar);
      final barHeight = tester.getSize(bar).height;
      await tester.tap(find.text('插件评分'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('高评分'));
      await tester.pumpAndSettle();
      expect(find.text('普通作品'), findsNothing);
      expect(find.text('高分作品'), findsOneWidget);
      expect(requests, hasLength(1));

      await tester.tap(find.text('录入时间'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(recentTitle));
      await tester.pumpAndSettle();
      expect(find.text('近期高分作品'), findsOneWidget);
      expect(requests.last.query.keys, unorderedEquals(['q', 'filters']));
      final strip = find.byKey(const Key('novel-filter-scroll'));
      final sort = find.text('搜索排序');
      final reset = find.byTooltip('清除筛选');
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
        tester.getCenter(find.text(recentTitle)).dy,
      );
      await tester.drag(strip, const Offset(-250, 0));
      await tester.pumpAndSettle();
      expect(sort.hitTestable(), findsOneWidget);
      expect(scrollable.position.pixels, greaterThan(0));
      expect(startFade, findsOneWidget);
      scrollable.position.jumpTo(scrollable.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(endFade, findsNothing);
      expect(
        find.descendant(
          of: reset,
          matching: find.byIcon(CupertinoIcons.arrow_counterclockwise),
        ),
        findsOneWidget,
      );
      await tester.tap(reset.hitTestable());
      await tester.pumpAndSettle();
      expect(find.text('普通作品'), findsOneWidget);
      expect(requests.last.query, {'q': '测试关键词'});
      expect(reset, findsNothing);

      await tester.tap(find.byKey(const Key('search-plugin-source')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('乙书源'));
      await tester.pumpAndSettle();
      expect(find.text('乙书源结果'), findsOneWidget);
      expect(find.text('近期高分作品'), findsNothing);
      expect(find.text('插件评分'), findsNothing);
      expect(find.text(recentTitle), findsNothing);
      expect(requests.last.source, 'beta');
      expect(requests.last.query, {'q': '测试关键词'});
    });
  }
}
