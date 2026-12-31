part of 'legado_book_pages.dart';

/// Each view uses channels provided by the source, without built-in rank data.
enum LegadoDiscoveryView { home, categories, rankings }

typedef LegadoExploreLoader =
    Future<List<LegadoBookItem>> Function(LegadoBookSource source, String url);

bool _isRankChannel(LegadoExploreChannel channel) => RegExp(
  r'排行榜|榜单|排行|'
  r'(?:新书|热门|热读|热销|热搜|人气|畅销|完本|完结|月票|推荐|收藏|点击|'
  r'更新|好评|评分|口碑|巅峰|飙升|潜力|原创|总|周|月|年|日|男生|女生|'
  r'玄幻|仙侠|武侠|都市|言情|历史|军事|游戏|科幻|悬疑|短篇|免费|连载|'
  r'阅读|收听|打赏|销量|作品|综合|分类|新作|热度|投票|年度|新锐)榜(?:$|[\s·（(])|'
  r'\brank(?:ing)?s?\b|\btop(?:\s*\d+)?\b',
  caseSensitive: false,
).hasMatch(channel.title);

class LegadoSourceDiscoveryPage extends StatefulWidget {
  const LegadoSourceDiscoveryPage({
    super.key,
    required this.source,
    this.view = LegadoDiscoveryView.home,
    this.exploreLoader,
    this.exploreService,
    this.detailService,
  });

  final LegadoBookSource source;
  final LegadoDiscoveryView view;
  final LegadoExploreLoader? exploreLoader;
  final LegadoBookService? exploreService;
  final LegadoBookService? detailService;

  @override
  State<LegadoSourceDiscoveryPage> createState() => _DiscoveryPageState();
}

class _DiscoveryPageState extends State<LegadoSourceDiscoveryPage> {
  final store = LegadoSourceStore.instance;
  // Standalone previews need not be the selected home source.
  late final bool _followHome =
      store.activeSource?.sourceId == widget.source.sourceId;

  @override
  Widget build(BuildContext context) {
    if (!_followHome) return _page(context, widget.source);
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final current = ModalRoute.isCurrentOf(context) == true;
        final source = store.activeSource;
        if (source != null) return _page(context, source);
        // A built-in or plugin source has its own discovery routes. Unwind
        // only visible Legado pages, never a picker or manager above them.
        if (current) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (context.mounted &&
                ModalRoute.isCurrentOf(context) == true &&
                store.activeSource == null) {
              Navigator.maybePop(context);
            }
          });
        }
        return const SizedBox.shrink();
      },
    );
  }

  Widget _page(BuildContext context, LegadoBookSource source) => Scaffold(
    backgroundColor: HomePalette.of(context).canvas,
    appBar: AppBar(
      title: Text(
        '${source.bookSourceName} · ${switch (widget.view) {
          LegadoDiscoveryView.home => '发现',
          LegadoDiscoveryView.categories => '分类',
          LegadoDiscoveryView.rankings => '榜单',
        }}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
    ),
    body: ThemeBackdrop(
      child: SafeArea(
        top: false,
        bottom: false,
        child: LegadoSourceHomeBody(
          source: source,
          view: widget.view,
          hasHomeToolbar: true,
          exploreLoader: widget.exploreLoader,
          exploreService: widget.exploreService,
          detailService: widget.detailService,
        ),
      ),
    ),
  );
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
    this.view = LegadoDiscoveryView.home,
    this.hasHomeToolbar = false,
  });

  final LegadoExploreLoader? exploreLoader;

  final LegadoBookSource source;
  final LegadoBookService? exploreService;
  final LegadoBookService? detailService;
  final LegadoDiscoveryView view;
  final bool hasHomeToolbar;

  @override
  State<LegadoSourceHomeBody> createState() => _LegadoSourceHomeBodyState();
}

class _LegadoSourceHomeBodyState extends State<LegadoSourceHomeBody> {
  LegadoBookService get _service =>
      widget.exploreService ?? LegadoBookService.instance;
  List<LegadoExploreChannel> _channels = const [];
  List<LegadoExploreChannel> _allChannels = const [];
  final Map<(int, String, String), GlobalKey> _channelKeys = {};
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
        previous.ruleSearch != source.ruleSearch ||
        oldWidget.view != widget.view) {
      _initExplore();
    }
  }

  Future<void> _initExplore() async {
    final request = ++_request;
    // Verification or a same-address edit can replace the channel list.
    // Never show a previous channel's content under new rules.
    setState(() {
      _channels = const [];
      _allChannels = const [];
      _channelKeys.clear();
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
      _allChannels = ch;
      _channels = _channelsForView(ch);
      _filters = filters;
      if (_channels.isEmpty) {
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

  List<LegadoExploreChannel> _channelsForView(
    List<LegadoExploreChannel> channels,
  ) => switch (widget.view) {
    LegadoDiscoveryView.home => channels,
    LegadoDiscoveryView.categories =>
      channels.where((channel) => !_isRankChannel(channel)).toList(),
    LegadoDiscoveryView.rankings => channels.where(_isRankChannel).toList(),
  };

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
    WidgetsBinding.instance.addPostFrameCallback((_) => _revealChannel());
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

  void _revealChannel() {
    if (!mounted || _selectedChannel >= _channels.length) return;
    final channel = _channels[_selectedChannel];
    final key = _channelKeys[(_selectedChannel, channel.title, channel.url)];
    final target = key?.currentContext;
    final object = target?.findRenderObject();
    if (target == null || object == null) return;
    final scroll = Scrollable.maybeOf(target, axis: Axis.horizontal);
    scroll?.position.ensureVisible(
      object,
      alignment: .5,
      duration: Duration.zero,
    );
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
      final allUpdated = await _service.parseExploreChannels(
        widget.source,
        infoMap: selection.values,
        actions: selection.actions,
      );
      if (!mounted || request != _request) return;
      final updated = _channelsForView(allUpdated);
      if (updated.isEmpty) throw StateError('筛选后没有可用频道');
      final same = updated.indexWhere(
        (channel) => channel.title == current.title,
      );
      final index = same < 0 ? 0 : same;
      final books = await _fetch(updated[index], 1, selection.values);
      if (!mounted || request != _request) return;
      setState(() {
        _channels = updated;
        _allChannels = allUpdated;
        _channelKeys.clear();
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
          if (_books.isNotEmpty)
            SliverToBoxAdapter(
              child: HomeSectionLabel(
                code: switch (widget.view) {
                  LegadoDiscoveryView.home => 'DISCOVERY',
                  LegadoDiscoveryView.categories => 'CATEGORIES',
                  LegadoDiscoveryView.rankings => 'RANKINGS',
                },
                title: switch (widget.view) {
                  LegadoDiscoveryView.home => '频道书籍',
                  LegadoDiscoveryView.categories => '分类书籍',
                  LegadoDiscoveryView.rankings => '榜单书籍',
                },
                action: Text(
                  '${_books.length} 本',
                  style: TextStyle(
                    color: HomePalette.of(context).muted,
                    fontSize: 12,
                  ),
                ),
                topPadding: 12,
              ),
            ),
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
    final palette = HomePalette.of(context);
    void select(int index) {
      if (!mounted || !identical(channels, _channels)) return;
      if (_loading && _selectedChannel == index) return;
      _loadChannel(index);
    }

    return Material(
      color: palette.canvas,
      child: Row(
        children: [
          Expanded(
            child: HomeTabBar(
              key: ObjectKey(channels),
              selectedIndex: _selectedChannel,
              onSelect: select,
              categories: [
                for (final channel in channels) HomeCategory(channel.title),
              ],
              tabKeys: [
                for (final (index, channel) in channels.indexed)
                  _channelKeys.putIfAbsent((
                    index,
                    channel.title,
                    channel.url,
                  ), () => GlobalKey()),
              ],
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

  void _searchSource() => Navigator.push(
    context,
    MaterialPageRoute<void>(
      builder: (_) => SearchPage.forLegado(source: widget.source),
    ),
  );

  void _searchAll() => Navigator.push(
    context,
    MaterialPageRoute<void>(
      builder: (_) => const SearchPage(initialScope: SearchScope.all()),
    ),
  );

  void _openView(LegadoDiscoveryView view) => Navigator.push(
    context,
    MaterialPageRoute<void>(
      builder: (_) => LegadoSourceDiscoveryPage(
        source: widget.source,
        view: view,
        exploreLoader: widget.exploreLoader,
        exploreService: widget.exploreService,
        detailService: widget.detailService,
      ),
    ),
  );

  Future<void> _verify() async {
    final src = widget.source;
    try {
      await LegadoWebViewClient.fetch(
        source: src,
        url: src.bookSourceUrl,
        title: '${src.bookSourceName} · 网页验证',
        interactive: true,
      );
      if (!mounted || widget.source != src) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('「${src.bookSourceName}」WebView 验证与独立 Cookie 已同步'),
        ),
      );
      if (src.supportsExplore) _initExplore();
    } catch (error) {
      if (!mounted || widget.source != src) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('$error')));
    }
  }

  Widget _sourceMenu() => PopupMenuButton<String>(
    tooltip: '发现页操作',
    onSelected: (value) {
      switch (value) {
        case 'source':
          showBookSourceSwitcherSheet(context);
          return;
        case 'verify':
          _verify();
          return;
        case 'manager':
          Navigator.push(
            context,
            MaterialPageRoute<void>(
              builder: (_) => const LegadoSourceManagerPage(),
            ),
          );
          return;
        case 'categories':
          _openView(LegadoDiscoveryView.categories);
          return;
        case 'rankings':
          _openView(LegadoDiscoveryView.rankings);
          return;
      }
    },
    itemBuilder: (_) => [
      if (widget.source.supportsExplore &&
          widget.view != LegadoDiscoveryView.categories)
        const PopupMenuItem(value: 'categories', child: Text('发现分类')),
      if (widget.source.supportsExplore &&
          widget.view != LegadoDiscoveryView.rankings)
        const PopupMenuItem(value: 'rankings', child: Text('书源榜单')),
      const PopupMenuItem(value: 'source', child: Text('切换书源')),
      const PopupMenuItem(value: 'verify', child: Text('WebView 验证')),
      const PopupMenuItem(value: 'manager', child: Text('书源管理')),
    ],
  );

  Widget _header(BuildContext context, LegadoBookSource src) {
    final palette = HomePalette.of(context);
    final check = LegadoSourceStore.instance.checkResultOf(src.sourceId);
    final section = switch (widget.view) {
      LegadoDiscoveryView.home => null,
      LegadoDiscoveryView.categories => '按书源原有发现频道浏览',
      LegadoDiscoveryView.rankings => '仅展示名称明确标注为榜单的发现频道',
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(homeGutter, 4, homeGutter, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!widget.hasHomeToolbar)
            Row(
              children: [
                Expanded(
                  child: Text(
                    src.bookSourceName,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: palette.ink,
                      fontWeight: FontWeight.w700,
                      fontSize: 18,
                    ),
                  ),
                ),
                _sourceMenu(),
              ],
            ),
          if (section != null)
            Padding(
              padding: const EdgeInsets.only(top: 4, bottom: 4),
              child: Text(
                section,
                style: TextStyle(
                  color: palette.muted,
                  fontSize: 12,
                  height: 1.5,
                ),
              ),
            ),
          Row(
            children: [
              Expanded(
                child: Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    if (src.supportsSearch &&
                        (src.supportsExplore &&
                            (_loading ||
                                _channels.isNotEmpty ||
                                _error != null)))
                      TextButton.icon(
                        onPressed: _searchSource,
                        icon: const Icon(Icons.search, size: 18),
                        label: const Text('搜索本书源'),
                      ),
                    TextButton.icon(
                      onPressed: _searchAll,
                      icon: const Icon(Icons.manage_search, size: 18),
                      label: const Text('聚合搜索'),
                    ),
                  ],
                ),
              ),
              if (widget.hasHomeToolbar) _sourceMenu(),
            ],
          ),
          if (check != null && check.canRetry)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    check.failed ? Icons.warning_amber : Icons.info_outline,
                    color: Theme.of(context).colorScheme.error,
                    size: 18,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      check.failed
                          ? '该书源最近校验失效（${check.stage}）：${check.message}'
                          : '${check.issue!.label}（${check.stage}）：${check.message}',
                      style: TextStyle(
                        color: palette.muted,
                        fontSize: 12,
                        height: 1.5,
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _status(BuildContext context, LegadoBookSource src) {
    final cs = Theme.of(context).colorScheme;
    if (_allChannels.isNotEmpty &&
        _channels.isEmpty &&
        !_loading &&
        _error == null) {
      final ranking = widget.view == LegadoDiscoveryView.rankings;
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                ranking ? Icons.leaderboard_outlined : Icons.category_outlined,
                size: 44,
                color: HomePalette.of(context).muted,
              ),
              const SizedBox(height: 12),
              Text(
                ranking ? '该书源未提供独立榜单频道' : '该书源仅提供榜单频道',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 8),
              FilledButton.tonal(
                onPressed: () => _openView(LegadoDiscoveryView.home),
                child: const Text('查看全部发现频道'),
              ),
            ],
          ),
        ),
      );
    }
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
            Icon(Icons.cloud_off, size: 44, color: cs.error),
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
    if (_books.isEmpty) {
      return const SliverToBoxAdapter(
        child: Padding(
          padding: EdgeInsets.fromLTRB(24, 80, 24, 96),
          child: Center(child: Text('该频道暂无书籍，可下拉刷新')),
        ),
      );
    }
    return SliverLayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.crossAxisExtent - homeGutter * 2;
        final cardWidth = homeShelfCardWidth(context, width);
        final tokens = AppStyleTokens.of(context);
        final palette = HomePalette.of(context);
        final radius = tokens.isClassic ? 12.0 : tokens.coverRadius;
        final titleSize = palette.useExpressiveLayout(context)
            ? 14.0
            : tokens.isClassic
            ? 15.0
            : homeCardTitleSize;
        return SliverPadding(
          padding: EdgeInsets.fromLTRB(
            homeGutter,
            8,
            homeGutter,
            _channels[_selectedChannel].canPage ? 0 : 96,
          ),
          sliver: SliverGrid(
            gridDelegate: homeShelfDelegate(
              context,
              width,
              titleSize: titleSize,
            ),
            delegate: SliverChildBuilderDelegate((ctx, index) {
              final book = _books[index];
              final item = LegadoReaderBridge.toShelfMediaItem(src, book);
              void open({bool detailsOnly = false}) {
                final source = _listedSource(ctx, src, search: false);
                if (source == null) return;
                Navigator.push(
                  ctx,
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
              }

              return Stack(
                key: ValueKey(('legado-discovery-book', book.scopedBookId)),
                children: [
                  HomeMediaCard(
                    item: item,
                    coverWidth: cardWidth,
                    radius: radius,
                    titleSize: titleSize,
                    archiveCode: tokens.isClassic ? null : homeFileCode(item),
                    coverBadge: widget.view == LegadoDiscoveryView.rankings
                        ? Tooltip(
                            message: '当前榜单顺序第 ${index + 1} 项',
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: palette.eink
                                    ? palette.ink
                                    : palette.surface,
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(color: palette.line),
                              ),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 3,
                                ),
                                child: Text(
                                  '${index + 1}',
                                  style: TextStyle(
                                    color: palette.eink
                                        ? palette.surface
                                        : palette.ink,
                                    fontSize: 12,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                            ),
                          )
                        : null,
                    onTap: open,
                  ),
                  PositionedDirectional(
                    top: 2,
                    end: 2,
                    child: Semantics(
                      button: true,
                      excludeSemantics: true,
                      onTap: () => open(detailsOnly: true),
                      label: '查看《${book.name}》详情',
                      child: IconButton(
                        tooltip: '查看详情',
                        onPressed: () => open(detailsOnly: true),
                        icon: DecoratedBox(
                          decoration: BoxDecoration(
                            color: palette.surface,
                            shape: BoxShape.circle,
                            border: Border.all(color: palette.line),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.all(5),
                            child: Icon(
                              Icons.info_outline,
                              size: 18,
                              color: palette.ink,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              );
            }, childCount: _books.length),
          ),
        );
      },
    );
  }
}
