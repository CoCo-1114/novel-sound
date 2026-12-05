import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/novel_plugins.dart';
import 'package:fqapp/src/rust/api.dart';
import 'package:fqapp/src/rust/frb_generated.dart';

void main() {
  final library = Platform.environment['FQAPP_RUST_HOST_LIB'];
  final pluginZip =
      Platform.environment['FQAPP_COPYMANGA_ZIP'] ??
      'dist/plugins/copymanga-plugin-1.0.0.zip';
  final online = Platform.environment['FQAPP_TEST_COPYMANGA_ONLINE'] == '1';

  test(
    'CopyManga ZIP installs cleanly and exposes mediaCatalog metadata and channels',
    () async {
      await RustLib.init(externalLibrary: ExternalLibrary.open(library!));
      addTearDown(RustLib.dispose);
      final storage = await Directory.systemTemp.createTemp(
        'fq-copymanga-meta-',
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
      expect(info['sourceId'], 'copymanga');
      expect(info['version'], '1.0.0');
      await registry.installZip(pluginZip, info['fingerprint'] as String);

      final plugin = registry.plugin('copymanga');
      expect(plugin, isNotNull);
      expect(plugin!.channels.map((ch) => ch.id).toList(), ['manga-recommend']);
      expect(plugin.channels.every((ch) => ch.kind == 'manga'), true);
      expect(
        plugin.capabilities,
        containsAll([
          NovelCapability.home,
          NovelCapability.rankings,
          NovelCapability.categories,
          NovelCapability.mediaCatalog,
        ]),
      );
    },
    skip: library == null || !File(pluginZip).existsSync(),
  );

  test(
    'CopyManga ZIP serves home channels, search, detail, directory, and comic images',
    () async {
      await RustLib.init(externalLibrary: ExternalLibrary.open(library!));
      addTearDown(RustLib.dispose);
      final storage = await Directory.systemTemp.createTemp('fq-copymanga-qa-');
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

      final source = registry.source('copymanga');
      final caps = source.optional;
      final mediaApi = registry.mediaApi('copymanga', kind: 'manga');
      expect(mediaApi, isNotNull);

      final recs = await caps.home('manga-recommend');
      expect(recs.items, isNotEmpty);
      expect(recs.items.every((item) => item.kind == 'manga'), true);
      expect(recs.items.first.id, startsWith('cm_'));

      // Rankings (日榜 / 周榜 / 月榜 / 总榜 + 男频榜 / 女频榜)
      final rankCatalog = await caps.rankCatalog();
      expect(rankCatalog.rankId, 'copy_rank');
      expect(
        rankCatalog.tabs.map((tab) => tab.name).toList(),
        ['日榜', '周榜', '月榜', '总榜'],
      );
      expect(
        rankCatalog.categories.map((cat) => cat.name).toList(),
        ['男频榜', '女频榜'],
      );
      for (final tab in rankCatalog.tabs) {
        final board = await caps.rankBoard(
          rankId: rankCatalog.rankId,
          algo: tab.algo,
          categoryId: 1,
        );
        expect(board.entries, isNotEmpty);
        expect(board.entries.every((entry) => entry.kind == 'manga'), true);
      }

      // Categories (探索里的题材分类 + 地区/排序筛选)
      final catFront = await caps.categories(tab: 1);
      expect(catFront.tabs.map((t) => t.name).toList(), ['全部', '日漫', '韩漫', '美漫']);
      expect(catFront.groups, isNotNull);
      expect(catFront.groups!, isNotEmpty);
      expect(
        catFront.filters.map((f) => f.id).toList(),
        ['region', 'ordering'],
      );
      final themeSelection = catFront.groups!.first.tiles
          .firstWhere((t) => t.name == '冒险')
          .selection!;
      final catResults = await caps.categoryResults(
        themeSelection,
        filters: const {'region': '0', 'ordering': '-popular'},
      );
      expect(catResults.items, isNotEmpty);
      expect(catResults.items.every((item) => item.kind == 'manga'), true);

      // General search also triggers novel search stub cleanly.
      final emptyBookSearch = await source.search('海贼');
      expect(emptyBookSearch.items, isEmpty);

      final searchTabs = await mediaApi!.searchTabs(
        '海贼',
        tabType: 8,
        pluginMedia: true,
      );
      expect(searchTabs, isNotEmpty);
      expect(searchTabs.first.items, isNotEmpty);
      final target = searchTabs.first.items.first;
      expect(target.kind, 'manga');
      expect(target.id, startsWith('cm_'));

      final emptyShortTab = await mediaApi.searchTabs(
        '海贼',
        tabType: 11,
        pluginMedia: true,
      );
      expect(emptyShortTab, isNotEmpty);
      expect(emptyShortTab.first.items, isEmpty);

      final detail = await mediaApi.bookDetail(target.id);
      expect(detail.title, isNotEmpty);
      expect(detail.cover, startsWith('https://'));

      final volumes = await mediaApi.directoryChapters(target.id, tab: '漫画');
      expect(volumes, isNotEmpty);
      expect(volumes.first, isNotEmpty);

      final firstChapter = volumes.first.first;
      final images = await mediaApi.comicImages(
        firstChapter.itemId,
        bookId: target.id,
      );
      expect(images, isNotEmpty);
      expect(images.first.url, startsWith('https://'));
    },
    timeout: const Timeout(Duration(minutes: 2)),
    skip: !online || library == null || !File(pluginZip).existsSync(),
  );
}
