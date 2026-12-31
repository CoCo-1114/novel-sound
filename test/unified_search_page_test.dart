import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/models/search_discovery.dart';
import 'package:fqapp/models/search_scope.dart';
import 'package:fqapp/pages/search_page.dart';
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/services/search_history_store.dart';

import 'support/app_ui_host.dart';
import 'support/search_finders.dart';

MediaItem _item(String title, String author, {String? id}) => MediaItem(
  id: id ?? title,
  title: title,
  author: author,
  kind: 'book',
  cover: '',
  badge: '',
  ep: '',
);

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  for (final style in AppThemeStyle.values) {
    testWidgets('${style.name} 窄屏双倍字号只有一个范围入口，提交才显示分类', (tester) async {
      tester.view.physicalSize = const Size(320, 740);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final store = AppThemeStyleStore(missingStyle: style);
      await tester.pumpWidget(
        AppUiHost(
          store: store,
          brightness: Brightness.dark,
          home: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: const TextScaler.linear(2)),
              child: SearchPage(
                searchLoader: (q, {required offset, required tabType}) async =>
                    [
                      SearchTab(
                        title: '综合',
                        items: [_item('三体', '刘慈欣')],
                        hasMore: false,
                      ),
                    ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('search-source-menu')), findsOneWidget);
      expect(find.byType(EditableText), findsOneWidget);
      expect(searchSegment('综合'), findsNothing);
      expect(find.byKey(const Key('search-layout-toggle')), findsNothing);
      await tester.enterText(find.byType(EditableText), '三体');
      await tester.pumpAndSettle();
      expect(find.text('搜索作者「三体」'), findsOneWidget);
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('search-category-tabs')), findsOneWidget);
      expect(find.byTooltip('匹配与排序'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('链接只按作品 ID 直查，附加参数不进入联想、历史和其他来源', (tester) async {
    final suggestions = <String>[], keywords = <String>[], ids = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: SearchPage(
          suggestLoader: (value) async {
            suggestions.add(value);
            return [];
          },
          searchLoader: (q, {required offset, required tabType}) async {
            keywords.add(q);
            return [];
          },
          idSearchLoader: (id) async {
            ids.add(id);
            return _item('链接直达', '作者', id: id);
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byType(EditableText),
      'https://fanqienovel.com/page/123456?from=test',
    );
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('查看 FQ 作品 · 123456'));
    await tester.pumpAndSettle();
    expect(ids, ['123456']);
    expect(keywords, isEmpty);
    expect(suggestions, isEmpty);
    expect(await SearchHistoryStore.instance.load(), ['id:123456']);
    expect(find.text('链接直达'), findsOneWidget);
  });

  testWidgets('本地历史优先于联想并去重，聚合草稿不会发给番茄', (tester) async {
    SharedPreferences.setMockInitialValues({
      'search_history_v1': ['山河故人'],
    });
    final requests = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: SearchPage(
          hotSearchLoader: () async => HotSearch.empty,
          suggestLoader: (value) async {
            requests.add(value);
            return const [
              SearchSuggestion(text: '山河故人'),
              SearchSuggestion(text: '山海经'),
            ];
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText), '山');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    final local = find.text('山河故人');
    expect(local, findsOneWidget);
    expect(
      tester.getTopLeft(local).dy,
      lessThan(tester.getTopLeft(find.text('山海经')).dy),
    );
    await switchSearchScope(tester, '聚合搜索');
    await tester.enterText(find.byType(EditableText), '山河');
    await tester.pump(const Duration(milliseconds: 300));
    expect(requests, ['山']);
    expect(
      tester.widget<SearchPage>(find.byType(SearchPage)).initialScope,
      isNull,
    );
  });

  testWidgets('作者搜索与精确书名共用已加载数据，重新选择不重复联网', (tester) async {
    final calls = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: SearchPage(
          initialScope: const SearchScope.fanqie(),
          searchLoader: (q, {required offset, required tabType}) async {
            calls.add(q);
            return [
              SearchTab(
                title: '综合',
                items: [_item('三体', '刘慈欣'), _item('刘慈欣', '另一位作者')],
                hasMore: false,
              ),
            ];
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText), '刘慈欣');
    await tester.pumpAndSettle();
    await tester.tap(find.text('搜索作者「刘慈欣」'));
    await tester.pumpAndSettle();
    expect(find.text('三体'), findsOneWidget);
    expect(find.textContaining('另一位作者'), findsNothing);
    await tester.tap(find.byTooltip('匹配与排序'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.ancestor(
        of: find.text('精确书名'),
        matching: find.byWidgetPredicate((w) => w is CheckedPopupMenuItem),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('三体'), findsNothing);
    expect(find.textContaining('另一位作者'), findsOneWidget);
    expect(calls, ['刘慈欣']);
  });

  testWidgets('编辑后恢复原关键词保留已加载列表与滚动位置', (tester) async {
    var calls = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: SearchPage(
          initialQuery: '山海',
          searchLoader: (q, {required tabType, required offset}) async {
            calls++;
            return [
              SearchTab(
                title: '综合',
                hasMore: false,
                items: [for (var i = 0; i < 60; i++) _item('山海 $i', '作者')],
              ),
            ];
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    final list = find.byType(CustomScrollView).first;
    final controller = tester.widget<CustomScrollView>(list).controller!;
    controller.jumpTo(860);
    await tester.pumpAndSettle();
    final offset = controller.offset;
    expect(offset, greaterThan(0));
    await tester.enterText(find.byType(EditableText), '山海经');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('search-layout-toggle')), findsNothing);
    await tester.enterText(find.byType(EditableText), '山海');
    await tester.pumpAndSettle();
    expect(controller.offset, closeTo(offset, 1));
    expect(calls, 1);
  });
}
