import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/widgets/home/home_media_card.dart';
import 'package:fqapp/widgets/wenku/book_collection_layout.dart';
import 'package:fqapp/widgets/wenku/sliver_masonry_grid.dart';

void main() {
  testWidgets(
    'SliverMasonryGrid places items in shortest column without row alignment',
    (tester) async {
      const heights = [100.0, 240.0, 100.0, 100.0, 100.0];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 340,
              height: 600,
              child: CustomScrollView(
                slivers: [
                  SliverMasonryGrid(
                    columns: 2,
                    mainAxisSpacing: 16,
                    crossAxisSpacing: 16,
                    delegate: SliverChildBuilderDelegate(
                      (context, index) => SizedBox(
                        key: ValueKey('card_$index'),
                        height: heights[index],
                        child: Text('Item $index'),
                      ),
                      childCount: heights.length,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final rect0 = tester.getRect(find.byKey(const ValueKey('card_0')));
      final rect1 = tester.getRect(find.byKey(const ValueKey('card_1')));
      final rect2 = tester.getRect(find.byKey(const ValueKey('card_2')));
      final rect3 = tester.getRect(find.byKey(const ValueKey('card_3')));
      final rect4 = tester.getRect(find.byKey(const ValueKey('card_4')));

      expect(rect0.width, closeTo(162, 0.1));
      expect(rect1.width, closeTo(162, 0.1));
      expect(rect0.top, 0);
      expect(rect1.top, 0);
      expect(rect1.left, greaterThan(rect0.right));

      // Item 2 goes under shorter col 0 at 100 + 16 = 116 (not 256).
      expect(rect2.left, rect0.left);
      expect(rect2.top, 116);

      // Item 3 still sees col 0 (216 + 16 = 232) shorter than col 1 (256).
      expect(rect3.left, rect0.left);
      expect(rect3.top, 232);

      // Item 4 goes under col 1 at 240 + 16 = 256.
      expect(rect4.left, rect1.left);
      expect(rect4.top, 256);
    },
  );

  testWidgets(
    'SliverMasonryGrid supports scrolling down, recycling, and scrolling back up',
    (tester) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      var tappedZero = false;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 360,
              height: 400,
              child: CustomScrollView(
                controller: controller,
                slivers: [
                  SliverMasonryGrid(
                    columns: 2,
                    mainAxisSpacing: 12,
                    crossAxisSpacing: 12,
                    delegate: SliverChildBuilderDelegate(
                      (context, index) => GestureDetector(
                        key: ValueKey('scroll_card_$index'),
                        onTap: () {
                          if (index == 0) tappedZero = true;
                        },
                        child: SizedBox(
                          height: index.isEven ? 120.0 : 210.0,
                          child: Text('Item $index'),
                        ),
                      ),
                      childCount: 40,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      controller.jumpTo(1500);
      await tester.pump();
      expect(find.byKey(const ValueKey('scroll_card_0')), findsNothing);

      controller.jumpTo(0);
      await tester.pump();
      expect(find.byKey(const ValueKey('scroll_card_0')), findsOneWidget);
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('scroll_card_0'))),
        Offset.zero,
      );

      await tester.tap(find.byKey(const ValueKey('scroll_card_0')));
      expect(tappedZero, isTrue);
    },
  );

  testWidgets(
    'cached jumps and page appends keep placement work near the viewport',
    (tester) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      final builtIndices = <int>[];
      var itemCount = 400;
      var tallerCard = false;

      Widget buildGrid() => MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 360,
            height: 400,
            child: CustomScrollView(
              controller: controller,
              slivers: [
                SliverMasonryGrid(
                  columns: 2,
                  delegate: SliverChildBuilderDelegate((_, index) {
                    builtIndices.add(index);
                    return SizedBox(
                      key: ValueKey(index),
                      height: tallerCard && index == 160 ? 240 : 100,
                    );
                  }, childCount: itemCount),
                ),
              ],
            ),
          ),
        ),
      );

      await tester.pumpWidget(buildGrid());
      controller.jumpTo(8000);
      await tester.pump();
      final card160 = find.byKey(const ValueKey(160));
      final originalPosition = tester.getTopLeft(card160);
      expect(originalPosition.dy, 0);

      for (final offset in [4000.0, 8000.0]) {
        builtIndices.clear();
        controller.jumpTo(offset);
        await tester.pump();
        expect(builtIndices, isNotEmpty);
        expect(builtIndices.length, lessThan(30));
        expect(
          tester.getTopLeft(find.byKey(ValueKey((offset / 50).round()))).dy,
          0,
        );
      }

      builtIndices.clear();
      itemCount += 50;
      await tester.pumpWidget(buildGrid());
      expect(builtIndices.length, lessThan(30));
      expect(tester.getTopLeft(card160), originalPosition);

      tallerCard = true;
      await tester.pumpWidget(buildGrid());
      final card162 = tester.getTopLeft(find.byKey(const ValueKey(162)));
      expect(card162.dx, greaterThan(originalPosition.dx));
      expect(card162.dy, 100);

      itemCount = 110;
      await tester.pumpWidget(buildGrid());
      await tester.pumpAndSettle();
      expect(controller.position.maxScrollExtent, 5100);
      expect(find.byKey(const ValueKey(109)), findsOneWidget);
    },
  );

  testWidgets(
    'BookCollectionSliver with masonry avoids blank row gaps for rich HomeMediaCard',
    (tester) async {
      final items = [
        MediaItem(
          id: 'short',
          title: '短标题',
          cover: '',
          author: '',
          badge: '',
          ep: '',
          kind: 'manga',
        ),
        MediaItem(
          id: 'tall',
          title: '很长很长的两行漫画标题用于测试左右卡片高度不同时的瀑布流排布效果',
          cover: '',
          author: '作者名',
          intro: '这是一段很长很长的两行简介文案，会让右侧这张卡片整体高度明显大于左侧卡片。',
          categories: ['热血'],
          badge: '高分',
          score: 9.5,
          ep: '',
          kind: 'manga',
        ),
        MediaItem(
          id: 'third',
          title: '第三张卡片',
          cover: '',
          author: '',
          badge: '',
          ep: '',
          kind: 'manga',
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 390,
              height: 800,
              child: CustomScrollView(
                slivers: [
                  SliverPadding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    sliver: BookCollectionSliver(
                      grid: true,
                      masonry: true,
                      gridDensity: const BookGridDensity.sized(
                        BookGridSize.medium,
                      ),
                      itemCount: items.length,
                      itemBuilder: (_, index) => HomeMediaCard(
                        key: ValueKey('media_$index'),
                        item: items[index],
                        richDetails: true,
                        onTap: () {},
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final rect0 = tester.getRect(find.byKey(const ValueKey('media_0')));
      final rect1 = tester.getRect(find.byKey(const ValueKey('media_1')));
      final rect2 = tester.getRect(find.byKey(const ValueKey('media_2')));

      expect(rect1.height, greaterThan(rect0.height + 20));
      expect(rect2.left, rect0.left);
      // Card 2 sits right below Card 0 (+ 16dp spacing), well above Card 1's bottom.
      expect(
        rect2.top,
        closeTo(rect0.bottom + BookCollectionLayout.gridGap, 0.5),
      );
      expect(rect2.top, lessThan(rect1.bottom));
    },
  );
}
