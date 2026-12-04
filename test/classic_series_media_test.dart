import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/widgets/home/home_design.dart';
import 'package:fqapp/widgets/series_detail/series_detail_common.dart';
import 'package:fqapp/widgets/wenku/wenku_ui.dart';

import 'support/app_ui_host.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('区块头：经典 15sp 文本头与档案编号头随主题切换', (tester) async {
    final store = AppThemeStyleStore()..value = AppThemeStyle.classic;
    addTearDown(store.dispose);
    await tester.pumpWidget(
      AppUiHost(
        store: store,
        home: const Scaffold(
          body: Padding(
            padding: EdgeInsets.all(16),
            child: SeriesSectionHeader(title: '选集'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(ArchiveSection), findsNothing);
    final classicTitle = tester.widget<Text>(find.text('选集'));
    expect(classicTitle.style?.fontSize, 15);
    expect(classicTitle.style?.height, 1.6);
    expect(classicTitle.style?.fontWeight, FontWeight.w700);
    expect(
      classicTitle.style?.color,
      HomePalette.of(tester.element(find.text('选集'))).ink,
    );

    await store.select(AppThemeStyle.archive);
    await tester.pumpAndSettle();

    expect(find.byType(ArchiveSection), findsOneWidget);
    final archiveTitle = tester.widget<Text>(find.text('选集'));
    expect(archiveTitle.style?.fontSize, 18);
  });
}
