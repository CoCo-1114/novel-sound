import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/pages/category_page.dart';
import 'package:fqapp/pages/novel_plugins_page.dart';
import 'package:fqapp/pages/plugin_home_page.dart';
import 'package:fqapp/pages/search_page.dart';
import 'package:fqapp/services/novel_plugins.dart';
import 'package:fqapp/widgets/reorderable_row.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'novel_plugins_test.dart' show metadata;

void main() {
  testWidgets(
    'plugin manager only offers ZIP and can remove an installed package',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      var installed = true;
      final registry = NovelPluginRegistry(
        supportsZipPackages: true,
        bridge: (action, args, archive) async {
          if (action == 'uninstall') {
            expect(args['sourceId'], 'shuqi');
            installed = false;
            return metadata(true);
          }
          expect(action, 'list');
          return metadata([
            if (installed)
              {
                'sourceId': 'shuqi',
                'name': '书旗',
                'version': '1.0.2',
                'protocol': 'native-v1',
              },
          ]);
        },
      );
      addTearDown(registry.dispose);
      await tester.pumpWidget(
        MaterialApp(home: NovelPluginsPage(registry: registry)),
      );
      await tester.pumpAndSettle();
      expect(find.text('导入或更新插件 ZIP'), findsOneWidget);
      expect(find.textContaining('APK'), findsNothing);
      expect(find.textContaining('JSON'), findsNothing);
      await tester.tap(find.byTooltip('卸载 书旗'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('卸载 书旗'), findsNothing);
    },
  );

  testWidgets('drag order is saved and shared by all browsing source menus', (
    tester,
  ) async {
    SharedPreferences.resetStatic();
    final previousPlatform = SharedPreferencesStorePlatform.instance;
    final preferences = _DelayedOrderWrite();
    SharedPreferencesStorePlatform.instance = preferences;
    addTearDown(() {
      SharedPreferencesStorePlatform.instance = previousPlatform;
      SharedPreferences.resetStatic();
    });
    const background = Color(0xFFF0EBE5);
    final sources = {'alpha': '甲源', 'beta': '乙源', 'legacy': '旧源'};
    NovelPluginRegistry makeRegistry() => NovelPluginRegistry(
      supportsZipPackages: true,
      bridge: (action, _, _) async {
        expect(action, 'list');
        return metadata([
          for (final entry in sources.entries)
            {
              'sourceId': entry.key,
              'name': entry.value,
              'version': '1.0.0',
              'protocol': 'json-v1',
              if (entry.key == 'legacy') 'legacyPublisher': true,
              'capabilities': {'accountImport': 1},
              'httpsHosts': ['example.org'],
              'login': {
                'entryUrl': 'https://example.org/login',
                'cookieUrl': 'https://example.org',
                'navigationHosts': ['example.org'],
                'sessionCookies': ['session'],
              },
            },
        ]);
      },
    );

    final registry = makeRegistry();
    addTearDown(registry.dispose);
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        theme: ThemeData(scaffoldBackgroundColor: background),
        home: PluginHomePage(registry: registry),
      ),
    );
    await tester.pumpAndSettle();
    navigator.currentState!.push<void>(
      MaterialPageRoute(builder: (_) => NovelPluginsPage(registry: registry)),
    );
    await tester.pumpAndSettle();

    Future<void> dragToTop(String name, String topId) async {
      final from = tester.getCenter(find.byTooltip('拖动排序 $name'));
      final target = tester.getCenter(find.byKey(ValueKey(topId))).dy;
      final drag = await tester.startGesture(from);
      await drag.moveBy(const Offset(0, -24));
      await tester.pump();
      await drag.moveTo(Offset(from.dx, target + 10));
      await tester.pumpAndSettle();

      final proxy = find.byType(ReorderableRowProxy);
      final material = tester.widget<Material>(
        find.descendant(of: proxy, matching: find.byType(Material)).first,
      );
      expect(material.color, background);
      expect(material.elevation, 0);
      final movingHandle = find.descendant(
        of: proxy,
        matching: find.byType(ReorderableRowHandle),
      );
      final decoration =
          tester
                  .widget<DecoratedBox>(
                    find.descendant(
                      of: movingHandle,
                      matching: find.byType(DecoratedBox),
                    ),
                  )
                  .decoration
              as BoxDecoration;
      expect(decoration.color, isNotNull);

      await drag.up();
      await tester.pumpAndSettle();
      expect(proxy, findsNothing);
      expect(find.byType(LinearProgressIndicator), findsNothing);
    }

    final importButton = find.widgetWithText(FilledButton, '导入或更新插件 ZIP');
    final initialButtonPosition = tester.getTopLeft(importButton);
    await dragToTop('乙源', 'alpha');
    expect(preferences.orderWrites, 1);
    expect(registry.plugins.map((plugin) => plugin.id), ['beta', 'alpha']);
    expect(
      tester.getTopLeft(find.byKey(const ValueKey('beta'))).dy,
      lessThan(tester.getTopLeft(find.byKey(const ValueKey('alpha'))).dy),
    );
    await dragToTop('旧源', 'beta');
    const order = ['legacy', 'beta', 'alpha'];
    expect(registry.installedPlugins.map((plugin) => plugin.id), order);
    expect(preferences.orderWrites, 1);
    expect(tester.getTopLeft(importButton), initialButtonPosition);
    expect(tester.widget<FilledButton>(importButton).onPressed, isNotNull);
    expect(registry.homeSource?.id, 'alpha');
    preferences.release.complete();
    await tester.pumpAndSettle();
    expect(preferences.orderWrites, 2);

    final restarted = makeRegistry();
    addTearDown(restarted.dispose);
    await (await SharedPreferences.getInstance()).reload();
    await restarted.load();
    expect(restarted.installedPlugins.map((plugin) => plugin.id), order);
    expect(restarted.accountPlugins.map((plugin) => plugin.id), [
      'beta',
      'alpha',
    ]);
    expect(restarted.homeSource?.id, 'alpha');

    Future<void> expectMenuOrder(String trigger) async {
      await tester.tap(find.byKey(ValueKey(trigger)));
      await tester.pumpAndSettle();
      final items = tester
          .widgetList<PopupMenuItem<String>>(find.byType(PopupMenuItem<String>))
          .toList();
      expect(items.map((item) => item.value), order);
      expect(items.map((item) => item.enabled), [false, true, true]);
      navigator.currentState!.pop();
      await tester.pumpAndSettle();
    }

    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    await expectMenuOrder('home_plugin_source');
    navigator.currentState!.push<void>(
      MaterialPageRoute(builder: (_) => SearchPage(novelRegistry: registry)),
    );
    await tester.pumpAndSettle();
    await expectMenuOrder('search-plugin-source');
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    navigator.currentState!.push<void>(
      MaterialPageRoute(
        builder: (_) => CategoryDestination(registry: registry),
      ),
    );
    await tester.pumpAndSettle();
    await expectMenuOrder('category_plugin_source');
  });
}

class _DelayedOrderWrite extends InMemorySharedPreferencesStore {
  _DelayedOrderWrite() : super.empty();

  final release = Completer<void>();
  int orderWrites = 0;

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (key == 'flutter.novelPlugins.order' && ++orderWrites == 1) {
      await release.future;
    }
    return super.setValue(valueType, key, value);
  }
}
