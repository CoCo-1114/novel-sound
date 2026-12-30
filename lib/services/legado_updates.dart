import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';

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
       latestTag = '',
       added = const [],
       _book = null,
       notice = null,
       baselineMissing = false;

  LegadoUpdateResult._success(
    this.item,
    LegadoBookItem book,
    this.latest,
    List<String>? ids, {
    this.latestTag = '',
    this.notice,
    bool keepOffline = false,
  }) : _book = ids == null || ids.isEmpty || keepOffline ? null : book,
       error = null,
       canSwitch = false,
       baselineMissing = ids == null,
       added = List.unmodifiable(ids ?? const []);

  final MediaItem item;
  final String? error;
  final String? notice;
  final bool canSwitch;
  final bool baselineMissing;
  final String latest;
  final String latestTag;
  final List<String> added;
  final LegadoBookItem? _book;
  bool get canCacheAdded => _book != null;
}

// Retain only an undelivered delta, never its full directory. Scope it to the
// cache instance so reopening the shelf can retry with a new coordinator.
class _PendingUpdate {
  _PendingUpdate(
    this.added,
    this.catalogue,
    this.source,
    this.token, {
    this.previousCatalogue,
  });

  final List<String> added;
  final String catalogue;
  final String? previousCatalogue;
  final Object source;
  final ChapterCacheWriteToken? token;
}

String _catalogueKey(CachedBook? book) {
  final baseline = book?.updateBaseline ?? book?.chapters;
  final ids = baseline?.map((c) => c.itemId).toList();
  return sha256.convert(utf8.encode(jsonEncode(ids))).toString();
}

bool _sameToken(ChapterCacheWriteToken? a, ChapterCacheWriteToken? b) =>
    a?.bookId == b?.bookId &&
    a?.clearRevision == b?.clearRevision &&
    a?.bookRevision == b?.bookRevision;

/// Exact chapter IDs survive renames, reordering and volume changes. A title
/// can only exclude a possible rewrite, never transfer progress or cached text.
({List<String>? added, Set<String> missing}) _chapterChanges(
  List<Chapter> previous,
  List<Chapter> current,
  String previousTitle,
) {
  if (previous.isEmpty) {
    final latest = previousTitle.trim();
    final index = current.indexWhere((c) => c.title.trim() == latest);
    if (latest.isEmpty ||
        index < 0 ||
        current.lastIndexWhere((c) => c.title.trim() == latest) != index) {
      return (added: null, missing: const <String>{});
    }
    return (
      added: [for (final chapter in current.skip(index + 1)) chapter.itemId],
      missing: const <String>{},
    );
  }
  final positions = {
    for (final (i, chapter) in previous.indexed) chapter.itemId: i,
  };
  final missing = positions.keys.toSet()
    ..removeAll(current.map((c) => c.itemId));
  final fresh = [
    for (final chapter in current)
      if (!positions.containsKey(chapter.itemId)) chapter,
  ];
  if (fresh.length == current.length) return (added: null, missing: missing);
  if (missing.isEmpty || fresh.isEmpty) {
    return (added: [for (final c in fresh) c.itemId], missing: missing);
  }

  // If several new URLs share a missing chapter's title there is no safe
  // choice among them. Count only distinct titles once all losses are explained.
  final losses = <String, int>{};
  for (final id in missing) {
    final title = previous[positions[id]!].title.trim();
    losses[title] = (losses[title] ?? 0) + 1;
  }
  for (final chapter in fresh) {
    final title = chapter.title.trim();
    if (losses.containsKey(title)) losses[title] = losses[title]! - 1;
  }
  final titlesAccountedFor = losses.values.every((count) => count <= 0);
  final added = <String>[];
  var left = -1;
  var start = 0;
  for (var i = 0; i <= current.length; i++) {
    final right = i == current.length
        ? previous.length
        : positions[current[i].itemId];
    if (right == null) continue;
    // A simultaneous URL and title change leaves an unexplained gap. Only
    // trust insertions between previously adjacent IDs (including the ends).
    if (titlesAccountedFor || left + 1 == right) {
      for (var j = start; j < i; j++) {
        final chapter = current[j];
        if (!losses.containsKey(chapter.title.trim())) {
          added.add(chapter.itemId);
        }
      }
    }
    left = right;
    start = i + 1;
  }
  return (added: added, missing: missing);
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

  static final _pending = Expando<Map<String, _PendingUpdate>>();
  static final _checks = Expando<Map<String, Future<void>>>();
  static const _maxPendingBooks = 80;

  Future<void> _serialCheck(
    ChapterCache cache,
    String id,
    Future<void> Function() action,
  ) {
    final checks = _checks[cache] ??= {};
    final previous = checks[id] ?? Future<void>.value();
    final next = previous.then((_) => action());
    final settled = next.then<void>((_) {}, onError: (Object _) {});
    checks[id] = settled;
    return next.whenComplete(() {
      if (identical(checks[id], settled)) checks.remove(id);
    });
  }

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
          await _serialCheck(cache, item.id, () async {
            if (!isCurrent(item)) return;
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
              if (result != null && result.error == null) {
                _pending[cache]?.remove(item.id);
              }
            }
          });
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
    final baseline = previous?.updateBaseline;
    final changes = _chapterChanges(
      baseline ?? previous?.chapters ?? const [],
      chapters,
      book.lastChapter,
    );
    var added = changes.added;
    // The last observed web directory advances even while the old offline
    // directory is protected. Re-check losses against the latter independently.
    final offlineMissing = baseline == null
        ? changes.missing
        : (previous!.chapters.map((c) => c.itemId).toSet()
            ..removeAll(chapters.map((c) => c.itemId)));
    var keepOffline = false;
    if (offlineMissing.isNotEmpty) {
      final cached = await cache.cachedChapterIds(item.id);
      if (!current()) return null;
      keepOffline = offlineMissing.any(cached.contains);
    }
    final pending = _pending[cache] ??= {};
    final undelivered = pending.remove(item.id);
    late final previousKey = _catalogueKey(previous);
    final retrying =
        undelivered != null &&
        identical(undelivered.source, source) &&
        _sameToken(undelivered.token, fence?.writeToken(item.id)) &&
        (undelivered.catalogue == previousKey ||
            undelivered.previousCatalogue == previousKey);
    if (retrying) {
      final ids = {...undelivered.added, ...?added};
      added = [
        for (final chapter in chapters)
          if (ids.contains(chapter.itemId)) chapter.itemId,
      ];
    }
    final saved = CachedBook(
      id: item.id,
      title: keepOffline ? previous!.title : item.title,
      cover: keepOffline ? previous!.cover : item.cover,
      chapters: keepOffline ? previous!.chapters : chapters,
      updateBaseline: keepOffline ? chapters : null,
    );
    if (added != null && added.isNotEmpty) {
      pending[item.id] = _PendingUpdate(
        List.unmodifiable(added),
        _catalogueKey(saved),
        source,
        token,
        // If another write fails before replacing this directory, keep the
        // earlier undelivered IDs as well as those from the latest response.
        previousCatalogue: retrying ? previousKey : null,
      );
      while (pending.length > _maxPendingBooks) {
        pending.remove(pending.keys.first);
      }
    }
    if (cache is ChapterCacheStore && token != null) {
      if (!await cache.saveCheckedBookIfCurrent(saved, token: token)) {
        return null;
      }
    } else if (fence != null && token != null) {
      if (!await fence.saveBookIfCurrent(saved, token: token)) return null;
    } else {
      await cache.saveBook(saved);
    }
    if (!current()) return null;
    if (!keepOffline && !identical(detail, book)) {
      await LegadoReaderBridge.rememberBook(source, detail);
    }
    if (!current()) return null;
    if (!keepOffline) onUpdated(item, chapters);
    return LegadoUpdateResult._success(
      item,
      detail,
      chapters.last.title,
      added,
      latestTag: chapters.last.tag,
      keepOffline: keepOffline,
      notice: keepOffline
          ? '已缓存章节的链接发生变化或被移除，已保留原离线目录。请在书籍详情核对最新目录。'
          : changes.missing.isEmpty
          ? null
          : '部分旧章节的链接发生变化或被移除。仅统计可确认的新增章节，请在目录中核对。',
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
