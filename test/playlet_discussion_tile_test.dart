import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/widgets/player/playlet_discussion_tile.dart';

void main() {
  testWidgets('shows plugin text and Unicode emoji as supplied', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: PlayletDiscussionTile(
            text: '这段😄死我了[未知]',
            userName: '观众',
            userAvatar: '',
            published: '刚刚',
            diggCount: 0,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('这段😄死我了[未知]'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
