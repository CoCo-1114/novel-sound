import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/chapter_text_formatter.dart';
import 'package:fqapp/services/novel_plugins.dart';
import 'package:fqapp/src/rust/api.dart';
import 'package:fqapp/src/rust/frb_generated.dart';

void main() {
  final library = Platform.environment['FQAPP_RUST_HOST_LIB'];
  final pluginZip =
      Platform.environment['FQAPP_QQBROWSER_ZIP'] ??
      'dist/plugins/qqbrowser-plugin-1.0.1.zip';
  final online = Platform.environment['FQAPP_TEST_QQBROWSER_ONLINE'] == '1';

  test(
    'QQ Browser ZIP installs cleanly and exposes metadata, login spec, and auth guard',
    () async {
      await RustLib.init(externalLibrary: ExternalLibrary.open(library!));
      addTearDown(RustLib.dispose);
      final storage = await Directory.systemTemp.createTemp(
        'fq-qqbrowser-meta-',
      );
      addTearDown(() => storage.delete(recursive: true));
      await setDevicePoolKey(key: Uint8List.fromList(List.filled(32, 7)));

      final registry = NovelPluginRegistry(
        supportsZipPackages: true,
        bridge: (action, arguments, archive) async => novelZipOperate(
          supportDir: storage.path,
          action: action,
          arguments: jsonEncode(arguments),
          archive: archive,
        ),
      );
      addTearDown(registry.dispose);

      final info = await registry.inspectZip(pluginZip);
      expect(info['sourceId'], 'qqbrowser');
      expect(info['version'], '1.0.1');
      await registry.installZip(pluginZip, info['fingerprint'] as String);

      final plugin = registry.plugin('qqbrowser');
      expect(plugin, isNotNull);
      expect(plugin!.login, isNotNull);
      expect(plugin.channels.map((ch) => ch.id).toList(), ['limited-free']);
      expect(
        plugin.capabilities,
        containsAll([
          NovelCapability.home,
          NovelCapability.categories,
          NovelCapability.rankings,
          NovelCapability.hotSearch,
          NovelCapability.bookReviews,
          NovelCapability.chapterReviews,
          NovelCapability.commentReplies,
          NovelCapability.sourceParagraphIds,
          NovelCapability.relatedWorks,
          NovelCapability.accountImport,
        ]),
      );

      final unauth = await novelZipOperate(
        supportDir: storage.path,
        action: 'request',
        arguments: jsonEncode({
          'sourceId': plugin.id,
          'version': plugin.version,
          'publisher': plugin.publisher,
          'method': 'POST',
          'path': '/v1/account/records',
          'query': '',
        }),
        archive: Uint8List.fromList(
          utf8.encode(
            jsonEncode({'collection': 'shelf', 'use_current_session': true}),
          ),
        ),
      );
      expect(ByteData.sublistView(unauth).getInt32(0), 401);

      final cleared = await novelZipOperate(
        supportDir: storage.path,
        action: 'request',
        arguments: jsonEncode({
          'sourceId': plugin.id,
          'version': plugin.version,
          'publisher': plugin.publisher,
          'method': 'POST',
          'path': '/v1/auth/clear',
          'query': '',
        }),
        archive: Uint8List.fromList(utf8.encode('{}')),
      );
      expect(ByteData.sublistView(cleared).getInt32(0), 200);
    },
    skip: library == null || !File(pluginZip).existsSync(),
  );

  test(
    'QQ Browser ZIP serves discovery, search, reading, paragraph reviews, and replies',
    () async {
      await RustLib.init(externalLibrary: ExternalLibrary.open(library!));
      addTearDown(RustLib.dispose);
      final storage = await Directory.systemTemp.createTemp('fq-qqbrowser-qa-');
      addTearDown(() => storage.delete(recursive: true));

      final registry = NovelPluginRegistry(
        supportsZipPackages: true,
        bridge: (action, arguments, archive) async {
          final bytes = await novelZipOperate(
            supportDir: storage.path,
            action: action,
            arguments: jsonEncode(arguments),
            archive: archive,
          );
          if (action == 'request' &&
              ByteData.sublistView(bytes).getInt32(0) != 200) {
            fail('${arguments['path']}: ${utf8.decode(bytes.sublist(4))}');
          }
          return bytes;
        },
      );
      addTearDown(registry.dispose);

      final info = await registry.inspectZip(pluginZip);
      await registry.installZip(pluginZip, info['fingerprint'] as String);

      final source = registry.source('qqbrowser');
      final caps = source.optional;

      // Home channel (当期限免 only)
      final limitedFree = await caps.home('limited-free');
      expect(limitedFree.items, isNotEmpty);

      // Rankings
      final rankCatalog = await caps.rankCatalog();
      expect(rankCatalog.rankId, 'qq_rank');
      expect(rankCatalog.tabs.length, 4);
      final rankBoard = await caps.rankBoard(
        rankId: rankCatalog.rankId,
        algo: 2,
        categoryId: 1,
      );
      expect(rankBoard.entries, isNotEmpty);

      // Categories & filtered category results
      final catFront = await caps.categories(tab: 1);
      expect(catFront.tabs.length, 3);
      expect(catFront.groups, isNotNull);
      expect(catFront.groups!, isNotEmpty);
      final firstSelection = catFront.groups!.first.tiles.first.selection!;
      final catPage1 = await caps.categoryResults(
        firstSelection,
        filters: const {'over': '200', 'sort': '10'},
      );
      expect(catPage1.items, isNotEmpty);

      // Hot search & Search
      final hot = await caps.hotSearch();
      expect(hot.entries, isNotEmpty);
      final searchPage = await source.search('武动乾坤');
      expect(searchPage.items, isNotEmpty);
      expect(searchPage.items.any((b) => b.id == '1100481126'), true);

      // Detail, related works & book reviews
      const bookId = '1100481126';
      final detail = await source.detail(bookId);
      expect(detail.title, '武动乾坤');
      expect(detail.author.name, '天蚕土豆');
      expect(detail.wordNumber, greaterThan(0));
      final related = await caps.relatedWorks(bookId);
      expect(related, isNotEmpty);
      final reviews = await caps.bookReviews(bookId);
      expect(reviews.comments, isNotEmpty);

      // Directory & Chapter & Paragraph comments & Replies
      final chapters = await source.directory(bookId);
      expect(chapters, isNotEmpty);
      final firstChapter = chapters.first;
      final content = await source.chapter(bookId, firstChapter);
      final cached = ChapterContent.fromCacheText(content.toCacheText());
      final anchors = cached.blocks
          .whereType<ChapterParagraph>()
          .map((block) => block.paraIndex)
          .whereType<int>()
          .toSet();
      expect(anchors, isNotEmpty);

      final ideas = await caps.chapterReviews(bookId, firstChapter.itemId);
      expect(ideas.bubbleCounts, isNotEmpty);
      expect(anchors, containsAll(ideas.bubbleCounts.keys));

      final active = ideas.withIdeas.reduce((a, b) => a.count > b.count ? a : b);
      final paraComments = await caps.paragraphReviews(
        bookId,
        firstChapter.itemId,
        index: active.paraIndex,
        version: ideas.itemVersion,
      );
      expect(paraComments.comments, isNotEmpty);
      final threaded = paraComments.comments.firstWhere(
        (comment) => comment.replyCount > 0,
      );
      final replies = await caps.commentReplies(
        bookId,
        threaded.id,
        chapterId: firstChapter.itemId,
      );
      expect(replies.replies, isNotEmpty);
    },
    timeout: const Timeout(Duration(minutes: 2)),
    skip: !online || library == null || !File(pluginZip).existsSync(),
  );
}
