import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fqapp/models/chapter_media.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/models/novel_plugin_book_id.dart';
import 'package:fqapp/services/novel_plugins.dart';
import 'package:fqapp/services/episode_source_cache.dart';
import 'package:fqapp/widgets/comment_body.dart';
import 'package:shared_preferences/shared_preferences.dart';

Uint8List metadata(Object? data) =>
    Uint8List.fromList(utf8.encode(jsonEncode({'value': data})));

Uint8List frame(Object data, {int status = 200}) {
  final json = utf8.encode(jsonEncode(data));
  final bytes = Uint8List(json.length + 4)..setRange(4, json.length + 4, json);
  ByteData.sublistView(bytes).setInt32(0, status);
  return bytes;
}

Map<String, dynamic> package(
  String id,
  String version, {
  bool legacy = false,
}) => {
  'sourceId': id,
  'name': switch (id) {
    'fanqie' => '番茄',
    'shuqi' => '书旗',
    _ => id,
  },
  'version': version,
  'publisher': legacy ? 'old' : 'new',
  'protocol': id == 'example' ? 'json-v1' : 'native-v1',
  if (id == 'fanqie') 'bookstoreFeed': true,
  if (id == 'fanqie') 'fanqieFullExperience': true,
  if (legacy) 'legacyPublisher': true,
};

void main() {
  test(
    'plugin-provided media cards retain their source and capability',
    () async {
      final requests = <(String?, String?)>[];
      final registry = NovelPluginRegistry(
        supportsZipPackages: true,
        bridge: (action, args, _) async {
          if (action == 'list') {
            return metadata([
              for (final id in [
                'media_source',
                'another_media_source',
                'book_source',
              ])
                {
                  ...package(id, '1.0.0'),
                  'protocol': 'json-v1',
                  'capabilities': {
                    'home': 1,
                    if (id != 'book_source') 'mediaCatalog': 1,
                    if (id == 'media_source') 'audioProvider': 1,
                  },
                  'channels': [
                    {'id': 'videos', 'title': '剧集'},
                  ],
                  'httpsHosts': ['example.com'],
                },
            ]);
          }
          requests.add((args['sourceId'], args['path']));
          if (args['path'] == '/v1/home/videos') {
            return frame({
              'items': [
                for (final kind in ['video', 'manju', 'manga', 'audio'])
                  {
                    'id': 'item-$kind',
                    'title': '剧集 $kind',
                    'kind': kind,
                    if (isVideoKind(kind)) 'seriesId': 'series-$kind',
                    if (isVideoKind(kind)) 'episodeId': 'episode-$kind',
                    'coverUrl': 'https://example.com/cover.jpg',
                  },
              ],
            });
          }
          if (args['path'] == '/api/v1/manga/comic-page') {
            return frame({
              'code': 0,
              'data': {
                'images': ['https://example.com/comic.jpg'],
              },
            });
          }
          if (args['path'] == '/api/v1/audio/books/album/chapters/talk') {
            return frame({
              'code': 0,
              'data': [
                {
                  'item_id': 'talk',
                  'main_url': 'https://example.com/audio.m4a',
                },
              ],
            });
          }
          return frame({
            'code': 0,
            'data': {'video_url': 'https://example.com/episode.mp4'},
          });
        },
      );
      addTearDown(registry.dispose);
      await registry.load();

      final catalogue = registry.source('media_source').optional;
      final items = (await catalogue.home('videos')).items;
      expect(items.map((item) => item.kind), [
        'video',
        'manju',
        'manga',
        'audio',
      ]);
      for (final item in items) {
        expect(item.source, 'media_source');
        expect(registry.mediaApi(item.source, kind: item.kind), isNotNull);
        if (!isVideoKind(item.kind)) continue;
        final response = await registry
            .mediaApi(item.source)!
            .content(
              item.episodeId!,
              tab: item.kind == 'manju' ? '漫剧' : '短剧',
              mode: 'stream',
            );
        expect(
          EpisodeSource.fromResponse(response).url,
          'https://example.com/episode.mp4',
        );
      }
      expect(requests, [
        ('media_source', '/v1/home/videos'),
        ('media_source', '/api/v1/videos/episode-video'),
        ('media_source', '/api/v1/videos/episode-manju'),
      ]);
      expect(registry.mediaApi('book_source'), isNull);
      final images = await registry
          .mediaApi('media_source', kind: 'manga')!
          .comicImages('comic-page', bookId: 'comic');
      expect(images.single.url, 'https://example.com/comic.jpg');
      final audio = await registry
          .mediaApi('media_source', kind: 'audio')!
          .audioSource('talk', bookId: 'album');
      expect(audio.url, 'https://example.com/audio.m4a');
      expect(requests.skip(requests.length - 2), [
        ('media_source', '/api/v1/manga/comic-page'),
        ('media_source', '/api/v1/audio/books/album/chapters/talk'),
      ]);
      expect(registry.mediaApi('another_media_source', kind: 'audio'), isNull);
      expect(
        catalogue.audioSession('book', const [])?.api,
        same(registry.mediaApi('media_source', kind: 'audio')),
      );
      expect(
        (await registry.source('book_source').optional.home('videos')).items,
        isEmpty,
      );
    },
  );

  test('media review replies stay with the selected JSON plugin', () async {
    final requests = <(String?, String?, String?, String?)>[];
    final registry = NovelPluginRegistry(
      supportsZipPackages: true,
      bridge: (action, args, _) async {
        if (action == 'list') {
          return metadata([
            for (final id in ['fanqie_category', 'other_media'])
              {
                ...package(id, '1.0.0'),
                'protocol': 'json-v1',
                'capabilities': {'mediaCatalog': 1, 'commentReplies': 1},
              },
          ]);
        }
        requests.add((
          args['sourceId'],
          args['method'],
          args['path'],
          Uri.splitQueryString(args['query'] ?? '')['book_id'],
        ));
        return frame({'code': 0, 'data': {}});
      },
    );
    addTearDown(registry.dispose);
    await registry.load();
    final source = registry.mediaApi('fanqie_category')!;
    await source.commentReplies('42', '8', groupId: '42');
    expect(requests, [
      ('fanqie_category', 'POST', '/api/v1/comments/8/replies', '42'),
    ]);
  });

  testWidgets('plugin reviews and replies display the supplied inline artwork', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    // A generated 2x2 alpha WebP, independent of any provider's artwork.
    const webp =
        'UklGRlAAAABXRUJQVlA4WAoAAAAQAAAAAQAAAQAAQUxQSAUAAAAAZGRkZABWUDggJAAAAFABAJ0BKgIAAgABQCYlAE6ALqAA/vsuS8XdiOMnh1VT19+gAA==';
    final registry = NovelPluginRegistry(
      supportsZipPackages: true,
      bridge: (action, args, _) async {
        if (action == 'list') {
          return metadata([
            {
              ...package('example', '1.0.0'),
              'capabilities': {'bookReviews': 1, 'commentReplies': 1},
            },
          ]);
        }
        return frame({
          'emojiImages': {'[测试]': webp, '[损坏]': 'invalid image'},
          'items': [
            if (args['path']!.endsWith('/replies'))
              {
                'id': 'reply',
                'text': '我也这么想 🙂',
                'emojiText': '我也[测试]这么想 [损坏]',
                'userName': '读者乙',
                'replyToUserName': '读者甲',
                'timeLabel': '11-02',
                'diggCount': 7,
              }
            else
              {
                'id': 'review',
                'text': '书评正文 🙂',
                'emojiText': '[测试]书评正文',
                'createdAt': 1793000000,
                'diggCount': 25,
                'replyCount': 1,
              },
          ],
        });
      },
    );
    addTearDown(registry.dispose);
    await registry.load();
    final source = registry.source('example').optional;
    final comment = (await source.bookReviews('42')).comments.single;
    expect(comment.createdAt?.millisecondsSinceEpoch, 1793000000000);
    expect(comment.diggCount, 25);
    expect(comment.emoji?.images.keys, ['[测试]']);

    final reply = (await source.commentReplies(
      '42',
      comment.id,
    )).replies.single;
    expect(reply.userName, '读者乙');
    expect(reply.replyToUserName, '读者甲');
    expect(reply.displayTime(), '11-02');
    expect(reply.diggCount, 7);
    expect(reply.emoji?.images.keys, ['[测试]']);
    expect(reply.text, '我也这么想 🙂');

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              CommentBody(
                comment.text,
                emoji: comment.emoji,
                style: const TextStyle(fontSize: 16),
              ),
              CommentBody(
                reply.text,
                emoji: reply.emoji,
                style: const TextStyle(fontSize: 16),
              ),
            ],
          ),
        ),
      ),
    );
    final images = tester.widgetList<Image>(find.byType(Image));
    expect(images.map((image) => image.semanticLabel), ['[测试]', '[测试]']);
    expect(find.textContaining('[损坏]', findRichText: true), findsOneWidget);
  });

  test('optional reviews and audio use only the declared source', () async {
    final routes = <(String?, String?)>[];
    final registry = NovelPluginRegistry(
      supportsZipPackages: true,
      bridge: (action, args, _) async {
        if (action == 'list') {
          return metadata([
            {
              ...package('example', '1.0.0'),
              'capabilities': {'bookReviews': 1},
            },
            for (final id in ['audio_a', 'audio_b'])
              {
                ...package(id, '1.0.0'),
                'protocol': 'json-v1',
                'capabilities': {'audio': 1},
                'httpsHosts': ['example.com'],
              },
          ]);
        }
        routes.add((args['sourceId'], args['path']));
        return frame({
          if (args['path']!.endsWith('/reviews'))
            'items': [
              {'id': 'r', 'text': '书评'},
            ]
          else
            'url': 'https://example.com/audio.m4a',
        });
      },
    );
    addTearDown(registry.dispose);
    await registry.load();
    final reviews = registry.source('example').optional;
    expect(reviews.supports(NovelCapability.bookReviews), isTrue);
    expect(reviews.supports(NovelCapability.commentReplies), isFalse);
    expect(reviews.audioSession('42', const []), isNull);
    expect((await reviews.bookReviews('42')).comments.single.text, '书评');

    final chapters = [Chapter(itemId: '9', title: '第一章', volumeName: '')];
    final first = registry
        .source('audio_a')
        .optional
        .audioSession('42', chapters)!;
    final second = registry
        .source('audio_b')
        .optional
        .audioSession('42', chapters)!;
    expect(first.bookId, isNot(second.bookId));
    expect(first.chapters.single.itemId, isNot(second.chapters.single.itemId));
    expect(
      await first.api.audioSource(
        first.chapters.single.itemId,
        bookId: first.bookId,
      ),
      isA<AudioSource>(),
    );
    expect(routes, [
      ('example', '/v1/books/42/reviews'),
      ('audio_a', '/v1/books/42/chapters/9/audio'),
    ]);
  });

  test(
    'ZIP sources preserve book and chapter identity across protocols',
    () async {
      final registry = NovelPluginRegistry(
        supportsZipPackages: true,
        bridge: (action, args, archive) async {
          if (action == 'list') return metadata([package('example', '1.0.0')]);
          return frame(switch (args['path']) {
            '/v1/search' => {
              'items': [
                {'bookId': '42', 'title': '查询结果'},
              ],
            },
            '/v1/books/42' => {
              'bookId': '42',
              'title': '插件标题',
              'author': '插件作者',
            },
            '/v1/books/42/chapters' => {
              'items': [
                {'chapterId': '9', 'title': '章节', 'volumeName': '第一卷'},
              ],
            },
            '/v1/books/42/chapters/9' => {
              'blocks': [
                {'type': 'paragraph', 'text': '插件正文'},
              ],
            },
            _ => throw StateError('${args['path']}'),
          });
        },
      );
      addTearDown(registry.dispose);
      await registry.load();
      final source = registry.source('example');
      expect((await source.search('查询')).items.single.source, 'example');
      final detail = await source.detail('42');
      expect(detail.title, '插件标题');
      expect(detail.author.name, '插件作者');
      final chapters = await source.volumes('42');
      expect(chapters.single.single.volumeName, '第一卷');
      expect(
        (await source.chapter('42', chapters.single.single)).toCacheText(),
        contains('插件正文'),
      );
      expect(source.fullApi, isNull);
      expect(
        novelBookCacheId('example', '42'),
        isNot(novelBookCacheId('fanqie', '42')),
      );
    },
  );

  test(
    'higher ZIP version replaces the source, including outstanding native requests',
    () async {
      final started = Completer<void>();
      final pending = Completer<Uint8List>();
      final folder = Directory.systemTemp.createTempSync('novel-zip-test-');
      addTearDown(() => folder.delete(recursive: true));
      final file = File('${folder.path}/plugin.zip')
        ..writeAsBytesSync([1, 2, 3]);
      final calls = <Map<String, String>>[];
      var version = '1.0.5';
      final registry = NovelPluginRegistry(
        supportsZipPackages: true,
        bridge: (action, args, archive) async {
          if (action == 'list') return metadata([package('fanqie', version)]);
          if (action == 'install') {
            expect(archive, [1, 2, 3]);
            expect(args['fingerprint'], 'known-file');
            version = '1.0.6';
            return metadata(true);
          }
          calls.add(args);
          if (args['path'] == '/api/v1/books/42/detail') {
            started.complete();
            return pending.future;
          }
          return frame({'code': 0, 'data': {}});
        },
      );
      addTearDown(registry.dispose);
      await registry.load();
      final old = registry.catalogApi!;
      await old.commentReplies('42', '9', groupId: '42');
      expect(calls.single['method'], 'POST');
      final failure = expectLater(old.detail('42'), throwsStateError);
      await started.future;
      await registry.installZip(file.path, 'known-file');
      expect(registry.catalogApi, isNot(same(old)));
      await failure;
      pending.complete(frame({}));
    },
  );

  test(
    'legacy publisher stays inactive through a failed replacement',
    () async {
      final folder = Directory.systemTemp.createTempSync(
        'novel-zip-reset-test-',
      );
      addTearDown(() => folder.delete(recursive: true));
      final file = File('${folder.path}/plugin.zip')
        ..writeAsBytesSync([1, 2, 3]);
      var legacy = true;
      final registry = NovelPluginRegistry(
        supportsZipPackages: true,
        bridge: (action, args, archive) async {
          if (action == 'list') {
            return metadata([
              package('fanqie', legacy ? '1.0.2' : '1.0.5', legacy: legacy),
            ]);
          }
          if (action == 'inspect') {
            return metadata({'fingerprint': 'zip', 'resetPublisher': 'old'});
          }
          if (args['resetPublisher'] != 'old') {
            throw const FormatException('确认重置');
          }
          legacy = false;
          return metadata(true);
        },
      );
      addTearDown(registry.dispose);
      await registry.load();
      expect(registry.legacyPlugins.single.version, '1.0.2');
      expect(registry.catalogApi, isNull);
      final inspected = await registry.inspectZip(file.path);
      await expectLater(
        registry.installZip(file.path, 'zip'),
        throwsFormatException,
      );
      expect(registry.legacyPlugins.single.version, '1.0.2');
      await registry.installZip(
        file.path,
        'zip',
        resetPublisher: inspected['resetPublisher'] as String,
      );
      expect(registry.plugins.single.version, '1.0.5');
      expect(registry.legacyPlugins, isEmpty);
    },
  );
}
