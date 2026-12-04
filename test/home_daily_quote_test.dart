import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/models/novel_filter.dart';
import 'package:fqapp/services/home_daily_quote.dart';
import 'package:fqapp/widgets/home/novel_home_filter_bar.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
    'uses one request per day and keeps the cached quote on failure',
    () async {
      var today = DateTime(2026, 12, 3, 12);
      var status = 200;
      final requests = <Uri>[];
      HomeDailyQuote createQuote() => HomeDailyQuote(
        clock: () => today,
        createClient: () => MockClient((request) async {
          requests.add(request.url);
          return http.Response(
            '海内存知己，天涯若比邻。',
            status,
            headers: {'content-type': 'text/plain; charset=utf-8'},
          );
        }),
      );

      final first = createQuote();
      await Future.wait([first.refresh(), first.refresh()]);
      final uri = requests.single;
      expect(uri.scheme, 'https');
      expect(uri.host, 'v1.hitokoto.cn');
      expect(uri.queryParametersAll['c'], ['a', 'b', 'c', 'd', 'h', 'i']);
      expect(uri.queryParameters['encode'], 'text');
      expect(first.text.value, '海内存知己，天涯若比邻。');

      final reopened = createQuote();
      reopened.preload(await SharedPreferences.getInstance());
      expect(reopened.text.value, first.text.value);
      expect(requests, hasLength(1));
      await reopened.refresh();
      expect(requests, hasLength(1));
      expect(reopened.text.value, first.text.value);

      today = DateTime(2026, 12, 4, 12);
      status = 503;
      await reopened.refresh();
      expect(requests, hasLength(2));
      expect(reopened.text.value, first.text.value);

      today = DateTime(2026, 12, 5, 12);
      status = 200;
      await reopened.refresh();
      expect(requests, hasLength(3));
    },
  );

  testWidgets(
    'the empty filter row shows the quote until a filter is selected',
    (tester) async {
      var requestCount = 0;
      final quote = HomeDailyQuote(
        createClient: () => MockClient((_) async {
          requestCount++;
          return http.Response(
            '海内存知己，天涯若比邻。',
            200,
            headers: {'content-type': 'text/plain; charset=utf-8'},
          );
        }),
      );
      final selections = <String, String>{};
      const status = NovelSearchFilter('status', '更新状态', null, [
        NovelSearchFilterOption('ended', '完结', null, null),
      ]);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => NovelHomeFilterBar(
                filters: const [status],
                selections: selections,
                dailyQuote: quote,
                onSelect: (filter, option) => setState(() {
                  if (option.isEmpty) {
                    selections.remove(filter.id);
                  } else {
                    selections[filter.id] = option;
                  }
                }),
                onClear: () => setState(selections.clear),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final sentence = find.text('海内存知己，天涯若比邻。');
      expect(sentence, findsOneWidget);
      expect(tester.widget<Text>(sentence).maxLines, 1);
      expect(requestCount, 1);
      expect(find.text('王勃'), findsNothing);

      await tester.tap(find.byTooltip('全部筛选'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(BottomSheet),
          matching: find.text('完结'),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('关闭'));
      await tester.pumpAndSettle();
      expect(sentence, findsNothing);
      expect(find.text('完结'), findsOneWidget);

      await tester.tap(find.text('完结'));
      await tester.pumpAndSettle();
      expect(sentence, findsOneWidget);
      expect(requestCount, 1);
    },
  );
}
