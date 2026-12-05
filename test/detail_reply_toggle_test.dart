import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/models/book_comment.dart';
import 'package:fqapp/models/comment_reply.dart';
import 'package:fqapp/widgets/detail/detail_comment_tile.dart';

void main() {
  Future<void> pump(WidgetTester tester, Widget child) async {
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: child)));
    await tester.pumpAndSettle();
  }

  testWidgets('书评下方对齐回复与点赞，展开后显示回复对象', (tester) async {
    var loads = 0;
    await pump(
      tester,
      DetailCommentTile(
        comment: const BookComment(
          id: 'c1',
          text: '书评正文',
          replyCount: 48,
          diggCount: 25,
          timeLabel: '10-26',
        ),
        replyLoader: (_) async {
          loads++;
          return const CommentReplyPage(
            replies: [
              CommentReply(
                id: 'r1',
                text: '第一条回复',
                userName: '读者乙',
                replyToUserName: '读者甲',
                timeLabel: '11-02',
                diggCount: 7,
              ),
            ],
            totalCount: 2,
          );
        },
      ),
    );

    final toggle = find.byKey(const ValueKey('detail_reply_toggle_c1'));
    final reviewTime = tester.getRect(find.text('10-26'));
    expect(
      reviewTime.top,
      greaterThan(tester.getBottomLeft(find.text('书评正文')).dy),
    );
    expect(reviewTime.top, tester.getTopLeft(find.text('回复')).dy);
    expect(reviewTime.right, lessThan(tester.getTopLeft(find.text('25')).dx));
    expect(tester.getTopLeft(toggle).dy, greaterThan(reviewTime.bottom));
    expect(find.text('展开 48 条回复'), findsOneWidget);
    await tester.tap(toggle);
    await tester.pumpAndSettle();

    expect(find.text('读者乙  ▸  读者甲'), findsOneWidget);
    expect(find.text('第一条回复'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('11-02')).dy,
      greaterThan(tester.getBottomLeft(find.text('第一条回复')).dy),
    );
    expect(
      tester.getTopRight(find.text('7')).dx,
      tester.getTopRight(find.text('25')).dx,
    );
    expect(
      tester.getTopLeft(find.text('收起')).dy,
      greaterThan(tester.getBottomLeft(find.text('11-02')).dy),
    );

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.text('展开 2 条回复'), findsOneWidget);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(loads, 1);
  });

  testWidgets('上游回空列表时保留原计数，并给出可重试的失败回执', (tester) async {
    await pump(
      tester,
      DetailCommentTile(
        comment: const BookComment(id: 'c1', text: '书评正文', replyCount: 48),
        replyLoader: (_) async => CommentReplyPage.empty,
      ),
    );

    await tester.tap(find.byKey(const ValueKey('detail_reply_toggle_c1')));
    await tester.pumpAndSettle();

    expect(find.text('展开 48 条回复'), findsOneWidget);
    expect(find.byKey(const ValueKey('detail_reply_error_c1')), findsOneWidget);
    expect(find.text('暂无回复'), findsNothing);
  });
}
