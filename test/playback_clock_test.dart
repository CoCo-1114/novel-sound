import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/playback_clock.dart';

void main() {
  test(
    'monotonic time counts Android suspend time without wall clock input',
    () async {
      var local = 100;
      var native = 100000;
      final clock = PlaybackClock(
        readLocal: () => local,
        readNative: () async => native,
      );
      await clock.synchronize();
      expect(clock.now, 100);
      local += 1000;
      native += 61000;
      await clock.synchronize();
      expect(clock.now, 61100);
      local += 1000;
      expect(clock.now, 62100);
      native -=
          90000; // A stale/reset sample cannot move elapsed time backwards.
      await clock.synchronize();
      expect(clock.now, 62100);
    },
  );

  test('platform failure retains monotonic local time', () async {
    var local = 0;
    final clock = PlaybackClock(
      readLocal: () => local,
      readNative: () async => throw StateError('offline'),
    );
    await clock.synchronize();
    local = 1500;
    expect(clock.now, 1500);
  });
}
