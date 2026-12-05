import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/episode_source_cache.dart';
import 'package:fqapp/services/novel_plugins.dart';
import 'package:fqapp/src/rust/api.dart';
import 'package:fqapp/src/rust/frb_generated.dart';

void main() {
  final library = Platform.environment['FQAPP_RUST_HOST_LIB'];
  final pluginZip =
      Platform.environment['FQAPP_HONGGUO_ZIP'] ??
      'dist/plugins/hongguo-plugin-1.0.2.zip';
  final online = Platform.environment['FQAPP_TEST_HONGGUO_ONLINE'] == '1';

  test(
    'Hongguo ZIP installs cleanly and exposes mediaCatalog metadata and channels',
    () async {
      await RustLib.init(externalLibrary: ExternalLibrary.open(library!));
      addTearDown(RustLib.dispose);
      final storage = await Directory.systemTemp.createTemp('fq-hongguo-meta-');
      addTearDown(() => storage.delete(recursive: true));
      await setDevicePoolKey(key: Uint8List.fromList(List.filled(32, 9)));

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
      expect(info['sourceId'], 'hongguo');
      expect(info['version'], '1.0.2');
      await registry.installZip(pluginZip, info['fingerprint'] as String);

      final plugin = registry.plugin('hongguo');
      expect(plugin, isNotNull);
      expect(plugin!.channels.map((ch) => ch.id).toList(), ['short']);
      expect(plugin.channels[0].title, '全部');
      expect(plugin.channels[0].kind, 'video');
      expect(
        plugin.capabilities,
        containsAll([
          NovelCapability.home,
          NovelCapability.rankings,
          NovelCapability.categories,
          NovelCapability.searchSuggestions,
          NovelCapability.hotSearch,
          NovelCapability.searchCue,
          NovelCapability.mediaCatalog,
        ]),
      );
    },
    skip: library == null || !File(pluginZip).existsSync(),
  );

  test(
    'Hongguo ZIP serves live discovery, rankings, categories, search, detail, directory, playback, and comments',
    () async {
      await RustLib.init(externalLibrary: ExternalLibrary.open(library!));
      addTearDown(RustLib.dispose);
      final storage = await Directory.systemTemp.createTemp('fq-hongguo-qa-');
      addTearDown(() => storage.delete(recursive: true));
      await setDevicePoolKey(key: Uint8List.fromList(List.filled(32, 9)));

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

      final source = registry.source('hongguo');
      final caps = source.optional;
      final mediaApi = registry.mediaApi('hongguo', kind: 'video');
      expect(mediaApi, isNotNull);

      // 1. Home (`short` = 全部) & complete filter options
      final shortFeed = await caps.home('short');
      expect(shortFeed.items, isNotEmpty);
      expect(shortFeed.items.first.id, matches(RegExp(r'^[0-9]+$')));
      final filterIds = (shortFeed.filters ?? const [])
          .map((f) => f.id)
          .toList();
      expect(
        filterIds,
        containsAll([
          'genre',
          'category_dim_theme',
          'category_dim_role',
          'category_dim_epoch',
          'sort',
          'creation_status',
          'gender',
        ]),
      );
      final roleFilter = shortFeed.filters!.firstWhere(
        (f) => f.id == 'category_dim_role',
      );
      expect(roleFilter.options.length, greaterThan(24));

      final manjuFiltered = await caps.home(
        'short',
        filters: {'genre': 'comic_series', 'creation_status': 'creation_status_0'},
      );
      expect(manjuFiltered.items, isNotEmpty);

      // 2. Rankings (总榜 / 女频 / 男频 + 全部 / 真人剧 / 漫剧 / AI剧)
      final rankCatalog = await caps.rankCatalog();
      expect(rankCatalog.rankId, 'hongguo');
      expect(rankCatalog.tabs.map((t) => t.name).toList(), ['总榜', '女频', '男频']);
      expect(
        rankCatalog.categories.map((c) => c.name).toList(),
        ['全部', '真人剧', '漫剧', 'AI剧'],
      );
      final hotBoard = await caps.rankBoard(
        rankId: rankCatalog.rankId,
        algo: rankCatalog.tabs.first.algo,
      );
      expect(hotBoard.entries, isNotEmpty);
      final femaleBoard = await caps.rankBoard(
        rankId: rankCatalog.rankId,
        algo: 2,
        categoryId: 1,
      );
      expect(femaleBoard.entries, isNotEmpty);
      final targetSeriesId = hotBoard.entries.first.seriesId.isNotEmpty
          ? hotBoard.entries.first.seriesId
          : hotBoard.entries.first.id;

      // 3. Categories (`真人剧`, `漫剧`) & category results (no filters)
      final realCatFront = await caps.categories(tab: 1);
      expect(realCatFront.tabs.map((t) => t.name).toList(), ['真人剧', '漫剧']);
      expect(realCatFront.groups!.map((g) => g.tiles.length).toList(), [27, 31, 11]);
      final realCatPage = await caps.categoryResults(
        realCatFront.tiles.first.selection!,
      );
      expect(realCatPage.items, isNotEmpty);
      expect(realCatPage.filters ?? const [], isEmpty);

      final manjuCatFront = await caps.categories(tab: 2);
      expect(manjuCatFront.groups!.map((g) => g.tiles.length).toList(), [7, 3, 9]);
      final manjuCatPage = await caps.categoryResults(
        manjuCatFront.tiles.first.selection!,
      );
      expect(manjuCatPage.items, isNotEmpty);
      expect(manjuCatPage.filters ?? const [], isEmpty);

      // 4. Search cue, suggestions, hot & media search
      final cue = await caps.searchCue();
      expect(cue.words, isNotEmpty);

      final suggestions = await caps.searchSuggestions('甜宠');
      expect(suggestions, isNotEmpty);

      final searchTabs = await mediaApi!.searchTabs(
        '总裁',
        tabType: 11,
        pluginMedia: true,
      );
      expect(searchTabs, isNotEmpty);
      expect(searchTabs.first.items, isNotEmpty);

      // 5. Detail, SeriesDetail, Directory, Related
      final bookDetail = await mediaApi.bookDetail(targetSeriesId);
      expect(bookDetail.title, isNotEmpty);

      final seriesDetail = await mediaApi.seriesDetail(targetSeriesId);
      expect(seriesDetail.title, isNotEmpty);
      expect(seriesDetail.episodeCount, greaterThan(0));

      final volumes = await mediaApi.directoryChapters(
        targetSeriesId,
        tab: '短剧',
      );
      expect(volumes, isNotEmpty);
      expect(volumes.first, isNotEmpty);
      final firstEpisode = volumes.first.first;
      expect(firstEpisode.itemId, matches(RegExp(r'^[0-9]+$')));

      final related = await mediaApi.relatedSeries(targetSeriesId);
      expect(related, isA<List>());

      // 6. Playback video model & variant negotiation
      final rawSource = await mediaApi.content(
        firstEpisode.itemId,
        tab: '短剧',
        transcode: true,
      );
      final parsedSource = EpisodeSource.fromResponse(rawSource);
      expect(parsedSource.url, startsWith('https://'));
      expect(parsedSource.codec, isNot('bytevc2'));

      // 7. Comments & Danmaku
      final comments = await mediaApi.playletComments(targetSeriesId);
      expect(comments.comments, isA<List>());
      final danmaku = await mediaApi.playletDanmaku(
        firstEpisode.itemId,
        seriesId: targetSeriesId,
        duration: const Duration(seconds: 90),
      );
      expect(danmaku.comments, isA<List>());
    },
    timeout: const Timeout(Duration(minutes: 2)),
    skip: !online || library == null || !File(pluginZip).existsSync(),
  );
}
