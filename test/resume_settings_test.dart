import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/resume_settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('missing or damaged preferences retain safe card defaults', () {
    for (final raw in [null, 1, '{', '[]', '{"style":"old","seconds":-1}']) {
      final options = ResumeOptions.decode(raw);
      expect(options.style, ResumeStyle.tinted);
      expect(options.seconds, 5);
      expect(options.hideOnScroll, isTrue);
      expect(options.keepBookmark, isFalse);
      expect(options.swipeToDismiss, isTrue);
      expect(options.oncePerLaunch, isTrue);
    }
  });

  test(
    'serializes rapid edits and a late initial read cannot undo them',
    () async {
      SharedPreferences.setMockInitialValues({
        ResumeSettings.key: const ResumeOptions(
          style: ResumeStyle.banner,
        ).encode(),
      });
      final store = ResumeSettings();
      final pending = store.load();
      final first = store.update(
        const ResumeOptions(style: ResumeStyle.player),
      );
      final last = store.value.copyWith(
        style: ResumeStyle.capsule,
        seconds: 0,
        keepBookmark: true,
        hideOnScroll: false,
        swipeToDismiss: false,
        oncePerLaunch: false,
      );
      await Future.wait([pending, first, store.update(last)]);
      expect(store.value.encode(), last.encode());
      final restored = ResumeSettings();
      await restored.load();
      expect(restored.value.encode(), last.encode());
    },
  );
}
