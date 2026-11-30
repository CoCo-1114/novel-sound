import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/models/novel_plugin_book_id.dart';
import 'package:fqapp/services/novel_plugins.dart';

void main() {
  test('a migrated source keeps its stable identity and package contract', () {
    final plugin = NovelPlugin.fromMetadata(_pluginMetadata);

    expect(plugin.id, 'shuqi');
    expect(plugin.name, '书旗小说');
    expect(plugin.version, '1.0.15');
    expect(plugin.publisher, 'fixture-publisher');
    expect(plugin.httpsHosts, contains('shuqi.com'));
    expect(plugin.capabilities, contains(NovelCapability.audio));
    expect(
      plugin.samePackage(NovelPlugin.fromMetadata(_pluginMetadata)),
      isTrue,
    );
    expect(novelBookCacheId(plugin.id, '34078'), 'plugin:shuqi:34078');
    expect(parseNovelPluginBookId('plugin:shuqi:34078'), (
      source: 'shuqi',
      bookId: '34078',
    ));
  });

  test(
    'the plugin source translates search, directory and chapter payloads',
    () async {
      final registry = NovelPluginRegistry(
        supportsZipPackages: true,
        bridge: (action, arguments, archive) async {
          if (action == 'list') {
            return _jsonResponse({
              'value': [_pluginMetadata],
            });
          }
          expect(action, 'request');
          final path = arguments['path'];
          return switch (path) {
            '/v1/search' => _httpResponse({
              'items': [
                {
                  'bookId': '34078',
                  'title': '凡人修仙传',
                  'author': '忘语',
                  'coverUrl': 'https://img.shuqi.com/34078.webp',
                  'intro': '一个普通山村小子',
                  'tags': ['玄幻', '修仙'],
                  'score': 9.1,
                  'creationStatus': 0,
                  'wordNumber': 24510000,
                },
              ],
              'nextCursor': null,
            }),
            '/v1/books/34078' => _httpResponse({
              'bookId': '34078',
              'title': '凡人修仙传',
              'author': '忘语',
              'authorId': 'author-1',
              'coverUrl': 'https://img.shuqi.com/34078.webp',
              'intro': '一个普通山村小子',
              'tags': ['玄幻'],
              'creationStatus': 0,
              'wordNumber': 24510000,
            }),
            '/v1/books/34078/chapters' => _httpResponse({
              'items': [
                {'chapterId': '2180322', 'title': '第1章 山边小村'},
                {'chapterId': '2180323', 'title': '第2章 惊变', 'volumeName': '卷一'},
              ],
              'nextCursor': null,
            }),
            '/v1/books/34078/chapters/2180322' => _httpResponse({
              'blocks': [
                {'type': 'paragraph', 'text': '正文第一段', 'paraIndex': 0},
                {
                  'type': 'image',
                  'url': 'https://img.shuqi.com/illustration.webp',
                  'alt': '插图',
                },
              ],
            }),
            _ => throw StateError('unexpected path: $path'),
          };
        },
      );
      addTearDown(registry.dispose);

      await registry.load();
      final source = registry.source('shuqi');
      final search = await source.search('凡人');
      final item = search.items.single;
      expect(item.id, '34078');
      expect(item.source, 'shuqi');
      expect(item.categories, ['玄幻', '修仙']);

      final detail = await source.detail(item.id);
      expect(detail.author.id, 'author-1');
      expect(detail.title, item.title);
      final chapters = await source.directory(item.id);
      expect(chapters.map((chapter) => chapter.itemId), ['2180322', '2180323']);
      expect(chapters.last.volumeName, '卷一');

      final content = await source.chapter(item.id, chapters.first);
      expect(content.toCacheText(), contains('正文第一段'));
      expect(content.blocks, hasLength(2));
    },
  );
}

const _pluginMetadata = {
  'sourceId': 'shuqi',
  'name': '书旗小说',
  'version': '1.0.15',
  'publisher': 'fixture-publisher',
  'protocol': 'json-v1',
  'capabilities': {'audio': 1},
  'httpsHosts': ['shuqi.com', 'img.shuqi.com'],
};

Uint8List _jsonResponse(Object value) =>
    Uint8List.fromList(utf8.encode(jsonEncode(value)));

Uint8List _httpResponse(Map<String, Object?> value) {
  final body = utf8.encode(jsonEncode(value));
  final response = Uint8List(4 + body.length);
  ByteData.sublistView(response).setInt32(0, 200);
  response.setRange(4, response.length, body);
  return response;
}
