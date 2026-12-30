import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:fqapp/services/theme_package.dart';
import 'dart:ui' show Tristate;
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/widgets/detail/expressive_detail_theme.dart';
import 'package:fqapp/widgets/expressive/expressive_button_group.dart';

import 'support/app_ui_host.dart';

void main() {
  for (final highContrast in [false, true]) {
    testWidgets(
      'M3 controls retain fallback colors without a cover, contrast=$highContrast',
      (t) async {
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = const Size(1024, 600);
        addTearDown(t.view.reset);
        var selected = 0;
        Color? controlColor;
        final scheme = ColorScheme.fromSeed(seedColor: Colors.teal);
        await t.pumpWidget(
          AppUiHost(
            store: AppThemeStyleStore()..value = AppThemeStyle.expressive,
            home: Builder(
              builder: (context) {
                return MediaQuery(
                  data: MediaQuery.of(context).copyWith(
                    highContrast: highContrast,
                    disableAnimations: !highContrast,
                  ),
                  child: Theme(
                    data: Theme.of(context).copyWith(colorScheme: scheme),
                    child: ExpressiveDetailTheme(
                      // Empty covers resolve locally, without requesting an image.
                      cover: '',
                      child: Scaffold(
                        body: StatefulBuilder(
                          builder: (context, update) {
                            controlColor = Theme.of(
                              context,
                            ).colorScheme.primary;
                            return Center(
                              child: SizedBox(
                                width: 400,
                                child: ExpressiveButtonGroup(
                                  segments: [
                                    for (var i = 0; i < 2; i++)
                                      ExpressiveSegment(
                                        key: ValueKey('segment-$i'),
                                        label: i == 0 ? '章节' : '简介',
                                        selected: selected == i,
                                        onTap: () => update(() => selected = i),
                                      ),
                                  ],
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        );
        await t.pumpAndSettle();
        expect(controlColor, scheme.primary);
        final detail = find.descendant(
          of: find.byType(ExpressiveDetailTheme),
          matching: find.byType(AnimatedTheme),
        );
        expect(t.widget<AnimatedTheme>(detail).duration, Duration.zero);
        await t.tap(find.text('简介'));
        await t.pumpAndSettle();
        expect(selected, 1);
        final flags = t.getSemantics(find.text('简介')).flagsCollection;
        expect(flags.isSelected, Tristate.isTrue);
        expect(flags.isButton, isTrue);
        final label = t.widget<Text>(find.text('简介'));
        final fills = t.widgetList<AnimatedContainer>(
          find.descendant(
            of: find.byKey(const ValueKey('segment-1')),
            matching: find.byType(AnimatedContainer),
          ),
        );
        final fill = (fills.single.decoration! as BoxDecoration).color!;
        expect(
          ThemeColors.contrast(label.style!.color!, fill),
          greaterThanOrEqualTo(4.5),
        );
        expect(t.takeException(), isNull);
      },
    );
  }
}
