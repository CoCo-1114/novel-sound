import 'dart:async';

import 'package:flutter_lucide/flutter_lucide.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/book_comment.dart';
import '../models/legado_book_source.dart';
import '../models/media_item.dart';
import '../models/search_scope.dart';
import '../services/aggregated_novel_search.dart';
import '../services/book_open_preferences.dart';
import '../services/chapter_download.dart';
import '../services/drama_feature_preferences.dart';
import '../services/legado_book_service.dart';
import '../services/legado_candidates.dart';
import '../services/legado_check_error.dart';
import '../services/legado_http_client.dart';
import '../services/legado_local_script.dart';
import '../services/legado_reader_bridge.dart';
import '../services/legado_reader_catalogue.dart';
import '../services/legado_source_store.dart';
import '../services/legado_switch.dart';
import '../services/legado_webview_client.dart';
import '../services/plugin_media_router.dart';
import '../services/search_history_store.dart';
import '../services/shelf_cover_store.dart';
import '../services/shelf_store.dart';
import '../widgets/app_motion.dart';
import '../widgets/app_refresh_indicator.dart';
import '../widgets/book_export_dialog.dart';
import '../widgets/book_source_switcher.dart';
import '../widgets/detail/detail_reviews_sheet.dart';
import '../widgets/detail/legado_book_directory.dart';
import '../widgets/detail/legado_file_download.dart';
import '../widgets/detail/legado_cover_picker.dart';
import '../widgets/expressive/expressive_feedback.dart';
import '../widgets/external_url.dart';
import '../widgets/home/home_design.dart';
import '../widgets/home/home_shelf.dart';
import '../widgets/legado_cache_sheet.dart';
import '../widgets/legado_explore_filters.dart';
import '../widgets/legado_search_failures.dart';
import '../widgets/legado_search_scope.dart';
import '../widgets/legado_switch_sheet.dart';
import '../widgets/search/expressive_search.dart' show DetailedSearchSkeleton;
import '../widgets/search/novel_search_preview.dart';
import '../widgets/search/novel_search_progress_sheet.dart';
import '../widgets/shelf/shelf_book_edit_sheet.dart';
import '../widgets/shelf/shelf_cover_image.dart';
import 'legado_source_manager_page.dart';

import 'search_page.dart';
import 'shuqi_detail_page.dart';
import 'detail_page.dart' show openBookDetail;

// A result can outlive its source while the user manages sources on another
// screen. Check the live rules before saving candidates or opening a route.
LegadoBookSource? _listedSource(
  BuildContext context,
  LegadoBookSource listed, {
  required bool search,
}) {
  final source = LegadoSourceStore.instance.findByUrl(listed.sourceId);
  if (source != null &&
      source.enabled &&
      (search ? source.supportsSearch : source.supportsExplore)) {
    return source;
  }
  final reason = source == null
      ? '书源已删除'
      : !source.enabled
      ? '书源已禁用'
      : !source.isTextSource
      ? '${source.typeLabel}书源暂不支持小说阅读'
      : '书源规则已更改';
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(content: Text('$reason，请${search ? '重新搜索' : '刷新发现页'}')),
  );
  return null;
}

/// Home body displayed when a Legado JSON book source is selected as the active
/// first-class book source. Shows explore channels (`exploreUrl`), quick search,
/// and explicit degradation when explore is unsupported or the source fails.
class LegadoSourceHomeBody extends StatefulWidget {
  const LegadoSourceHomeBody({
    super.key,
    required this.source,
    this.exploreLoader,
    this.exploreService,
    this.detailService,
  });

  final Future<List<LegadoBookItem>> Function(
    LegadoBookSource source,
    String url,
  )?
  exploreLoader;

  final LegadoBookSource source;
  final LegadoBookService? exploreService;
  final LegadoBookService? detailService;

  @override
  State<LegadoSourceHomeBody> createState() => _LegadoSourceHomeBodyState();
}

class _LegadoSourceHomeBodyState extends State<LegadoSourceHomeBody> {
  LegadoBookService get _service =>
      widget.exploreService ?? LegadoBookService.instance;
  List<LegadoExploreChannel> _channels = const [];
  Map<String, String> _filters = const {};
  int _selectedChannel = 0;
  int _request = 0;
  int _page = 0;
  bool _more = false;
  bool _loadingMore = false;
  bool _retryMore = false;
  List<LegadoBookItem> _books = const [];
  // 空列表也是已完成加载的频道，下拉时仍需保留可滚动的刷新视图。
  bool _hasResult = false;
  bool _loading = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _initExplore();
  }

  @override
  void didUpdateWidget(covariant LegadoSourceHomeBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    final previous = oldWidget.source;
    final source = widget.source;
    if (previous.sourceId != source.sourceId ||
        previous.exploreUrl != source.exploreUrl ||
        previous.jsLib != source.jsLib ||
        previous.supportsExplore != source.supportsExplore ||
        previous.ruleExplore != source.ruleExplore ||
        previous.ruleSearch != source.ruleSearch) {
      _initExplore();
    }
  }

  Future<void> _initExplore() async {
    final request = ++_request;
    // Verification or a same-address edit can replace the channel list.
    // Never show a previous channel's content under new rules.
    setState(() {
      _channels = const [];
      _filters = const {};
      _clearPaging();
      _selectedChannel = 0;
      _hasResult = false;
      _books = const [];
      _loading = widget.source.supportsExplore;
      _error = null;
    });
    if (!_loading) return;
    try {
      final filters = <String, String>{};
      final ch = await _service.parseExploreChannels(
        widget.source,
        infoMap: filters,
      );
      if (!mounted || request != _request) return;
      _channels = ch;
      _filters = filters;
      if (ch.isEmpty) {
        setState(() => _loading = false);
        return;
      }
      await _loadChannel(0);
    } catch (e) {
      if (!mounted || request != _request) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  void _clearPaging() {
    _page = 0;
    _more = false;
    _loadingMore = false;
    _retryMore = false;
  }

  Future<List<LegadoBookItem>> _fetch(
    LegadoExploreChannel channel,
    int page,
    Map<String, String> filters,
  ) {
    final source = widget.source;
    return widget.exploreLoader?.call(source, channel.url) ??
        _service.explore(
          source,
          channel.url,
          page: page,
          infoMap: filters,
          controls: channel.controls,
        );
  }

  void _replaceBooks(List<LegadoBookItem> list) {
    final seen = <String>{};
    _books = list.where((book) => seen.add(book.scopedBookId)).toList();
    _hasResult = true;
    _page = 1;
    _more = _books.isNotEmpty && _channels[_selectedChannel].canPage;
    _loadingMore = false;
    _retryMore = false;
    _loading = false;
    _error = null;
  }

  Future<void> _loadChannel(int index) async {
    if (index < 0 || index >= _channels.length) return;
    final request = ++_request;
    final refreshing = _selectedChannel == index && _hasResult;
    setState(() {
      if (index != _selectedChannel) {
        _books = const [];
        _hasResult = false;
        _clearPaging();
      }
      _selectedChannel = index;
      _loadingMore = false;
      _loading = true;
      _error = null;
    });
    try {
      final list = await _fetch(_channels[index], 1, _filters);
      if (!mounted || request != _request) return;
      setState(() => _replaceBooks(list));
    } catch (e) {
      if (!mounted || request != _request) return;
      if (refreshing) showRefreshFailure(context);
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  Future<void> _nextPage() async {
    if (_loading || _loadingMore || !_more) return;
    final request = ++_request;
    final next = _page + 1;
    setState(() => _loadingMore = true);
    try {
      final list = await _fetch(_channels[_selectedChannel], next, _filters);
      if (!mounted || request != _request) return;
      final known = _books.map((book) => book.scopedBookId).toSet();
      final fresh = list.where((book) => known.add(book.scopedBookId)).toList();
      setState(() {
        _books = [..._books, ...fresh];
        _page = next;
        _more = fresh.isNotEmpty;
        _retryMore = false;
        _loadingMore = false;
      });
    } catch (_) {
      if (!mounted || request != _request) return;
      setState(() {
        _loadingMore = false;
        _retryMore = true;
      });
    }
  }

  Future<void> _chooseFilters() async {
    final channels = _channels;
    final current = channels[_selectedChannel];
    final selection = await showLegadoExploreFilters(
      context,
      controls: current.controls,
      current: _filters,
    );
    if (!mounted || selection == null || !identical(_channels, channels)) {
      return;
    }
    final request = ++_request;
    setState(() => _loading = true);
    try {
      final updated = await _service.parseExploreChannels(
        widget.source,
        infoMap: selection.values,
        actions: selection.actions,
      );
      if (!mounted || request != _request) return;
      if (updated.isEmpty) throw StateError('筛选后没有可用频道');
      final same = updated.indexWhere(
        (channel) => channel.title == current.title,
      );
      final index = same < 0 ? 0 : same;
      final books = await _fetch(updated[index], 1, selection.values);
      if (!mounted || request != _request) return;
      setState(() {
        _channels = updated;
        _selectedChannel = index;
        _filters = selection.values;
        _replaceBooks(books);
      });
    } catch (_) {
      if (!mounted || request != _request) return;
      setState(() => _loading = false);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('筛选失败，保留原频道和列表')));
    }
  }

  Widget _pageFooter() {
    return SliverToBoxAdapter(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 96),
        child: Center(
          child: _loadingMore
              ? const CircularProgressIndicator()
              : !_more
              ? const Text('已到最后一页')
              : TextButton(
                  onPressed: _loading ? null : _nextPage,
                  child: Text(_retryMore ? '加载失败，重试下一页' : '加载下一页'),
                ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final src = widget.source;
    final page = CustomScrollView(
      physics: const AlwaysScrollableScrollPhysics(),
      slivers: [
        SliverToBoxAdapter(child: _header(context, src)),
        if (_channels.isNotEmpty)
          PinnedHeaderSliver(child: _channelBar(context)),
        if (_hasResult) ...[
          _booksSliver(src),
          if (_books.isNotEmpty && _channels[_selectedChannel].canPage)
            _pageFooter(),
        ] else
          SliverFillRemaining(
            hasScrollBody: false,
            child: _status(context, src),
          ),
      ],
    );
    if (_channels.isEmpty) return page;
    return AppRefreshIndicator(
      key: ValueKey((src.sourceId, _selectedChannel)),
      loading: _loading,
      onRefresh: () => _loadChannel(_selectedChannel),
      child: page,
    );
  }

  Widget _channelBar(BuildContext context) {
    final channels = _channels;
    final theme = Theme.of(context);
    void select(int index) {
      if (!mounted || !identical(channels, _channels)) return;
      if (_loading && _selectedChannel == index) return;
      _loadChannel(index);
    }

    return Material(
      color: theme.scaffoldBackgroundColor,
      child: Row(
        children: [
          Expanded(
            child: DefaultTabController(
              key: ObjectKey(channels),
              length: channels.length,
              initialIndex: _selectedChannel,
              child: TabBar(
                isScrollable: true,
                tabAlignment: TabAlignment.start,
                onTap: select,
                tabs: [
                  for (final channel in channels)
                    Tab(
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          maxWidth: MediaQuery.sizeOf(context).width * .6,
                        ),
                        child: Text(
                          channel.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          if (channels[_selectedChannel].controls.isNotEmpty)
            IconButton(
              tooltip: '筛选发现频道',
              onPressed: _loading || _loadingMore ? null : _chooseFilters,
              icon: const Icon(Icons.tune),
            ),
          if (channels.length > 1)
            PopupMenuButton<int>(
              tooltip: '全部发现频道',
              icon: const Icon(Icons.grid_view_rounded),
              initialValue: _selectedChannel,
              onSelected: select,
              itemBuilder: (_) => [
                for (final (index, channel) in channels.indexed)
                  CheckedPopupMenuItem(
                    value: index,
                    checked: index == _selectedChannel,
                    child: Text(channel.title),
                  ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _header(BuildContext context, LegadoBookSource src) {
    final cs = Theme.of(context).colorScheme;
    final check = LegadoSourceStore.instance.checkResultOf(src.sourceId);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: cs.secondaryContainer.withValues(alpha: 0.45),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.code, size: 18, color: cs.secondary),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Legado 书源：${src.bookSourceName}'
                        '${src.bookSourceGroup.isEmpty ? '' : ' · ${src.bookSourceGroup}'}',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    TextButton(
                      onPressed: () => showBookSourceSwitcherSheet(context),
                      child: const Text('切换'),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    if (src.supportsSearch)
                      ActionChip(
                        avatar: const Icon(Icons.search, size: 16),
                        label: const Text('搜索本书源'),
                        onPressed: () {
                          Navigator.push(
                            context,
                            MaterialPageRoute<void>(
                              builder: (_) => SearchPage.forLegado(source: src),
                            ),
                          );
                        },
                      ),
                    ActionChip(
                      avatar: const Icon(Icons.manage_search, size: 16),
                      label: const Text('聚合搜索'),
                      onPressed: () {
                        Navigator.push(
                          context,
                          MaterialPageRoute<void>(
                            builder: (_) => const SearchPage(
                              initialScope: SearchScope.all(),
                            ),
                          ),
                        );
                      },
                    ),
                    ActionChip(
                      avatar: const Icon(Icons.public, size: 16),
                      label: const Text('WebView 验证'),
                      onPressed: () async {
                        try {
                          await LegadoWebViewClient.fetch(
                            source: src,
                            url: src.bookSourceUrl,
                            title: '${src.bookSourceName} · 网页验证',
                            interactive: true,
                          );
                          if (!context.mounted) return;
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(
                                '「${src.bookSourceName}」WebView 验证与独立 Cookie 已同步',
                              ),
                            ),
                          );
                          if (src.supportsExplore) _initExplore();
                        } catch (e) {
                          if (!context.mounted) return;
                          ScaffoldMessenger.of(
                            context,
                          ).showSnackBar(SnackBar(content: Text('$e')));
                        }
                      },
                    ),
                    ActionChip(
                      avatar: const Icon(Icons.tune, size: 16),
                      label: const Text('书源管理'),
                      onPressed: () {
                        Navigator.push(
                          context,
                          MaterialPageRoute<void>(
                            builder: (_) => const LegadoSourceManagerPage(),
                          ),
                        );
                      },
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        if (check != null && check.canRetry)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
            child: Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: check.failed ? cs.errorContainer : cs.secondaryContainer,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                children: [
                  Icon(
                    check.failed ? Icons.warning_amber : Icons.info_outline,
                    color: check.failed
                        ? cs.onErrorContainer
                        : cs.onSecondaryContainer,
                    size: 18,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      check.failed
                          ? '该书源最近校验失效（${check.stage}）：${check.message}'
                          : '${check.issue!.label}（${check.stage}）：${check.message}',
                      style: TextStyle(
                        fontSize: 12,
                        color: check.failed
                            ? cs.onErrorContainer
                            : cs.onSecondaryContainer,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget _status(BuildContext context, LegadoBookSource src) {
    final cs = Theme.of(context).colorScheme;
    if (!src.supportsExplore ||
        (_channels.isEmpty && !_loading && _error == null)) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 24, 24, 110),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.explore_off_outlined,
                size: 46,
                color: cs.onSurfaceVariant,
              ),
              const SizedBox(height: 10),
              Text(
                '当前 Legado 书源未配置「发现」频道',
                style: Theme.of(context).textTheme.titleMedium,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 6),
              Text(
                src.supportsSearch
                    ? '可以直接搜索「${src.bookSourceName}」，或切换其他书源。'
                    : '可以使用聚合搜索，或切换其他书源。',
                style: Theme.of(
                  context,
                ).textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 16),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  if (src.supportsSearch)
                    FilledButton.icon(
                      onPressed: () {
                        Navigator.push(
                          context,
                          MaterialPageRoute<void>(
                            builder: (_) => SearchPage.forLegado(source: src),
                          ),
                        );
                      },
                      icon: const Icon(Icons.search),
                      label: const Text('搜索本书源'),
                    ),
                  OutlinedButton.icon(
                    onPressed: () =>
                        LegadoSourceStore.instance.setActiveSource(null),
                    icon: const Icon(Icons.restore),
                    label: const Text('切回默认书源'),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    }
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    return Center(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 24, 24, 110),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.cloud_off, size: 44, color: Colors.red.shade400),
            const SizedBox(height: 10),
            Text(
              '书源「${src.bookSourceName}」加载失败（已降级）',
              style: Theme.of(context).textTheme.titleSmall,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 6),
            Text(
              _error!,
              style: Theme.of(context).textTheme.bodySmall,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 14),
            Wrap(
              spacing: 10,
              children: [
                FilledButton.tonal(
                  onPressed: _channels.isEmpty
                      ? _initExplore
                      : () => _loadChannel(_selectedChannel),
                  child: const Text('重试'),
                ),
                OutlinedButton(
                  onPressed: () =>
                      LegadoSourceStore.instance.setActiveSource(null),
                  child: const Text('切回默认书源'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _booksSliver(LegadoBookSource src) {
    return SliverPadding(
      padding: EdgeInsets.fromLTRB(
        16,
        8,
        16,
        _channels[_selectedChannel].canPage && _books.isNotEmpty ? 0 : 96,
      ),
      sliver: SliverList.separated(
        itemCount: _books.isEmpty ? 1 : _books.length,
        separatorBuilder: (_, _) => const SizedBox(height: 8),
        itemBuilder: (ctx, i) {
          if (_books.isEmpty) {
            return const Padding(
              padding: EdgeInsets.only(top: 100),
              child: Center(child: Text('该频道暂无书籍，可下拉刷新')),
            );
          }
          final b = _books[i];
          void open({bool detailsOnly = false}) {
            final source = _listedSource(ctx, src, search: false);
            if (source == null) return;
            Navigator.push(
              ctx,
              MaterialPageRoute<void>(
                builder: (_) => LegadoBookDetailPage(
                  source: source,
                  book: b,
                  requireInstalled: true,
                  fromDiscovery: !detailsOnly,
                  service: widget.detailService,
                ),
              ),
            );
          }

          return Card(
            margin: EdgeInsets.zero,
            child: ListTile(
              title: Text(b.name, maxLines: 1, overflow: TextOverflow.ellipsis),
              subtitle: Text(
                [
                  if (b.author.isNotEmpty) b.author,
                  if (b.kind.isNotEmpty) b.kind,
                  if (b.lastChapter.isNotEmpty) b.lastChapter,
                ].join(' · '),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: IconButton(
                tooltip: '查看详情',
                icon: const Icon(Icons.info_outline),
                onPressed: () => open(detailsOnly: true),
              ),
              onTap: open,
            ),
          );
        },
      ),
    );
  }
}

/// Search page for a specific Legado book source or aggregated search across
/// all enabled Legado sources, displaying explicit degradation notices for any
/// failing/invalid sources.
class LegadoSearchPage extends StatefulWidget {
  const LegadoSearchPage({
    super.key,
    this.initialSource,
    this.initialQuery = '',
    this.searchService,
    this.detailService,
    this.embeddedScope,
    this.onPickScope,
    this.onSearchAll,
  });

  final LegadoBookSource? initialSource;
  final String initialQuery;
  final AggregatedNovelSearchService? searchService;
  final LegadoBookService? detailService;

  /// A result panel hosted by the unified search page. The parent owns input,
  /// history and scope. Its key changes when the committed query changes.
  final SearchScope? embeddedScope;
  final VoidCallback? onPickScope;
  final VoidCallback? onSearchAll;

  @override
  State<LegadoSearchPage> createState() => _LegadoSearchPageState();
}

class _LegadoSearchPageState extends State<LegadoSearchPage> {
  late final _ctrl = TextEditingController(text: widget.initialQuery);
  List<AggregatedNovelSearchEntry> _results = const [];
  List<AggregatedNovelSearchFailure> _failures = const [];
  final _groupIndex = NovelSearchGroups();
  int _indexedCount = 0;
  (bool, bool, String?)? _indexedFilters;
  List<AggregatedNovelSearchCandidateGroup>? _sorted;
  Map<ValueKey<String>, int> _indices = const {};
  ({int completed, int total, Map<String, NovelSourceSearchStatus> statuses})?
  _beforeRetry;
  AggregatedNovelSearchCancellation? _cancellation;
  int _searchGeneration = 0;
  String _searchedQuery = '';
  RegExp? _highlightPattern;
  bool _exactOnly = false;
  bool _searching = false;
  bool _hasSearched = false;
  bool _cancelled = false;
  int _completed = 0;
  int _total = 0;
  int _failed = 0;
  String? _group;
  late LegadoBookSource? _source = widget.initialSource;
  int _parallelism = 6;
  List<String> _history = const [];
  int _historyGeneration = 0;
  final _sourceStatuses = <String, NovelSourceSearchStatus>{};
  final _sourceStatusRevision = ValueNotifier<int>(0);
  _NovelSearchSort _sort = _NovelSearchSort.relevance;
  static const _searchVariantsKey = 'novel_search_variants_enabled_v1';
  bool _searchVariants = true;
  bool _searchPreferencesLoaded = false;
  late final Future<void> _searchPreferencesReady;
  String? _contentKind;
  final _knownKinds = <String>{};
  bool get _embedded => widget.embeddedScope != null;

  Future<void> _loadSearchPreferences() async {
    if (!_embedded) return;
    try {
      final preferences = await SharedPreferences.getInstance();
      if (!mounted) return;
      setState(() {
        _searchVariants = preferences.getBool(_searchVariantsKey) ?? true;
      });
    } catch (error) {
      debugPrint('搜索偏好读取失败，${novelSourceError(error)}');
    } finally {
      if (mounted) setState(() => _searchPreferencesLoaded = true);
    }
  }

  Future<void> _setSearchVariants(bool value) async {
    setState(() => _searchVariants = value);
    if (_hasSearched) unawaited(_doSearch());
    try {
      final preferences = await SharedPreferences.getInstance();
      if (!await preferences.setBool(_searchVariantsKey, value)) {
        throw StateError('搜索偏好保存失败');
      }
    } catch (_) {
      if (mounted) showAppNotice(context, '简繁搜索偏好未能保存，本次选择仍有效');
    }
  }

  Future<void> _updateHistory(Future<List<String>> operation) async {
    final generation = ++_historyGeneration;
    try {
      final items = await operation;
      if (mounted && generation == _historyGeneration) {
        setState(() => _history = items);
      }
    } catch (error) {
      debugPrint('搜索历史不可用，$error');
      if (mounted && generation == _historyGeneration) {
        showAppNotice(context, '搜索历史暂不可用');
      }
    }
  }

  Future<void> _confirmClearHistory() async {
    FocusScope.of(context).unfocus();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AppConfirmDialog(
        title: '清空搜索历史',
        content: const Text('将清空搜索页和聚合搜索共用的全部记录。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _updateHistory(
      SearchHistoryStore.instance.clear().then((_) => const <String>[]),
    );
  }

  void _changeScope(String scope) {
    final query = _ctrl.text.trim();
    if (scope == 'fanqie' || scope == 'shuqi') {
      _stopCurrentSearch();
      Navigator.pushReplacement(
        context,
        MaterialPageRoute<void>(
          builder: (_) => SearchPage(
            initialQuery: query,
            initialShuqi: scope == 'shuqi',
            fromAggregate: true,
          ),
        ),
      );
      return;
    }
    final source = scope.startsWith('source:')
        ? LegadoSourceStore.instance.findByUrl(scope.substring(7))
        : null;
    if (scope.startsWith('source:') && source == null) {
      // The sheet shows a snapshot. Never widen a removed selection to all
      // providers and send the user's query to unrelated sources.
      showAppNotice(context, '该书源已移除，请重新选择搜索范围');
      return;
    }
    _onQueryChanged();
    setState(() {
      _source = source;
      _group = scope.startsWith('group:') ? scope.substring(6) : null;
    });
    if (query.isNotEmpty) unawaited(_doSearch());
  }

  final _expanded = <String>{};
  final _openedDuringSearch = <String, LegadoBookItem>{};
  Map<String, int>? _pinnedOrder;

  @override
  void initState() {
    super.initState();
    _searchPreferencesReady = _loadSearchPreferences();
    DramaFeaturePreferences.visibility.addListener(_visibilityChanged);
    LegadoSourceStore.instance.addListener(_catalogChanged);
    final source = _source;
    if (source != null) {
      _source = LegadoSourceStore.instance.findByUrl(source.sourceId) ?? source;
    }
    if (widget.initialQuery.trim().isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _doSearch();
      });
    } else if (!_embedded) {
      unawaited(_updateHistory(SearchHistoryStore.instance.load()));
    }
  }

  @override
  void dispose() {
    DramaFeaturePreferences.visibility.removeListener(_visibilityChanged);
    LegadoSourceStore.instance.removeListener(_catalogChanged);
    _stopCurrentSearch();
    _ctrl.dispose();
    _sourceStatusRevision.dispose();
    super.dispose();
  }

  void _catalogChanged() {
    final source = _source;
    if (source == null) {
      if (!_hasSearched && _ctrl.text.trim().isEmpty) setState(() {});
      return;
    }
    final latest =
        LegadoSourceStore.instance.findByUrl(source.sourceId) ??
        source.copyWith(enabled: false);
    if (identical(source, latest)) return;
    setState(() => _source = latest);
    if (!latest.canSearchNovels || !source.canSearchNovels) _onQueryChanged();
  }

  void _stopCurrentSearch() {
    // Results belong to the committed query, never to the text currently in
    // the field. Invalidate the generation before a provider can complete.
    _cancellation?.cancel();
    _cancellation = null;
    ++_searchGeneration;
    _saveOpenedCandidates();
  }

  void _onQueryChanged() {
    _stopCurrentSearch();
    setState(() {
      _searching = false;
      _hasSearched = false;
      _searchedQuery = '';
      _highlightPattern = null;
      _total = _completed = _failed = 0;
      _pinnedOrder = null;
      _replaceResults(const []);
      _failures = const [];
      _beforeRetry = null;
      _expanded.clear();
    });
  }

  void _replaceResults(List<AggregatedNovelSearchEntry> entries) {
    _results = entries;
    _knownKinds
      ..clear()
      ..addAll(entries.map((entry) => entry.contentKind));
    _groupIndex.clear();
    _indexedCount = 0;
    _sorted = null;
    _indices = const {};
  }

  Future<void> _doSearch({
    bool retryAll = false,
    AggregatedNovelSearchFailure? retryFailure,
  }) async {
    final waitingGeneration = _searchGeneration;
    await _searchPreferencesReady;
    if (!mounted || waitingGeneration != _searchGeneration) return;
    final kw = _ctrl.text.trim();
    if (kw.isEmpty || !mounted) return;
    if (_source?.canSearchNovels == false) return;
    final retried = retryFailure == null
        ? (retryAll ? _failures : null)
        : [retryFailure];
    final retry = retried != null;
    if (retry && (_searching || kw != _searchedQuery || _failures.isEmpty)) {
      return;
    }
    FocusScope.of(context).unfocus();
    if (!retry && !_embedded) {
      unawaited(_updateHistory(SearchHistoryStore.instance.add(kw)));
    }
    _stopCurrentSearch();
    final cancellation = AggregatedNovelSearchCancellation();
    _cancellation = cancellation;
    final generation = _searchGeneration;

    setState(() {
      _searching = true;
      _hasSearched = true;
      if (!retry) _cancelled = false;
      _searchedQuery = kw;
      _highlightPattern = RegExp(
        RegExp.escape(kw),
        caseSensitive: false,
        unicode: true,
      );
      _beforeRetry = retry
          ? (
              completed: _completed,
              total: _total,
              statuses: Map.of(_sourceStatuses),
            )
          : null;
      if (!retry) {
        _replaceResults([]);
        _pinnedOrder = null;
        _expanded.clear();
        _failures = const [];
        _sourceStatuses.clear();
      }
      _total = _completed = _failed = 0;
    });

    try {
      final src = _source;
      final group = _group;
      final engine =
          widget.searchService ??
          AggregatedNovelSearchService(
            legadoCatalogLoader: src == null ? null : () async => [src],
          );
      void receiveProgress(
        int done,
        int count,
        List<AggregatedNovelSearchEntry> rows,
        int failed,
      ) {
        if (!mounted || generation != _searchGeneration) return;
        setState(() {
          _completed = done;
          _total = count;
          _failed = failed;
          // Commit retries atomically so cancellation leaves the original
          // list, failed targets and scroll position intact.
          if (!retry) {
            _results.addAll(rows);
            _knownKinds.addAll(rows.map((entry) => entry.contentKind));
          }
        });
      }

      final scope = widget.embeddedScope;
      final response = scope == null
          ? await engine.search(
              kw,
              cancellation: cancellation,
              onlyFailures: retried,
              parallelism: _parallelism,
              legadoOnly: group != null || src != null,
              includeLegado: (item) =>
                  (group == null || item.groups.contains(group)) &&
                  (src == null || item.sourceId == src.sourceId),
              onProgress: receiveProgress,
            )
          : await engine.searchInScope(
              kw,
              cancellation: cancellation,
              onlyFailures: retried,
              parallelism: _parallelism,
              sourceIds: scope.kind == SearchScopeKind.selection
                  ? scope.ids
                  : null,
              searchVariants: _searchVariants,
              onProgress: receiveProgress,
              onSourceStatus: (status) {
                if (!mounted || generation != _searchGeneration) return;
                setState(() {
                  _sourceStatuses[status.scopeId] = status;
                  ++_sourceStatusRevision.value;
                  if (_sort == _NovelSearchSort.response &&
                      status.state == NovelSourceSearchState.success) {
                    _sorted = null;
                  }
                });
              },
            );

      if (!mounted || generation != _searchGeneration) return;
      setState(() {
        if (retry) {
          final previousTasks = retried
              .where((item) => item.target?.id != null)
              .length;
          // A stopped search may still have unfinished sources. Retrying
          // failures must not count those sources as completed.
          final original = _beforeRetry!;
          final added = (_total - previousTasks).clamp(0, _total);
          _completed = original.completed + added;
          _total = original.total + added;
          _beforeRetry = null;
          _replaceResults(
            {
              for (final entry in _results) entry.identityKey: entry,
              for (final entry in response.entries) entry.identityKey: entry,
            }.values.toList(),
          );
        } else {
          _replaceResults(response.entries);
        }
        _failures = [
          if (retryFailure != null)
            ..._failures.where((item) => item != retryFailure),
          ...response.failures,
        ];
        _failed = _failures.length;
        _searching = false;
        _clearUnavailableKind();
        ++_sourceStatusRevision.value;
      });
    } catch (error) {
      if (!mounted || generation != _searchGeneration) return;
      setState(() {
        if (retry) {
          _restoreRetry();
        } else {
          _failures = [
            AggregatedNovelSearchFailure(
              sourceLabel: _source?.bookSourceName ?? '搜索',
              message: novelSourceError(error),
            ),
          ];
        }
        _searching = false;
        _clearUnavailableKind();
        ++_sourceStatusRevision.value;
      });
      if (retry) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('重试失败：${novelSourceError(error)}')),
        );
      }
    } finally {
      if (generation == _searchGeneration) _saveOpenedCandidates();
    }
  }

  void _restoreRetry() {
    final original = _beforeRetry;
    if (original == null) return;
    _completed = original.completed;
    _total = original.total;
    _failed = _failures.length;
    _sourceStatuses
      ..clear()
      ..addAll(original.statuses);
    _sorted = null;
    _beforeRetry = null;
  }

  void _cancelSearch() {
    if (!_searching) return;
    _stopCurrentSearch();
    setState(() {
      if (_beforeRetry != null) {
        _restoreRetry();
      } else {
        _cancelled = true;
        // Cancellation invalidates the response. Retain only sources that
        // had actually failed before the user stopped this search.
        if (_embedded) {
          _failures = [
            for (final status in _sourceStatuses.values)
              if (status.state == NovelSourceSearchState.failed)
                AggregatedNovelSearchFailure(
                  sourceLabel: status.sourceLabel,
                  message: status.message ?? '搜索失败',
                  target: status.target,
                ),
          ];
          _failed = _failures.length;
        }
      }
      _searching = false;
      _clearUnavailableKind();
      for (final entry in _sourceStatuses.entries.toList()) {
        final status = entry.value;
        if (status.state == NovelSourceSearchState.queued ||
            status.state == NovelSourceSearchState.searching) {
          _sourceStatuses[entry.key] = NovelSourceSearchStatus(
            target: status.target,
            sourceLabel: status.sourceLabel,
            state: NovelSourceSearchState.cancelled,
            elapsed: status.elapsed,
            resultCount: status.resultCount,
          );
        }
      }
      ++_sourceStatusRevision.value;
    });
  }

  // A fast result can open before the other providers finish. Merge the
  // editions that arrived before cancellation or a change of query, too.
  void _saveOpenedCandidates() {
    for (final book in _openedDuringSearch.values) {
      _rememberCandidates(book);
    }
    _openedDuringSearch.clear();
  }

  void _rememberCandidates(LegadoBookItem book) {
    unawaited(
      LegadoCandidates.save(
        book,
        _results.map((e) => e.legadoBook).whereType<LegadoBookItem>(),
      ).catchError((Object error) => debugPrint('候选书源保存失败，$error')),
    );
  }

  void _openResult(
    BuildContext context,
    AggregatedNovelSearchEntry entry, {
    bool detailsOnly = false,
  }) {
    switch (entry.kind) {
      case AggregatedNovelSourceKind.fanqie:
        unawaited(openBookDetail(context, entry.mediaItem!));
        break;
      case AggregatedNovelSourceKind.officialPlugin:
      case AggregatedNovelSourceKind.thirdPartyPlugin:
        final plugin = resolveSearchPlugin(context, entry.plugin!);
        if (plugin == null) return;
        final book = entry.pluginBook!;
        if (!allowsPluginMedia(book.category, book.tags)) return;
        unawaited(
          openPluginMediaCard(
            context,
            plugin: plugin,
            item: book,
            channelId: kindToPluginChannel(entry.contentKind),
          ),
        );
        break;
      case AggregatedNovelSourceKind.shuqi:
        final item = entry.mediaItem!;
        Navigator.push(
          context,
          MaterialPageRoute<void>(
            builder: (_) => ShuqiDetailPage(
              bookId: item.id,
              initialTitle: item.title,
              initialCover: item.cover,
            ),
          ),
        );
        break;
      case AggregatedNovelSourceKind.legado:
        final source = _listedSource(
          context,
          entry.legadoSource!,
          search: true,
        );
        if (source == null) return;
        final book = entry.legadoBook!;
        if (_searching) _openedDuringSearch[entry.identityKey] = book;
        _rememberCandidates(book);
        Navigator.push(
          context,
          MaterialPageRoute<void>(
            builder: (_) => LegadoBookDetailPage(
              source: source,
              book: book,
              requireInstalled: true,
              fromDiscovery: !detailsOnly,
              service: widget.detailService,
            ),
          ),
        );
        break;
    }
  }

  MediaItem _shelfItemFor(AggregatedNovelSearchEntry entry) =>
      switch (entry.kind) {
        AggregatedNovelSourceKind.officialPlugin ||
        AggregatedNovelSourceKind.thirdPartyPlugin =>
          entry.pluginBook!.toMediaItem(
            kind: entry.contentKind,
            source: entry.plugin!.id,
          ),
        AggregatedNovelSourceKind.shuqi ||
        AggregatedNovelSourceKind.fanqie => entry.mediaItem!,
        AggregatedNovelSourceKind.legado => LegadoReaderBridge.toShelfMediaItem(
          entry.legadoSource!,
          entry.legadoBook!,
        ),
      };

  Widget _emptyResults(BuildContext context) {
    final source = _source;
    if (source != null && !source.canSearchNovels) {
      final reason = !source.isTextSource
          ? '${source.typeLabel}书源暂不支持小说搜索'
          : !source.enabled
          ? '该书源已停用或移除'
          : '该书源未配置搜索规则';
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Text('$reason，请切换搜索范围。', textAlign: TextAlign.center),
        ),
      );
    }
    if (_searching) {
      return ListView.builder(
        itemCount: 4,
        primary: false,
        physics: const NeverScrollableScrollPhysics(),
        itemBuilder: (_, _) => const DetailedSearchSkeleton(),
      );
    }
    if (!_hasSearched && _ctrl.text.trim().isEmpty) {
      if (_history.isNotEmpty) {
        return _NovelSearchHistory(
          history: _history,
          onClear: _confirmClearHistory,
          onRemove: (word) =>
              _updateHistory(SearchHistoryStore.instance.remove(word)),
          onPick: (word) {
            _ctrl.value = TextEditingValue(
              text: word,
              selection: TextSelection.collapsed(offset: word.length),
            );
            _doSearch();
          },
        );
      }
      final sources = source == null
          ? LegadoSourceStore.instance.searchableSources
          : [source];
      final count = sources
          .where((s) => _group == null || s.groups.contains(_group))
          .length;
      final theme = Theme.of(context);
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.menu_book_outlined,
                size: 38,
                color: theme.colorScheme.onSurfaceVariant,
              ),
              const SizedBox(height: 12),
              Text('搜书名或作者', style: theme.textTheme.titleMedium),
              const SizedBox(height: 4),
              Text(
                '当前范围内有 $count 个可搜索的社区书源',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall,
              ),
            ],
          ),
        ),
      );
    }
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Text(
          !_hasSearched
              ? '搜索词已变化，请重新搜索'
              : _cancelled
              ? '搜索已取消，点击「搜索」重新查找'
              : _results.isEmpty && _failures.isNotEmpty
              ? '暂无结果，可查看失败来源后重试'
              : _group != null && _total == 0
              ? '该分组没有可搜索的文本书源，请切换搜索范围。'
              : _exactOnly
              ? '没有标题或作者与搜索词完全一致的结果'
              : '未搜索到匹配书籍',
          textAlign: TextAlign.center,
        ),
      ),
    );
  }

  TextSpan _highlight(String text, Color accent) {
    final matches = _highlightPattern?.allMatches(text).toList();
    if (matches == null || matches.isEmpty) return TextSpan(text: text);
    final spans = <InlineSpan>[];
    var offset = 0;
    for (final match in matches) {
      spans.add(TextSpan(text: text.substring(offset, match.start)));
      spans.add(
        TextSpan(
          text: match.group(0),
          style: TextStyle(color: accent, fontWeight: FontWeight.bold),
        ),
      );
      offset = match.end;
    }
    spans.add(TextSpan(text: text.substring(offset)));
    return TextSpan(children: spans);
  }

  Widget _resultList(
    List<AggregatedNovelSearchCandidateGroup> groups, {
    required IndexedWidgetBuilder itemBuilder,
  }) {
    final indices = _indices;
    return NotificationListener<ScrollNotification>(
      onNotification: (notification) {
        if (notification.depth != 0) return false;
        // Keep new matches below the rows being read until the list is idle
        // at the top, even if the final provider finishes during the drag.
        if (notification is ScrollStartNotification) {
          _pinnedOrder ??= indices.map(
            (key, index) => MapEntry(key.value, index),
          );
        } else if (notification is ScrollEndNotification &&
            notification.metrics.extentBefore == 0 &&
            _pinnedOrder != null) {
          setState(() {
            _pinnedOrder = null;
            _sorted = null;
          });
        }
        return false;
      },
      child: ValueListenableBuilder<int>(
        valueListenable: ShelfStore.instance.listenable,
        builder: (context, _, _) => ListView.separated(
          padding: const EdgeInsets.all(12),
          itemCount: groups.length,
          findItemIndexCallback: (key) => indices[key],
          separatorBuilder: (_, _) => const SizedBox(height: 8),
          itemBuilder: itemBuilder,
        ),
      ),
    );
  }

  void _visibilityChanged() => setState(_clearUnavailableKind);

  void _clearUnavailableKind() {
    final kind = _contentKind;
    if (kind == null) return;
    // A later source can still return the selected type while streaming.
    if (DramaFeaturePreferences.allowsKind(kind) &&
        (_searching || _knownKinds.contains(kind))) {
      return;
    }
    _contentKind = null;
    _pinnedOrder = null;
  }

  List<AggregatedNovelSearchCandidateGroup> _visibleGroups() {
    final filters = (_exactOnly, DramaFeaturePreferences.visible, _contentKind);
    if (_indexedFilters != filters) {
      _indexedFilters = filters;
      _replaceResults(_results);
    }
    // Filter before grouping to keep hidden editions out of the chooser.
    // Index only new rows. Progress-only frames reuse the order and indices.
    while (_indexedCount < _results.length) {
      final entry = _results[_indexedCount++];
      if (_contentKind != null && entry.contentKind != _contentKind) continue;
      if (!DramaFeaturePreferences.allowsKind(entry.contentKind)) continue;
      final book = entry.pluginBook;
      if (book != null && !allowsPluginMedia(book.category, book.tags)) {
        continue;
      }
      if (_exactOnly && entry.exactMatchField(_searchedQuery) == null) continue;
      final key = _groupIndex.add(entry);
      final order = _pinnedOrder;
      if (order != null) order.putIfAbsent(key, () => order.length);
      _sorted = null;
    }
    if (_sorted case final cached?) return cached;
    final candidateGroups = _groupIndex.values.toList();
    if (candidateGroups.length > 1) {
      final q = novelSearchText(_searchedQuery);
      int score(AggregatedNovelSearchCandidateGroup g) {
        final name = novelSearchText(g.title);
        final author = novelSearchText(g.author);
        return name == q
            ? 5
            : author == q
            ? 4
            : name.startsWith(q)
            ? 3
            : name.contains(q)
            ? 2
            : author.contains(q)
            ? 1
            : 0;
      }

      final order = _pinnedOrder;
      final ranks = {
        for (final (index, group) in candidateGroups.indexed)
          group: (
            position: order?[group.key] ?? order?.length ?? 0,
            score: score(group),
            index: index,
          ),
      };
      candidateGroups.sort((a, b) {
        final left = ranks[a]!;
        final right = ranks[b]!;
        final position = left.position.compareTo(right.position);
        if (position != 0) return position;
        final preferred = switch (_sort) {
          _NovelSearchSort.relevance => 0,
          _NovelSearchSort.sources => b.candidates.length.compareTo(
            a.candidates.length,
          ),
          _NovelSearchSort.response => _responseMillis(
            a,
          ).compareTo(_responseMillis(b)),
          _NovelSearchSort.title => a.title.compareTo(b.title),
        };
        if (preferred != 0) return preferred;
        final byScore = right.score.compareTo(left.score);
        if (byScore != 0) return byScore;
        final count = b.candidates.length.compareTo(a.candidates.length);
        return count != 0 ? count : left.index.compareTo(right.index);
      });
    }
    _indices = {
      for (final (index, group) in candidateGroups.indexed)
        ValueKey(group.key): index,
    };
    return _sorted = candidateGroups;
  }

  Set<String> get _resultKinds => {
    for (final kind in _knownKinds)
      if (DramaFeaturePreferences.allowsKind(kind)) kind,
  };

  String _kindTitle(String kind) => switch (kind) {
    'book' => '小说',
    'manga' => '漫画',
    'audio' => '听书',
    'video' => '短剧',
    'manju' => '漫剧',
    _ => '其他',
  };

  Future<void> _showSourceProgress() async {
    final generation = _searchGeneration;
    await showNovelSearchProgress(
      context,
      statuses: _sourceStatuses,
      revision: _sourceStatusRevision,
      canRetry: () => mounted && !_searching && generation == _searchGeneration,
      onRetry: (status) {
        if (!mounted || _searching || generation != _searchGeneration) return;
        final failed = _failures
            .where((failure) => failure.target == status.target)
            .firstOrNull;
        if (failed != null) unawaited(_doSearch(retryFailure: failed));
      },
    );
  }

  int _responseMillis(AggregatedNovelSearchCandidateGroup group) {
    var fastest = 1 << 30;
    for (final entry in group.candidates) {
      final status = _sourceStatuses[entry.scopeId];
      final ms = status?.state == NovelSourceSearchState.success
          ? status!.elapsed.inMilliseconds
          : null;
      if (ms != null && ms < fastest) fastest = ms;
    }
    return fastest;
  }

  Future<void> _showFailures() async {
    final generation = _searchGeneration;
    final selected = await showNovelSearchFailures(context, _failures);
    if (!mounted || generation != _searchGeneration || selected == null) return;
    await _doSearch(retryFailure: selected);
  }

  Widget _progress(BuildContext context) {
    final action = _beforeRetry == null ? '搜索进度' : '重试进度';
    if (_total == 0) {
      return LinearProgressIndicator(semanticsLabel: action);
    }
    return TweenAnimationBuilder<double>(
      key: ValueKey(_searchGeneration),
      tween: Tween<double>(begin: 0, end: _completed / _total),
      duration: AppMotion.enabled(context)
          ? const Duration(milliseconds: 180)
          : Duration.zero,
      curve: Curves.easeOut,
      builder: (_, value, _) => LinearProgressIndicator(
        value: value,
        semanticsLabel: '$action，已完成 $_completed 个，共 $_total 个来源',
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    final candidateGroups = _visibleGroups();

    final content = _searchContent(context, palette, candidateGroups);
    if (_embedded) return content;
    return Scaffold(
      backgroundColor: palette.canvas,
      appBar: AppBar(
        backgroundColor: palette.canvas,
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0,
        elevation: 0,
        toolbarHeight: 56,
        leadingWidth: 48,
        leading: IconButton(
          tooltip: '返回',
          onPressed: () => Navigator.maybePop(context),
          icon: Icon(LucideIcons.chevron_left, size: 22, color: palette.ink),
        ),
        titleSpacing: 0,
        title: Container(
          constraints: const BoxConstraints(minHeight: 40),
          margin: const EdgeInsets.only(right: homeGutter),
          decoration: BoxDecoration(
            color: palette.searchBar,
            borderRadius: BorderRadius.circular(20),
          ),
          child: TextField(
            key: const Key('search-input'),
            controller: _ctrl,
            autofocus: widget.initialQuery.trim().isEmpty,
            textInputAction: TextInputAction.search,
            onChanged: (_) => _onQueryChanged(),
            onSubmitted: (_) => _doSearch(),
            style: TextStyle(fontSize: 14, color: palette.ink),
            decoration: InputDecoration(
              isDense: true,
              hintText: _source != null
                  ? '在「${_source!.bookSourceName}」中搜索'
                  : '书名或作者',
              hintStyle: TextStyle(fontSize: 13.5, color: palette.muted),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 16,
                vertical: 10,
              ),
              border: InputBorder.none,
              enabledBorder: InputBorder.none,
              focusedBorder: InputBorder.none,
              suffixIconConstraints: const BoxConstraints(minWidth: 48),
              suffixIcon: ValueListenableBuilder<TextEditingValue>(
                valueListenable: _ctrl,
                builder: (context, value, _) => Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (value.text.isNotEmpty)
                      IconButton(
                        tooltip: '清空',
                        onPressed: () {
                          _ctrl.clear();
                          _onQueryChanged();
                        },
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints.tightFor(
                          width: 36,
                          height: 36,
                        ),
                        icon: Icon(
                          LucideIcons.x,
                          size: 16,
                          color: palette.muted,
                        ),
                      ),
                    TextButton(
                      onPressed: _source?.canSearchNovels == false
                          ? null
                          : _searching
                          ? _cancelSearch
                          : _doSearch,
                      style: TextButton.styleFrom(
                        foregroundColor: palette.accentText,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        minimumSize: const Size(48, 40),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      child: Text(
                        _searching ? '取消' : '搜索',
                        style: const TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
      body: content,
    );
  }

  Widget _searchContent(
    BuildContext context,
    HomePalette palette,
    List<AggregatedNovelSearchCandidateGroup> candidateGroups,
  ) => Column(
    children: [
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              if (!_embedded)
                SizedBox(
                  width: 130,
                  child: LegadoSearchScopeButton(
                    current: _source != null
                        ? 'source:${_source!.sourceId}'
                        : _group != null
                        ? 'group:$_group'
                        : 'all',
                    onSelected: _changeScope,
                    child: SizedBox(
                      height: 48,
                      child: Row(
                        children: [
                          Flexible(
                            child: Text(
                              _source?.bookSourceName ?? _group ?? '聚合搜索',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.titleSmall,
                            ),
                          ),
                          const Icon(Icons.arrow_drop_down),
                        ],
                      ),
                    ),
                  ),
                ),
              if (_embedded && widget.onPickScope != null)
                TextButton.icon(
                  onPressed: widget.onPickScope,
                  icon: const Icon(Icons.filter_list, size: 18),
                  label: const Text('搜索范围'),
                ),
              Tooltip(
                message: '只显示书名或作者完全匹配的结果',
                child: FilterChip(
                  key: const Key('novel-search-exact-only-mode'),
                  label: const Text('精确匹配'),
                  selected: _exactOnly,
                  onSelected: (value) => setState(() {
                    _pinnedOrder = null;
                    _exactOnly = value;
                  }),
                ),
              ),
              const SizedBox(width: 8),
              PopupMenuButton<_NovelSearchSort>(
                tooltip: '结果排序',
                initialValue: _sort,
                itemBuilder: (_) => [
                  for (final mode in _NovelSearchSort.values)
                    CheckedPopupMenuItem(
                      value: mode,
                      checked: mode == _sort,
                      child: Text(mode.label),
                    ),
                ],
                onSelected: (value) => setState(() {
                  _sort = value;
                  _pinnedOrder = null;
                  _sorted = null;
                }),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 12,
                  ),
                  child: Row(
                    children: [
                      Text(_sort.label),
                      const Icon(Icons.arrow_drop_down),
                    ],
                  ),
                ),
              ),
              if (_embedded)
                FilterChip(
                  label: const Text('简繁同搜'),
                  selected: _searchVariants,
                  onSelected: _searchPreferencesLoaded
                      ? _setSearchVariants
                      : null,
                ),
              if (_source == null)
                PopupMenuButton<int>(
                  tooltip: '搜索并发数',
                  icon: const Icon(Icons.tune, size: 21),
                  initialValue: _parallelism,
                  itemBuilder: (_) => [
                    for (final n in [1, 2, 4, 6])
                      CheckedPopupMenuItem(
                        value: n,
                        checked: n == _parallelism,
                        child: Text('同时搜索 $n 个来源'),
                      ),
                  ],
                  onSelected: (value) {
                    if (value == _parallelism) return;
                    setState(() => _parallelism = value);
                    // Keep an in-flight retry scoped to its failed sources.
                    // The new limit applies to the next search or retry.
                    if (_searching && _beforeRetry == null) {
                      unawaited(_doSearch());
                    }
                  },
                ),
            ],
          ),
        ),
      ),
      if (_embedded && (_resultKinds.length > 1 || _contentKind != null))
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(
            children: [
              ChoiceChip(
                label: const Text('全部类型'),
                selected: _contentKind == null,
                onSelected: (_) => setState(() {
                  _contentKind = null;
                  _pinnedOrder = null;
                }),
              ),
              for (final kind in _resultKinds)
                Padding(
                  padding: const EdgeInsets.only(left: 6),
                  child: ChoiceChip(
                    label: Text(_kindTitle(kind)),
                    selected: _contentKind == kind,
                    onSelected: (_) => setState(() {
                      _contentKind = kind;
                      _pinnedOrder = null;
                    }),
                  ),
                ),
            ],
          ),
        ),
      if (_total > 0)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
          child: Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            children: [
              InkWell(
                onTap: _sourceStatuses.isEmpty ? null : _showSourceProgress,
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Text(
                    '共 ${candidateGroups.length} 本  ·  ${_beforeRetry == null ? "" : "重试 "}$_completed/$_total 个来源${_failed == 0 ? "" : "  ·  失败 $_failed"}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              ),
              if (_sourceStatuses.isNotEmpty)
                TextButton(
                  onPressed: _showSourceProgress,
                  child: const Text('来源状态'),
                ),
              if (_embedded && _searching)
                TextButton.icon(
                  onPressed: _cancelSearch,
                  icon: const Icon(Icons.stop_circle_outlined, size: 18),
                  label: const Text('停止'),
                ),
            ],
          ),
        ),
      SizedBox(height: 3, child: _searching ? _progress(context) : null),
      if (!_searching && _failures.isNotEmpty)
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Wrap(
            spacing: 8,
            children: [
              TextButton.icon(
                onPressed: _showFailures,
                icon: const Icon(Icons.info_outline, size: 18),
                label: const Text('查看失败来源'),
              ),
              if (_failures.any((item) => item.target != null))
                TextButton.icon(
                  onPressed: () => _doSearch(retryAll: true),
                  icon: const Icon(Icons.refresh, size: 18),
                  label: const Text('仅重试失败项'),
                ),
            ],
          ),
        ),
      if (_embedded &&
          !_searching &&
          _hasSearched &&
          candidateGroups.isEmpty &&
          widget.onSearchAll != null &&
          widget.embeddedScope!.kind == SearchScopeKind.selection)
        Padding(
          padding: const EdgeInsets.all(8),
          child: TextButton.icon(
            onPressed: widget.onSearchAll,
            icon: const Icon(Icons.travel_explore),
            label: const Text('在全部来源中搜索'),
          ),
        ),
      Expanded(
        child: candidateGroups.isEmpty
            ? _emptyResults(context)
            : _resultList(
                candidateGroups,
                itemBuilder: (ctx, i) {
                  final group = candidateGroups[i];
                  final first = group.candidates.firstWhere(
                    (e) => ShelfStore.instance.containsItem(_shelfItemFor(e)),
                    orElse: () => group.candidates.first,
                  );
                  final compact =
                      group.candidates.length > 1 &&
                      (_embedded ||
                          group.candidates.every((e) => e.legadoBook != null));
                  final groupKey = group.key;
                  final expanded = _expanded.contains(groupKey);
                  final item = _shelfItemFor(first);
                  final cover = first.coverUrl.trim().isEmpty
                      ? group.coverUrl
                      : first.coverUrl;
                  final showCover =
                      cover.isNotEmpty ||
                      ShelfStore.instance.editedCoverOf(item) != null;
                  final intro =
                      (first.intro.trim().isEmpty ? group.intro : first.intro)
                          .trim()
                          .replaceAll(RegExp(r'[\r\n]+'), ' ');
                  // Borrow missing display metadata only. Opening a
                  // card still uses the selected edition's identity.
                  String summary(
                    String Function(AggregatedNovelSearchEntry) read,
                  ) {
                    final preferred = read(first).trim();
                    if (!compact || preferred.isNotEmpty) return preferred;
                    for (final entry in group.candidates) {
                      final value = read(entry).trim();
                      if (value.isNotEmpty) return value;
                    }
                    return '';
                  }

                  final words = summary((e) => e.legadoBook?.wordCount ?? '');
                  final category = summary((e) => e.category);
                  final latest = summary((e) => e.latestChapter);
                  final meta = [
                    if (group.author.isNotEmpty) group.author,
                    if (compact && category.isNotEmpty) category,
                    if (words.isNotEmpty) words,
                  ].join(' · ');
                  return Card(
                    key: ValueKey(groupKey),
                    margin: EdgeInsets.zero,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        InkWell(
                          onTap: () => _openResult(ctx, first),
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
                            child: Row(
                              children: [
                                if (showCover) ...[
                                  ShelfCoverImage(
                                    item: item.copyWith(cover: cover),
                                    width: 58,
                                    height: 80,
                                    radius: 6,
                                  ),
                                  const SizedBox(width: 12),
                                ],
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text.rich(
                                        _highlight(
                                          group.title,
                                          palette.accentText,
                                        ),
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: Theme.of(
                                          context,
                                        ).textTheme.titleMedium,
                                      ),
                                      if (meta.isNotEmpty) ...[
                                        const SizedBox(height: 2),
                                        Text.rich(
                                          _highlight(meta, palette.accentText),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: Theme.of(
                                            context,
                                          ).textTheme.bodySmall,
                                        ),
                                      ],
                                      if (intro.isNotEmpty)
                                        Text(
                                          intro,
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: Theme.of(
                                            context,
                                          ).textTheme.bodySmall,
                                        ),
                                      if (compact && latest.isNotEmpty)
                                        Text(
                                          latest,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        if (compact)
                          TextButton.icon(
                            icon: Icon(
                              expanded ? Icons.expand_less : Icons.expand_more,
                            ),
                            onPressed: () => setState(() {
                              if (!_expanded.remove(groupKey)) {
                                _expanded.add(groupKey);
                              }
                            }),
                            label: Text(
                              '${group.candidates.length} 个书源 · ${first.sourceLabel}${ShelfStore.instance.containsItem(item) ? " · 已在书架" : ""}',
                            ),
                          ),
                        if (!compact || expanded)
                          for (final entry in group.candidates)
                            _NovelSearchCandidateRow(
                              entry: entry,
                              exactField: entry.exactMatchField(_searchedQuery),
                              inShelf: ShelfStore.instance.containsItem(
                                _shelfItemFor(entry),
                              ),
                              onTap: () => _openResult(ctx, entry),
                              onPreview: entry.legadoBook == null
                                  ? null
                                  : () {
                                      final source = _listedSource(
                                        ctx,
                                        entry.legadoSource!,
                                        search: true,
                                      );
                                      if (source != null) {
                                        showNovelSearchPreview(
                                          ctx,
                                          source: source,
                                          book: entry.legadoBook!,
                                          service: widget.detailService,
                                        );
                                      }
                                    },
                              onDetails: entry.legadoBook == null
                                  ? null
                                  : () => _openResult(
                                      ctx,
                                      entry,
                                      detailsOnly: true,
                                    ),
                            ),
                      ],
                    ),
                  );
                },
              ),
      ),
    ],
  );
}

enum _NovelSearchSort {
  relevance('综合排序'),
  sources('来源数量'),
  response('响应速度'),
  title('书名排序');

  const _NovelSearchSort(this.label);
  final String label;
}

class _NovelSearchHistory extends StatefulWidget {
  const _NovelSearchHistory({
    required this.history,
    required this.onPick,
    required this.onRemove,
    required this.onClear,
  });

  final List<String> history;
  final ValueChanged<String> onPick;
  final ValueChanged<String> onRemove;
  final VoidCallback onClear;

  @override
  State<_NovelSearchHistory> createState() => _NovelSearchHistoryState();
}

class _NovelSearchHistoryState extends State<_NovelSearchHistory> {
  bool _expanded = false;
  bool _overflows = false;

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    return ListView(
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      padding: EdgeInsets.fromLTRB(
        16,
        4,
        16,
        16 + MediaQuery.paddingOf(context).bottom,
      ),
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '最近搜索',
                style: Theme.of(context).textTheme.titleSmall,
              ),
            ),
            if (widget.history.length > 1 && (_expanded || _overflows))
              IconButton(
                tooltip: _expanded ? '收起搜索历史' : '展开搜索历史',
                onPressed: () => setState(() => _expanded = !_expanded),
                icon: Icon(_expanded ? Icons.expand_less : Icons.expand_more),
              ),
            IconButton(
              tooltip: '清空最近搜索',
              onPressed: widget.onClear,
              icon: const Icon(Icons.delete_outline, size: 20),
            ),
          ],
        ),
        LayoutBuilder(
          builder: (context, constraints) {
            final chips = [
              for (final word in widget.history)
                Semantics(
                  onLongPressHint: '删除这条搜索记录',
                  child: Material(
                    color: palette.soft,
                    shape: const StadiumBorder(),
                    child: InkWell(
                      customBorder: const StadiumBorder(),
                      onTap: () => widget.onPick(word),
                      onLongPress: () => widget.onRemove(word),
                      child: Container(
                        constraints: BoxConstraints(
                          maxWidth: constraints.maxWidth,
                          minHeight: 44,
                        ),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 8,
                        ),
                        child: Center(
                          widthFactor: 1,
                          child: Text(
                            word,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ];
            if (_expanded) {
              return Wrap(spacing: 8, runSpacing: 6, children: chips);
            }
            return NotificationListener<ScrollMetricsNotification>(
              onNotification: (notification) {
                final overflow = notification.metrics.maxScrollExtent > 0;
                if (_overflows != overflow) {
                  setState(() => _overflows = overflow);
                }
                return false;
              },
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(spacing: 8, children: chips),
              ),
            );
          },
        ),
      ],
    );
  }
}

class _NovelSearchCandidateRow extends StatelessWidget {
  const _NovelSearchCandidateRow({
    required this.entry,
    required this.exactField,
    required this.inShelf,
    required this.onTap,
    this.onDetails,
    this.onPreview,
  });

  final AggregatedNovelSearchEntry entry;
  final AggregatedNovelExactMatchField? exactField;
  final bool inShelf;
  final VoidCallback onTap;
  final VoidCallback? onDetails;
  final VoidCallback? onPreview;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) => InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                _NovelSearchSourceBadge(
                  text: entry.sourceLabel,
                  maxWidth: (constraints.maxWidth - 32) * 0.66,
                ),
                if (exactField case final field?)
                  _NovelSearchExactBadge(field: field),
                if (inShelf) const _NovelSearchShelfBadge(),
                if (onPreview != null)
                  TextButton.icon(
                    onPressed: onPreview,
                    icon: const Icon(
                      Icons.chrome_reader_mode_outlined,
                      size: 16,
                    ),
                    label: const Text('试读'),
                  ),
                if (onDetails != null)
                  IconButton(
                    tooltip: '查看详情',
                    onPressed: onDetails,
                    icon: const Icon(Icons.info_outline, size: 18),
                  ),
              ],
            ),
            const SizedBox(height: 4),
            if (entry.category.isNotEmpty || entry.latestChapter.isNotEmpty)
              Text(
                [
                  if (entry.category.isNotEmpty) entry.category,
                  if (entry.latestChapter.isNotEmpty) entry.latestChapter,
                ].join(' · '),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            Text(
              '来源 ID：${entry.sourceId}  ·  条目 ID：${entry.candidateId}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      ),
    ),
  );
}

class _NovelSearchSourceBadge extends StatelessWidget {
  const _NovelSearchSourceBadge({required this.text, required this.maxWidth});

  final String text;
  final double maxWidth;

  @override
  Widget build(BuildContext context) => ConstrainedBox(
    constraints: BoxConstraints(maxWidth: maxWidth),
    child: DecoratedBox(
      key: ValueKey('novel-search-source-${text.hashCode}'),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.secondaryContainer,
        borderRadius: BorderRadius.circular(5),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
        child: Text(text, maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
    ),
  );
}

class _NovelSearchExactBadge extends StatelessWidget {
  const _NovelSearchExactBadge({required this.field});

  final AggregatedNovelExactMatchField field;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    key: const ValueKey('novel-search-exact-badge'),
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.primaryContainer,
      borderRadius: BorderRadius.circular(5),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
      child: Text(field.label, style: const TextStyle(fontSize: 10)),
    ),
  );
}

class _NovelSearchShelfBadge extends StatelessWidget {
  const _NovelSearchShelfBadge();

  @override
  Widget build(BuildContext context) => DecoratedBox(
    key: const ValueKey('novel-search-in-shelf-badge'),
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.tertiaryContainer,
      borderRadius: BorderRadius.circular(5),
    ),
    child: const Padding(
      padding: EdgeInsets.symmetric(horizontal: 5, vertical: 2),
      child: Text('已在书架', style: TextStyle(fontSize: 10)),
    ),
  );
}

/// A saved directory has reader IDs, not source URLs. Keep it read-only and
/// leave remote covers, reviews and chapter requests to the online details.
class LegadoOfflineDetailPage extends StatelessWidget {
  const LegadoOfflineDetailPage({
    super.key,
    required this.item,
    required this.book,
    required this.chapters,
    required this.reason,
  });

  final MediaItem item;
  final LegadoBookItem? book;
  final List<Chapter> chapters;
  final String reason;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final intro = item.intro.trim().isNotEmpty
        ? item.intro.trim()
        : book?.intro.trim() ?? '';
    final author = item.author.trim().isNotEmpty
        ? item.author.trim()
        : book?.author.trim() ?? '';
    return Scaffold(
      appBar: AppBar(
        title: Text(item.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
      body: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 840),
            child: ListView.builder(
              padding: const EdgeInsets.all(20),
              itemCount: chapters.length + 1,
              itemBuilder: (_, index) {
                if (index == 0) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '$reason。仅显示本机保存的信息，暂时无法查看书评。',
                        style: text.bodyMedium,
                      ),
                      const SizedBox(height: 20),
                      if (author.isNotEmpty)
                        Text(author, style: text.titleMedium),
                      const SizedBox(height: 8),
                      Text(
                        intro.isEmpty ? '暂无简介' : intro,
                        style: text.bodyLarge?.copyWith(height: 1.65),
                      ),
                      const SizedBox(height: 24),
                      Text(
                        chapters.isEmpty
                            ? '暂无离线目录'
                            : '目录 · ${chapters.length} 章',
                        style: text.titleMedium,
                      ),
                      const Divider(),
                    ],
                  );
                }
                final chapter = chapters[index - 1];
                final volume = chapter.volumeName.trim();
                return Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (volume.isNotEmpty &&
                          (index == 1 ||
                              volume != chapters[index - 2].volumeName.trim()))
                        Text(volume, style: text.titleSmall),
                      Text(chapter.title),
                      if (chapter.tag.isNotEmpty)
                        Text(chapter.tag, style: text.bodySmall),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

/// Book detail & paginated TOC page for a Legado book, wired directly into
/// main `ReaderPage`, `ShelfStore`, `LibraryStore` history, and chapter cache.
class LegadoBookDetailPage extends StatefulWidget {
  const LegadoBookDetailPage({
    super.key,
    required this.source,
    required this.book,
    this.autoOpenReader = false,
    this.fromDiscovery = false,
    this.requireInstalled = false,
    this.service,
  });

  final LegadoBookSource source;
  final LegadoBookItem book;
  final bool autoOpenReader;
  final bool fromDiscovery;
  final bool requireInstalled;
  final LegadoBookService? service;

  @override
  State<LegadoBookDetailPage> createState() => _LegadoBookDetailPageState();
}

class _LegadoBookDetailPageState extends State<LegadoBookDetailPage> {
  late LegadoBookItem _book;
  late LegadoBookSource _source;
  bool _requireInstalled = false;
  int _request = 0;
  int get _firstReadable => _chapters.indexWhere((c) => !c.isVolume);
  bool get _canCache =>
      _firstReadable >= 0 && LegadoCandidates.readable(_source);
  ShelfCoverDraft? _draftCover;
  bool _savingShelf = false;
  int _edition = 0;
  DateTime? _conflictAddedAt;

  bool get _shelfConflict =>
      _conflictAddedAt != null &&
      ShelfStore.instance
              .recordOf(LegadoReaderBridge.toShelfMediaItem(_source, _book))
              ?.addedAt ==
          _conflictAddedAt;

  void _resetEdition() {
    _edition++;
    _conflictAddedAt = null;
    _draftCover = null;
    _savingShelf = false;
    _loadingToc = false;
    _error = null;
  }

  @override
  void didUpdateWidget(covariant LegadoBookDetailPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.book.scopedBookId == widget.book.scopedBookId &&
        oldWidget.source.sourceId == widget.source.sourceId &&
        !LegadoCandidates.conflicts(oldWidget.book, widget.book)) {
      return;
    }
    _resetEdition();
    _refreshOnReturn = false;
    _requireInstalled = false;
    _source = widget.source;
    _book = widget.book;
    _chapters = const [];
    _resumeIndex = null;
    _load(discoveryTap: widget.fromDiscovery);
  }

  void _followSourceChange() {
    final event = LegadoSwitch.changed.value;
    if (event == null || event.oldId != _book.scopedBookId) return;
    _request++;
    final target = event.target;
    setState(() {
      // The original reader push completes at the first replacement. Further
      // switches still belong to that visit and must retain its return refresh.
      _resetEdition();
      _requireInstalled = true;
      _source = target.source;
      _book = target.book;
      _chapters = target.chapters;
      _resumeIndex = target.index;
    });
  }

  @override
  void dispose() {
    LegadoSwitch.changed.removeListener(_followSourceChange);
    ShelfStore.instance.listenable.removeListener(_discardSavedDraft);
    super.dispose();
  }

  List<LegadoChapterItem> _chapters = const [];
  bool _loadingToc = false;
  bool _openingExport = false;
  String? _error;
  int? _resumeIndex;

  @override
  void initState() {
    super.initState();
    _book = widget.book;
    _source = widget.source;
    LegadoSwitch.changed.addListener(_followSourceChange);
    ShelfStore.instance.listenable.addListener(_discardSavedDraft);
    _load(discoveryTap: widget.fromDiscovery);
  }

  static bool _canUseSavedDirectory(LegadoBookSource source, Object error) {
    if (error is LegadoHttpStatusError &&
        const {403, 407, 429, 451}.contains(error.statusCode)) {
      return false;
    }
    // A login script can reject a successful HTTP response by returning
    // invalid data. Never hide that failure behind a cached directory.
    return switch (classifyLegadoCheckError(error)) {
      LegadoCheckIssue.network => true,
      LegadoCheckIssue.rule => source.loginCheckJs.trim().isEmpty,
      _ => false,
    };
  }

  Future<void> _load({bool refresh = false, bool discoveryTap = false}) async {
    if (_loadingToc) return;
    final request = ++_request;
    setState(() {
      _loadingToc = true;
      _error = null;
    });
    try {
      final service = widget.service ?? LegadoBookService.instance;
      final initial = _book;
      // Some sources initialise variables or cookies in the detail rule.
      // Wait for that rule before requesting an uncached directory.
      final source = _source;
      final store = LegadoSourceStore.instance;
      // Allow a standalone preview, but never demote an installed source to
      // a preview when the user deletes it and retries this page.
      _requireInstalled =
          _requireInstalled ||
          widget.requireInstalled ||
          store.findByUrl(source.sourceId) != null;
      void checkSource() => LegadoReaderCatalogue.requireEnabled(
        source,
        allowUninstalled: !_requireInstalled,
      );
      Future<LegadoBookItem?> checkEdition(
        LegadoBookItem book, {
        bool resolved = false,
      }) async {
        final item = LegadoReaderBridge.toShelfMediaItem(source, book);
        try {
          return await LegadoReaderBridge.checkedShelfEdition(
            item,
            resolvingConflict: _shelfConflict,
            renamedFrom:
                resolved &&
                    source.ruleBookInfo?.canReName.trim().isNotEmpty == true
                ? initial
                : null,
          );
        } on LegadoShelfConflict {
          if (mounted && request == _request) {
            _conflictAddedAt = ShelfStore.instance.recordOf(item)?.addedAt;
          }
          rethrow;
        }
      }

      final result = await LegadoBookService.withSession(source, () async {
        if (!mounted || request != _request) return null;
        checkSource();
        LegadoBookItem info;
        List<LegadoChapterItem>? offline;
        try {
          info = await service.bookInfo(source, initial);
        } catch (error, stack) {
          if (!mounted || request != _request) return null;
          // A failed retry cannot disprove a conflict established by a
          // previous detail response, even if the list omits the author.
          if (refresh || _shelfConflict || initial.downloadOnly(source)) {
            rethrow;
          }
          checkSource();
          LegadoBookItem? saved;
          try {
            saved = await checkEdition(initial);
          } on LegadoShelfConflict {
            // Keep the actual site error visible alongside the shelf conflict.
            Error.throwWithStackTrace(error, stack);
          }
          if (!mounted || request != _request) return null;
          checkSource();
          if (!_canUseSavedDirectory(source, error)) rethrow;
          info = initial;
          // A search or discovery row may omit the separate directory URL,
          // author or latest chapter used to key the saved directory. Only
          // consult that edition's cache, never request an old address here.
          if (_requireInstalled && saved != null) {
            if (saved.sourceUrl != source.sourceId ||
                saved.downloadOnly(source)) {
              rethrow;
            }
            if (initial.tocUrl.trim().isEmpty) {
              final candidate = saved.copyWith(
                requestUrl: initial.requestUrl,
                ruleVariables: initial.ruleVariables,
              );
              offline = await service.cachedToc(source, candidate);
              if (offline != null && offline.isNotEmpty) info = candidate;
            }
          }
          // The shelf can retain a previous account's directory URL. If the
          // detail request failed, only the current login's cache is trusted.
          offline ??=
              initial.tocUrl.trim().isEmpty ||
                  source.needsBookInitialization ||
                  service.hasLoginDirectory(source)
              ? await service.cachedToc(source, initial)
              : await service.toc(source, initial);
          if (offline == null || offline.isEmpty) rethrow;
        }
        if (offline == null) await checkEdition(info, resolved: true);
        if (!mounted || request != _request) return null;
        checkSource();
        final downloadOnly = info.downloadOnly(source);
        final loaded = downloadOnly
            ? const <LegadoChapterItem>[]
            : refresh
            ? await service.refreshToc(source, info)
            : offline ?? await service.toc(source, info);
        if (refresh && !downloadOnly && !loaded.any((c) => !c.isVolume)) {
          throw StateError('未找到可读章节');
        }
        return (info, loaded, offline == null);
      });
      if (result == null || !mounted || request != _request) return;
      final (info, loaded, detailLoaded) = result;
      // Discovery only resumes a saved chapter on the first successful tap.
      // A retry or a cached directory after detail failure stays on this page.
      final preferences = BookOpenPreferences.instance;
      if (discoveryTap) await preferences.load();
      if (!mounted || request != _request) return;
      checkSource();
      final resumeDiscovery =
          discoveryTap &&
          detailLoaded &&
          preferences.directReaderFor(BookOpenEntry.discover) &&
          _draftCover == null &&
          !_savingShelf;
      setState(() {
        if (info.scopedBookId != _book.scopedBookId) _resetEdition();
        _conflictAddedAt = null;
        _book = info;
        _chapters = loaded;
        // A refreshed directory may be shorter or reorder existing chapters.
        _resumeIndex = null;
        _loadingToc = false;
      });
      if (info.downloadOnly(source)) return;
      if (!refresh &&
          (widget.autoOpenReader || resumeDiscovery) &&
          loaded.isNotEmpty) {
        await LegadoReaderBridge.openInMainReader(
          context,
          source: _source,
          book: info,
          chapters: loaded,
          service: service,
          resume: true,
          onToggleShelf: _resumeShelfAction(_source, info, _draftCover),
        );
        return;
      }
      // An incomplete listing must not overwrite the shelf's full metadata
      // or the origin needed for restoring chapter variables.
      if (detailLoaded) await LegadoReaderBridge.rememberBook(_source, info);
      final resumeIndex = await LegadoReaderBridge.savedChapterIndex(
        info.scopedBookId,
        loaded,
      );
      if (!mounted || request != _request) return;
      setState(() {
        _resumeIndex = resumeIndex;
      });
    } catch (e) {
      if (!mounted || request != _request) return;
      if (!refresh &&
          !_shelfConflict &&
          widget.autoOpenReader &&
          !_book.downloadOnly(_source)) {
        await LegadoReaderBridge.openOffline(
          context,
          LegadoReaderBridge.toShelfMediaItem(_source, _book),
        );
      }
      if (!mounted || request != _request) return;
      setState(() {
        _error = novelSourceError(e);
        _loadingToc = false;
      });
    }
  }

  void _discardSavedDraft() {
    if (_draftCover != null && LegadoReaderBridge.isInShelf(_source, _book)) {
      setState(() => _draftCover = null);
    }
  }

  Future<void> _changeShelf({bool editCover = false}) async {
    if (_savingShelf) return;
    final edition = _edition;
    bool current() => mounted && _edition == edition;
    setState(() => _savingShelf = true);
    try {
      if (_shelfConflict) throw const LegadoShelfConflict();
      if (_loadingToc && LegadoReaderBridge.isInShelf(_source, _book)) {
        throw const FormatException('正在核对书架版本，请稍后再试');
      }
      if (editCover) {
        final book = _book;
        final item = LegadoReaderBridge.toShelfMediaItem(_source, book);
        final record = ShelfStore.instance.recordOf(item);
        if (record != null) {
          await LegadoReaderBridge.checkedShelfEdition(item);
          if (!mounted || _edition != edition) return;
        }
        final draft = await showShelfCoverEditor(
          context,
          item: item,
          saved: record,
          draft: _draftCover,
          browseCovers: (context) =>
              showLegadoCoverPicker(context, book: book, item: item),
        );
        if (!current() || draft == null) return;
        if (_shelfConflict) throw const LegadoShelfConflict();
        if (record == null) {
          if (ShelfStore.instance.containsItem(item)) {
            throw const FormatException('书架记录已变化，请重新操作');
          }
          setState(() => _draftCover = draft.custom ? draft : null);
          return;
        }
        await LegadoReaderBridge.saveShelfCover(
          LegadoReaderBridge.toShelfMediaItem(_source, _book),
          draft,
          original: record,
          stillCurrent: () => current() && !_shelfConflict && !_loadingToc,
        );
      } else {
        final added = await LegadoReaderBridge.toggleShelf(
          _source,
          _book,
          draft: _draftCover,
          stillCurrent: current,
        );
        if (!mounted || _edition != edition) return;
        unawaited(
          _sourceEvent(
            added ? LegadoBookEvent.addBookShelf : LegadoBookEvent.delBookShelf,
          ),
        );
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(added ? '已加入书架，可缓存章节供离线阅读' : '已移出书架')),
        );
      }
    } catch (error) {
      if (!mounted || _edition != edition) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(error is FormatException ? error.message : '保存失败，请重试'),
        ),
      );
    } finally {
      if (current()) setState(() => _savingShelf = false);
    }
  }

  void _openCache() {
    showLegadoCacheSheet(
      context,
      source: _source,
      book: _book,
      chapters: _chapters,
      currentIndex: _resumeIndex ?? _firstReadable,
      service: widget.service,
    );
  }

  Future<void> _openReviews() async {
    final service = widget.service ?? LegadoBookService.instance;
    final source = _source;
    final book = _book;
    final allowUninstalled = !_requireInstalled;
    void checkSource() => LegadoReaderCatalogue.requireEnabled(
      source,
      allowUninstalled: allowUninstalled,
    );
    await showDetailReviewsSheet(
      context,
      bookId: book.scopedBookId,
      title: book.name,
      initialComments: const BookCommentPage(hasMore: true),
      loader: (offset) async {
        checkSource();
        final page = await service.bookReviews(
          source,
          book,
          cursor: offset == 0 ? null : '$offset',
        );
        checkSource();
        return page;
      },
    );
  }

  bool _refreshOnReturn = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Replacing a reader completes its original push before the user returns.
    // Wait for this detail route to be visible to read the final position.
    if (_refreshOnReturn && ModalRoute.isCurrentOf(context) == true) {
      _refreshOnReturn = false;
      unawaited(_refreshProgress());
    }
  }

  // Auto-resume replaces this route. Its reader must own the pending image
  // without retaining the disposed detail state or reusing it after removal.
  static Future<bool> Function()? _resumeShelfAction(
    LegadoBookSource source,
    LegadoBookItem book,
    ShelfCoverDraft? draft,
  ) {
    if (draft == null) return null;
    var saving = false;
    return () async {
      if (saving) throw const FormatException('正在保存书架，请稍候');
      saving = true;
      try {
        return await LegadoReaderBridge.toggleShelf(source, book, draft: draft);
      } finally {
        saving = false;
        if (LegadoReaderBridge.isInShelf(source, book)) draft = null;
      }
    };
  }

  // Commit the pending image with the reader's shelf write. A listener
  // cannot distinguish that action from a sync or an external edit.
  Future<bool> Function()? get _readerShelfAction {
    if (_draftCover == null) return null;
    final edition = _edition;
    bool current() => mounted && edition == _edition;
    return () async {
      if (!current() || _savingShelf) {
        throw const FormatException('书架记录已变化，请重新操作');
      }
      setState(() => _savingShelf = true);
      try {
        return await LegadoReaderBridge.toggleShelf(
          _source,
          _book,
          draft: _draftCover,
          stillCurrent: current,
        );
      } finally {
        if (current()) setState(() => _savingShelf = false);
      }
    };
  }

  Future<void> _openChapter(int index) async {
    final chapter = _chapters[index];
    if (chapter.requiresPurchase) {
      final page = chapter.accessPage(_source);
      final edition = _edition;
      final open = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('VIP 章节'),
          scrollable: true,
          content: Text(
            '《${chapter.title}》尚未确认已购。'
            '${page == null ? '请在原站确认权限。' : '可在浏览器打开 ${page.host} 确认权限。'}'
            '应用不会自动购买，确认后请刷新目录。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消'),
            ),
            if (page != null)
              FilledButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                child: const Text('前往原站'),
              ),
          ],
        ),
      );
      if (mounted && open == true && page != null && edition == _edition) {
        await launchExternalUrl(context, page.toString());
      }
      return;
    }
    await LegadoReaderBridge.openInMainReader(
      context,
      source: _source,
      book: _book,
      chapters: _chapters,
      startIndex: index,
      service: widget.service,
      onToggleShelf: _readerShelfAction,
    );
    if (!mounted) return;
    if (ModalRoute.isCurrentOf(context) == false) {
      _refreshOnReturn = true;
      return;
    }
    await _refreshProgress();
  }

  Future<void> _refreshProgress() async {
    final request = _request;
    final resumeIndex = await LegadoReaderBridge.savedChapterIndex(
      _book.scopedBookId,
      _chapters,
    );
    if (!mounted || request != _request) return;
    setState(() {
      _resumeIndex = resumeIndex;
    });
  }

  void _switchSource() {
    showLegadoSwitchSheet(
      context,
      source: _source,
      book: _book,
      service: widget.service,
      currentToc: _chapters.isEmpty ? null : _chapters,
      currentChapter: _resumeIndex == null
          ? null
          : Chapter(
              itemId: _chapters[_resumeIndex!].chapterId,
              title: _chapters[_resumeIndex!].title,
              volumeName: '',
            ),
    );
  }

  Future<void> _sourceEvent(LegadoBookEvent event) async {
    final edition = _edition;
    final script = LegadoLocalScript.forBook(_book.scopedBookId);
    if (script == null) return;
    final message = await script.dispatch(
      event,
      title: _book.name,
      author: _book.author,
    );
    if (message == null || !mounted || edition != _edition) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('书源提示：$message')));
  }

  Widget _actions() {
    return Wrap(
      spacing: 8,
      runSpacing: 6,
      children: [
        if (_book.downloadUrls.isNotEmpty)
          FilledButton.icon(
            key: const Key('legado-file-download'),
            onPressed: () =>
                showLegadoFileDownload(context, source: _source, book: _book),
            icon: const Icon(Icons.download_outlined),
            label: const Text('下载电子书'),
          ),
        if (_firstReadable >= 0)
          FilledButton.icon(
            onPressed: () => _openChapter(_resumeIndex ?? _firstReadable),
            icon: const Icon(Icons.menu_book),
            label: Text(
              _resumeIndex == null
                  ? '开始阅读'
                  : '继续阅读 · 第${_chapters.take(_resumeIndex! + 1).where((c) => !c.isVolume).length}章',
            ),
          ),
        if (!_book.downloadOnly(_source))
          ValueListenableBuilder<int>(
            valueListenable: ShelfStore.instance.listenable,
            builder: (context, _, _) {
              final saved = LegadoReaderBridge.isInShelf(_source, _book);
              final conflict = _shelfConflict;
              return OutlinedButton.icon(
                onPressed: _savingShelf ? null : _changeShelf,
                icon: Icon(
                  conflict
                      ? Icons.info_outline
                      : saved
                      ? Icons.bookmark
                      : Icons.bookmark_border,
                ),
                label: Text(
                  conflict
                      ? '书架版本不同'
                      : saved
                      ? '已在书架'
                      : '加入书架',
                ),
              );
            },
          ),
        if (LegadoLocalScript.forBook(_book.scopedBookId)?.hasButton ?? false)
          OutlinedButton.icon(
            key: const Key('legado-detail-source-button'),
            onPressed: () => _sourceEvent(LegadoBookEvent.clickCustomButton),
            onLongPress: () =>
                _sourceEvent(LegadoBookEvent.longClickCustomButton),
            icon: const Icon(Icons.extension_outlined),
            label: const Text('书源操作'),
          ),
        if (_source.ruleComment?.hasReviews ?? false)
          OutlinedButton.icon(
            key: const Key('legado_detail_reviews'),
            onPressed: _openReviews,
            icon: const Icon(Icons.chat_bubble_outline),
            label: const Text('书评'),
          ),
        if (_firstReadable >= 0)
          OutlinedButton.icon(
            key: const Key('detail_action_export'),
            onPressed: _openingExport
                ? null
                : () async {
                    setState(() => _openingExport = true);
                    try {
                      await LegadoReaderBridge.rememberBook(_source, _book);
                      if (!mounted) return;
                      await showBookExportFlow(
                        context,
                        item: LegadoReaderBridge.toShelfMediaItem(
                          _source,
                          _book,
                        ),
                        authorOverride: _book.author,
                        coverOverride: _book.coverUrl,
                        initialChapters: LegadoReaderBridge.readerChaptersOf(
                          _chapters,
                        ),
                      );
                    } finally {
                      if (mounted) {
                        setState(() => _openingExport = false);
                      }
                    }
                  },
            icon: const Icon(LucideIcons.hard_drive_download, size: 16),
            label: const Text('导出'),
          ),
      ],
    );
  }

  Widget _metadata(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final size = MediaQuery.sizeOf(context);
    final coverWidth = size.width < 360 ? 92.0 : 116.0;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _detailCover(coverWidth),
        const SizedBox(width: 16),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(_book.name, style: text.titleLarge),
              const SizedBox(height: 8),
              if (_book.author.isNotEmpty)
                Text(_book.author, style: text.titleSmall),
              if (_book.kind.isNotEmpty || _book.wordCount.isNotEmpty)
                Text(
                  [
                    if (_book.kind.isNotEmpty) _book.kind,
                    if (_book.wordCount.isNotEmpty) _book.wordCount,
                  ].join(' · '),
                  style: text.bodySmall,
                ),
              const SizedBox(height: 8),
              Text('书源：${_source.bookSourceName}', style: text.bodySmall),
              if (_draftCover != null) Text('加入书架后保存封面', style: text.bodySmall),
            ],
          ),
        ),
      ],
    );
  }

  Widget _detailCover(double width) {
    final height = width * 1.4;
    final draft = _draftCover;
    final item = LegadoReaderBridge.toShelfMediaItem(_source, _book);
    return Tooltip(
      message: '编辑封面',
      child: InkWell(
        key: const Key('legado-detail-cover'),
        borderRadius: BorderRadius.circular(10),
        onTap: _savingShelf ? null : () => _changeShelf(editCover: true),
        child: Stack(
          children: [
            if (draft?.picked case final image?)
              ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: Image.memory(
                  image.bytes,
                  width: width,
                  height: height,
                  fit: BoxFit.cover,
                ),
              )
            else
              ValueListenableBuilder<int>(
                key: ValueKey(item.id),
                valueListenable: ShelfStore.instance.listenable,
                builder: (context, _, _) => ShelfCoverImage(
                  item: draft == null ? item : item.copyWith(cover: draft.link),
                  editingCover: draft != null || _shelfConflict || _loadingToc,
                  width: width,
                  height: height,
                  radius: 10,
                ),
              ),
            const PositionedDirectional(
              top: 5,
              end: 5,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: Colors.black54,
                ),
                child: Padding(
                  padding: EdgeInsets.all(5),
                  child: Icon(
                    Icons.edit_outlined,
                    size: 14,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _emptyDirectory() {
    if (_loadingToc) return const Center(child: Text('正在加载目录…'));
    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        Text(
          _error != null
              ? '加载详情与目录失败：$_error'
              : _book.downloadOnly(_source)
              ? '本书提供文件下载。请从简介页下载，导入后可在本地书架查看目录。'
              : '暂无可读章节',
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 12),
        Center(
          child: FilledButton.tonal(
            onPressed: () => _load(refresh: _error == null),
            child: const Text('重试'),
          ),
        ),
      ],
    );
  }

  Widget _intro(BuildContext context) {
    final current = _resumeIndex ?? _firstReadable;
    final last = _chapters.lastIndexWhere((chapter) => !chapter.isVolume);
    final latest = last < 0 ? _book.lastChapter : _chapters[last].title;
    final count = _chapters.where((chapter) => !chapter.isVolume).length;
    final text = Theme.of(context).textTheme;
    return ListView(
      key: PageStorageKey('legado-intro-${_book.scopedBookId}'),
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 36),
      children: [
        _metadata(context),
        const SizedBox(height: 16),
        _actions(),
        if (_canCache)
          _DetailCacheStatus(bookId: _book.scopedBookId, onPressed: _openCache),
        const SizedBox(height: 12),
        Card.filled(
          margin: EdgeInsets.zero,
          clipBehavior: Clip.antiAlias,
          child: ListTile(
            title: Text(
              count > 0
                  ? '目录 · 共 $count 章'
                  : _loadingToc
                  ? '目录加载中…'
                  : _book.downloadOnly(_source)
                  ? _book.downloadUrls.isEmpty
                        ? '文件型书籍，暂无可用下载地址'
                        : '文件型书籍，下载后可在本地书架阅读'
                  : _error == null
                  ? '暂无可读章节'
                  : '加载目录失败',
            ),
            subtitle: current < 0
                ? _error == null
                      ? null
                      : Semantics(liveRegion: true, child: Text(_error!))
                : Text(
                    _chapters[current].title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => DefaultTabController.of(context).animateTo(1),
          ),
        ),
        if (latest.isNotEmpty && last != current) ...[
          const SizedBox(height: 10),
          Text('最新章节 · $latest', style: text.bodySmall),
        ],
        const SizedBox(height: 20),
        Text(
          _book.intro.trim().isEmpty ? '暂无简介' : _book.intro.trim(),
          style: text.bodyLarge?.copyWith(height: 1.65),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final compact =
        MediaQuery.sizeOf(context).width < 360 ||
        MediaQuery.textScalerOf(context).scale(14) > 18;
    final readable = _firstReadable >= 0;
    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: AppBar(
          title: Text(_book.name, maxLines: 1, overflow: TextOverflow.ellipsis),
          actions: [
            if (compact)
              IconButton(
                key: const Key('legado-detail-switch'),
                tooltip: '换源',
                icon: const Icon(Icons.swap_horiz),
                onPressed: _switchSource,
              )
            else
              TextButton.icon(
                key: const Key('legado-detail-switch'),
                icon: const Icon(Icons.swap_horiz),
                label: const Text('换源'),
                onPressed: _switchSource,
              ),
            if (_canCache)
              _DetailCacheButton(
                bookId: _book.scopedBookId,
                onPressed: _openCache,
              ),
            IconButton(
              tooltip: '刷新目录',
              icon: const Icon(Icons.refresh),
              onPressed: _loadingToc ? null : () => _load(refresh: true),
            ),
          ],
          bottom: const TabBar(
            tabs: [
              Tab(text: '简介'),
              Tab(text: '目录'),
            ],
          ),
        ),
        body: SafeArea(
          top: false,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 840),
              child: Column(
                children: [
                  if (_loadingToc)
                    const LinearProgressIndicator(semanticsLabel: '正在加载目录')
                  else if (_error != null && readable)
                    Material(
                      color: Theme.of(context).colorScheme.errorContainer,
                      child: Padding(
                        padding: const EdgeInsetsDirectional.only(
                          start: 16,
                          end: 4,
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Semantics(
                                liveRegion: true,
                                child: Text(
                                  '目录刷新失败，已保留原目录。$_error',
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context).textTheme.bodySmall
                                      ?.copyWith(
                                        color: Theme.of(
                                          context,
                                        ).colorScheme.onErrorContainer,
                                      ),
                                ),
                              ),
                            ),
                            TextButton(
                              onPressed: () => _load(refresh: true),
                              child: const Text('重试'),
                            ),
                          ],
                        ),
                      ),
                    ),
                  Expanded(
                    child: TabBarView(
                      children: [
                        Builder(builder: _intro),
                        if (!readable)
                          _emptyDirectory()
                        else
                          LegadoBookDirectory(
                            key: ValueKey(_book.scopedBookId),
                            bookId: _book.scopedBookId,
                            chapters: _chapters,
                            currentIndex: _resumeIndex,
                            onSelected: _openChapter,
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Open the cache panel for the exact failed chapters and its retry controls.
class _DetailCacheStatus extends StatelessWidget {
  const _DetailCacheStatus({required this.bookId, required this.onPressed});

  final String bookId;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
    valueListenable: WholeBookDownload.changes,
    builder: (context, _, _) {
      final task = WholeBookDownload.taskForBook(bookId)?.value;
      if (task == null ||
          !(task.running || task.paused || task.failed || task.incomplete)) {
        return const SizedBox.shrink();
      }
      final problem = task.failed || task.incomplete;
      final colors = Theme.of(context).colorScheme;
      final count = '${task.completed}/${task.total} 章';
      final label = problem
          ? task.message ?? task.errorReason ?? '缓存未完成'
          : '${task.paused ? '缓存已暂停' : '缓存中'} · $count';
      return Padding(
        padding: const EdgeInsets.only(top: 12),
        child: Card.filled(
          key: const Key('legado-detail-cache-status'),
          margin: EdgeInsets.zero,
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onPressed,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    label,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: problem ? colors.error : colors.onSurface,
                    ),
                  ),
                  const SizedBox(height: 8),
                  if (problem)
                    Text('查看详情并重试', style: TextStyle(color: colors.primary))
                  else
                    LinearProgressIndicator(
                      value: task.fraction,
                      semanticsLabel: label,
                      borderRadius: BorderRadius.circular(4),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );
}

/// Show only this edition's task. A completed batch may cover a small range,
/// so it must not be advertised as a fully downloaded book.
class _DetailCacheButton extends StatelessWidget {
  const _DetailCacheButton({required this.bookId, required this.onPressed});

  final String bookId;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
    valueListenable: WholeBookDownload.changes,
    builder: (context, _, _) {
      final task = WholeBookDownload.taskForBook(bookId)?.value;
      final colors = Theme.of(context).colorScheme;
      final (label, icon) = switch (task?.status) {
        ChapterDownloadStatus.downloading => (
          '缓存中 · ${task!.completed}/${task.total} 章',
          Icons.downloading,
        ),
        ChapterDownloadStatus.paused => (
          '缓存已暂停 · ${task!.completed}/${task.total} 章',
          Icons.pause_circle_outline,
        ),
        ChapterDownloadStatus.failed => ('缓存失败，查看详情', Icons.error_outline),
        ChapterDownloadStatus.incomplete => (
          '缓存不完整，查看详情',
          Icons.warning_amber_rounded,
        ),
        _ => ('缓存章节', Icons.download_outlined),
      };
      return IconButton(
        tooltip: label,
        color: task?.running == true
            ? colors.primary
            : task?.failed == true || task?.incomplete == true
            ? colors.error
            : null,
        icon: Icon(icon),
        onPressed: onPressed,
      );
    },
  );
}
