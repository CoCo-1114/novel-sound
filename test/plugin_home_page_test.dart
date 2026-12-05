import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/pages/detail_page.dart';
import 'package:fqapp/pages/player_page.dart';
import 'package:fqapp/pages/plugin_home_page.dart';
import 'package:fqapp/services/app_log.dart';
import 'package:fqapp/services/novel_plugins.dart';
import 'package:fqapp/services/app_style_tokens.dart';
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/services/home_feed_cache.dart';
import 'package:fqapp/widgets/home/classic_home_rank_rail.dart';
import 'package:fqapp/widgets/home/home_design.dart';
import 'package:fqapp/widgets/home/home_tab_bar.dart';
import 'package:fqapp/widgets/reorderable_row.dart';
import 'package:fqapp/widgets/search/novel_filter_bar.dart';
import 'package:fqapp/widgets/wenku/sliver_masonry_grid.dart';
import 'package:hive_ce_flutter/hive_ce_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'novel_plugins_test.dart' show frame, metadata;
import 'support/secure_key_storage_mock.dart';

void main() {
  testWidgets('cached plugin filters appear before the first home response', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    SharedPreferences.setMockInitialValues({});
    final directory = Directory.systemTemp.createTempSync(
      'fqapp-filter-cache-',
    );
    final cache = HomeFeedCache.instance;
    addTearDown(() async {
      HomeFeedCache.hiveReady = false;
      await cache.close();
      await Hive.close();
      directory.deleteSync(recursive: true);
    });
    await tester.runAsync(() async {
      Hive.init(directory.path);
      HomeFeedCache.hiveReady = true;
      await cache.warmUp();
      await cache.savePlugin(
        'other_source',
        'cache-key',
        'books',
        [
          MediaItem(
            id: '100',
            title: '缓存书单',
            cover: '',
            author: '',
            badge: '',
            ep: '',
            kind: 'book',
          ),
        ],
        pluginVersion: '1.0.0',
        filters: const [
          NovelSearchFilter('status', '状态', null, [
            NovelSearchFilterOption('ended', '完结', null, null),
          ]),
        ],
      );
      await cache.close();
      await cache.warmUp();
    });

    final page = Completer<Uint8List>();
    final registry = NovelPluginRegistry(
      supportsZipPackages: true,
      bridge: (action, args, _) async {
        if (action == 'list') {
          return metadata([
            {
              'sourceId': 'other_source',
              'name': '测试书源',
              'version': '1.0.0',
              'publisher': 'cache-key',
              'protocol': 'json-v1',
              'capabilities': {'home': 1},
              'channels': [
                {'id': 'books', 'title': '书单'},
              ],
            },
          ]);
        }
        return page.future;
      },
    );
    addTearDown(registry.dispose);

    await tester.pumpWidget(
      MaterialApp(home: PluginHomePage(registry: registry)),
    );
    await tester.pump();
    expect(find.text('缓存书单'), findsOneWidget);
    final filterButton = find.byTooltip('全部筛选');
    expect(filterButton, findsOneWidget);
    expect(page.isCompleted, isFalse);

    await tester.tap(filterButton);
    await tester.pumpAndSettle();
    expect(find.text('完结'), findsOneWidget);
    expect(page.isCompleted, isFalse);
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();

    // The cache round trip is complete. Keep the refresh assertions in
    // Flutter's fake clock without starting another asynchronous Hive write.
    HomeFeedCache.hiveReady = false;
    page.complete(
      frame({
        'items': [
          {'bookId': '101', 'title': '刷新书单'},
        ],
      }),
    );
    await tester.pumpAndSettle();
    expect(find.text('刷新书单'), findsOneWidget);
    expect(filterButton, findsNothing);
  });

  testWidgets('plugin home keeps its masonry layout while appending a page', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final nextPage = Completer<Uint8List>();
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    var requestedNextPage = false;

    List<Map<String, String>> books(int start, int count) => [
      for (var i = start; i < start + count; i++)
        {'bookId': 'book-$i', 'title': 'Book $i'},
    ];

    final registry = NovelPluginRegistry(
      supportsZipPackages: true,
      bridge: (action, args, _) async {
        if (action == 'list') {
          return metadata([
            {
              'sourceId': 'pagination_fixture',
              'name': 'Pagination fixture',
              'version': '1.0.0',
              'publisher': 'fixture-key',
              'protocol': 'json-v1',
              'capabilities': {'home': 1},
              'channels': [
                {'id': 'books', 'title': '书单'},
              ],
            },
          ]);
        }
        if (Uri.splitQueryString(args['query'] ?? '')['cursor'] == 'next') {
          requestedNextPage = true;
          return nextPage.future;
        }
        return frame({'items': books(0, 30), 'nextCursor': 'next'});
      },
    );
    addTearDown(registry.dispose);

    SliverMasonryGrid grid() => tester.widget(find.byType(SliverMasonryGrid));
    await tester.pumpWidget(
      MaterialApp(
        home: PluginHomePage(registry: registry, scrollController: scroll),
      ),
    );
    await tester.pumpAndSettle();
    final layoutKey = grid().layoutKey;
    expect(grid().delegate.estimatedChildCount, 30);

    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pump();
    expect(requestedNextPage, isTrue);
    expect(grid().layoutKey, layoutKey);

    nextPage.complete(frame({'items': books(30, 10)}));
    await tester.pumpAndSettle();
    expect(grid().delegate.estimatedChildCount, 40);
    expect(grid().layoutKey, layoutKey);
  });

  testWidgets('home cards display the fields supplied by each channel', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    const channels = [
      (id: 'recommended', label: '推荐', kind: 'book'),
      (id: 'novels', label: '小说', kind: 'book'),
      (id: 'dramas', label: '短剧', kind: 'video'),
      (id: 'animated', label: '漫剧', kind: 'manju'),
      (id: 'comics', label: '漫画', kind: 'manga'),
      (id: 'audiobooks', label: '听书', kind: 'audio'),
    ];
    final requests = <String>[];
    final registry = NovelPluginRegistry(
      supportsZipPackages: true,
      bridge: (action, args, _) async {
        if (action == 'list') {
          return metadata([
            {
              'sourceId': 'showcase',
              'name': '测试书源',
              'version': '1.0.0',
              'publisher': 'test',
              'protocol': 'json-v1',
              'capabilities': {
                'home': 1,
                'mediaCatalog': 1,
                'audioProvider': 1,
              },
              'channels': [
                for (final channel in channels)
                  {
                    'id': channel.id,
                    'title': channel.label,
                    'kind': channel.kind,
                  },
              ],
            },
          ]);
        }
        final path = args['path']!;
        requests.add(path);
        final channel = channels.singleWhere(
          (entry) => path == '/v1/home/${entry.id}',
        );
        return frame({
          'items': [
            {
              if (channel.kind == 'book') ...{
                'bookId': channel.id,
                'wordNumber': 240000,
                'creationStatus': 1,
              } else ...{
                'id': channel.id,
                'kind': channel.kind,
                'episodes': 12,
              },
              'title': '作品 ${channel.label}',
              'author': '作者名',
              'intro': '作品简介',
              'score': channel.kind == 'book' ? 9.4 : '9.4',
              'readCount': '50000',
              'tags': ['冒险题材'],
            },
          ],
        });
      },
    );
    addTearDown(registry.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          extensions: [AppStyleTokens.forStyle(AppThemeStyle.classic)],
        ),
        home: PluginHomePage(registry: registry),
      ),
    );
    await tester.pumpAndSettle();

    for (final channel in channels) {
      if (channel.id != 'recommended') {
        final tab = find.descendant(
          of: find.byType(HomeTabBar),
          matching: find.text(channel.label),
        );
        await tester.tap(tab);
        await tester.pumpAndSettle();
      }
      expect(find.text('作品 ${channel.label}'), findsOneWidget);
      expect(find.text('作者 作者名 · 作品简介'), findsOneWidget);
      expect(find.text('9.4分'), findsOneWidget);
      expect(find.text('冒险题材'), findsOneWidget);
      final length = switch (channel.kind) {
        'book' => '24万字',
        'manga' => '共12话',
        _ => '共12集',
      };
      expect(find.text(length), findsOneWidget);
      final audience = switch (channel.kind) {
        'video' || 'manju' => '5万人在看',
        'audio' => '5万人在听',
        _ => '5万人在读',
      };
      expect(find.text(audience), findsOneWidget);
      if (channel.kind == 'book') {
        expect(find.text('连载中'), findsOneWidget);
      }
    }
    expect(requests, [
      for (final channel in channels) '/v1/home/${channel.id}',
    ]);
  });

  testWidgets('plugin drama and manju cards route playback to their source', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const nativePlayer = MethodChannel('fqapp/native_player');
    const nativeEvents = MethodChannel('fqapp/native_player/events');
    final openedUrls = <String>[];
    messenger.setMockMethodCallHandler(nativeEvents, (_) async => null);
    messenger.setMockMethodCallHandler(nativePlayer, (call) async {
      if (call.method != 'create') return null;
      openedUrls.add(call.arguments['cdnUrl'] as String);
      final id = openedUrls.length;
      await messenger.handlePlatformMessage(
        nativeEvents.name,
        const StandardMethodCodec().encodeSuccessEnvelope({
          'playerId': id,
          'type': 'created',
          'value': id,
        }),
        (_) {},
      );
      return {'playerId': id, 'textureId': id};
    });
    SharedPreferences.setMockInitialValues({'drama_feature_enabled': false});
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(() => messenger.setMockMethodCallHandler(nativePlayer, null));
    addTearDown(() => messenger.setMockMethodCallHandler(nativeEvents, null));

    final requests = <(String?, String?)>[];
    final registry = NovelPluginRegistry(
      supportsZipPackages: true,
      bridge: (action, args, _) async {
        if (action == 'list') {
          return metadata([
            {
              'sourceId': 'media_source',
              'name': '测试剧集',
              'version': '1.0.0',
              'publisher': 'media-key',
              'protocol': 'json-v1',
              'capabilities': {'home': 1, 'mediaCatalog': 1},
              'channels': [
                {'id': 'videos', 'title': '剧集'},
              ],
            },
          ]);
        }
        final path = args['path'];
        requests.add((args['sourceId'], path));
        if (path == '/v1/home/videos') {
          return frame({
            'items': [
              for (final kind in ['video', 'manju'])
                {
                  'id': 'series-$kind',
                  'title': '测试 $kind',
                  'kind': kind,
                  'episodeId': 'episode-$kind',
                },
            ],
          });
        }
        if (path != null && path.startsWith('/api/v1/videos/')) {
          return frame({
            'code': 0,
            'data': {
              'video_url':
                  'https://example.invalid/${path.split('/').last}.mp4',
            },
          });
        }
        return frame({'code': 0, 'data': {}});
      },
    );
    addTearDown(registry.dispose);

    try {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(
            extensions: [AppStyleTokens.forStyle(AppThemeStyle.classic)],
          ),
          home: PluginHomePage(registry: registry),
        ),
      );
      await tester.pumpAndSettle();
      for (final kind in ['video', 'manju']) {
        await tester.tap(find.text('测试 $kind'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        final detail = tester.widget<DetailPage>(find.byType(DetailPage));
        expect(detail.novelApi, same(registry.mediaApi('media_source')));

        final play = find.byKey(const Key('detail_read_button')).hitTestable();
        for (var attempt = 0; attempt < 20 && !tester.any(play); attempt++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(play, findsOneWidget);
        await tester.tap(play);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        final expectedUrl = 'https://example.invalid/episode-$kind.mp4';
        for (
          var attempt = 0;
          attempt < 20 && !openedUrls.contains(expectedUrl);
          attempt++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        final player = tester.widget<PlayerPage>(find.byType(PlayerPage));
        expect(player.kind, kind);
        expect(player.source, 'media_source');
        expect(player.eps.single.itemId, 'episode-$kind');
        expect(player.mediaApi, same(detail.novelApi));
        expect(
          requests,
          contains(('media_source', '/api/v1/videos/episode-$kind')),
        );
        expect(openedUrls, contains(expectedUrl));
        final navigator = tester.state<NavigatorState>(find.byType(Navigator));
        navigator.pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        navigator.pop();
        await tester.pumpAndSettle();
      }
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      await tester.pump(const Duration(seconds: 31));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump(const Duration(seconds: 31));
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets(
    'home swipes between visible channels and keeps scroll positions',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({
        'home.novelChannels.swipe_fixture':
            '[["recommended",true],["hidden",false],["novels",true]]',
      });
      final paths = <String>[];
      final registry = NovelPluginRegistry(
        supportsZipPackages: true,
        bridge: (action, args, _) async {
          if (action == 'list') {
            return metadata([
              {
                'sourceId': 'swipe_fixture',
                'name': '横滑测试',
                'version': '1.0.0',
                'publisher': 'swipe-key',
                'protocol': 'json-v1',
                'capabilities': {'home': 1},
                'channels': [
                  {'id': 'novels', 'title': '小说'},
                  {'id': 'hidden', 'title': '隐藏栏目'},
                  {'id': 'recommended', 'title': '推荐'},
                ],
              },
            ]);
          }
          final path = args['path']!;
          paths.add(path);
          final channel = path.split('/').last;
          return frame({
            'items': [
              for (var index = 0; index < 30; index++)
                {'bookId': '$channel-$index', 'title': '$channel 书目 $index'},
            ],
          });
        },
      );
      addTearDown(registry.dispose);
      final shellScroll = ScrollController();
      addTearDown(shellScroll.dispose);
      Finder feed(String channel) =>
          find.byKey(PageStorageKey(('swipe_fixture', channel))).hitTestable();
      int selectedIndex() =>
          tester.widget<HomeTabBar>(find.byType(HomeTabBar)).selectedIndex;

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(
            extensions: [AppStyleTokens.forStyle(AppThemeStyle.classic)],
          ),
          home: PluginHomePage(
            registry: registry,
            scrollController: shellScroll,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(paths, ['/v1/home/recommended']);
      expect(find.text('隐藏栏目'), findsNothing);
      expect(selectedIndex(), 0);

      final recommendedPosition = shellScroll.position;
      await tester.drag(feed('recommended'), const Offset(0, -360));
      await tester.pumpAndSettle();
      final recommendedOffset = recommendedPosition.pixels;
      expect(recommendedOffset, greaterThan(0));
      expect(selectedIndex(), 0);

      await tester.fling(feed('recommended'), const Offset(300, 0), 1200);
      await tester.pumpAndSettle();
      expect(selectedIndex(), 0);

      await tester.fling(feed('recommended'), const Offset(-300, 0), 1200);
      await tester.pumpAndSettle();
      expect(selectedIndex(), 1);
      expect(feed('novels'), findsOneWidget);
      expect(shellScroll.position, isNot(same(recommendedPosition)));
      expect(paths, ['/v1/home/recommended', '/v1/home/novels']);

      await tester.fling(feed('novels'), const Offset(-300, 0), 1200);
      await tester.pumpAndSettle();
      expect(selectedIndex(), 1);

      await tester.fling(feed('novels'), const Offset(300, 0), 1200);
      await tester.pumpAndSettle();
      expect(selectedIndex(), 0);
      expect(shellScroll.position, same(recommendedPosition));
      expect(shellScroll.offset, closeTo(recommendedOffset, 0.01));

      await tester.tap(find.text('小说'));
      await tester.pumpAndSettle();
      expect(selectedIndex(), 1);
      expect(feed('novels'), findsOneWidget);
      expect(paths, ['/v1/home/recommended', '/v1/home/novels']);
    },
  );

  for (final style in AppThemeStyle.values) {
    testWidgets(
      '${style.name} home remembers the selected source and its channels',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        Widget app(Widget home) => MaterialApp(
          theme: ThemeData(extensions: [AppStyleTokens.forStyle(style)]),
          home: home,
        );
        SharedPreferences.setMockInitialValues({});
        final calls = <(String?, String?)>[];
        final oldResponse = Completer<Map<String, Object>>();
        final registry = NovelPluginRegistry(
          supportsZipPackages: true,
          bridge: (action, args, _) async {
            if (action == 'list') {
              return metadata([
                {
                  'sourceId': 'fanqie',
                  'name': '番茄',
                  'version': '1.0.6',
                  'publisher': 'fanqie-key',
                  'protocol': 'native-v1',
                  'bookstoreFeed': true,
                },
                {
                  'sourceId': 'qimao',
                  'name': '七猫小说',
                  'version': '1.0.0',
                  'publisher': 'qimao-key',
                  'protocol': 'json-v1',
                  'capabilities': {'home': 1},
                  'channels': [
                    {'id': 'popular', 'title': '七猫推荐'},
                    {'id': 'complete', 'title': '七猫完本'},
                  ],
                },
              ]);
            }
            calls.add((args['sourceId'], args['path']));
            if (args['sourceId'] == 'fanqie') {
              return frame(await oldResponse.future);
            }
            return frame({
              'items': [
                {'bookId': '42', 'title': '七猫书籍'},
              ],
            });
          },
        );
        addTearDown(registry.dispose);
        await tester.pumpWidget(app(PluginHomePage(registry: registry)));
        await tester.pump(const Duration(milliseconds: 40));
        expect(find.text('番茄'), findsOneWidget);
        expect(find.text('小说'), findsOneWidget);
        final sourceButton = find.byKey(const Key('home_plugin_source'));
        final buttonRect = tester.getRect(sourceButton);
        final triggerRadius = BorderRadius.circular(20);
        expect(
          tester.widget<PopupMenuButton<String>>(sourceButton).borderRadius,
          triggerRadius,
        );
        expect(
          find.ancestor(
            of: sourceButton,
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is Material &&
                  widget.clipBehavior == Clip.antiAlias &&
                  widget.borderRadius == triggerRadius,
            ),
          ),
          findsOneWidget,
        );

        await tester.tap(sourceButton);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 320));
        final activeItem = find.widgetWithText(PopupMenuItem<String>, '番茄');
        final activeRect = tester.getRect(activeItem);
        expect(activeRect.top, buttonRect.bottom + 10);
        if (style == AppThemeStyle.classic) {
          expect(activeRect.left, buttonRect.left);
        } else {
          expect(activeRect.right, buttonRect.right);
        }
        expect(activeRect.width, lessThan(224));
        expect(activeRect.height, 48);
        expect(
          find.descendant(
            of: activeItem,
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is Semantics && widget.properties.selected == true,
            ),
          ),
          findsOneWidget,
        );
        await tester.tap(find.widgetWithText(PopupMenuItem<String>, '七猫小说'));
        await tester.pumpAndSettle();
        expect(tester.getSize(sourceButton).width, buttonRect.width);
        expect(find.text('七猫推荐'), findsOneWidget);
        expect(find.text('七猫书籍'), findsOneWidget);
        expect(find.text('小说'), findsNothing);
        expect(calls, contains(('qimao', '/v1/home/popular')));

        oldResponse.complete({'data': {}});
        await tester.pumpAndSettle();
        expect(find.text('七猫书籍'), findsOneWidget);

        await tester.tap(find.byKey(const Key('home_manage_channels')));
        await tester.pumpAndSettle();
        final channelList = find.byType(ReorderableListView);
        final firstChannel = find.byKey(const ValueKey('popular'));
        final secondChannelHandle = find.descendant(
          of: find.byKey(const ValueKey('complete')),
          matching: find.byType(ReorderableRowHandle),
        );
        final from = tester.getCenter(secondChannelHandle);
        final to = tester.getCenter(firstChannel);
        final drag = await tester.startGesture(from);
        await drag.moveBy(const Offset(0, -24));
        await tester.pump();
        await drag.moveTo(Offset(from.dx, to.dy + 10));
        await tester.pumpAndSettle();

        final proxy = find.byType(ReorderableRowProxy);
        final material = tester.widget<Material>(
          find.descendant(of: proxy, matching: find.byType(Material)).first,
        );
        expect(
          material.color,
          homeSheetColor(HomePalette.of(tester.element(channelList))),
        );
        expect(material.elevation, 0);
        expect(
          find.descendant(
            of: proxy,
            matching: find.byType(ReorderableRowHandle),
          ),
          findsOneWidget,
        );
        await drag.up();
        await tester.pumpAndSettle();
        expect(proxy, findsNothing);
        expect(
          tester.getCenter(secondChannelHandle).dy,
          lessThan(tester.getCenter(firstChannel).dy),
        );
        await tester.tap(find.text('完成'));
        await tester.pumpAndSettle();
        expect(
          tester.getCenter(find.text('七猫完本')).dx,
          lessThan(tester.getCenter(find.text('七猫推荐')).dx),
        );

        await tester.tap(find.byKey(const Key('home_manage_channels')));
        await tester.pumpAndSettle();
        final switchRow = find.ancestor(
          of: find.text('七猫推荐').last,
          matching: find.byType(ListTile),
        );
        await tester.tap(
          find.descendant(of: switchRow, matching: find.byType(Switch)),
        );
        await tester.tap(find.text('完成'));
        await tester.pumpAndSettle();
        expect(find.text('七猫推荐'), findsNothing);
        expect(find.text('七猫完本'), findsOneWidget);
        expect(calls, contains(('qimao', '/v1/home/complete')));

        await tester.pumpWidget(app(const SizedBox()));
        await tester.pumpWidget(app(PluginHomePage(registry: registry)));
        await tester.pumpAndSettle();
        final sourceName = find.text('七猫小说');
        expect(sourceName, findsOneWidget);
        expect(find.text('七猫推荐'), findsNothing);
        expect(find.text('七猫完本'), findsOneWidget);

        final start = tester.getTopLeft(sourceName).dx;
        await tester.pump(const Duration(seconds: 1));
        await tester.pump(const Duration(milliseconds: 400));
        expect(tester.getTopLeft(sourceName).dx, lessThan(start));
        expect(tester.getSize(sourceButton).width, buttonRect.width);

        await tester.pump(const Duration(seconds: 1));
        await tester.pump(const Duration(seconds: 1));
        await tester.pump(const Duration(seconds: 1));
        expect(tester.getTopLeft(sourceName).dx, closeTo(start, 0.01));
      },
    );
  }

  testWidgets('custom home channel uses the common local and remote filters', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    SharedPreferences.setMockInitialValues({'drama_feature_enabled': false});
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final queries = <String>[];
    final registry = NovelPluginRegistry(
      supportsZipPackages: true,
      bridge: (action, args, _) async {
        if (action == 'list') {
          return metadata([
            {
              'sourceId': 'otherwise_test',
              'name': '测试书源',
              'version': '1.0.0',
              'publisher': 'test-key',
              'protocol': 'json-v1',
              'capabilities': {'home': 1},
              'channels': [
                {'id': 'book-picks', 'title': '精选书单'},
                {'id': 'fresh', 'title': '无筛选栏目'},
              ],
            },
          ]);
        }
        if (args['path'] == '/v1/home/book-picks') {
          final query = args['query'] ?? '';
          queries.add(query);
          final parsed = Uri.splitQueryString(query);
          final filtered = parsed['filters']?.contains('editor') == true;
          return frame({
            'filters': [
              {
                'id': 'comp',
                'title': '综合',
                'options': [
                  {'id': 'editor', 'title': '编辑推荐'},
                ],
              },
              {
                'id': 'status',
                'title': '状态不限',
                'field': 'creationStatus',
                'options': [
                  {'id': 'end', 'title': '完结', 'min': 0, 'max': 1},
                ],
              },
            ],
            'items': filtered
                ? [
                    {'bookId': '201', 'title': '编辑推荐书', 'creationStatus': 0},
                  ]
                : [
                    {'bookId': '101', 'title': '普通完结书', 'creationStatus': 0},
                    {'bookId': '102', 'title': '普通连载书', 'creationStatus': 1},
                  ],
            'nextCursor': null,
          });
        }
        if (args['path'] == '/v1/home/fresh') {
          return frame({
            'items': [
              {'bookId': '301', 'title': '无筛选书单'},
            ],
          });
        }
        return frame({'code': 0, 'data': {}});
      },
    );
    addTearDown(registry.dispose);

    try {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(
            extensions: [AppStyleTokens.forStyle(AppThemeStyle.classic)],
          ),
          home: PluginHomePage(registry: registry),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('普通完结书'), findsOneWidget);
      expect(find.text('普通连载书'), findsOneWidget);
      final filterButton = find.byTooltip('全部筛选');
      expect(filterButton, findsOneWidget);
      expect(find.text('编辑推荐'), findsNothing);
      expect(queries, ['']);

      Future<void> openFilters() async {
        await tester.tap(filterButton);
        await tester.pumpAndSettle();
        expect(find.text('综合'), findsOneWidget);
        expect(find.text('状态不限'), findsOneWidget);
      }

      Future<void> closeFilters() async {
        await tester.tap(find.byTooltip('关闭'));
        await tester.pumpAndSettle();
      }

      // Local field filter applies in memory without issuing a home request.
      await openFilters();
      await tester.tap(find.text('完结'));
      await tester.pumpAndSettle();
      await closeFilters();
      expect(find.text('完结'), findsOneWidget);
      expect(find.text('普通完结书'), findsOneWidget);
      expect(find.text('普通连载书'), findsNothing);
      expect(queries.length, 1);

      // Remote filter reloads from page 1 with encoded filters.
      await openFilters();
      await tester.tap(find.text('编辑推荐'));
      await tester.pumpAndSettle();
      await closeFilters();
      expect(find.text('编辑推荐'), findsOneWidget);
      expect(find.text('编辑推荐书'), findsOneWidget);
      expect(queries.length, 2);
      expect(
        Uri.splitQueryString(queries.last)['filters'],
        '{"comp":"editor"}',
      );

      await openFilters();
      await tester.tap(find.text('清除筛选'));
      await tester.pumpAndSettle();
      await closeFilters();
      expect(find.text('普通完结书'), findsOneWidget);
      expect(find.text('普通连载书'), findsOneWidget);
      expect(queries.length, 3);
      expect(queries.last, '');

      await tester.tap(find.text('无筛选栏目'));
      await tester.pumpAndSettle();
      expect(find.text('无筛选书单'), findsOneWidget);
      expect(filterButton.hitTestable(), findsNothing);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets(
    'Fanqie novel strip shows only selected filters and fades at overflow',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      SharedPreferences.setMockInitialValues({'drama_feature_enabled': false});
      const connectivity = MethodChannel(
        'dev.fluttercommunity.plus/connectivity',
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(connectivity, (_) async => ['wifi']);
      addTearDown(() => messenger.setMockMethodCallHandler(connectivity, null));
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final requests = <Map<String, dynamic>>[];
      final registry = NovelPluginRegistry(
        supportsZipPackages: true,
        bridge: (action, args, _) async {
          if (action == 'list') {
            return metadata([
              {
                'sourceId': 'fanqie_category_v2',
                'name': '番茄（新版分类）',
                'version': '1.0.26',
                'publisher': 'test-key',
                'protocol': 'json-v1',
                'capabilities': {'home': 1},
                'channels': [
                  {'id': 'novels', 'title': '小说'},
                  {'id': 'comics', 'title': '漫画'},
                ],
              },
            ]);
          }
          if (args['path'] != '/v1/home/novels') {
            return frame({'items': []});
          }
          final query = Uri.splitQueryString(args['query'] ?? '');
          final filters = jsonDecode(query['filters'] ?? '{}') as Map;
          requests.add(Map<String, dynamic>.from(filters));
          return frame({
            'filters': [
              {
                'id': 'genre',
                'title': '题材',
                'options': [
                  {'id': 'fantasy', 'title': '奇幻仙侠'},
                  {'id': 'history', 'title': '历史古代'},
                  {'id': 'mystery', 'title': '悬疑脑洞'},
                ],
              },
              {
                'id': 'status',
                'title': '更新状态',
                'options': [
                  {'id': 'finished', 'title': '完结'},
                  {'id': 'ongoing', 'title': '连载中'},
                ],
              },
              {
                'id': 'time',
                'title': '上架时间',
                'options': [
                  {'id': 'last-year', 'title': '一年内上架'},
                ],
              },
              {
                'id': 'length',
                'title': '字数',
                'options': [
                  {'id': 'long', 'title': '200 万字以上'},
                ],
              },
              {
                'id': 'rating',
                'title': '口碑',
                'options': [
                  {'id': 'readers', 'title': '高口碑读者推荐作品'},
                ],
              },
            ],
            'items': [
              {'bookId': '123', 'title': filters.isEmpty ? '默认书单' : '筛选书单'},
            ],
          });
        },
      );
      addTearDown(registry.dispose);

      await tester.pumpWidget(
        MaterialApp(home: PluginHomePage(registry: registry)),
      );
      await tester.pumpAndSettle();
      expect(requests, [isEmpty]);
      final selectedFilters = find.byKey(
        const ValueKey('novel-home-selected-filters'),
      );
      final endFade = find.byKey(const ValueKey('novel-home-filter-end-fade'));
      Finder tag(String label) =>
          find.descendant(of: selectedFilters, matching: find.text(label));
      final fullFilters = find.byTooltip('全部筛选');
      final arrowPosition = tester.getCenter(fullFilters);
      expect(selectedFilters, findsNothing);
      expect(find.text('完结'), findsNothing);
      expect(endFade, findsNothing);

      Future<void> openPanel() async {
        await tester.tap(fullFilters);
        await tester.pumpAndSettle();
        expect(find.text('全部筛选'), findsOneWidget);
      }

      Future<void> pickOption(String label) async {
        final option = find.descendant(
          of: find.byType(BottomSheet),
          matching: find.text(label),
        );
        await tester.ensureVisible(option);
        await tester.pumpAndSettle();
        await tester.tap(option);
        await tester.pumpAndSettle();
      }

      Future<void> closePanel() async {
        await tester.tap(find.byTooltip('关闭'));
        await tester.pumpAndSettle();
      }

      await openPanel();
      expect(find.text('题材'), findsOneWidget);
      await pickOption('完结');
      await closePanel();
      expect(requests.last, {'status': 'finished'});
      expect(find.text('筛选书单'), findsOneWidget);
      expect(tag('完结'), findsOneWidget);
      expect(tag('连载中'), findsNothing);
      expect(tag('一年内上架'), findsNothing);
      expect(endFade, findsNothing);

      await openPanel();
      await pickOption('一年内上架');
      await pickOption('200 万字以上');
      await pickOption('历史古代');
      await pickOption('高口碑读者推荐作品');
      await closePanel();
      const chosen = {
        'status': 'finished',
        'time': 'last-year',
        'length': 'long',
        'genre': 'history',
      };
      expect(requests.last, {...chosen, 'rating': 'readers'});
      expect(tag('奇幻仙侠'), findsNothing);
      expect(tester.getCenter(tag('完结')).dy, tester.getCenter(tag('一年内上架')).dy);
      expect(endFade, findsOneWidget);

      final lateOption = tag('高口碑读者推荐作品');
      expect(lateOption.hitTestable(), findsNothing);
      await tester.fling(selectedFilters, const Offset(-260, 0), 700);
      await tester.pumpAndSettle();
      expect(lateOption.hitTestable(), findsOneWidget);
      expect(endFade, findsNothing);
      expect(tester.getCenter(fullFilters), arrowPosition);
      await tester.tap(lateOption);
      await tester.pumpAndSettle();
      expect(requests.last, chosen);
      expect(lateOption, findsNothing);

      await openPanel();
      await tester.tap(find.text('清除筛选'));
      await tester.pumpAndSettle();
      expect(requests.last, isEmpty);
      await closePanel();
      expect(selectedFilters, findsNothing);
      expect(fullFilters, findsOneWidget);
      expect(find.text('默认书单'), findsOneWidget);
    },
  );

  testWidgets(
    'the first visible channel loads its books before a separate rank preview',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      SharedPreferences.setMockInitialValues({
        'drama_feature_enabled': false,
        'home.novelChannels.qimao_rank_test':
            '[["recommended",false],["books",true]]',
      });
      mockSecureKeyStorage();
      const connectivity = MethodChannel(
        'dev.fluttercommunity.plus/connectivity',
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(connectivity, (_) async => ['wifi']);
      addTearDown(() => messenger.setMockMethodCallHandler(connectivity, null));
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final boardQueries = <String>[];
      final requests = <String>[];
      final firstBoard = Completer<Uint8List>();
      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      final registry = NovelPluginRegistry(
        supportsZipPackages: true,
        bridge: (action, args, _) async {
          if (action == 'list') {
            return metadata([
              {
                'sourceId': 'qimao_rank_test',
                'name': '排行测试源',
                'version': '1.0.0',
                'publisher': 'rank-key',
                'protocol': 'json-v1',
                'capabilities': {'home': 1, 'rankings': 1},
                'channels': [
                  {'id': 'recommended', 'title': '推荐'},
                  {'id': 'books', 'title': '书目'},
                ],
              },
            ]);
          }
          final path = args['path'] ?? '';
          requests.add(path);
          if (path == '/v1/home/books') {
            return frame({
              'items': [
                {'bookId': 'rec-1', 'title': '推荐网格书'},
                for (var index = 0; index < 30; index++)
                  {'bookId': 'extra-$index', 'title': '补充网格书 $index'},
              ],
            });
          }
          if (path == '/v1/rankings') {
            return frame({
              'rankId': 'novel',
              'tabs': [
                {'name': '推荐榜', 'algo': 1},
                {'name': '必读榜', 'algo': 2},
              ],
              'categories': [
                {'name': '男生榜', 'id': 10},
                {'name': '女生榜', 'id': 20},
              ],
            });
          }
          if (path == '/v1/rankings/novel') {
            final query = args['query'] ?? '';
            boardQueries.add(query);
            final algo = Uri.splitQueryString(query)['algo'];
            if (algo == '1') return firstBoard.future;
            return frame({
              'entries': [
                {'position': 1, 'id': 'rank-201', 'title': '必读榜第一名'},
              ],
            });
          }
          if (path == '/v1/books/rank-201') {
            return frame({
              'bookId': 'rank-201',
              'title': '必读榜第一名',
              'author': '必读作者',
            });
          }
          return frame({'code': 0, 'data': {}});
        },
      );
      addTearDown(registry.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(
            extensions: [AppStyleTokens.forStyle(AppThemeStyle.classic)],
          ),
          home: PluginHomePage(registry: registry, scrollController: scroll),
        ),
      );
      await tester.pumpAndSettle();

      expect(requests, [
        '/v1/home/books',
        '/v1/rankings',
        '/v1/rankings/novel',
      ]);
      expect(find.text('推荐网格书'), findsOneWidget);
      expect(find.text('推荐榜第一名'), findsNothing);
      expect(find.text('排行榜'), findsOneWidget);

      scroll.jumpTo(500);
      await tester.pumpAndSettle();
      final visibleBook = find.textContaining('补充网格书').hitTestable().first;
      final title = tester.widget<Text>(visibleBook);
      final anchor = find.text(title.data ?? title.textSpan!.toPlainText());
      final anchorY = tester.getTopLeft(anchor).dy;

      firstBoard.complete(
        frame({
          'entries': [
            {'position': 1, 'id': 'rank-101', 'title': '推荐榜第一名'},
          ],
        }),
      );
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(anchor).dy, closeTo(anchorY, 0.1));
      scroll.jumpTo(0);
      await tester.pumpAndSettle();

      expect(find.text('排行榜'), findsOneWidget);
      expect(find.text('推荐榜'), findsOneWidget);
      expect(find.text('必读榜'), findsOneWidget);
      expect(find.text('推荐榜第一名'), findsOneWidget);
      expect(find.text('推荐网格书'), findsOneWidget);
      expect(
        Uri.splitQueryString(boardQueries.single),
        containsPair('algo', '1'),
      );
      expect(
        Uri.splitQueryString(boardQueries.single),
        containsPair('categoryId', '10'),
      );

      await tester.tap(find.text('必读榜'));
      await tester.pumpAndSettle();

      expect(find.text('必读榜第一名'), findsOneWidget);
      expect(find.text('推荐榜第一名'), findsNothing);
      expect(
        Uri.splitQueryString(boardQueries.last),
        containsPair('algo', '2'),
      );
      expect(
        Uri.splitQueryString(boardQueries.last),
        containsPair('categoryId', '10'),
      );

      await tester.tap(find.text('必读榜第一名'));
      await tester.pumpAndSettle();
      final detail = tester.widget<DetailPage>(find.byType(DetailPage));
      expect(detail.item.source, 'qimao_rank_test');
      expect(detail.item.id, 'rank-201');
    },
  );

  testWidgets('an inline rank preview follows the first visible channel', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({});
    final requests = <String>[];
    final registry = NovelPluginRegistry(
      supportsZipPackages: true,
      bridge: (action, args, _) async {
        if (action == 'list') {
          return metadata([
            {
              'sourceId': 'inline_rank_source',
              'name': '内嵌榜单测试',
              'publisher': 'inline-rank-key',
              'version': '1.0.0',
              'protocol': 'json-v1',
              'capabilities': {'home': 1, 'rankings': 1},
              'channels': [
                {'id': 'fiction', 'title': '小说馆'},
                {'id': 'finished', 'title': '完本馆'},
              ],
            },
          ]);
        }
        final path = args['path']!;
        requests.add(path);
        final fiction = path == '/v1/home/fiction';
        return frame({
          'items': [
            {'bookId': 'book-1', 'title': fiction ? '小说馆作品' : '完本馆作品'},
          ],
          'rankPreview': {
            'rankId': 'novel',
            'tabs': [
              {'name': '人气榜', 'algo': 1},
              {'name': '完本榜', 'algo': 2},
            ],
            'algo': fiction ? 1 : 2,
            'categoryId': 0,
            'entries': [
              {'id': 'rank-1', 'title': fiction ? '小说馆榜首' : '完本馆榜首'},
            ],
          },
        });
      },
    );
    addTearDown(registry.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          extensions: [AppStyleTokens.forStyle(AppThemeStyle.classic)],
        ),
        home: PluginHomePage(registry: registry),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('小说馆榜首'), findsOneWidget);
    expect(find.text('小说馆作品'), findsOneWidget);

    await tester.tap(find.byKey(const Key('home_manage_channels')));
    await tester.pumpAndSettle();
    tester
        .widget<ReorderableListView>(find.byType(ReorderableListView))
        .onReorderItem!(0, 1);
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    expect(find.text('小说馆作品'), findsOneWidget);
    expect(find.text('排行榜'), findsNothing);

    await tester.tap(find.text('完本馆'));
    await tester.pumpAndSettle();
    expect(find.text('完本馆榜首'), findsOneWidget);
    expect(find.text('完本馆作品'), findsOneWidget);
    expect(
      tester
          .widget<ClassicHomeRankRail>(find.byType(ClassicHomeRankRail))
          .selectedIndex,
      1,
    );

    await tester.tap(find.byKey(const Key('home_manage_channels')));
    await tester.pumpAndSettle();
    final row = find.ancestor(
      of: find.text('完本馆').last,
      matching: find.byType(ListTile),
    );
    await tester.tap(find.descendant(of: row, matching: find.byType(Switch)));
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    expect(find.text('小说馆榜首'), findsOneWidget);
    expect(find.text('完本馆榜首'), findsNothing);
    expect(requests, ['/v1/home/fiction', '/v1/home/finished']);
  });

  for (final (failure, logMessage) in [
    ('empty catalog', '榜单目录缺少榜单 ID 或标签'),
    ('catalog HTTP 500', '读取榜单目录 失败'),
    ('first board HTTP 500', '读取首榜书籍（榜单 1，分类 0） 失败'),
  ]) {
    testWidgets('json-v1 rankings fall back to ListTile after $failure', (
      tester,
    ) async {
      AppLog.instance.clear();
      addTearDown(AppLog.instance.clear);
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      SharedPreferences.setMockInitialValues({'drama_feature_enabled': false});
      const connectivity = MethodChannel(
        'dev.fluttercommunity.plus/connectivity',
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(connectivity, (_) async => ['wifi']);
      addTearDown(() => messenger.setMockMethodCallHandler(connectivity, null));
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
                'sourceId': 'empty_rank_test',
                'name': '空榜单源',
                'version': '1.0.0',
                'publisher': 'empty-key',
                'protocol': 'json-v1',
                'capabilities': {'home': 1, 'rankings': 1},
                'channels': [
                  {'id': 'recommended', 'title': '推荐'},
                ],
              },
            ]);
          }
          if (args['path'] == '/v1/home/recommended') {
            return frame({
              'items': [
                {'bookId': 'rec-1', 'title': '推荐网格书'},
              ],
            });
          }
          if (args['path'] == '/v1/rankings') {
            return switch (failure) {
              'empty catalog' => frame({'rankId': '', 'tabs': []}),
              'catalog HTTP 500' => frame({}, status: 500),
              _ => frame({
                'rankId': 'novel',
                'tabs': [
                  {'name': '推荐榜', 'algo': 1},
                ],
              }),
            };
          }
          if (args['path'] == '/v1/rankings/novel') {
            return frame({}, status: 500);
          }
          return frame({});
        },
      );
      addTearDown(registry.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(
            extensions: [AppStyleTokens.forStyle(AppThemeStyle.classic)],
          ),
          home: PluginHomePage(registry: registry),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.widgetWithText(ListTile, '排行榜'), findsOneWidget);
      expect(find.text('推荐网格书'), findsOneWidget);
      expect(tester.takeException(), isNull);
      final log = AppLog.instance.entries.singleWhere(
        (entry) => entry.tag == 'home-rank',
      );
      expect(log.message, contains(logMessage));
      if (failure.endsWith('500')) expect(log.message, contains('HTTP 500'));
    });
  }

  for (final style in AppThemeStyle.values) {
    testWidgets(
      '${style.name} home hides channel title and manage button when plugin has only one channel',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        SharedPreferences.setMockInitialValues({
          // Even a stale hidden entry from a previous multi-channel setup
          // must not hide the sole channel when management is unavailable.
          'home.novelChannels.single_channel': '[["only",false]]',
        });
        final registry = NovelPluginRegistry(
          supportsZipPackages: true,
          bridge: (action, args, _) async {
            if (action == 'list') {
              return metadata([
                {
                  'sourceId': 'single_channel',
                  'name': '单频道源',
                  'version': '1.0.0',
                  'publisher': 'single-key',
                  'protocol': 'json-v1',
                  'capabilities': {'home': 1},
                  'channels': [
                    {'id': 'only', 'title': '唯一频道'},
                  ],
                },
              ]);
            }
            return frame({
              'items': [
                {'bookId': 'only-1', 'title': '单频道作品'},
              ],
            });
          },
        );
        addTearDown(registry.dispose);
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(extensions: [AppStyleTokens.forStyle(style)]),
            home: PluginHomePage(registry: registry),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(HomeTabBar), findsNothing);
        expect(find.text('唯一频道'), findsNothing);
        expect(find.byKey(const Key('home_manage_channels')), findsNothing);
        expect(find.text('单频道作品'), findsOneWidget);
      },
    );
  }

  testWidgets(
    'home filter sheet keeps >24 options and highlights id=all option without adding active pill',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({});
      String lastQuery = '';
      final registry = NovelPluginRegistry(
        supportsZipPackages: true,
        bridge: (action, args, _) async {
          if (action == 'list') {
            return metadata([
              {
                'sourceId': 'filter_limit_test',
                'name': '筛选数量测试',
                'version': '1.0.0',
                'publisher': 'filter-key',
                'protocol': 'json-v1',
                'capabilities': {'home': 1},
                'channels': [
                  {'id': 'short', 'title': '全部'},
                ],
              },
            ]);
          }
          lastQuery = args['query'] ?? '';
          return frame({
            'filters': [
              {
                'id': 'genre',
                'title': '体裁',
                'options': [
                  {'id': 'all', 'title': '全部体裁'},
                  {'id': 'short_play', 'title': '真人剧'},
                ],
              },
              {
                'id': 'category_dim_role',
                'title': '设定',
                'options': [
                  {'id': 'all', 'title': '全部'},
                  for (var i = 1; i <= 35; i++)
                    {'id': 'cate_$i', 'title': '设定项$i'},
                ],
              },
            ],
            'items': [
              {'bookId': 'book-1', 'title': '测试作品'},
            ],
          });
        },
      );
      addTearDown(registry.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(
            extensions: [AppStyleTokens.forStyle(AppThemeStyle.classic)],
          ),
          home: PluginHomePage(registry: registry),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('全部筛选'));
      await tester.pumpAndSettle();

      final allGenrePill = find.byWidgetPredicate(
        (w) => w is NovelFilterPill && w.label == '全部体裁',
      );
      expect(tester.widget<NovelFilterPill>(allGenrePill).active, isTrue);
      expect(find.text('设定项35'), findsOneWidget);

      await tester.tap(find.text('真人剧'));
      await tester.pumpAndSettle();
      expect(
        Uri.splitQueryString(lastQuery)['filters'],
        contains('"genre":"short_play"'),
      );

      await tester.tap(allGenrePill);
      await tester.pumpAndSettle();
      expect(Uri.splitQueryString(lastQuery)['filters'], isNull);
      expect(tester.widget<NovelFilterPill>(allGenrePill).active, isTrue);
    },
  );
}
