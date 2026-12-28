import 'dart:io';
import 'dart:ui' as ui;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:fqapp/services/startup_preferences.dart';
import 'package:fqapp/services/drama_feature_preferences.dart';
import 'package:fqapp/widgets/desktop_app_frame.dart';
import 'package:fqapp/main.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/pages/home_provider.dart';
import 'package:fqapp/widgets/windows_hongguo_home.dart';

class _Wing extends HomeNotifier {
  _Wing(this.kind);
  final String kind;
  @override
  HomeState build() => HomeState(
    items: [
      for (var i = 0; i < 4; i++)
        MediaItem(
          id: '$kind-$i',
          title: '$kind 剧集 $i',
          cover: '',
          author: '',
          badge: '',
          ep: '全80集',
          kind: kind,
        ),
    ],
    pagination: const HomePaginationExhausted(),
  );
  @override
  Future<void> load({bool manualRefresh = false}) async {}
}

void main() {
  testWidgets('Windows 冷启动加载沉浸首页，跳转短剧后可后退，关闭短剧时展示漫画', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final startup = StartupPreferences.instance;
    final enabled = DramaFeaturePreferences.instance.enabled;
    final before = enabled.value;
    try {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      enabled.value = true;
      await startup.setDefaultPage(StartupPage.immersive);
      startup.resetForTest();
      startup.load(await SharedPreferences.getInstance());
      expect(startup.resolveDefaultPage(), StartupPage.immersive);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            windowsDramaWing.overrideWith(() => _Wing('video')),
            windowsNovelWing.overrideWith(() => _Wing('book')),
            windowsMangaWing.overrideWith(() => _Wing('manga')),
          ],
          child: MaterialApp(home: RootShell(backendStarter: () async {})),
        ),
      );
      await tester.pump();
      expect(find.byType(WindowsHongguoHome), findsOneWidget);
      expect(desktopTab.value, StartupPage.immersive.tabIndex);
      await tester.tap(find.text('短剧'));
      expect(desktopTab.value, StartupPage.drama.tabIndex);
      desktopTab.back();
      expect(desktopTab.value, StartupPage.immersive.tabIndex);
      enabled.value = false;
      await tester.pump();
      await tester.pump();
      expect(find.text('短剧'), findsNothing);
      expect(find.text('漫剧'), findsNothing);
      expect(find.text('manga 剧集 0'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      expect(startup.resolveDefaultPage(), StartupPage.home);
    } finally {
      debugDefaultTargetPlatformOverride = null;
      enabled.value = before;
      desktopTab.reset(0);
      startup.resetForTest();
    }
  });

  test('本地偏好优先展示最近作者，保留其他作品顺序', () {
    MediaItem book(String author) => MediaItem(
      id: author,
      title: author,
      author: author,
      cover: '',
      badge: '',
      ep: '',
      kind: 'book',
    );
    final items = [book('甲'), book('乙'), book('丙')];
    expect(
      immersivePicks(items, [
        {'author': '乙'},
      ]).map((e) => e.author),
      ['乙', '甲', '丙'],
    );
  });
  for (final size in [
    const Size(1280, 720),
    const Size(900, 600),
    const Size(640, 480),
  ]) {
    testWidgets('orbit retains both wings and all channel actions at $size', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final boundary = GlobalKey();
      final channels = <int>[];
      final opened = <MediaItem>[];
      final resumed = <MediaItem>[];
      final lastBook = MediaItem(
        id: 'recent',
        title: '最后一本小说',
        kind: 'book',
        cover: '',
        author: '',
        badge: '',
        ep: '',
      );
      final lastVideo = lastBook.copyWith(kind: 'video');
      var browseAll = 0;
      var searches = 0;
      var ranks = 0;
      var categories = 0;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            windowsDramaWing.overrideWith(() => _Wing('video')),
            windowsNovelWing.overrideWith(() => _Wing('book')),
          ],
          child: MaterialApp(
            home: RepaintBoundary(
              key: boundary,
              child: WindowsHongguoHome(
                channels: const ['小说', '听书', '短剧', '漫剧', '漫画'],
                onChannel: channels.add,
                onBrowseAll: () => browseAll++,
                onSearch: () => searches++,
                onRank: () => ranks++,
                onCategory: () => categories++,
                onOpen: opened.add,
                recent: [('继续阅读', lastBook), ('继续观看', lastVideo)],
                onResume: resumed.add,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      if (const bool.fromEnvironment('FQAPP_CAPTURE_LAYOUT')) {
        final render =
            boundary.currentContext!.findRenderObject()!
                as RenderRepaintBoundary;
        await tester.runAsync(() async {
          final image = await render.toImage(pixelRatio: 1);
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          final file = File(
            'build/hongguo-reference/orbit-${size.width.toInt()}.png',
          );
          await file.parent.create(recursive: true);
          await file.writeAsBytes(bytes!.buffer.asUint8List());
          image.dispose();
        });
      }
      expect(find.text('● 小说'), findsOneWidget);
      expect(find.text('● 短剧'), findsOneWidget);
      expect(find.text('video 剧集 0'), findsOneWidget);
      expect(find.text('book 剧集 0'), findsOneWidget);
      await tester.tap(find.text('book 剧集 0'));
      expect(opened.removeLast().kind, 'book');
      await tester.tap(find.text('video 剧集 0'));
      expect(opened.single.kind, 'video');
      await tester.tap(find.text('搜索作品、作者或作品 ID…'));
      await tester.tap(find.byTooltip('排行榜'));
      await tester.tap(find.byTooltip('分类'));
      expect([searches, ranks, categories], [1, 1, 1]);
      for (final label in ['小说', '听书', '短剧', '漫剧', '漫画']) {
        await tester.tap(find.text(label));
      }
      expect(channels, [0, 1, 2, 3, 4]);
      await tester.ensureVisible(find.text('浏览综合首页'));
      await tester.tap(find.textContaining('继续阅读'));
      await tester.tap(find.textContaining('继续观看'));
      expect(resumed, [lastBook, lastVideo]);
      await tester.tap(find.text('浏览综合首页'));
      expect(browseAll, 1);
      expect(tester.takeException(), isNull);
    });
  }
}
