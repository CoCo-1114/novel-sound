import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/services/ai_reading/ai_settings.dart';
import 'package:fqapp/services/encrypted_hive.dart';
import 'package:fqapp/services/library_store.dart';
import 'package:fqapp/services/reader_preferences.dart';
import 'package:fqapp/services/shelf_store.dart';

import 'support/secure_key_storage_mock.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('preview data survives migration and reopening', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final keyStorage = mockSecureKeyStorage();
    SharedPreferences.setMockInitialValues({
      'reader_font_size': 27.0,
      'reader_theme_preset': 'dark',
    });

    final directory = await Directory.systemTemp.createTemp('preview-hive-');
    addTearDown(() async {
      await Hive.close();
      await directory.delete(recursive: true);
    });
    Hive.init(directory.path);

    // These are the unencrypted box names and persisted field shapes in 1.0.207.
    final shelf = await Hive.openBox<dynamic>('shelf');
    await shelf.put('shelf_v1:book:123', {
      'id': '123',
      'kind': 'book',
      'title': 'Preview novel',
      'addedAt': 1796688000000,
    });
    final history = await Hive.openBox<dynamic>('history');
    await history.put('123', {
      'id': '123',
      'kind': 'book',
      'title': 'Preview novel',
      'chapterId': '456',
      'progress': 0.625,
      'fanqieImported': true,
      'time': 1796688000000,
    });
    final ai = await Hive.openBox<dynamic>('ai_settings_v1');
    await ai.put('global', {'requestTimeoutSeconds': 73});
    await Hive.close();

    await ShelfStore.instance.init();
    await LibraryStore.instance.init();
    await AiSettingsStore.instance.init();
    expect(AiSettingsStore.instance.isAvailable, isTrue);
    expect(AiSettingsStore.instance.global.requestTimeoutSeconds, 73);

    for (final boxName in ['shelf', 'history', 'ai_settings_v1']) {
      expect(await Hive.boxExists(boxName), isFalse, reason: boxName);
      expect(await Hive.boxExists('${boxName}_enc'), isTrue, reason: boxName);
    }
    expect(keyStorage, contains('fqapp_hive_encryption_key_v1'));

    await Hive.close();
    Hive.init(directory.path);
    await ShelfStore.instance.init();
    await LibraryStore.instance.init();
    expect(ShelfStore.instance.records().single.item.title, 'Preview novel');
    final savedHistory = await LibraryStore.instance.historyEntry('123');
    expect(savedHistory?['chapterId'], '456');
    expect(savedHistory?['progress'], 0.625);
    expect(savedHistory?['accountImported'], isTrue);
    final savedAi = await EncryptedHive.openBox<dynamic>(
      Hive,
      'ai_settings_v1',
    );
    expect((savedAi.get('global') as Map)['requestTimeoutSeconds'], 73);
    final reader = await ReaderPreferences.load();
    expect(reader.fontSize, 27);
    expect(reader.themePreset.name, 'dark');
  });
}
