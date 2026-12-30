import 'dart:io';
import 'dart:typed_data';

import '../../services/chapter_content_blocks.dart';
import '../../services/chapter_offline_images.dart';
import '../../services/legado_local_script.dart';
import '../../services/poster_cache.dart';
import 'heif_illustration_provider.dart';

/// Keep the normal fetch policy and decode caps. Only the in-memory image key
/// is scoped to the rule so two editions can use one original cached file.
HeifIllustrationProvider legadoImageProvider(
  LegadoImageScript script, {
  required int width,
  required int height,
  Uint8List? offline,
  ChapterImage? image,
  PosterCache? cache,
  Future<String?> Function(String)? cachedCover,
}) {
  Future<Uint8List> load() async {
    if (offline != null) return offline;
    final url = script.url;
    final File file;
    if (cachedCover != null) {
      final path = await cachedCover(url);
      if (path == null) throw const FormatException('封面未缓存');
      file = File(path);
    } else {
      final manager = cache ?? PosterCache.instance;
      final cached = await manager.getFileFromCache(image?.cacheKey ?? url);
      if (cached != null) {
        file = cached.file;
      } else {
        // A fullscreen retry can outlive a source edit or removal.
        if (!script.isCurrent) throw StateError('书源已变更，请重新打开书籍');
        file = await manager.getSingleFile(
          url,
          key: image?.cacheKey ?? url,
          headers: script.cover
              ? PosterCacheFileService.coverHeaders
              : image?.requestHeaders ?? const {},
        );
      }
    }
    if (await file.length() > ChapterOfflineImages.maxImageBytes) {
      throw const FormatException('书源图片过大');
    }
    return file.readAsBytes();
  }

  // A cache miss must be retried when Wi-Fi becomes available. Flutter
  // compares image keys without comparing the loader closures.
  final mode = offline != null
      ? identityHashCode(offline)
      : cachedCover != null
      ? 'cache-only'
      : 'remote';
  return HeifIllustrationProvider(
    '${script.cacheKey}:$mode${image?.referer ?? ''}',
    maxWidth: width,
    maxHeight: height,
    allowHeifBridge: Platform.isWindows,
    loader: (_) async => script.displayBytes(await load()),
  );
}
