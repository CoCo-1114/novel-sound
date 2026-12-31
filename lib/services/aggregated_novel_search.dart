import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';

import '../models/legado_book_source.dart';
import '../models/media_item.dart';
import '../models/plugin_media_identity.dart';
import '../models/search_scope.dart';
import '../services/api_client.dart';
import '../services/backend_transport.dart';
import '../services/legado_book_service.dart';
import '../services/legado_http_client.dart';
import '../services/legado_source_store.dart';
import '../services/plugin_manager.dart';
import '../services/reader_content_config.dart';
import '../services/search_source_health.dart';
import '../services/user_facing_error.dart';
import '../pages/search_shuqi.dart';

enum AggregatedNovelSourceKind {
  fanqie,
  officialPlugin,
  shuqi,
  legado,
  thirdPartyPlugin,
}

enum AggregatedNovelExactMatchField {
  title('书名精确匹配'),
  author('作者精确匹配');

  const AggregatedNovelExactMatchField(this.label);

  final String label;
}

typedef AggregatedPluginCatalogLoader =
    Future<List<InstalledPlugin>> Function();
typedef AggregatedLegadoCatalogLoader =
    Future<List<LegadoBookSource>> Function();
typedef AggregatedPluginSearchLoader =
    Future<List<PluginDiscoverItem>> Function(
      InstalledPlugin plugin,
      String query,
    );
typedef AggregatedLegadoSearchLoader =
    Future<List<LegadoBookItem>> Function(
      LegadoBookSource source,
      String query,
    );
typedef AggregatedCancellableShuqiSearchLoader =
    Future<Map<String, dynamic>> Function(String query, BackendRequest request);
typedef AggregatedFanqieSearchLoader =
    Future<List<MediaItem>> Function(String query, BackendRequest request);

class AggregatedNovelSearchEntry {
  const AggregatedNovelSearchEntry._({
    required this.kind,
    required this.sourceId,
    required this.sourceLabel,
    required this.title,
    required this.author,
    required this.category,
    required this.intro,
    required this.latestChapter,
    required this.coverUrl,
    this.plugin,
    this.pluginBook,
    this.mediaItem,
    this.legadoSource,
    this.legadoBook,
  });

  factory AggregatedNovelSearchEntry.fromLegado({
    required LegadoBookSource source,
    required LegadoBookItem book,
  }) => AggregatedNovelSearchEntry._legado(source, source.sourceKey, book);

  factory AggregatedNovelSearchEntry._legado(
    LegadoBookSource source,
    String sourceKey,
    LegadoBookItem book,
  ) => AggregatedNovelSearchEntry._(
    kind: AggregatedNovelSourceKind.legado,
    sourceId: sourceKey,
    sourceLabel: source.bookSourceName,
    title: book.name,
    author: book.author,
    category: book.kind,
    intro: book.intro,
    latestChapter: book.lastChapter,
    coverUrl: book.coverUrl,
    legadoSource: source,
    legadoBook: book,
  );

  final AggregatedNovelSourceKind kind;
  final String sourceId;
  final String sourceLabel;
  final String title;
  final String author;
  final String category;
  final String intro;
  final String latestChapter;
  final String coverUrl;
  final InstalledPlugin? plugin;
  final PluginDiscoverItem? pluginBook;
  final MediaItem? mediaItem;
  final LegadoBookSource? legadoSource;
  final LegadoBookItem? legadoBook;

  String get scopeId {
    if (kind == AggregatedNovelSourceKind.fanqie) return 'fanqie';
    if (kind == AggregatedNovelSourceKind.shuqi) return 'shuqi';
    if (plugin != null) return 'plugin:${plugin!.id}';
    return 'legado:${legadoSource?.sourceId ?? sourceId}';
  }

  String get contentKind {
    if (mediaItem case final item?) return item.kind;
    final book = pluginBook;
    if (book == null) return 'book';
    // Only structured metadata identifies plugin media. A synopsis mentioning
    // an adaptation must not route an ordinary novel into a player.
    return pluginMediaKindFromMetadata(book.category, book.tags);
  }

  /// Provider-local ID retained when results are shown in a cross-source
  /// candidate group. Legado's URL is its upstream book identity.
  String get candidateId {
    if (pluginBook case final book?) return book.bookId;
    if (legadoBook case final book?) return book.bookUrl;
    if (mediaItem case final item?) return item.id;
    return identityKey;
  }

  /// IDs are only unique inside their provider. Keep the provider in this key
  /// so an official, Shuqi, Legado and third-party book may share an upstream
  /// ID without one result hiding another.
  String get identityKey {
    if (plugin != null && pluginBook != null) {
      return 'plugin:${plugin!.id}:${pluginBook!.bookId.trim()}';
    }
    if (legadoSource != null && legadoBook != null) {
      return 'legado:$sourceId:${legadoBook!.bookUrl.trim()}';
    }
    final item = mediaItem;
    if (item != null) {
      return '${kind == AggregatedNovelSourceKind.fanqie ? "fanqie" : "shuqi"}:${item.kind}:${item.id.trim()}';
    }
    return '$sourceId:$title:$author';
  }

  AggregatedNovelExactMatchField? exactMatchField(String query) {
    final normalizedQuery = novelSearchText(query);
    if (normalizedQuery.isEmpty) return null;
    if (novelSearchText(title) == normalizedQuery) {
      return AggregatedNovelExactMatchField.title;
    }
    if (novelSearchText(author) == normalizedQuery) {
      return AggregatedNovelExactMatchField.author;
    }
    return null;
  }

  /// Title matches rank ahead of author matches when both are exact.
  int exactMatchRank(String query) => switch (exactMatchField(query)) {
    AggregatedNovelExactMatchField.title => 0,
    AggregatedNovelExactMatchField.author => 1,
    null => 2,
  };

  bool isExactTitleMatch(String query) =>
      exactMatchField(query) == AggregatedNovelExactMatchField.title;
}

enum NovelSearchProvider { plugin, legado, shuqi, fanqie }

/// A null ID means that the provider's catalogue itself failed to load.
/// Display labels are not unique, even within a single provider.
typedef NovelSearchTarget = ({NovelSearchProvider provider, String? id});

String novelSearchScopeId(NovelSearchTarget target) =>
    switch (target.provider) {
      NovelSearchProvider.fanqie => 'fanqie',
      NovelSearchProvider.shuqi => 'shuqi',
      NovelSearchProvider.plugin => 'plugin:${target.id ?? ""}',
      NovelSearchProvider.legado => 'legado:${target.id ?? ""}',
    };

enum NovelSourceSearchState {
  queued,
  searching,
  success,
  empty,
  failed,
  cancelled,
}

class NovelSourceSearchStatus {
  const NovelSourceSearchStatus({
    required this.target,
    required this.sourceLabel,
    required this.state,
    this.elapsed = Duration.zero,
    this.resultCount = 0,
    this.message,
    this.alternateQuery = false,
  });

  final NovelSearchTarget target;
  final String sourceLabel;
  final NovelSourceSearchState state;
  final Duration elapsed;
  final int resultCount;
  final String? message;
  final bool alternateQuery;
  String get scopeId => novelSearchScopeId(target);
}

typedef NovelSourceStatusCallback =
    void Function(NovelSourceSearchStatus status);

class AggregatedNovelSearchFailure {
  const AggregatedNovelSearchFailure({
    required this.sourceLabel,
    required this.message,
    this.target,
  });

  final String sourceLabel;
  final String message;
  final NovelSearchTarget? target;

  @override
  String toString() => '$sourceLabel：$message';
}

/// One completed provider. Delivering only its new rows keeps large source
/// collections from copying all previously returned books on every completion.
typedef NovelSearchProgress =
    void Function(
      int completed,
      int total,
      List<AggregatedNovelSearchEntry> added,
      int failures,
    );

final _fullWidth = RegExp(r'[！-～]');
final _titleDecorations = RegExp(r'[\s《》【】()\[\]「」『』“”‘’·:]');
final _authorLabel = RegExp(r'^(?:作者\s*:?|著\s*:)');
final _spaces = RegExp(r'\s+');

String _normalizeWidth(String text) => text
    .replaceAllMapped(
      _fullWidth,
      (m) => String.fromCharCode(m[0]!.codeUnitAt(0) - 0xfee0),
    )
    .trim()
    .toLowerCase();

String novelTitleKey(String value) =>
    _normalizeWidth(_searchSimplified(value)).replaceAll(_titleDecorations, '');

String novelAuthorKey(String value) => _normalizeWidth(
  _searchSimplified(value),
).replaceFirst(_authorLabel, '').replaceAll(_spaces, '');

String _searchSimplified(String value) => ReaderChineseConverter.isLoadedFor(1)
    ? ReaderChineseConverter.convert(value, 1)
    : value;

class AggregatedNovelSearchResponse {
  const AggregatedNovelSearchResponse({
    required this.entries,
    required this.failures,
    this.statuses = const [],
  });

  final List<AggregatedNovelSearchEntry> entries;
  final List<AggregatedNovelSearchFailure> failures;
  final List<NovelSourceSearchStatus> statuses;
}

/// Results with the same normalized title and non-empty author are presented
/// together. Every [candidate] stays source-scoped and keeps its own provider
/// ID, so edition choices remain visible and independently openable.
class AggregatedNovelSearchCandidateGroup {
  const AggregatedNovelSearchCandidateGroup({
    required this.title,
    required this.author,
    required this.candidates,
  }) : _key = null;

  AggregatedNovelSearchCandidateGroup._(
    this._key,
    AggregatedNovelSearchEntry first,
    List<AggregatedNovelSearchEntry> entries,
  ) : title = first.title,
      author = first.author,
      candidates = UnmodifiableListView(entries);

  final String title;
  final String author;
  final List<AggregatedNovelSearchEntry> candidates;

  final String? _key;
  String get key => _key ?? _groupKey(candidates.first);

  /// Fill display gaps without changing the chosen edition's provider,
  /// catalogue URL or reader identity.
  String get intro => candidates
      .map((e) => e.intro)
      .firstWhere((s) => s.trim().isNotEmpty, orElse: () => '');

  String get coverUrl => candidates
      .map((e) => e.coverUrl)
      .firstWhere((s) => s.trim().isNotEmpty, orElse: () => '');
}

String _groupKey(AggregatedNovelSearchEntry entry) {
  final title = novelTitleKey(entry.title);
  final author = novelAuthorKey(entry.author);
  // Unknown authors are not evidence of a match, even for identical titles.
  return title.isEmpty || author.isEmpty
      ? 'identity:${entry.identityKey}'
      : 'kind:${entry.contentKind}|title:${title.length}:$title|author:${author.length}:$author';
}

/// Incrementally group a stream of distinct entries. Only the current query
/// owns this index. Clear it when the visible source or exact filter changes.
class NovelSearchGroups {
  final _groups =
      <
        String,
        (AggregatedNovelSearchCandidateGroup, List<AggregatedNovelSearchEntry>)
      >{};
  Iterable<AggregatedNovelSearchCandidateGroup> get values =>
      _groups.values.map((item) => item.$1);

  void clear() => _groups.clear();

  String add(AggregatedNovelSearchEntry entry) {
    final key = _groupKey(entry);
    final group = _groups.putIfAbsent(key, () {
      final entries = <AggregatedNovelSearchEntry>[];
      return (
        AggregatedNovelSearchCandidateGroup._(key, entry, entries),
        entries,
      );
    });
    group.$2.add(entry);
    return key;
  }
}

List<AggregatedNovelSearchCandidateGroup> groupNovelSearchCandidates(
  Iterable<AggregatedNovelSearchEntry> entries,
) {
  final groups = NovelSearchGroups();
  final seen = <String>{};
  for (final entry in entries) {
    if (seen.add(entry.identityKey)) groups.add(entry);
  }
  return List.unmodifiable(groups.values);
}

/// Cancels queued calls, Shuqi, and the active built-in Legado HTTP requests.
/// Custom loaders and plugins keep their slots until they actually finish.
class AggregatedNovelSearchCancellation {
  /// The one Shuqi transport request owned by this aggregate query.
  final BackendRequest shuqiRequest = BackendRequest();
  final BackendRequest fanqieRequest = BackendRequest();
  final _legadoRequests = <LegadoHttpCancellation>{};
  final Completer<void> _cancelledSignal = Completer<void>();
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  Future<void> get whenCancelled => _cancelledSignal.future;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _cancelledSignal.complete();
    shuqiRequest.cancel();
    fanqieRequest.cancel();
    for (final request in _legadoRequests) {
      request.cancel();
    }
    _legadoRequests.clear();
  }
}

class AggregatedNovelSearchService {
  AggregatedNovelSearchService({
    AggregatedPluginCatalogLoader? pluginCatalogLoader,
    AggregatedLegadoCatalogLoader? legadoCatalogLoader,
    ShuqiSearchLoader? shuqiSearchLoader,
    AggregatedCancellableShuqiSearchLoader? cancellableShuqiSearchLoader,
    AggregatedFanqieSearchLoader? fanqieSearchLoader,
    AggregatedPluginSearchLoader? pluginSearchLoader,
    this._legadoSearchLoader,
    SearchSourceHealthStore? healthStore,
    this.maxConcurrentSources = 6,
    Duration? sourceTimeout,
  }) : sourceTimeout = sourceTimeout ?? const Duration(seconds: 15),
       _legadoTimeout = sourceTimeout ?? LegadoHttpClient.callTimeout,
       _pluginCatalogLoader = pluginCatalogLoader ?? _loadPlugins,
       _legadoCatalogLoader = legadoCatalogLoader ?? _loadLegadoSources,
       _shuqiSearchLoader = shuqiSearchLoader ?? ApiClient.instance.shuqiSearch,
       _cancellableShuqiSearchLoader =
           cancellableShuqiSearchLoader ??
           (shuqiSearchLoader == null ? _defaultCancellableShuqiSearch : null),
       _pluginSearchLoader =
           pluginSearchLoader ?? PluginManager.instance.search,
       _health = healthStore ?? SearchSourceHealthStore.instance,
       _fanqieSearchLoader =
           fanqieSearchLoader ??
           (pluginCatalogLoader == null &&
                   legadoCatalogLoader == null &&
                   shuqiSearchLoader == null &&
                   cancellableShuqiSearchLoader == null &&
                   pluginSearchLoader == null &&
                   _legadoSearchLoader == null
               ? _defaultFanqieSearch
               : null) {
    if (maxConcurrentSources < 1) {
      throw ArgumentError.value(
        maxConcurrentSources,
        'maxConcurrentSources',
        'must be at least 1',
      );
    }
  }

  final AggregatedPluginCatalogLoader _pluginCatalogLoader;
  final AggregatedLegadoCatalogLoader _legadoCatalogLoader;
  final ShuqiSearchLoader _shuqiSearchLoader;
  final AggregatedCancellableShuqiSearchLoader? _cancellableShuqiSearchLoader;
  final AggregatedPluginSearchLoader _pluginSearchLoader;
  final AggregatedLegadoSearchLoader? _legadoSearchLoader;
  final AggregatedFanqieSearchLoader? _fanqieSearchLoader;
  final SearchSourceHealthStore _health;
  final int maxConcurrentSources;
  final Duration sourceTimeout;
  final Duration _legadoTimeout;

  static final _SourcePermitPool _defaultSourcePermitPool = _SourcePermitPool(
    6,
  );
  late final _SourcePermitPool _sourcePermitPool = maxConcurrentSources == 6
      ? _defaultSourcePermitPool
      : _SourcePermitPool(maxConcurrentSources);

  /// Number of provider futures still running, including calls whose caller
  /// already timed out or cancelled. Exposed for deterministic regression tests.
  int get activeProviderRequests => _sourcePermitPool.activeRequests;

  /// Number of provider calls waiting for actual service-wide capacity.
  int get queuedProviderRequests => _sourcePermitPool.queuedRequests;

  static Future<List<InstalledPlugin>> _loadPlugins() async {
    await PluginManager.instance.init();
    return PluginManager.instance.plugins;
  }

  static Future<List<LegadoBookSource>> _loadLegadoSources() async {
    await LegadoSourceStore.instance.init();
    return LegadoSourceStore.instance.searchableSources;
  }

  static Future<Map<String, dynamic>> _defaultCancellableShuqiSearch(
    String query,
    BackendRequest request,
  ) => ApiClient.instance.shuqiSearch(query, request: request);

  static Future<List<MediaItem>> _defaultFanqieSearch(
    String query,
    BackendRequest request,
  ) => ApiClient.instance.withCancellation(request, () async {
    final tabs = await ApiClient.instance.searchTabs(
      query,
      tabType: 1,
      offset: 0,
    );
    return [for (final tab in tabs) ...tab.items];
  });

  Future<AggregatedNovelSearchResponse> search(
    String rawQuery, {
    AggregatedNovelSearchCancellation? cancellation,
    NovelSearchProgress? onProgress,
    bool legadoOnly = false,
    int? parallelism,
    bool Function(LegadoBookSource source)? includeLegado,
    List<AggregatedNovelSearchFailure>? onlyFailures,
  }) => _search(
    rawQuery,
    cancellation: cancellation,
    onProgress: onProgress,
    legadoOnly: legadoOnly,
    parallelism: parallelism,
    includeLegado: includeLegado,
    onlyFailures: onlyFailures,
  );

  /// Search a stable, explicit snapshot without changing the home source.
  /// An empty selection remains empty. A missing selected ID is never widened
  /// to all providers. Native Fanqie is enabled only for production instances
  /// or an explicit test loader, independently of officially signed plugins.
  Future<AggregatedNovelSearchResponse> searchInScope(
    String rawQuery, {
    Set<String>? sourceIds,
    NovelSourceStatusCallback? onSourceStatus,
    bool searchVariants = true,
    AggregatedNovelSearchCancellation? cancellation,
    NovelSearchProgress? onProgress,
    bool legadoOnly = false,
    int? parallelism,
    bool Function(LegadoBookSource source)? includeLegado,
    List<AggregatedNovelSearchFailure>? onlyFailures,
  }) async {
    final query = rawQuery.trim();
    if (query.isEmpty ||
        cancellation?.isCancelled == true ||
        sourceIds?.isEmpty == true) {
      return const AggregatedNovelSearchResponse(entries: [], failures: []);
    }
    final selection = sourceIds == null ? null : Set<String>.of(sourceIds);
    try {
      await _health.load();
    } catch (error) {
      debugPrint('搜索来源响应记录读取失败，${novelSourceError(error)}');
    }
    if (searchVariants &&
        (!ReaderChineseConverter.isLoadedFor(1) ||
            !ReaderChineseConverter.isLoadedFor(2))) {
      await ReaderChineseConverter.load();
    }
    if (cancellation?.isCancelled == true) {
      return const AggregatedNovelSearchResponse(entries: [], failures: []);
    }
    final simplified = searchVariants
        ? ReaderChineseConverter.convert(query, 1)
        : query;
    final traditional = searchVariants
        ? ReaderChineseConverter.convert(simplified, 2)
        : query;
    String preferred(String scopeId) =>
        switch (_health[scopeId]?.preferredScript) {
          'traditional' when searchVariants => traditional,
          'simplified' when searchVariants => simplified,
          _ => query,
        };
    // Preserve the original spelling as well as both canonical forms. Usually
    // these are only two distinct queries. Mixed-script input may need three.
    final variants = {query, simplified, traditional};
    final attempted = <String, Set<String>>{};
    final lastQuery = <String, String>{};
    String recordQuery(String id, String text) {
      attempted.putIfAbsent(id, () => <String>{}).add(text);
      lastQuery[id] = text;
      return text;
    }

    final statuses = <String, NovelSourceSearchStatus>{};
    void status(NovelSourceSearchStatus value) {
      statuses[value.scopeId] = value;
      onSourceStatus?.call(value);
    }

    var completed = 0;
    var total = 0;
    var failureCount = 0;
    final first = await _search(
      query,
      sourceIds: selection,
      onSourceStatus: status,
      queryForSource: (id) => recordQuery(id, preferred(id)),
      prioritizeResponsiveSources: true,
      includeFanqie: true,
      cancellation: cancellation,
      onProgress: (c, t, added, failures) {
        completed = c;
        total = t;
        failureCount = failures;
        onProgress?.call(c, t, added, failures);
      },
      legadoOnly: legadoOnly,
      parallelism: parallelism,
      includeLegado: includeLegado,
      onlyFailures: onlyFailures,
    );
    final entries = <String, AggregatedNovelSearchEntry>{
      for (final entry in first.entries) entry.identityKey: entry,
    };
    final failures = [...first.failures];
    final related = <String>{};
    final key = novelTitleKey(query);
    final author = novelAuthorKey(query);
    bool relevant(AggregatedNovelSearchEntry entry) =>
        (key.isNotEmpty && novelTitleKey(entry.title).contains(key)) ||
        (author.isNotEmpty && novelAuthorKey(entry.author).contains(author));
    for (final entry in first.entries) {
      if (relevant(entry)) related.add(entry.scopeId);
    }
    while (searchVariants &&
        variants.length > 1 &&
        cancellation?.isCancelled != true) {
      final fallback = <String, String>{};
      for (final s in statuses.values) {
        if (s.target.id == null ||
            related.contains(s.scopeId) ||
            s.state != NovelSourceSearchState.success &&
                s.state != NovelSourceSearchState.empty) {
          continue;
        }
        final tried = attempted.putIfAbsent(s.scopeId, () => <String>{});
        final next = variants
            .where((text) => !tried.contains(text))
            .firstOrNull;
        if (next != null) {
          fallback[s.scopeId] = next;
          // A source can disappear before the next catalog snapshot. Count
          // this attempt even if no task starts, so it cannot loop forever.
          tried.add(next);
        }
      }
      if (fallback.isEmpty) break;
      final previousElapsed = {
        for (final value in statuses.values) value.scopeId: value.elapsed,
      };
      final supplement = await _search(
        query,
        sourceIds: fallback.keys.toSet(),
        queryForSource: (id) => recordQuery(id, fallback[id] ?? query),
        onSourceStatus: (value) => status(
          NovelSourceSearchStatus(
            target: value.target,
            sourceLabel: value.sourceLabel,
            state: value.state,
            elapsed:
                (previousElapsed[value.scopeId] ?? Duration.zero) +
                value.elapsed,
            resultCount: value.resultCount,
            message: value.message,
            alternateQuery: true,
          ),
        ),
        includeFanqie: true,
        prioritizeResponsiveSources: true,
        cancellation: cancellation,
        onProgress: (_, _, added, count) {
          final fresh = <AggregatedNovelSearchEntry>[];
          for (final entry in added) {
            if (!entries.containsKey(entry.identityKey)) {
              entries[entry.identityKey] = entry;
              fresh.add(entry);
            }
          }
          onProgress?.call(completed, total, fresh, failureCount + count);
        },
        legadoOnly: legadoOnly,
        parallelism: parallelism,
        includeLegado: includeLegado,
      );
      failures.addAll(supplement.failures);
      failureCount = failures.length;
      for (final entry in supplement.entries) {
        entries.putIfAbsent(entry.identityKey, () => entry);
        if (relevant(entry)) related.add(entry.scopeId);
      }
    }
    final sourceCounts = <String, int>{};
    for (final entry in entries.values) {
      sourceCounts.update(entry.scopeId, (n) => n + 1, ifAbsent: () => 1);
    }
    for (final value in statuses.values.toList(growable: false)) {
      final count = sourceCounts[value.scopeId] ?? 0;
      final state = value.state == NovelSourceSearchState.empty && count > 0
          ? NovelSourceSearchState.success
          : value.state;
      if (count != value.resultCount || state != value.state) {
        status(
          NovelSourceSearchStatus(
            target: value.target,
            sourceLabel: value.sourceLabel,
            state: state,
            elapsed: value.elapsed,
            resultCount: count,
            message: value.message,
            alternateQuery: value.alternateQuery,
          ),
        );
      }
    }
    final relevantSources = {
      for (final entry in entries.values)
        if (relevant(entry)) entry.scopeId,
    };
    for (final value in statuses.values) {
      if (value.state != NovelSourceSearchState.success &&
          value.state != NovelSourceSearchState.empty &&
          value.state != NovelSourceSearchState.failed) {
        continue;
      }
      String? script;
      if (value.state == NovelSourceSearchState.success &&
          simplified != traditional &&
          relevantSources.contains(value.scopeId)) {
        final used = lastQuery[value.scopeId];
        if (used == traditional) {
          script = 'traditional';
        } else if (used == simplified) {
          script = 'simplified';
        }
      }
      _health.observe(
        value.scopeId,
        elapsed: value.elapsed,
        failed: value.state == NovelSourceSearchState.failed,
        preferredScript: script,
      );
    }
    try {
      await _health.save();
    } catch (error) {
      debugPrint('搜索来源响应记录保存失败，${novelSourceError(error)}');
    }
    final ranked = List.generate(3, (_) => <AggregatedNovelSearchEntry>[]);
    for (final entry in entries.values) {
      ranked[entry.exactMatchRank(query)].add(entry);
    }
    return AggregatedNovelSearchResponse(
      entries: List.unmodifiable(ranked.expand((bucket) => bucket)),
      failures: List.unmodifiable(failures),
      statuses: List.unmodifiable(statuses.values),
    );
  }

  Future<AggregatedNovelSearchResponse> _search(
    String rawQuery, {
    Set<String>? sourceIds,
    NovelSourceStatusCallback? onSourceStatus,
    String Function(String scopeId)? queryForSource,
    bool prioritizeResponsiveSources = false,
    bool includeFanqie = false,
    AggregatedNovelSearchCancellation? cancellation,
    NovelSearchProgress? onProgress,
    bool legadoOnly = false,
    int? parallelism,
    bool Function(LegadoBookSource source)? includeLegado,
    List<AggregatedNovelSearchFailure>? onlyFailures,
  }) async {
    final query = rawQuery.trim();
    if (query.isEmpty || cancellation?.isCancelled == true) {
      return const AggregatedNovelSearchResponse(entries: [], failures: []);
    }

    final failures = <AggregatedNovelSearchFailure>[];
    final targets = onlyFailures?.map((e) => e.target).nonNulls.toSet();
    bool selected(NovelSearchProvider provider, String id) =>
        (sourceIds == null ||
            sourceIds.contains(
              novelSearchScopeId((provider: provider, id: id)),
            )) &&
        (targets == null ||
            targets.contains((provider: provider, id: null)) ||
            targets.contains((provider: provider, id: id)));
    bool needsCatalogue(NovelSearchProvider provider) =>
        sourceIds == null ||
        sourceIds.any((id) => id.startsWith('${provider.name}:'));
    Future<List<T>> load<T>(
      NovelSearchProvider provider,
      Future<List<T>> Function() loader,
      String label,
    ) async {
      if (targets != null && !targets.any((e) => e.provider == provider)) {
        return const [];
      }
      if (!needsCatalogue(provider)) return const [];
      try {
        return await loader();
      } catch (error) {
        // A temporary catalogue error during retry must never widen the next
        // retry to include sources that succeeded in the original query.
        final message = novelSourceError(error);
        if (onlyFailures != null) {
          for (final old in onlyFailures.where(
            (e) => e.target?.provider == provider,
          )) {
            failures.add(
              AggregatedNovelSearchFailure(
                sourceLabel: old.sourceLabel,
                message: message,
                target: old.target,
              ),
            );
          }
        } else {
          failures.add(
            AggregatedNovelSearchFailure(
              sourceLabel: label,
              message: message,
              target: (provider: provider, id: null),
            ),
          );
        }
        return const [];
      }
    }

    final shuqiRequest = cancellation?.shuqiRequest ?? BackendRequest();
    final fanqieRequest = cancellation?.fanqieRequest ?? BackendRequest();
    final catalogsFuture = Future.wait([
      legadoOnly
          ? Future.value(const <InstalledPlugin>[])
          : load(NovelSearchProvider.plugin, _pluginCatalogLoader, '内容源插件'),
      load(NovelSearchProvider.legado, _legadoCatalogLoader, 'Legado 书源'),
    ]);
    final catalogs = cancellation == null
        ? await catalogsFuture
        : await Future.any<List<Object?>?>([
            catalogsFuture.then((value) => value),
            cancellation.whenCancelled.then((_) => null),
          ]);
    if (catalogs == null || cancellation?.isCancelled == true) {
      return AggregatedNovelSearchResponse(
        entries: const [],
        failures: List.unmodifiable(failures),
      );
    }

    final plugins = catalogs[0] as List<InstalledPlugin>;
    final legadoSources = catalogs[1] as List<LegadoBookSource>;
    final tasks = <_SourceTask>[];

    final searchablePlugins = plugins
        .where(
          (source) =>
              source.enabled &&
              !source.isRevoked &&
              source.supportsSearch &&
              selected(NovelSearchProvider.plugin, source.id),
        )
        .toList(growable: false);
    void addPluginTask(
      InstalledPlugin plugin,
      AggregatedNovelSourceKind kind,
      String sourceLabel,
    ) {
      tasks.add(
        _SourceTask(
          (provider: NovelSearchProvider.plugin, id: plugin.id),
          sourceLabel,
          () async {
            final text = queryForSource?.call('plugin:${plugin.id}') ?? query;
            final books = await _pluginSearchLoader(plugin, text);
            return [
              for (final book in books)
                if (book.bookId.trim().isNotEmpty)
                  AggregatedNovelSearchEntry._(
                    kind: kind,
                    sourceId: plugin.id,
                    sourceLabel: sourceLabel,
                    title: book.title,
                    author: book.author,
                    category: book.category,
                    intro: book.intro,
                    latestChapter: book.latestChapter,
                    coverUrl: book.coverUrl,
                    plugin: plugin,
                    pluginBook: book,
                  ),
            ];
          },
        ),
      );
    }

    for (final plugin in searchablePlugins.where(
      (source) => source.isOfficial,
    )) {
      addPluginTask(
        plugin,
        AggregatedNovelSourceKind.officialPlugin,
        '${plugin.name} · 官方',
      );
    }

    if (includeFanqie &&
        !legadoOnly &&
        _fanqieSearchLoader != null &&
        selected(NovelSearchProvider.fanqie, 'fanqie')) {
      tasks.add(
        _SourceTask(
          (provider: NovelSearchProvider.fanqie, id: 'fanqie'),
          SearchScope.fanqieLabel,
          () async {
            final items = await _fanqieSearchLoader(
              queryForSource?.call('fanqie') ?? query,
              fanqieRequest,
            );
            return [
              for (final item in items)
                if (item.id.trim().isNotEmpty)
                  AggregatedNovelSearchEntry._(
                    kind: AggregatedNovelSourceKind.fanqie,
                    sourceId: 'fanqie',
                    sourceLabel: SearchScope.fanqieLabel,
                    title: item.title,
                    author: item.author,
                    category: item.categories.join(' · '),
                    intro: item.intro,
                    latestChapter: item.ep,
                    coverUrl: item.cover,
                    mediaItem: item,
                  ),
            ];
          },
        ),
      );
    }

    if (!legadoOnly && selected(NovelSearchProvider.shuqi, 'shuqi')) {
      tasks.add(
        _SourceTask(
          (provider: NovelSearchProvider.shuqi, id: 'shuqi'),
          SearchScope.shuqiLabel,
          () async {
            final text = queryForSource?.call('shuqi') ?? query;
            final items = _cancellableShuqiSearchLoader == null
                ? await loadShuqiSearch(_shuqiSearchLoader, text)
                : await loadCancellableShuqiSearch(
                    _cancellableShuqiSearchLoader,
                    text,
                    shuqiRequest,
                  );
            return [
              for (final item in items)
                AggregatedNovelSearchEntry._(
                  kind: AggregatedNovelSourceKind.shuqi,
                  sourceId: item.source,
                  sourceLabel: SearchScope.shuqiLabel,
                  title: item.title,
                  author: item.author,
                  category: item.categories.join(' · '),
                  intro: item.intro,
                  latestChapter: item.ep,
                  coverUrl: item.cover,
                  mediaItem: item,
                ),
            ];
          },
        ),
      );
    }
    for (final source in legadoSources.where(
      (source) =>
          source.canSearchNovels &&
          selected(NovelSearchProvider.legado, source.sourceId) &&
          (includeLegado == null || includeLegado(source)),
    )) {
      tasks.add(
        _SourceTask(
          (provider: NovelSearchProvider.legado, id: source.sourceId),
          source.bookSourceName,
          () async {
            final search =
                _legadoSearchLoader ?? LegadoBookService.instance.search;
            final books = mergeLegadoSearchBooks(
              await search(
                source,
                queryForSource?.call('legado:${source.sourceId}') ?? query,
              ),
            );
            late final sourceKey = source.sourceKey;
            return [
              for (final book in books)
                if (book.bookUrl.trim().isNotEmpty &&
                    book.name.trim().isNotEmpty)
                  AggregatedNovelSearchEntry._legado(source, sourceKey, book),
            ];
          },
        ),
      );
    }

    for (final plugin in searchablePlugins.where(
      (source) => !source.isOfficial,
    )) {
      addPluginTask(
        plugin,
        AggregatedNovelSourceKind.thirdPartyPlugin,
        plugin.name,
      );
    }

    if (prioritizeResponsiveSources) {
      final indexes = {for (var i = 0; i < tasks.length; i++) tasks[i]: i};
      tasks.sort((a, b) {
        final x = _health[novelSearchScopeId(a.target)]?.priority ?? 0;
        final y = _health[novelSearchScopeId(b.target)]?.priority ?? 0;
        return x != y ? x.compareTo(y) : indexes[a]!.compareTo(indexes[b]!);
      });
    }

    final statuses = <String, NovelSourceSearchStatus>{};
    void status(
      _SourceTask task,
      NovelSourceSearchState state, {
      Duration elapsed = Duration.zero,
      int resultCount = 0,
      String? message,
    }) {
      if (onSourceStatus == null) return;
      final value = NovelSourceSearchStatus(
        target: task.target,
        sourceLabel: task.sourceLabel,
        state: state,
        elapsed: elapsed,
        resultCount: resultCount,
        message: message,
      );
      statuses[value.scopeId] = value;
      onSourceStatus(value);
    }

    for (final task in tasks) {
      status(task, NovelSourceSearchState.queued);
    }
    for (final f in failures) {
      if (f.target case final target?) {
        final value = NovelSourceSearchStatus(
          target: target,
          sourceLabel: f.sourceLabel,
          state: NovelSourceSearchState.failed,
          message: f.message,
        );
        statuses[value.scopeId] = value;
        onSourceStatus?.call(value);
      }
    }

    final outcomes = List<_SourceOutcome?>.filled(tasks.length, null);
    var completed = 0;
    var failed = failures.length;
    final sent = <String>{};
    onProgress?.call(0, tasks.length, const [], failed);
    void publish(int index, _SourceOutcome outcome) {
      outcomes[index] = outcome;
      if (outcome.failure case final f?) {
        final task = tasks[index];
        if (statuses[novelSearchScopeId(task.target)]?.state !=
            NovelSourceSearchState.failed) {
          status(task, NovelSourceSearchState.failed, message: f.message);
        }
      }
      if (onProgress == null || cancellation?.isCancelled == true) return;
      if (outcome.failure != null) failed++;
      onProgress(++completed, tasks.length, [
        for (final entry in outcome.entries)
          if (sent.add(entry.identityKey)) entry,
      ], failed);
    }

    var nextTask = 0;
    Future<void> worker() async {
      while (cancellation?.isCancelled != true) {
        final index = nextTask++;
        if (index >= tasks.length) return;
        final task = tasks[index];
        final budget = task.target.provider == NovelSearchProvider.legado
            ? _legadoTimeout
            : sourceTimeout;
        final taskWatch = Stopwatch()..start();
        _SourcePermit? permit;
        try {
          permit = await _sourcePermitPool.acquire(
            cancellation: cancellation,
            timeout: budget,
          );
        } on TimeoutException catch (error) {
          if (cancellation?.isCancelled == true) return;
          publish(index, _failedOutcome(task, error));
          continue;
        } catch (error) {
          if (cancellation?.isCancelled == true) return;
          publish(index, _failedOutcome(task, error));
          continue;
        }
        if (permit == null || cancellation?.isCancelled == true) {
          permit?.release();
          return;
        }

        final remaining = budget - taskWatch.elapsed;
        if (remaining <= Duration.zero) {
          permit.release();
          publish(
            index,
            _failedOutcome(task, TimeoutException('等待来源并发名额超时', budget)),
          );
          continue;
        }

        final sourcePermit = permit;
        status(task, NovelSourceSearchState.searching);
        final sourceWatch = Stopwatch()..start();
        final request =
            _legadoSearchLoader == null &&
                task.target.provider == NovelSearchProvider.legado
            ? LegadoHttpCancellation()
            : null;
        if (request != null) cancellation?._legadoRequests.add(request);
        final sourceFuture = Future<List<AggregatedNovelSearchEntry>>.sync(
          () => request?.run(task.run) ?? task.run(),
        );
        // The UI-facing timeout/cancellation may finish first, but the actual
        // provider slot stays occupied until the unabortable loader settles.
        unawaited(
          sourceFuture.then<void>(
            (_) => sourcePermit.release(),
            onError: (Object _, StackTrace _) => sourcePermit.release(),
          ),
        );

        try {
          // The outer worker wait already races cancellation. A separate
          // listener per completed source would retain every race until the
          // query is cancelled, even for a successful multi-thousand run.
          final entries = await sourceFuture.timeout(remaining);
          if (cancellation?.isCancelled == true) return;
          status(
            task,
            entries.isEmpty
                ? NovelSourceSearchState.empty
                : NovelSourceSearchState.success,
            elapsed: sourceWatch.elapsed,
            resultCount: entries.length,
          );
          publish(index, _SourceOutcome(entries: entries));
        } catch (error) {
          if (error is TimeoutException) {
            request?.cancel();
            if (task.target.provider == NovelSearchProvider.fanqie) {
              fanqieRequest.cancel();
            }
            if (task.target.provider == NovelSearchProvider.shuqi) {
              shuqiRequest.cancel();
            }
          }
          if (cancellation?.isCancelled == true) return;
          status(
            task,
            NovelSourceSearchState.failed,
            elapsed: sourceWatch.elapsed,
            message: novelSourceError(error),
          );
          publish(index, _failedOutcome(task, error));
        } finally {
          if (request != null) cancellation?._legadoRequests.remove(request);
        }
      }
    }

    // Per-search limits never expand the shared provider budget.
    final limit = (parallelism ?? maxConcurrentSources).clamp(
      1,
      maxConcurrentSources,
    );
    final workerCount = tasks.length < limit ? tasks.length : limit;
    final workers = Future.wait(List.generate(workerCount, (_) => worker()));
    if (cancellation == null) {
      await workers;
    } else {
      await Future.any<Object?>([
        workers.then<Object?>((_) => null),
        cancellation.whenCancelled.then<Object?>((_) => null),
      ]);
    }

    if (cancellation?.isCancelled == true) {
      for (final task in tasks) {
        final value = statuses[novelSearchScopeId(task.target)];
        if (value?.state == NovelSourceSearchState.queued ||
            value?.state == NovelSourceSearchState.searching) {
          status(task, NovelSourceSearchState.cancelled);
        }
      }
      return AggregatedNovelSearchResponse(
        entries: const [],
        failures: List.unmodifiable(failures),
        statuses: List.unmodifiable(statuses.values),
      );
    }

    // Stable provider order within each of the three match ranks.
    final ranked = List.generate(3, (_) => <AggregatedNovelSearchEntry>[]);
    final seen = <String>{};
    for (final outcome in outcomes) {
      if (outcome == null) continue;
      if (outcome.failure case final failure?) failures.add(failure);
      for (final entry in outcome.entries) {
        if (seen.add(entry.identityKey)) {
          ranked[entry.exactMatchRank(query)].add(entry);
        }
      }
    }
    return AggregatedNovelSearchResponse(
      entries: List.unmodifiable(ranked.expand((bucket) => bucket)),
      failures: List.unmodifiable(failures),
      statuses: List.unmodifiable(statuses.values),
    );
  }
}

/// Keep the source's short stage/HTTP diagnostic. Do not expose request URLs
/// or raw network exceptions in the list of failed sources.
String novelSourceError(Object error) {
  if (error is StateError) {
    final message = error.message.trim();
    if (message.length <= 160 &&
        RegExp(r'[\u4e00-\u9fff]').hasMatch(message) &&
        !message.contains('://')) {
      return message;
    }
  }
  return userFacingError(error);
}

_SourceOutcome _failedOutcome(_SourceTask task, Object error) => _SourceOutcome(
  entries: const [],
  failure: AggregatedNovelSearchFailure(
    target: task.target,
    sourceLabel: task.sourceLabel,
    message: novelSourceError(error),
  ),
);

class _SourceTask {
  const _SourceTask(this.target, this.sourceLabel, this.run);

  final NovelSearchTarget target;
  final String sourceLabel;
  final Future<List<AggregatedNovelSearchEntry>> Function() run;
}

class _SourceOutcome {
  const _SourceOutcome({required this.entries, this.failure});

  final List<AggregatedNovelSearchEntry> entries;
  final AggregatedNovelSearchFailure? failure;
}

class _SourcePermitPool {
  _SourcePermitPool(this.limit);

  final int limit;
  final Queue<_SourcePermitWaiter> _waiters = Queue<_SourcePermitWaiter>();
  int _activeRequests = 0;

  int get activeRequests => _activeRequests;

  int get queuedRequests => _waiters.length;

  Future<_SourcePermit?> acquire({
    required AggregatedNovelSearchCancellation? cancellation,
    required Duration timeout,
  }) {
    if (cancellation?.isCancelled == true) return Future.value(null);
    if (_activeRequests < limit) {
      _activeRequests++;
      return Future.value(_SourcePermit(this));
    }

    final waiter = _SourcePermitWaiter(cancellation);
    _waiters.addLast(waiter);
    waiter.timer = Timer(timeout, () {
      if (waiter.completer.isCompleted) return;
      _waiters.remove(waiter);
      waiter.completer.completeError(TimeoutException('等待来源并发名额超时', timeout));
    });
    cancellation?.whenCancelled.then((_) {
      if (waiter.completer.isCompleted) return;
      _waiters.remove(waiter);
      waiter.timer?.cancel();
      waiter.completer.complete(null);
    });
    return waiter.completer.future;
  }

  void _release() {
    while (_waiters.isNotEmpty) {
      final waiter = _waiters.removeFirst();
      waiter.timer?.cancel();
      if (waiter.cancellation?.isCancelled == true) {
        if (!waiter.completer.isCompleted) waiter.completer.complete(null);
        continue;
      }
      if (!waiter.completer.isCompleted) {
        // Transfer the existing slot without lowering the active count.
        waiter.completer.complete(_SourcePermit(this));
        return;
      }
    }
    _activeRequests--;
  }
}

class _SourcePermitWaiter {
  _SourcePermitWaiter(this.cancellation);

  final AggregatedNovelSearchCancellation? cancellation;
  final Completer<_SourcePermit?> completer = Completer<_SourcePermit?>();
  Timer? timer;
}

class _SourcePermit {
  _SourcePermit(this._pool);

  final _SourcePermitPool _pool;
  bool _released = false;

  void release() {
    if (_released) return;
    _released = true;
    _pool._release();
  }
}

/// Shared search comparison that preserves title punctuation.
String novelSearchText(String value) =>
    _normalizeWidth(_searchSimplified(value));
