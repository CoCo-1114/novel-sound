import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:fqapp/widgets/home/classic_home_skeleton.dart';
import 'package:fqapp/widgets/home/home_skeleton.dart';

void main() {
  Future<void> expectTwoColumns(WidgetTester tester, Widget skeleton) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: SingleChildScrollView(child: skeleton)),
      ),
    );
    await tester.pump();

    final covers = find.descendant(
      of: find.byWidget(skeleton),
      matching: find.byType(AspectRatio),
    );
    expect(covers, findsNWidgets(4));

    final tops = [
      for (var i = 0; i < 4; i++) tester.getTopLeft(covers.at(i)).dy,
    ];
    expect(tops[0], tops[1]);
    expect(tops[2], tops[3]);
    expect(tops[2], greaterThan(tops[0]));
  }

  testWidgets('ClassicHomeSkeleton renders 2 rows of 2 columns', (
    tester,
  ) async {
    await expectTwoColumns(tester, const ClassicHomeSkeleton());
  });

  testWidgets('HomeSkeleton renders 2 rows of 2 columns', (tester) async {
    await expectTwoColumns(tester, const HomeSkeleton());
  });
}
