import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/author_profile.dart';
import 'package:fqapp/pages/author_page.dart';
import 'package:fqapp/pages/novel_plugins_page.dart';
import 'package:fqapp/services/app_theme.dart';
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/services/shelf_store.dart';
import 'package:fqapp/widgets/app_ui/app_ui_scope.dart';
import 'package:fqapp/widgets/detail/detail_archive.dart';
import 'package:fqapp/widgets/home/home_back_button.dart';
import 'package:fqapp/widgets/home/home_media_card.dart';
import 'package:fqapp/widgets/wenku/sliver_masonry_grid.dart';
import 'package:fqapp/widgets/wenku/wenku_ui.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory hiveDirectory;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    hiveDirectory = await Directory.systemTemp.createTemp('fqapp-classic-2-');
    Hive.init(hiveDirectory.path);
    await ShelfStore.instance.init();
  });

  tearDown(() async {
    await Hive.close();
    if (hiveDirectory.existsSync()) {
      await hiveDirectory.delete(recursive: true);
    }
  });

  group('classic author home', () {
    testWidgets('uses the old header and the works grid', (tester) async {
      final store = await _pumpAuthor(tester);
      addTearDown(store.dispose);

      expect(find.byKey(const Key('author-classic-page')), findsOneWidget);
      expect(find.byType(ArchiveFeaturePage), findsNothing);
      expect(find.byType(HomeBackButton), findsOneWidget);
      expect(find.text('作者作品'), findsNothing);
      expect(find.text('作者'), findsOneWidget);
      expect(find.byKey(const Key('author_name')), findsOneWidget);
      expect(find.text('作家Lv.5'), findsOneWidget);
      expect(find.text('2.1万粉丝 · 5 部作品'), findsOneWidget);
      expect(find.byKey(const Key('author_description')), findsOneWidget);
      expect(find.text('全部作品'), findsOneWidget);
      // Works are the home cards, not the archive rows.
      expect(find.byType(HomeMediaCard), findsNWidgets(2));
      expect(find.byType(SliverMasonryGrid), findsOneWidget);
      expect(
        find.byKey(const ValueKey('author_work_7676082357077543960')),
        findsOneWidget,
      );
      // No decorative archive file codes in classic.
      expect(
        find.text(detailArchiveFileCode('7676082357077543960')),
        findsNothing,
      );
      // word_number still reaches the card subtitle.
      expect(find.textContaining('11.6万字'), findsOneWidget);
    });

    testWidgets('a failure offers a retry that reloads', (tester) async {
      var attempts = 0;
      final store = await _pumpAuthor(
        tester,
        loader: (_) async {
          attempts++;
          if (attempts == 1) throw StateError('offline');
          return _author;
        },
      );
      addTearDown(store.dispose);

      expect(find.byKey(const Key('author_retry')), findsOneWidget);
      expect(find.text('作家Lv.5'), findsNothing);
      await tester.tap(find.byKey(const Key('author_retry')));
      await tester.pumpAndSettle();
      expect(attempts, 2);
      expect(find.text('作家Lv.5'), findsOneWidget);
      expect(find.byType(HomeMediaCard), findsNWidgets(2));
    });

    testWidgets('an empty profile keeps the header and reports no works', (
      tester,
    ) async {
      final store = await _pumpAuthor(
        tester,
        loader: (_) async =>
            const AuthorProfile(id: '1', name: '无作品作者', followerCount: 12),
      );
      addTearDown(store.dispose);

      expect(find.text('无作品作者'), findsOneWidget);
      expect(find.byKey(const Key('author_empty')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a work offers plugin import when the source is absent', (
      tester,
    ) async {
      final observer = _RouteObserver();
      final store = await _pumpAuthor(tester, observer: observer);
      addTearDown(store.dispose);
      final context = tester.element(find.byType(AuthorPage));

      await tester.tap(
        find.byKey(const ValueKey('author_work_7676082357077543960')),
      );
      await tester.idle();
      await tester.pump();
      final route = observer.lastRoute;
      expect(route, isA<MaterialPageRoute>());
      final pushed = (route! as MaterialPageRoute).builder(context);
      expect(pushed, isA<NovelPluginsPage>());
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('renders on light, dark and a narrow screen', (tester) async {
      for (final brightness in [Brightness.light, Brightness.dark]) {
        final store = await _pumpAuthor(tester, brightness: brightness);
        expect(tester.takeException(), isNull);
        expect(find.byKey(const Key('author-classic-page')), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
        store.dispose();
      }
      final store = await _pumpAuthor(tester, size: const Size(320, 640));
      expect(tester.takeException(), isNull);
      expect(find.byType(HomeMediaCard), findsNWidgets(2));
      await tester.pumpWidget(const SizedBox.shrink());
      store.dispose();
    });
  });
}

Widget _host({
  required AppThemeStyleStore store,
  required Widget home,
  Brightness brightness = Brightness.light,
  List<NavigatorObserver> observers = const [],
}) => ValueListenableBuilder<AppThemeStyle>(
  valueListenable: store,
  builder: (context, style, _) => MaterialApp(
    navigatorObservers: observers,
    theme: AppTheme.createTheme(brightness, style: style),
    builder: (context, child) =>
        AppUiScope(store: store, child: child ?? const SizedBox.shrink()),
    home: home,
  ),
);

Future<void> _size(
  WidgetTester tester, [
  Size size = const Size(393, 852),
]) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
}

Future<AppThemeStyleStore> _pumpAuthor(
  WidgetTester tester, {
  Brightness brightness = Brightness.light,
  Size size = const Size(400, 800),
  _RouteObserver? observer,
  AuthorLoader? loader,
}) async {
  final store = AppThemeStyleStore();
  await store.select(AppThemeStyle.classic);
  await _size(tester, size);
  await tester.pumpWidget(
    _host(
      store: store,
      brightness: brightness,
      observers: observer == null ? const [] : [observer],
      home: AuthorPage(
        authorId: _author.id,
        fallbackName: _author.name,
        loader: loader ?? (_) async => _author,
      ),
    ),
  );
  await tester.pumpAndSettle();
  return store;
}

const _author = AuthorProfile(
  id: '1988336383174046',
  name: '七彩虹桥的吕师傅',
  description: '人生是旷野呀朋友！',
  level: '作家Lv.5',
  followerCount: 20905,
  workCount: 5,
  works: [
    AuthorWork(
      id: '7676082357077543960',
      title: '发现青梅真香且喜欢我，我重生了',
      abstract: '【轻松校园】',
      category: '都市脑洞',
      creationStatus: 1,
      wordNumber: 115815,
    ),
    AuthorWork(
      id: '7491705400958405694',
      title: '霸凌？穿书黄毛！学霸也是霸！',
      category: '都市脑洞',
      creationStatus: 0,
      wordNumber: 1328318,
    ),
  ],
);

class _RouteObserver extends NavigatorObserver {
  Route<dynamic>? lastRoute;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    lastRoute = route;
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    if (newRoute != null) lastRoute = newRoute;
  }
}
