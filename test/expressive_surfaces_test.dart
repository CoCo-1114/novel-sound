import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/services/app_theme.dart';
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/services/appearance_preferences.dart';
import 'package:fqapp/services/theme_package.dart';
import 'package:fqapp/widgets/expressive/expressive_motion.dart';
import 'package:fqapp/widgets/expressive/expressive_feedback.dart';
import 'package:fqapp/widgets/wenku/src/performance_preferences.dart';

void main() {
  test(
    'Expressive input, menus and notices follow light, dark and OLED schemes',
    () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = AppearancePreferences.instance;
      final saved = prefs.expressiveSeed;
      addTearDown(() => prefs.setExpressiveSeed(saved));
      for (final seed in [
        Colors.yellow,
        Colors.lightGreen,
        Colors.blueGrey,
        Colors.blue,
      ]) {
        await prefs.setExpressiveSeed(seed);
        for (final (mode, oled) in [
          (Brightness.light, false),
          (Brightness.dark, false),
          (Brightness.dark, true),
        ]) {
          final theme = AppTheme.createTheme(
            mode,
            style: AppThemeStyle.expressive,
            oledMode: oled,
          );
          final scheme = theme.colorScheme;
          expect(theme.textSelectionTheme.cursorColor, scheme.primary);
          expect(theme.textSelectionTheme.selectionHandleColor, scheme.primary);
          expect(theme.popupMenuTheme.color, scheme.surfaceContainerHigh);
          expect(
            ThemeColors.contrast(scheme.onSurface, theme.popupMenuTheme.color!),
            greaterThanOrEqualTo(4.5),
          );
          expect(
            ThemeColors.contrast(
              theme.snackBarTheme.contentTextStyle!.color!,
              theme.snackBarTheme.backgroundColor!,
            ),
            greaterThanOrEqualTo(4.5),
          );
          expect(
            theme.bottomSheetTheme.modalBackgroundColor,
            scheme.surfaceContainerLow,
          );
          if (oled) expect(theme.scaffoldBackgroundColor, Colors.black);
        }
      }
      expect(
        AppTheme.createTheme(
          Brightness.light,
          style: AppThemeStyle.classic,
        ).textSelectionTheme.cursorColor,
        AppTheme.accentStrong,
      );
    },
  );
  testWidgets(
    'Expressive motion honors accessibility and the lightweight preset',
    (tester) async {
      for (final data in [
        const MediaQueryData(disableAnimations: true),
        const MediaQueryData(accessibleNavigation: true),
        const MediaQueryData(highContrast: true),
        const MediaQueryData(),
      ]) {
        await tester.pumpWidget(
          MediaQuery(
            data: data,
            child: PerformanceScope(
              preferences: PerformancePreferences(
                enabled: data == const MediaQueryData(),
              ),
              child: Builder(
                builder: (context) {
                  expect(expressiveMotionEnabled(context), isFalse);
                  return const SizedBox.shrink();
                },
              ),
            ),
          ),
        );
      }
    },
  );
  testWidgets('Expressive confirmation actions stay above the keyboard', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 620);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.createTheme(
          Brightness.light,
          style: AppThemeStyle.expressive,
        ),
        home: MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 620),
            viewInsets: EdgeInsets.only(bottom: 265),
          ),
          child: AppConfirmDialog(
            title: '清空历史记录',
            content: Text('确认删除全部历史记录？' * 20),
            actions: [
              TextButton(onPressed: () {}, child: const Text('取消')),
              FilledButton(onPressed: () {}, child: const Text('确定')),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.getBottomRight(find.text('确定')).dy, lessThan(355));
    expect(find.text('确定').hitTestable(), findsOneWidget);
  });
}
