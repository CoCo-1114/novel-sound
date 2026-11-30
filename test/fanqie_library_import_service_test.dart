import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/novel_plugins.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('account import keeps its plugin source and imported marker', () async {
    const loginChannel = MethodChannel('fqapp/source_login');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(loginChannel, (call) async {
          expect(call.method, 'login');
          return 'sessionid=fixture-session';
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(loginChannel, null),
    );

    final importedCollections = <String>[];
    final registry = NovelPluginRegistry(
      supportsZipPackages: true,
      bridge: (action, arguments, body) async {
        if (action == 'list') {
          return Uint8List.fromList(
            utf8.encode(
              jsonEncode({
                'value': [_accountPlugin],
              }),
            ),
          );
        }
        expect(action, 'request');
        if (arguments['path'] == '/v1/auth/complete') {
          return _httpResponse({});
        }
        expect(arguments['path'], '/v1/account/records');
        final request = jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
        final collection = request['collection'] as String;
        importedCollections.add(collection);
        return _httpResponse({
          'items': switch (collection) {
            'shelf' => [
              {
                'bookId': '101',
                'title': 'Shelf book',
                'coverUrl': 'https://cdn.fanqienovel.com/101.webp',
              },
            ],
            'history' => [
              {'bookId': '101', 'title': 'Read book', 'time': 1000},
              {'bookId': '102', 'title': 'History book', 'time': 2000},
            ],
            _ => throw StateError('unexpected collection: $collection'),
          },
          'nextCursor': null,
        });
      },
    );
    addTearDown(registry.dispose);

    final backup = await registry.readAccountLibrary('fanqie_compat');

    expect(importedCollections, ['shelf', 'history']);
    expect(backup, isNotNull);
    expect(backup!.shelf.map((record) => record.item.id), ['101']);
    expect(backup.shelf.single.item.source, 'fanqie_compat');
    expect(backup.history.map((record) => record['id']), ['101', '102']);
    expect(
      backup.history.every((record) => record['accountImported'] == true),
      isTrue,
    );
    expect(
      backup.history.every((record) => record['source'] == 'fanqie_compat'),
      isTrue,
    );
  });
}

const _accountPlugin = {
  'sourceId': 'fanqie_compat',
  'name': '番茄兼容书源',
  'version': '1.0.15',
  'publisher': 'fixture-publisher',
  'protocol': 'json-v1',
  'capabilities': {'accountImport': 1},
  'httpsHosts': ['fanqienovel.com', 'cdn.fanqienovel.com'],
  'login': {
    'entryUrl': 'https://fanqienovel.com/login',
    'cookieUrl': 'https://fanqienovel.com/',
    'navigationHosts': ['fanqienovel.com', '*.fanqienovel.com'],
    'sessionCookies': ['sessionid'],
  },
};

Uint8List _httpResponse(Map<String, Object?> value) {
  final body = utf8.encode(jsonEncode(value));
  final response = Uint8List(4 + body.length);
  ByteData.sublistView(response).setInt32(0, 200);
  response.setRange(4, response.length, body);
  return response;
}
