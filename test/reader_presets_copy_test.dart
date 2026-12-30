import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/reader_preferences.dart';
import 'package:fqapp/services/reader_style_store.dart';
import 'package:fqapp/widgets/reader/reader_presets_sheet.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fakes.dart' show completeReaderIo;

Future<void> _settle(WidgetTester tester) async {
  await tester.pumpAndSettle();
  // The name dialog waits for the pending edits. Applying the copy also
  // waits for its write, even after the strip has finished animating.
  await completeReaderIo(
    tester,
    ReaderStyleStore.instance.drainWritesForTesting,
  );
  await tester.pumpAndSettle();
}

void main() {
  for (final scenario in ['active', 'inactive', 'independent']) {
    testWidgets('copy $scenario preset after saving pending edits', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      final dir = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('readerPresetCopy'),
      ))!;
      final store = ReaderStyleStore.instance;
      addTearDown(() async {
        await completeReaderIo(tester, () async {
          await store.drainWritesForTesting();
          store.resetForTesting();
          await dir.delete(recursive: true);
        });
      });
      const initial = ReaderPreferences(fontSize: 20);
      const edited = ReaderPreferences(fontSize: 30);
      await tester.runAsync(() async {
        store.resetForTesting(supportDirectoryProvider: () async => dir);
        await store.load();
        await store.saveForBook('book', initial);
        if (scenario == 'inactive') {
          await store.create(
            'Other',
            const ReaderPreferences(fontSize: 24),
            activate: false,
          );
        } else if (scenario == 'independent') {
          await store.setIndependent('book', true, initial);
        }
      });
      final activeId = store.readStyleSelect;
      final source = scenario == 'inactive'
          ? store.presets.last
          : store.presets.first;
      expect(source.preferences.fontSize, scenario == 'inactive' ? 24 : 20);
      var saveCount = 0;
      ReaderPreferences? applied;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              height: 200,
              child: ReaderPresetStrip(
                bookId: 'book',
                preferences: edited,
                beforeChange: () async {
                  saveCount++;
                  await store.saveForBook('book', edited);
                },
                onChanged: (value) => applied = value,
              ),
            ),
          ),
        ),
      );
      await _settle(tester);
      await tester.longPress(
        find.byKey(ValueKey('reader-quick-preset-${source.id}')),
      );
      await _settle(tester);
      await tester.tap(find.text('复制'));
      await _settle(tester);
      expect(saveCount, 1);
      expect(
        store.presets.first.preferences.fontSize,
        scenario == 'independent' ? 20 : 30,
      );
      await tester.enterText(find.byType(TextFormField), 'Copy');
      await tester.tap(find.text('确定'));
      await _settle(tester);
      final expectedFontSize = switch (scenario) {
        'active' => 30,
        'inactive' => 24,
        _ => 20,
      };
      final copy = store.presets.last;
      expect(copy.name, 'Copy');
      expect(copy.preferences.fontSize, expectedFontSize);
      expect(tester.takeException(), isNull);
      if (scenario == 'independent') {
        expect(store.isIndependent('book'), isTrue);
        expect(store.readStyleSelect, activeId);
        expect(applied, isNull);
        final resolved = await store.resolve('book', initial);
        expect(resolved.fontSize, 30);
      } else {
        expect(store.readStyleSelect, copy.id);
        expect(applied?.fontSize, expectedFontSize);
      }
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
