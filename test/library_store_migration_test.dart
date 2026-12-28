import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/library_store.dart';
import 'package:hive_ce/hive.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final store = LibraryStore.instance;
  late Directory directory;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('library-migration-');
    Hive.init(directory.path);
  });

  tearDown(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  Future<void> restart() async {
    await Hive.close();
    Hive.init(directory.path);
    await store.init();
  }

  test(
    'history keeps Hive and the last valid legacy row across batches',
    () async {
      final history = await Hive.openBox('history');
      await history.put('current', {'id': 'current', 'episode': 9});
      SharedPreferences.setMockInitialValues({
        'hist': jsonEncode([
          {'id': 'current', 'episode': 1},
          {'id': 'far', 'episode': 2},
          for (var i = 0; i < 513; i++) {'id': 'item$i', 'episode': i},
          {'id': 'near', 'episode': 3},
          {'id': 'near', 'episode': 4},
          {'id': 'far', 'episode': 5},
        ]),
      });
      await store.init();
      expect(
        (await SharedPreferences.getInstance()).containsKey('hist'),
        isFalse,
      );
      await restart();
      expect(store.historySnapshot(), hasLength(516));
      expect((await store.historyEntry('current'))?['episode'], 9);
      expect((await store.historyEntry('near'))?['episode'], 4);
      expect((await store.historyEntry('far'))?['episode'], 5);
      expect((await store.historyEntry('item0'))?['episode'], 0);
    },
  );

  test(
    'migration prunes days and includes the final batch in the identity cap',
    () async {
      final oldCap = store.maxReadTimeIdentities;
      final oldDays = store.readTimeRetentionDays;
      addTearDown(() {
        store.maxReadTimeIdentities = oldCap;
        store.readTimeRetentionDays = oldDays;
      });
      store.maxReadTimeIdentities = 257;
      store.readTimeRetentionDays = 2;
      final times = await Hive.openBox('read_time');
      await times.put('stale', {'2026-9-7': 1.0});
      SharedPreferences.setMockInitialValues({
        'read_time_map': jsonEncode({
          for (var i = 0; i < 257; i++)
            'book$i': {'2026-9-7': 1, '2026-9-9': 2, '2026-9-10': 3},
        }),
      });
      await store.init();
      await restart();
      expect(store.readTimeSnapshot(), {
        for (var i = 0; i < 257; i++)
          'book$i': {'2026-9-9': 2.0, '2026-9-10': 3.0},
      });
    },
  );

  test(
    'failed time migration keeps its source and replays old seconds once',
    () async {
      const day = '2026-9-7';
      final valid = '书' * 85;
      final invalid = '${valid}x';
      final times = {
        for (var i = 0; i < 256; i++) 'item$i': {day: i + 1},
        valid: {day: 20},
        invalid: {day: 7},
        'remaining': {day: 30},
      };
      final source = jsonEncode(times);
      SharedPreferences.setMockInitialValues({
        'hist': jsonEncode([
          {'id': 'remaining'},
        ]),
        'read_time_map': source,
      });
      await store.init();
      final sp = await SharedPreferences.getInstance();
      expect(sp.containsKey('hist'), isFalse);
      expect(sp.getString('read_time_map'), source);
      final partial = store.readTimeSnapshot();
      expect(partial, hasLength(257));
      expect(partial[valid], {day: 20.0});
      expect(partial.containsKey('remaining'), isFalse);

      await store.accumulateReadTime(
        valid,
        'book',
        5,
        at: DateTime(2026, 9, 7),
      );
      times.remove(invalid);
      await sp.setString('read_time_map', jsonEncode(times));
      await restart();
      expect(sp.containsKey('read_time_map'), isFalse);
      await restart();
      expect(store.readTimeSnapshot(), {
        ...times,
        valid: {day: 25.0},
      });
    },
  );
}
