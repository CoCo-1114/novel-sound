import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/novel_plugins.dart';
import 'package:fqapp/services/source_login.dart';

import 'novel_plugins_test.dart' show frame, metadata;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const login = {
    'entryUrl': 'https://example.org/login',
    'cookieUrl': 'https://example.org/',
    'navigationHosts': ['example.org'],
    'sessionCookies': ['test_session'],
  };

  test('login metadata requires the signed cookie hostname', () {
    expect(SourceLogin.parse(login, {'example.org'}), isNotNull);
    expect(SourceLogin.parse(login, {'unrelated.org'}), isNull);
    expect(
      SourceLogin.parse(
        {...login, 'entryUrl': 'http://example.org/login'},
        {'example.org'},
      ),
      isNull,
    );
    expect(
      SourceLogin.parse(
        {
          ...login,
          'navigationHosts': ['example.org', '127.0.0.1'],
        },
        {'example.org'},
      ),
      isNull,
    );
  });

  test('wildcards apply only to the specified navigation subdomains', () {
    final source = SourceLogin.parse(
      {
        ...login,
        'navigationHosts': ['example.org', '*.example.org'],
      },
      {'example.org'},
    )!;
    expect(
      source.allowsNavigation(Uri.parse('https://sso.example.org/')),
      isTrue,
    );
    for (final url in [
      'https://otherexample.org/',
      'https://example.org.unrelated.org/',
      'https://user@sso.example.org/',
      'https://sso.example.org:8443/',
    ]) {
      expect(source.allowsNavigation(Uri.parse(url)), isFalse, reason: url);
    }
  });

  test('the selected module owns login and logout', () async {
    final requests = <(String?, String?, Object?)>[];
    final registry = NovelPluginRegistry(
      supportsZipPackages: true,
      bridge: (action, args, bytes) async {
        if (action == 'list') {
          return metadata([
            for (final id in ['source_a', 'source_b'])
              {
                'sourceId': id,
                'name': id,
                'publisher': 'test-publisher',
                'version': '1.0.0',
                'protocol': 'json-v1',
                'httpsHosts': ['example.org'],
                'login': login,
              },
          ]);
        }
        requests.add((
          args['sourceId'],
          args['path'],
          jsonDecode(utf8.decode(bytes)),
        ));
        return frame({'success': true});
      },
    );
    addTearDown(registry.dispose);
    const channel = MethodChannel('fqapp/source_login');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final windows = <(String, String)>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = (call.arguments as Map).cast<String, dynamic>();
      windows.add((call.method, args['profile'] as String));
      if (call.method == 'login') {
        expect(args['cookieUrl'], 'https://example.org/');
        return 'test_session=fixture';
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    expect(await registry.signIn('source_b'), isTrue);
    await registry.clearLogin('source_b');
    final profile = SourceLogin.profile('source_b', 'test-publisher');
    expect(profile, isNot(SourceLogin.profile('source_a', 'test-publisher')));
    expect(windows, [('login', profile), ('clearSession', profile)]);
    expect(requests.map((request) => (request.$1, request.$2)), [
      ('source_b', '/v1/auth/complete'),
      ('source_b', '/v1/auth/clear'),
    ]);
    expect(requests.first.$3, {'cookie': 'test_session=fixture'});
    expect(requests.last.$3, isEmpty);
  });

  test(
    'account import fills missing shelf titles through the selected plugin',
    () async {
      final details = <String>[];
      final progress = <(int, int)>[];
      final registry = NovelPluginRegistry(
        supportsZipPackages: true,
        bridge: (action, args, bytes) async {
          if (action == 'list') {
            return metadata([
              {
                'sourceId': 'example',
                'name': '示例书源',
                'publisher': 'test-publisher',
                'version': '1.0.0',
                'protocol': 'json-v1',
                'httpsHosts': ['example.org'],
                'login': login,
                'capabilities': {'accountImport': 1},
              },
            ]);
          }
          expect(args['sourceId'], 'example');
          if (args['path'] == '/v1/auth/complete') {
            return frame({'success': true});
          }
          if (args['path'] case final String path
              when path.startsWith('/v1/books/')) {
            expect(bytes, isEmpty);
            details.add(path);
            return path == '/v1/books/43'
                ? frame({
                    'bookId': '43',
                    'title': '详情书名',
                    'author': '详情作者',
                    'coverUrl': 'https://example.org/book.jpg',
                  })
                : frame({'error': '作品不可用'}, status: 404);
          }
          expect(args['path'], '/v1/account/records');
          final input = jsonDecode(utf8.decode(bytes)) as Map;
          expect(input['use_current_session'], isTrue);
          expect(input, isNot(contains('cookie')));
          return frame({
            'items': [
              if (input['collection'] == 'shelf') ...[
                {'bookId': '42', 'time': 200},
                {'bookId': '43', 'title': '   ', 'time': 300},
                {'bookId': '44', 'title': '书架书名', 'time': 400},
                {'bookId': '45', 'time': 500},
              ] else
                {'bookId': '42', 'title': '历史书名', 'time': 100},
            ],
          });
        },
      );
      addTearDown(registry.dispose);
      const channel = MethodChannel('fqapp/source_login');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        channel,
        (_) async => 'test_session=fixture',
      );
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final backup = (await registry.readAccountLibrary(
        'example',
        onShelfMetadataProgress: (done, total) => progress.add((done, total)),
      ))!;
      final books = {for (final entry in backup.shelf) entry.item.id: entry};
      expect(
        books.values.map((entry) => entry.item.source),
        everyElement('example'),
      );
      expect(books['42']!.item.title, '历史书名');
      expect(books['43']!.item.title, '详情书名');
      expect(books['43']!.item.author, '详情作者');
      expect(books['43']!.item.cover, 'https://example.org/book.jpg');
      expect(books['43']!.addedAt.millisecondsSinceEpoch, 300);
      expect(books['44']!.item.title, '书架书名');
      expect(books['45']!.item.title, isEmpty);
      expect(details, unorderedEquals(['/v1/books/43', '/v1/books/45']));
      expect(progress, [(0, 2), (1, 2), (2, 2)]);
      expect(backup.history.single['source'], 'example');
      expect(backup.history.single['bookId'], '42');
    },
  );
}
