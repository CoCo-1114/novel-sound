import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/models/novel_plugin_book_id.dart';

void main() {
  test('pre-plugin and current cache IDs resolve to the same source book', () {
    expect(parseScopedBookId('fanqie_compat:101'), (
      source: 'fanqie_compat',
      bookId: '101',
    ));
    expect(parseNovelPluginBookId('plugin:fanqie_compat:101'), (
      source: 'fanqie_compat',
      bookId: '101',
    ));
    expect(
      novelBookCacheId('fanqie_compat', '101'),
      'plugin:fanqie_compat:101',
    );
  });

  test(
    'malformed and default-source cache IDs are not mistaken for plugins',
    () {
      expect(parseNovelPluginBookId('plugin:catalog:101'), isNull);
      expect(parseScopedBookId('fanqie_compat:not-an-id'), isNull);
      expect(novelBookCacheId('catalog', '101'), '101');
    },
  );
}
