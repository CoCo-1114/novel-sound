import 'dart:async';

import '../models/media_item.dart';
import 'app_log.dart';
import 'chapter_cache_store.dart';
import 'legado_book_service.dart';
import 'legado_cache_batch.dart';
import 'legado_candidates.dart';
import 'legado_http_client.dart';
import 'legado_reader_bridge.dart';
import 'legado_source_store.dart';
import 'legado_webview_client.dart';

/// Keep only the delta for the results panel. Holding every complete directory
/// here would defeat the book service's bounded catalogue cache.
class LegadoUpdateResult {
  const LegadoUpdateResult.failed(
    this.item,
    this.error, {
    this.canSwitch = true,
  }) : latest = '',
       added = const [],
       _book = null,
       baselineMissing = false;

  LegadoUpdateResult._success(
    this.item,
    LegadoBookItem book,
    this.latest,
    List<String>? ids,
  ) : _book = ids == null || ids.isEmpty ? null : book,
      error = null,
      canSwitch = false,
      baselineMissing = ids == null,
      added = List.unmodifiable(ids ?? const []);

  final MediaItem item;
  final String? error;
  final bool canSwitch;
  final bool baselineMissing;
  final String latest;
  final List<String> added;
  final LegadoBookItem? _book;
}

/// A first lookup must not offer to download the entire book. Once a catalogue
/// exists, compare readable IDs so moves, title edits and volume headers do not
/// count as releases. If the site rewrote every URL, establish a new baseline.
List<String>? _addedChapters(
  List<Chapter> previous,
  List<Chapter> current,
  String previousTitle,
) {
  if (previous.isEmpty) {
    final latest = previousTitle.trim();
    if (latest.isEmpty) return null;
    final index = current.indexWhere((c) => c.title.trim() == latest);
    if (index < 0 ||
        current.lastIndexWhere((c) => c.title.trim() == latest) != index) {
      return null;
    }
    return [for (final chapter in current.skip(index + 1)) chapter.itemId];
  }
  final known = previous.map((c) => c.itemId).toSet();
  final added = [
    for (final chapter in current)
      if (!known.contains(chapter.itemId)) chapter.itemId,
  ];
  return added.length == current.length ? null : added;
}

/// Only user-triggered shelf refreshes may contact community sources.
/// Books on the same source share JS state and must be checked in order.
class LegadoUpdates {
  const LegadoUpdates({
    this.service,
    this.timeout = const Duration(seconds: 12),
  });

  final LegadoBookService? service;
  final Duration timeout;

  Future<void> check(
    Iterable<MediaItem> items, {
    required ChapterCache cache,
    required bool Function(MediaItem) isCurrent,
    required void Function(MediaItem, List<Chapter>) onUpdated,
    void Function(LegadoUpdateResult)? onResult,
  }) async {
    final groups = <String, List<MediaItem>>{};
    for (final item in items) {
      if (item.kind != 'book' || !LegadoReaderBridge.isLegadoItem(item)) {
        continue;
      }
      (groups[item.source] ??= []).add(item);
    }
    if (groups.isEmpty) return;
    final store = LegadoSourceStore.instance;
    await store.init();
    final pending = groups.values.iterator;

    Future<void> worker() async {
      while (pending.moveNext()) {
        final batch = pending.current;
        for (final item in batch) {
          if (!isCurrent(item)) continue;
          LegadoUpdateResult? result;
          try {
            result = await _refresh(item, cache, isCurrent, onUpdated);
          } catch (error, stack) {
            if (error is! LegadoWebViewUnavailableException) {
              AppLog.w(
                'shelf',
                'Legado 书架查更失败（${item.id}），保留上次记录',
                error: error,
                stack: stack,
              );
            }
            result = LegadoUpdateResult.failed(item, switch (error) {
              LegadoWebViewUnavailableException() => '请打开图书完成站点验证',
              TimeoutException() => '查更超时，请稍后重试',
              LegadoHttpStatusError() => error.message,
              _ => '读取目录失败，请重试或换源',
            });
          }
          if (isCurrent(item)) {
            onResult?.call(
              result ?? LegadoUpdateResult.failed(item, '书源或缓存已变化，请重试'),
            );
          }
        }
      }
    }

    await Future.wait([worker(), worker()]);
  }

  Future<LegadoUpdateResult?> _refresh(
    MediaItem item,
    ChapterCache cache,
    bool Function(MediaItem) isCurrent,
    void Function(MediaItem, List<Chapter>) onUpdated,
  ) async {
    final book = await LegadoReaderBridge.loadRememberedBook(item.id);
    if (book == null || book.scopedBookId != item.id) {
      return LegadoUpdateResult.failed(item, '缺少原书资料，请重新搜索', canSwitch: false);
    }
    final store = LegadoSourceStore.instance;
    final source = store.findByUrl(book.sourceUrl);
    if (source == null || source.sourceKey != item.source) {
      return LegadoUpdateResult.failed(item, '原书源已移除');
    }
    if (!LegadoCandidates.readable(source)) {
      return LegadoUpdateResult.failed(
        item,
        source.enabled ? '书源不支持阅读' : '原书源已停用',
      );
    }
    bool current() =>
        isCurrent(item) && identical(store.findByUrl(book.sourceUrl), source);
    if (!current()) return null;

    final fence = cache is ChapterCacheWriteFence
        ? cache as ChapterCacheWriteFence
        : null;
    final token = fence?.writeToken(item.id);
    final engine = service ?? LegadoBookService.instance;
    final probe = LegadoBackgroundProbe(current);
    final (detail, toc) = await probe.run(
      timeout,
      () => LegadoBookService.withSession(source, () async {
        probe.check();
        final needDetails =
            source.needsBookInitialization ||
            (book.tocUrl.isEmpty &&
                (source.ruleBookInfo?.tocUrl.trim().isNotEmpty ?? false));
        final detail = needDetails ? await engine.bookInfo(source, book) : book;
        probe.check();
        final toc = await engine.refreshToc(source, detail);
        probe.check();
        return (detail, toc);
      }),
    );

    if (!current()) return null;
    final chapters = LegadoReaderBridge.readerChaptersOf(toc);
    if (chapters.isEmpty) return LegadoUpdateResult.failed(item, '目录中没有可读章节');
    final previous = await cache.savedCatalogue(item.id);
    if (!current()) return null;
    final added = _addedChapters(
      previous?.chapters ?? const [],
      chapters,
      book.lastChapter,
    );
    final saved = CachedBook(
      id: item.id,
      title: item.title,
      cover: item.cover,
      chapters: chapters,
    );
    if (fence != null && token != null) {
      if (!await fence.saveBookIfCurrent(saved, token: token)) return null;
    } else {
      await cache.saveBook(saved);
    }
    if (!current()) return null;
    if (!identical(detail, book)) {
      await LegadoReaderBridge.rememberBook(source, detail);
    }
    if (!current()) return null;
    onUpdated(item, chapters);
    return LegadoUpdateResult._success(
      item,
      detail,
      chapters.last.title,
      added,
    );
  }

  /// Called explicitly from a report. Reopen the book service's current TOC so
  /// a later directory change can never shift an old range onto other chapters.
  Future<void> cacheAdded(
    LegadoUpdateResult result, {
    required ChapterCache cache,
    required bool Function() isCurrent,
  }) async {
    final book = result._book;
    if (book == null || result.added.isEmpty || !isCurrent()) {
      throw StateError('查更结果已过期，请重新查更');
    }
    final store = LegadoSourceStore.instance;
    final source = store.findByUrl(book.sourceUrl);
    if (source == null ||
        source.sourceKey != result.item.source ||
        !LegadoCandidates.readable(source)) {
      throw StateError('书源已停用或移除');
    }
    final engine = service ?? LegadoBookService.instance;
    bool current() =>
        isCurrent() && identical(source, store.findByUrl(book.sourceUrl));
    final probe = LegadoBackgroundProbe(current);
    final toc = await probe.run(
      timeout,
      () => LegadoBookService.withSession(source, () async {
        probe.check();
        final cached = await engine.cachedToc(source, book);
        if (cached != null) return cached;
        probe.check();
        final detail = source.needsBookInitialization
            ? await engine.bookInfo(source, book)
            : book;
        probe.check();
        return engine.refreshToc(source, detail);
      }),
    );
    final saved = await cache.savedCatalogue(result.item.id);
    if (!current() || saved == null) throw StateError('书源或目录已变化，请重新查更');
    // A batch also persists its complete directory. Do not replace a more
    // recent local catalogue with a stale TOC that still contains the delta.
    var index = 0;
    for (final entry in toc) {
      if (entry.isVolume) continue;
      if (index == saved.chapters.length ||
          saved.chapters[index++].itemId != entry.chapterId) {
        throw StateError('目录已变化，请重新查更');
      }
    }
    if (index != saved.chapters.length) throw StateError('目录已变化，请重新查更');
    LegadoCacheBatch.start(
      source: source,
      book: book,
      chapters: toc,
      chapterIds: result.added,
      service: engine,
      cache: cache,
    );
  }
}
