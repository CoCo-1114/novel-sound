import 'dart:async';
import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_lucide/flutter_lucide.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/media_item.dart';
import '../models/media_id.dart';
import '../models/search_discovery.dart';
import '../services/api_client.dart';
import '../services/app_theme_style.dart';
import '../services/backend_transport.dart';
import '../services/novel_plugins.dart';
import '../services/desktop_platform.dart';
import '../services/search_filters.dart';
import '../services/search_history_store.dart';
import '../services/user_facing_error.dart';
import '../widgets/app_ui/app_ui_scope.dart';
import '../widgets/desktop_shell_scope.dart';
import '../widgets/home/home_design.dart';
import '../widgets/home/home_hero.dart';
import '../widgets/home/home_shelf.dart' show homeGutter;
import '../widgets/home/novel_source_selector.dart';
import '../widgets/search/classic_search_content_toolbar.dart';
import '../widgets/search/classic_search_discovery.dart';
import '../widgets/search/classic_search_result_row.dart';
import '../widgets/search/classic_search_scope_bar.dart';
import '../widgets/search/novel_filter_bar.dart';
import '../widgets/search/search_discovery.dart';
import '../widgets/search/search_media_tile.dart';
import '../widgets/wenku/wenku_ui.dart';
import 'detail_page.dart';
import 'novel_plugins_page.dart';

typedef SearchPageLoader =
    Future<List<SearchTab>> Function(
      String query, {
      required int tabType,
      required int offset,
    });

/// Query suggestions for the search field.
///
/// Note: 联想词取 `query_result`、热搜词两层嵌套且有空 cell — 见
/// .agents/notes/implemented/feature/2026-09-11-discovery-pages.md
typedef SearchSuggestLoader =
    Future<List<SearchSuggestion>> Function(String query);

/// The hot search board.
typedef HotSearchLoader = Future<HotSearch> Function();

/// fqapp opens search as a route rather than upstream's in-shell overlay. The
/// route keeps upstream's 420ms `ArchivePlaneTransition` (diagonal incoming
/// sheet) for the archive style. The classic style uses the platform
/// `PageTransitionsTheme` builder and duration, exactly like the rest of the
/// app's `MaterialPageRoute`s, instead of the archive plane.
///
/// Only the transition changes: [builder], [RouteSettings] and the generic
/// result type are the same in both styles. The transition policy is fixed when
/// the route is pushed ([open]); the page body keeps reading the live scope.
class SearchRoute<T> extends PageRouteBuilder<T> {
  SearchRoute({
    required WidgetBuilder builder,
    super.settings,
    this.classic = false,
    Duration? classicTransitionDuration,
    Duration? classicReverseTransitionDuration,
  }) : super(
         transitionDuration: classic
             ? classicTransitionDuration ?? _fallbackTransitionDuration
             : WenkuMotion.enter,
         reverseTransitionDuration: classic
             ? classicReverseTransitionDuration ?? _fallbackTransitionDuration
             : WenkuMotion.exit,
         pageBuilder: (context, _, _) => builder(context),
       );

  /// Pushes search with the transition of the current style. Use this instead
  /// of constructing [SearchRoute] directly so classic/archive is resolved from
  /// the caller's live [AppUiScope].
  static SearchRoute<T> open<T>(
    BuildContext context, {
    required WidgetBuilder builder,
    RouteSettings? settings,
  }) {
    if (!AppUiScope.isClassic(context)) {
      return SearchRoute<T>(builder: builder, settings: settings);
    }
    final transition = _classicTransitionBuilder(context);
    return SearchRoute<T>(
      builder: builder,
      settings: settings,
      classic: true,
      classicTransitionDuration: transition.transitionDuration,
      classicReverseTransitionDuration: transition.reverseTransitionDuration,
    );
  }

  static const _fallbackTransitionDuration = Duration(milliseconds: 300);

  /// Resolved at push time; an open route never switches geometry mid-flight.
  final bool classic;

  static PageTransitionsBuilder _classicTransitionBuilder(
    BuildContext context,
  ) {
    final theme = Theme.of(context);
    return theme.pageTransitionsTheme.builders[theme.platform] ??
        switch (theme.platform) {
          TargetPlatform.iOS ||
          TargetPlatform.macOS => const CupertinoPageTransitionsBuilder(),
          _ => const ZoomPageTransitionsBuilder(),
        };
  }

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    if (classic) {
      return _classicTransitionBuilder(context).buildTransitions<T>(
        this,
        context,
        animation,
        secondaryAnimation,
        child,
      );
    }
    return MediaQuery.disableAnimationsOf(context)
        ? child
        : ArchivePlaneTransition(animation: animation, child: child);
  }

  /// Mirror `MaterialRouteTransitionMixin`: the page underneath animates out
  /// with the same platform builder instead of snapping behind the new route.
  @override
  DelegatedTransitionBuilder? get delegatedTransition =>
      classic ? _classicDelegatedTransition : null;

  static Widget? _classicDelegatedTransition(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    bool allowSnapshotting,
    Widget? child,
  ) {
    final theme = Theme.of(context);
    return theme.pageTransitionsTheme
        .delegatedTransition(theme.platform)
        ?.call(
          context,
          animation,
          secondaryAnimation,
          allowSnapshotting,
          child,
        );
  }
}

Future<void> openNovelPluginSearch(
  BuildContext context, {
  String query = '',
  String? sourceId,
  NovelPluginRegistry? registry,
}) => Navigator.of(context).push(
  SearchRoute.open<void>(
    context,
    builder: (_) => SearchPage(
      initialQuery: query,
      initialCategory: SearchCategory.book,
      novelSourceId: sourceId,
      novelRegistry: registry,
    ),
  ),
);

class SearchPage extends StatefulWidget {
  final String? initialQuery;

  /// 分类入口带进来的分类词(如「都市」)。设置后结果按作品的分类标签过滤,
  /// 而不是把分类词当关键词只匹配书名。
  final String? initialTag;
  final SearchPageLoader? searchLoader;
  final Future<MediaItem?> Function(String id)? idSearchLoader;
  final SearchHistoryRepository? historyStore;
  final String? novelSourceId;
  final NovelPluginRegistry? novelRegistry;

  /// 打开搜索时选中的分类页签，默认是「综合」。
  final SearchCategory initialCategory;

  /// Optional discovery sources. Leaving them null fetches from the backend
  /// unless another loader was injected, which marks the caller as offline (the
  /// rule the other pages follow).
  final SearchSuggestLoader? suggestLoader;
  final HotSearchLoader? hotSearchLoader;

  const SearchPage({
    super.key,
    this.initialQuery,
    this.initialTag,
    this.searchLoader,
    this.idSearchLoader,
    this.historyStore,
    this.novelSourceId,
    this.novelRegistry,
    this.suggestLoader,
    this.hotSearchLoader,
    this.initialCategory = SearchCategory.general,
  });

  @override
  State<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends State<SearchPage> {
  bool get _usesNovelPlugins => widget.searchLoader == null;

  late final _plugins = widget.novelRegistry ?? NovelPluginRegistry.instance;
  bool get _pluginSearchMode =>
      _usesNovelPlugins && _plugins.supportsZipPackages;
  NovelPlugin? _searchPlugin;
  late String? _selectedPluginId = widget.novelSourceId;
  String? _lastHomeSourceId;
  final _pluginSelections = <SearchCategory, Map<String, String>>{};
  bool _pluginSelectionReady = false;
  bool _searchAsKeyword = false;

  NovelSourceCapabilities? get _searchCapabilities => switch (_searchPlugin) {
    final plugin? => _plugins.source(plugin.id).optional,
    null => null,
  };

  NovelPlugin? _preferredSearchPlugin() => switch (_selectedPluginId) {
    final id? => _plugins.plugin(id),
    null => _plugins.homeSource,
  };

  void _changeSearchPlugin(NovelPlugin? plugin) {
    if (identical(_searchPlugin, plugin)) return;
    _suggestDebounce?.cancel();
    ++_suggestGeneration;
    ++_requestGeneration;
    setState(() {
      final previousCategory = _searchPlugin == null
          ? widget.initialCategory
          : _categories[_tabIndex];
      _searchPlugin = plugin;
      _selectedPluginId ??= plugin?.id;
      _pluginSelections.clear();
      _hot = HotSearch.empty;
      _suggestions = const [];
      _categories = _searchCategories();
      _tabIndex = _initialTab(previousCategory);
      _idQuery = _findIdQuery(_query);
      _resetFeeds();
    });
    if (_refining) _onQueryChanged(_draft);
    if (_query.isNotEmpty) unawaited(_loadTab(_tabIndex));
    unawaited(_loadHotSearch());
  }

  Future<void> _loadSearchPlugins() async {
    if (!_pluginSelectionReady) {
      await _plugins.loadHomeSourcePreference();
      if (!mounted) return;
      _pluginSelectionReady = true;
      _lastHomeSourceId = _plugins.selectedHomeSourceId;
    }
    try {
      await _plugins.load();
    } catch (_) {
      // The search page still offers plugin import and any loaded sources.
    }
    _pluginsChanged();
  }

  void _pickSearchPlugin(String id) {
    final plugin = _plugins.plugin(id);
    if (plugin == null) return;
    _selectedPluginId = id;
    _lastHomeSourceId = id;
    _changeSearchPlugin(plugin);
    _plugins.selectHomeSource(id);
  }

  ApiClient? _catalogApi;
  void _pluginsChanged() {
    if (!mounted) return;
    if (_pluginSearchMode) {
      if (!_pluginSelectionReady) return;
      final homeId = _plugins.selectedHomeSourceId;
      if (homeId != _lastHomeSourceId) {
        _lastHomeSourceId = homeId;
        if (homeId != null) _selectedPluginId = homeId;
      }
      final source = _preferredSearchPlugin();
      if (identical(source, _searchPlugin)) {
        setState(() {});
      } else {
        _changeSearchPlugin(source);
      }
      return;
    }
    final api = _plugins.catalogApi;
    if (identical(api, _catalogApi)) return;
    setState(() => _catalogApi = api);
    unawaited(_loadHotSearch());
    if (_query.isNotEmpty) {
      unawaited(_search(_query, asKeyword: _idQuery == null));
    }
  }

  static const _paginationThreshold = 480.0;
  late List<SearchCategory> _categories = _searchCategories();

  List<SearchCategory> _searchCategories() {
    if (!_pluginSearchMode) return SearchCategory.values;
    final plugin = _searchPlugin;
    final media =
        plugin?.capabilities.contains(NovelCapability.mediaCatalog) == true;
    final audio =
        plugin?.capabilities.contains(NovelCapability.audioProvider) == true;
    return [
      if (media || audio) SearchCategory.general,
      SearchCategory.book,
      if (media) ...[
        SearchCategory.video,
        SearchCategory.manju,
        SearchCategory.manga,
      ],
      if (audio) SearchCategory.audio,
    ];
  }

  int _initialTab(SearchCategory preferred) {
    final index = _categories.indexOf(preferred);
    return index < 0 ? 0 : index;
  }

  static const _listViewPreference = 'search_list_view';
  final TextEditingController _ctrl = TextEditingController();
  final ScrollController _scrollController = ScrollController(
    keepScrollOffset: false,
  );

  /// 两套搜索框共用同一个焦点节点：切主题会替换整棵展示树，但焦点、键盘
  /// 连接和 controller 里的 IME composition 不能跟着换。
  final FocusNode _searchFocus = FocusNode(debugLabel: 'search-input');

  /// 档案页头的实际渲染尺寸：切到档案时用它算出被玻璃页头遮住的高度，
  /// 内容锚点按“可见内容顶”而不是滚动视口顶对齐。
  final GlobalKey _archiveHeaderKey = GlobalKey(
    debugLabel: 'search-archive-header',
  );

  /// 每个结果条目的稳定 GlobalKey，按来源限定的 kind:id 复用。切换风格或
  /// 列表/网格时用它测量“当前可见作品 + 行内偏移”，不能只靠像素偏移。
  final Map<String, GlobalKey> _resultKeys = <String, GlobalKey>{};
  late List<_SearchFeed> _feeds = [for (final _ in _categories) _SearchFeed()];

  void _resetFeeds() {
    for (final feed in _feeds) {
      feed.pluginRequest?.cancel();
    }
    _feeds = [for (final _ in _categories) _SearchFeed()];
  }

  String? _findIdQuery(String query) =>
      _searchAsKeyword ||
          (_pluginSearchMode &&
              _searchPlugin?.hasNativeCatalog != true &&
              _categories.length == 1)
      ? null
      : mediaIdFromSearch(query);
  String _query = '';
  String? _idQuery;
  int _tabIndex = 0;
  int _requestGeneration = 0;
  String? _entryTag;

  /// Upstream search results are always `NovelRow` lists; the cover grid is
  /// an opt-in that fqapp persists.
  bool _listView = true;

  bool _layoutChosen = false;

  /// 本地存档里的版式；null 表示用户从没手动选过，保持上游默认列表。
  bool? _savedLayout;
  Future<void> _layoutWrite = Future<void>.value();

  /// In-flight search / id-lookup. Superseded searches and page disposal cancel
  /// it so a fast typist does not leave a queue of upstream requests behind.
  BackendRequest? _activeRequest;
  List<String> _history = const [];
  bool _historyLoading = true;
  int _historyGeneration = 0;

  /// Live text in the field, which differs from [_query] while it is edited.
  String _draft = '';
  HotSearch _hot = HotSearch.empty;
  List<SearchSuggestion> _suggestions = const [];
  Timer? _suggestDebounce;
  int _suggestGeneration = 0;

  /// 上一次 build 用的展示风格；只在这一帧真正换风格时捕获锚点。
  AppThemeStyle? _presentedStyle;

  _SearchResultAnchor? _pendingResultAnchor;
  int _anchorRestoreAttempts = 0;
  int _anchorRestoreGeneration = 0;
  int _focusRestoreGeneration = 0;
  bool _searchFocusWasActive = false;
  TextEditingValue? _pendingFocusValue;

  SearchHistoryRepository get _historyStore =>
      widget.historyStore ?? SearchHistoryStore.instance;

  /// The viewer is editing the field rather than reading the executed query.
  bool get _refining => _draft.trim() != _query;

  /// Suggestions are only useful while the text differs from the executed
  /// query, i.e. the user is refining rather than reading results.
  bool get _showSuggestions => _suggestions.isNotEmpty && _refining;

  SearchSuggestLoader get _suggestLoader =>
      widget.suggestLoader ??
      (_pluginSearchMode
          ? _searchCapabilities!.searchSuggestions
          : (widget.searchLoader != null || widget.idSearchLoader != null
                ? (_) async => const <SearchSuggestion>[]
                : _catalogSuggestions));

  Future<List<SearchSuggestion>> _catalogSuggestions(String query) async {
    final api = _catalogApi;
    if (api == null) return const [];
    final suggestions = await api.searchSuggestions(query);
    if (suggestions.isNotEmpty || !identical(api, _catalogApi)) {
      return suggestions;
    }
    try {
      final tabs = await api.searchTabs(query, tabType: 3, offset: 0);
      return [
        for (final title in {
          for (final tab in tabs)
            for (final item in tab.items)
              if (item.kind == 'book' && item.title.trim().isNotEmpty)
                item.title,
        }.take(6))
          SearchSuggestion(text: title),
      ];
    } catch (_) {
      return const [];
    }
  }

  HotSearchLoader get _hotLoader =>
      widget.hotSearchLoader ??
      (_pluginSearchMode
          ? _searchCapabilities!.hotSearch
          : (widget.searchLoader != null || widget.idSearchLoader != null
                ? () async => HotSearch.empty
                : _catalogApi?.hotSearch ?? (() async => HotSearch.empty)));

  @override
  void initState() {
    super.initState();
    if (isWindowsDesktop) DesktopShellState.enterSearch();
    if (_usesNovelPlugins) {
      _plugins.addListener(_pluginsChanged);
      if (_pluginSearchMode) {
        _lastHomeSourceId = _plugins.selectedHomeSourceId;
        _pluginSelectionReady = widget.novelSourceId != null;
        if (_pluginSelectionReady) _searchPlugin = _preferredSearchPlugin();
        unawaited(_loadSearchPlugins());
      } else {
        _catalogApi = _plugins.catalogApi;
      }
    }
    _tabIndex = _initialTab(widget.initialCategory);
    _scrollController.addListener(_onScroll);
    _loadHistory();
    unawaited(_loadLayout());
    unawaited(_loadHotSearch());
    final tag = widget.initialTag?.trim() ?? '';
    if (!_pluginSearchMode && tag.isNotEmpty) _entryTag = tag;
    final query = widget.initialQuery?.trim() ?? '';
    final initial = query.isNotEmpty ? query : tag;
    if (initial.isNotEmpty) {
      _ctrl.text = initial;
      _draft = initial;
      _search(initial);
    } else {
      // 只有这次新开的搜索页是空的才自动聚焦；换主题重挂输入框时不能再
      // 无条件 autofocus，否则会把用户主动移走的焦点抢回来。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _searchFocus.hasFocus) return;
        _searchFocus.requestFocus();
      });
    }
  }

  Future<void> _loadLayout() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      if (!mounted) return;
      final saved = preferences.get(_listViewPreference);
      _savedLayout = saved is bool ? saved : null;
      if (_layoutChosen || _savedLayout == null) return;
      setState(() => _listView = _savedLayout!);
    } catch (_) {
      // Search remains usable if local preferences cannot be read.
    }
  }

  void _toggleLayout() {
    final value = !_listView;
    // 列表/网格的行高完全不同，切之前先记下当前可见作品与行内偏移。
    final anchor = _captureResultAnchor();
    setState(() {
      _layoutChosen = true;
      _listView = value;
    });
    if (anchor != null) {
      _pendingResultAnchor = anchor;
      _anchorRestoreAttempts = 0;
      _scheduleResultAnchorRestore();
    }
    // Serialize rapid toggles so the final user choice is persisted last.
    _layoutWrite = _layoutWrite.then((_) async {
      try {
        final preferences = await SharedPreferences.getInstance();
        if (!await preferences.setBool(_listViewPreference, value)) {
          throw StateError('Search layout was not saved');
        }
      } catch (_) {
        if (!mounted) return;
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('视图设置未保存，本次选择仍有效')));
      }
    });
  }

  List<NovelSearchFilter> get _categoryFilters =>
      _filtersFor(_categories[_tabIndex]);

  List<NovelSearchFilter> _filtersFor(SearchCategory category) => [
    for (final filter
        in _searchPlugin?.searchFilters ?? const <NovelSearchFilter>[])
      if (filter.appliesToSearch(category.name)) filter,
  ];

  Map<String, String> get _selections =>
      _pluginSelections[_categories[_tabIndex]] ?? const {};

  bool get _hasResultFilters =>
      _selections.isNotEmpty || (_entryTag != null && _idQuery == null);

  bool get _hasLocalResultFilters =>
      (_entryTag != null && _idQuery == null) ||
      _categoryFilters.any(
        (filter) => filter.field != null && _selections.containsKey(filter.id),
      );

  void _updateResultFilters(int index) {
    final category = _categories[index];
    final selections = _pluginSelections[category] ?? const <String, String>{};
    _feeds[index].results.updateFilters(
      selections.isEmpty ? const [] : _filtersFor(category),
      selections,
      entryFilters: SearchFilters(tag: _idQuery == null ? _entryTag : null),
    );
  }

  void _reloadPluginTab() {
    setState(() {
      _feeds[_tabIndex].pluginRequest?.cancel();
      _feeds[_tabIndex] = _SearchFeed();
    });
    unawaited(_loadTab(_tabIndex));
  }

  void _setPluginFilter(NovelSearchFilter filter, String value) {
    if ((_selections[filter.id] ?? '') == value) return;
    setState(() {
      final selections = _pluginSelections.putIfAbsent(
        _categories[_tabIndex],
        () => {},
      );
      if (value.isEmpty) {
        selections.remove(filter.id);
      } else {
        selections[filter.id] = value;
      }
      if (filter.field != null) _updateResultFilters(_tabIndex);
    });
    if (filter.field == null) {
      _reloadPluginTab();
    } else {
      _scheduleLoadMoreIfNeeded(_tabIndex, _requestGeneration);
    }
  }

  void _clearLoadedFilters() {
    final reload = _categoryFilters.any(
      (filter) => filter.field == null && _selections.containsKey(filter.id),
    );
    setState(() {
      _entryTag = null;
      _pluginSelections.remove(_categories[_tabIndex]);
      for (var index = 0; index < _feeds.length; index++) {
        if (!reload || index != _tabIndex) _updateResultFilters(index);
      }
    });
    if (reload) _reloadPluginTab();
  }

  /// 结果条目的来源限定身份。其他书源和默认书源各自有自己的 id 命名空间，不能只按
  /// id 或 kind 匹配。
  String _resultIdentity(MediaItem item) =>
      '${item.source}:${item.kind}:${item.id}';

  Object get _resultMasonryLayoutKey {
    final results = _feeds[_tabIndex].results;
    return (results, results.layoutRevision);
  }

  /// [KeyedSubtree] 的类型在两种主题、列表/网格之间保持一致，GlobalKey 才能
  /// 在同一帧里跟着内容移动；行/卡片自身仍保留原来的 ValueKey。
  GlobalKey _resultKey(MediaItem item) => _resultKeys.putIfAbsent(
    _resultIdentity(item),
    () => GlobalKey(debugLabel: 'search-result-${item.kind}-${item.id}'),
  );

  /// 当前结果视口里真正显示的作品（已排除评分过滤和发现/联想态）。
  List<MediaItem> _visibleResultItems() {
    if (_query.isEmpty || _refining || _showSuggestions) return const [];
    final feed = _feeds[_tabIndex];
    return feed.initialized ? feed.results.visibleItems : const [];
  }

  RenderBox? _resultBox(MediaItem item) {
    final object = _resultKeys[_resultIdentity(item)]?.currentContext
        ?.findRenderObject();
    return object is RenderBox && object.hasSize ? object : null;
  }

  RenderBox? _viewportOf(RenderBox box) {
    final viewport = RenderAbstractViewport.of(box);
    return viewport is RenderBox ? viewport as RenderBox : null;
  }

  /// 新布局里“真正可见的内容顶”：经典主题就是滚动视口顶；档案主题的玻璃
  /// 页头盖在滚动视口上，要排除它的实际高度，否则锚点会被藏在搜索框下面。
  double _visibleResultTop(RenderBox viewport) {
    if (_presentedStyle != AppThemeStyle.archive) return 0;
    final header = _archiveHeaderKey.currentContext?.findRenderObject();
    if (header is RenderBox && header.hasSize) {
      return header.localToGlobal(Offset.zero, ancestor: viewport).dy +
          header.size.height;
    }
    return 0;
  }

  /// 记录结果区顶部第一条可见作品及其行内偏移。
  ///
  /// 只用像素不够：两种主题、列表/网格的行高完全不同。这里存内容身份
  /// （来源限定 kind:id）和“作品顶部相对可见内容顶的位置”，恢复时按新布局
  /// 重新测量。
  _SearchResultAnchor? _captureResultAnchor() {
    if (!_scrollController.hasClients) return null;
    final items = _visibleResultItems();
    if (items.isEmpty) return null;
    final viewportHeight = _scrollController.position.viewportDimension;
    for (var index = 0; index < items.length; index++) {
      final box = _resultBox(items[index]);
      if (box == null) continue;
      final viewport = _viewportOf(box);
      if (viewport == null) continue;
      final top = box.localToGlobal(Offset.zero, ancestor: viewport).dy;
      // 档案主题的玻璃页头盖在视口上：只与视口相交、但完全落在页头下面
      // 的上一行不算“可见”，否则恢复后会跳过真正露出的那条作品。
      final visibleTop = _visibleResultTop(viewport);
      if (top + box.size.height <= visibleTop || top >= viewportHeight) {
        continue;
      }
      return _SearchResultAnchor(
        identity: _resultIdentity(items[index]),
        distanceAboveVisibleTop: visibleTop - top,
      );
    }
    return null;
  }

  void _captureResultAnchorForLayoutChange() {
    final anchor = _captureResultAnchor();
    if (anchor == null) return;
    _pendingResultAnchor = anchor;
    _anchorRestoreAttempts = 0;
    _scheduleResultAnchorRestore();
  }

  void _scheduleResultAnchorRestore() {
    if (_pendingResultAnchor == null) return;
    final generation = ++_anchorRestoreGeneration;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _restoreResultAnchor(generation);
    });
  }

  RenderBox? _resultViewport(List<MediaItem> items) {
    for (final item in items) {
      final box = _resultBox(item);
      if (box == null) continue;
      final viewport = _viewportOf(box);
      if (viewport != null) return viewport;
    }
    return null;
  }

  double _clampScrollOffset(double value) {
    final position = _scrollController.position;
    return value.clamp(position.minScrollExtent, position.maxScrollExtent);
  }

  /// 新布局里锚点条目可能还没被懒构建：先用已构建条目的平均每条高度估算
  /// 目标偏移，跳过去后再逐帧精确测量。估算只用当前布局自己的几何，不会
  /// 把两种主题/列表网格的像素直接画等号。
  void _restoreResultAnchor(int generation) {
    if (!mounted || generation != _anchorRestoreGeneration) return;
    final anchor = _pendingResultAnchor;
    if (anchor == null || !_scrollController.hasClients) return;
    final items = _visibleResultItems();
    final index = items.indexWhere(
      (item) => _resultIdentity(item) == anchor.identity,
    );
    if (index < 0) {
      _pendingResultAnchor = null;
      return;
    }
    final viewport = _resultViewport(items);
    if (viewport == null) return;
    final visibleTop = _visibleResultTop(viewport);
    final box = _resultBox(items[index]);
    if (box != null) {
      final top = box.localToGlobal(Offset.zero, ancestor: viewport).dy;
      // A shorter row still needs to be visible after switching layouts.
      final distance = math.min(
        anchor.distanceAboveVisibleTop,
        math.max(0.0, box.size.height - 1),
      );
      final desiredTop = visibleTop - distance;
      final target = _clampScrollOffset(
        _scrollController.offset + top - desiredTop,
      );
      if ((target - _scrollController.offset).abs() > .5) {
        _scrollController.jumpTo(target);
      }
      _pendingResultAnchor = null;
      return;
    }
    final estimate = _estimateScrollOffsetForIndex(
      items,
      index,
      visibleTop - anchor.distanceAboveVisibleTop,
      viewport,
    );
    if (estimate != null) {
      final target = _clampScrollOffset(estimate);
      if ((target - _scrollController.offset).abs() > .5) {
        _scrollController.jumpTo(target);
      }
    }
    if (++_anchorRestoreAttempts >= 8) {
      _pendingResultAnchor = null;
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _restoreResultAnchor(generation);
    });
  }

  double? _estimateScrollOffsetForIndex(
    List<MediaItem> items,
    int targetIndex,
    double desiredTop,
    RenderBox viewport,
  ) {
    int? firstIndex;
    int? lastIndex;
    double? firstTop;
    double? lastTop;
    for (var index = 0; index < items.length; index++) {
      final box = _resultBox(items[index]);
      if (box == null) continue;
      final top = box.localToGlobal(Offset.zero, ancestor: viewport).dy;
      firstIndex ??= index;
      lastIndex = index;
      firstTop ??= top;
      lastTop = top;
    }
    if (firstIndex == null ||
        lastIndex == null ||
        firstTop == null ||
        lastTop == null) {
      return null;
    }
    final offset = _scrollController.offset;
    final firstContentTop = offset + firstTop;
    var perIndex = lastIndex == firstIndex
        ? 0.0
        : ((offset + lastTop) - firstContentTop) / (lastIndex - firstIndex);
    if (!(perIndex > 0)) {
      final box = _resultBox(items[firstIndex]);
      perIndex = math.max(1, (box?.size.height ?? 1) / 2);
    }
    return firstContentTop + (targetIndex - firstIndex) * perIndex - desiredTop;
  }

  /// 切主题会换掉整棵输入子树；只有切换前正在编辑时才在新树上恢复焦点，
  /// 未聚焦时绝不抢焦点。新 EditableText 若直接继承一个“仍然聚焦”的节点，
  /// 不会重新打开输入连接，所以先显式收掉再请求一次。
  void _scheduleSearchFocusRestore() {
    if (_searchFocus.hasFocus) {
      _searchFocusWasActive = true;
      // 旧 EditableText 在失焦时会 clearComposing；先存下完整值，重挂后再
      // 写回，IME 的 composing/selection 不在切换中丢失。
      _pendingFocusValue ??= _ctrl.value;
    }
    if (!_searchFocusWasActive) return;
    final generation = ++_focusRestoreGeneration;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || generation != _focusRestoreGeneration) return;
      if (_searchFocus.hasFocus) _searchFocus.unfocus();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || generation != _focusRestoreGeneration) return;
        _searchFocus.requestFocus();
        final value = _pendingFocusValue;
        _pendingFocusValue = null;
        _searchFocusWasActive = false;
        // Only put the composition back if nothing else changed the field in
        // the two frames this took; never overwrite newer user input.
        if (value != null &&
            _ctrl.value.text == value.text &&
            _ctrl.value.selection == value.selection &&
            _ctrl.value.composing != value.composing) {
          _ctrl.value = value;
        }
      });
    });
  }

  Future<void> _loadHotSearch() async {
    if (_pluginSearchMode &&
        widget.hotSearchLoader == null &&
        _searchCapabilities?.supports(NovelCapability.hotSearch) != true) {
      return;
    }
    final source = _searchPlugin;
    try {
      final hot = await _hotLoader();
      if (!mounted || !identical(source, _searchPlugin) || hot.isEmpty) return;
      setState(() => _hot = hot);
    } on Exception {
      // Discovery can fail independently of the search itself.
    }
  }

  /// Debounced so a fast typist does not issue a request per keystroke.
  void _onQueryChanged(String value) {
    _suggestDebounce?.cancel();
    // Invalidate at the edit, before the debounce window. A response for the
    // previous draft must not become selectable under the new text.
    final generation = ++_suggestGeneration;
    setState(() {
      _draft = value;
      _suggestions = const [];
    });
    final query = value.trim();
    if (query.isEmpty) {
      _showHistory();
      return;
    }
    if (_pluginSearchMode &&
        widget.suggestLoader == null &&
        _searchCapabilities?.supports(NovelCapability.searchSuggestions) !=
            true) {
      return;
    }
    _suggestDebounce = Timer(
      const Duration(milliseconds: 250),
      () => unawaited(_fetchSuggestions(query, generation)),
    );
  }

  Future<void> _fetchSuggestions(String query, int generation) async {
    List<SearchSuggestion> suggestions;
    try {
      suggestions = await _suggestLoader(query);
    } on Exception {
      return;
    }
    // A late response must not overwrite a newer query's suggestions.
    if (!mounted ||
        generation != _suggestGeneration ||
        query != _draft.trim()) {
      return;
    }
    setState(() => _suggestions = suggestions);
  }

  Future<void> _loadHistory() async {
    final generation = _historyGeneration;
    try {
      final history = await _historyStore.load();
      if (!mounted || generation != _historyGeneration) return;
      setState(() {
        _history = history;
        _historyLoading = false;
      });
    } catch (_) {
      if (mounted && generation == _historyGeneration) {
        setState(() => _historyLoading = false);
      }
    }
  }

  Future<void> _search(String q, {bool asKeyword = false}) async {
    final query = normalizeSearchQuery(q);
    if (query.isEmpty) return;
    _suggestDebounce?.cancel();
    if (_ctrl.text != query) {
      _ctrl.value = TextEditingValue(
        text: query,
        selection: TextSelection.collapsed(offset: query.length),
      );
    }
    FocusManager.instance.primaryFocus?.unfocus();
    _rememberQuery(query);
    ++_requestGeneration;
    // Picking a suggestion runs a different query than the text typed so far, so
    // the draft follows the executed query; otherwise the suggestion panel would
    // linger over the results it just produced.
    ++_suggestGeneration;
    setState(() {
      _query = query;
      _draft = query;
      _suggestions = const [];
      _searchAsKeyword = asKeyword;
      _idQuery = _findIdQuery(query);
      _resetFeeds();
    });
    await _loadTab(_tabIndex);
  }

  void _rememberQuery(String query) {
    final generation = ++_historyGeneration;
    setState(() {
      _history = mergeSearchHistory(_history, query);
      _historyLoading = false;
    });
    unawaited(_persistQuery(query, generation));
  }

  Future<void> _persistQuery(String query, int generation) async {
    try {
      final history = await _historyStore.add(query);
      if (mounted && generation == _historyGeneration) {
        setState(() => _history = history);
      }
    } catch (_) {
      // Search remains available even if local history persistence fails.
    }
  }

  Future<void> _removeHistory(String query) async {
    final generation = ++_historyGeneration;
    setState(() {
      final normalized = normalizeSearchQuery(query).toLowerCase();
      _history = _history
          .where((item) => item.toLowerCase() != normalized)
          .toList(growable: false);
    });
    try {
      final history = await _historyStore.remove(query);
      if (mounted && generation == _historyGeneration) {
        setState(() => _history = history);
      }
    } catch (_) {}
  }

  Future<void> _confirmClearHistory() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('清空搜索历史'),
        content: const Text('确定清空全部搜索记录吗？'),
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
    ++_historyGeneration;
    setState(() => _history = const []);
    try {
      await _historyStore.clear();
    } catch (_) {}
  }

  void _showHistory() {
    _suggestDebounce?.cancel();
    _activeRequest?.cancel();
    ++_requestGeneration;
    ++_suggestGeneration;
    setState(() {
      _query = '';
      _idQuery = null;
      _draft = '';
      _suggestions = const [];
      _resetFeeds();
    });
  }

  /// 经典 AppBar 的清空按钮：清掉输入框，回到发现区。
  void _clearSearchInput() {
    _ctrl.clear();
    _showHistory();
  }

  Future<void> _loadMore() {
    return _loadTab(_tabIndex);
  }

  Future<void> _loadId(String id) async {
    if (_feeds.first.loading || _feeds.first.initialized) return;
    final generation = _requestGeneration;
    setState(() {
      for (final feed in _feeds) {
        feed.loading = true;
        feed.error = null;
      }
    });
    try {
      _activeRequest?.cancel();
      final request = _activeRequest = BackendRequest();
      final item = await ApiClient.instance.withCancellation(request, () async {
        final custom = widget.idSearchLoader;
        if (custom != null) return custom(id);
        if (!_usesNovelPlugins) return ApiClient.instance.lookupMediaById(id);
        final category = _categories[_tabIndex];
        if (category == SearchCategory.general ||
            category == SearchCategory.book) {
          final novel = await _catalogApi?.lookupMediaById(id);
          if (novel?.kind == 'book') return novel;
          if (category == SearchCategory.book) return null;
          final media = await _fetchGeneralMedia(
            ApiClient.instance.searchTabs,
            id,
            _SearchFeed(),
            request,
          );
          return media.page?.items
              .where(
                (item) =>
                    item.kind != 'book' &&
                    (item.id == id ||
                        item.seriesId == id ||
                        item.episodeId == id),
              )
              .firstOrNull;
        }
        return ApiClient.instance.lookupMediaById(id, mediaTab: category.title);
      });
      if (!mounted || generation != _requestGeneration) return;
      setState(() {
        for (var index = 0; index < _categories.length; index++) {
          final feed = _feeds[index];
          final kind = _categories[index].kind;
          if (item != null && (kind == null || kind == item.kind)) {
            _updateResultFilters(index);
            feed.results.add(item);
          }
          feed.initialized = true;
          feed.loading = false;
          feed.hasMore = false;
        }
      });
    } catch (error) {
      if (!mounted || generation != _requestGeneration) return;
      setState(() {
        for (final feed in _feeds) {
          feed.loading = false;
          feed.error = userFacingError(error);
        }
      });
    }
  }

  // Note: 分类来源、游标与请求隔离见 .agents/notes/implemented/bug-fix/2026-09-10-search-categories.md
  Future<({SearchTab? page, Object? error})> _fetchSearch(
    SearchPageLoader loader,
    String query,
    SearchCategory category,
    int offset, {
    bool includeManju = false,
  }) async {
    try {
      final tabs = await loader(
        query,
        tabType: category.tabType,
        offset: offset,
      );
      final matching = tabs
          .where(
            (tab) =>
                tab.title == category.sourceTitle ||
                tab.title == category.title,
          )
          .toList();
      if (includeManju) {
        final page = matching.firstOrNull;
        return (
          page: SearchTab(
            title: category.title,
            items: [
              ...?page?.items,
              for (final tab in tabs)
                if (tab.title == SearchCategory.manju.title) ...tab.items,
            ],
            nextOffset: page?.nextOffset,
            hasMore: page?.hasMore,
          ),
          error: null,
        );
      }
      final page = separateManjuSearchTabs(matching).firstWhere(
        (tab) =>
            tab.title == category.title ||
            (category == SearchCategory.book &&
                tab.title == category.sourceTitle),
        orElse: () => SearchTab(title: category.title, items: []),
      );
      return (page: page, error: null);
    } catch (error) {
      return (page: null, error: error);
    }
  }

  Future<({SearchTab? page, Object? error})> _fetchGeneralMedia(
    SearchPageLoader loader,
    String query,
    _SearchFeed feed,
    BackendRequest request,
  ) async {
    final pages = await Future.wait([
      for (final MapEntry(key: category, value: offset)
          in feed.mediaOffsets.entries)
        _fetchSearch(
          loader,
          query,
          category,
          offset,
          includeManju: category == SearchCategory.video,
        ).then(
          (result) => (category: category, offset: offset, result: result),
        ),
    ]);
    if (request.isCancelled) return (page: null, error: null);
    final items = <MediaItem>[];
    Object? error;
    var hasPage = false;
    for (final entry in pages) {
      error ??= entry.result.error;
      final page = entry.result.page;
      if (page == null) continue;
      hasPage = true;
      items.addAll(page.items);
      final next = page.nextOffset;
      if (page.hasMore != false && next != null && next > entry.offset) {
        feed.mediaOffsets[entry.category] = next;
      } else {
        feed.mediaOffsets.remove(entry.category);
      }
    }
    return (
      page: hasPage
          ? SearchTab(title: SearchCategory.general.title, items: items)
          : null,
      error: error,
    );
  }

  Future<void> _loadTab(int index) async {
    if (_pluginSearchMode) return _loadPluginTab(index);
    if (_idQuery != null) return _loadId(_idQuery!);
    final feed = _feeds[index];
    if (_query.isEmpty || feed.loading || (feed.initialized && !feed.hasMore)) {
      return;
    }

    final generation = _requestGeneration;
    final category = _categories[index];
    setState(() {
      feed.loading = true;
      feed.error = null;
    });

    try {
      final loader = widget.searchLoader ?? ApiClient.instance.searchTabs;
      _activeRequest?.cancel();
      final request = _activeRequest = BackendRequest();
      final api = _catalogApi;
      final query = _query;
      final combinedMedia =
          widget.searchLoader == null && category == SearchCategory.general;
      final loadMain =
          (!_usesNovelPlugins || category != SearchCategory.book) &&
          !feed.mainExhausted;
      final loadNovel =
          api != null &&
          !feed.novelExhausted &&
          (category == SearchCategory.general ||
              category == SearchCategory.book);
      const skipped = (page: null, error: null);
      final (main, novel) = await ApiClient.instance.withCancellation(
        request,
        () => (
          loadMain
              ? combinedMedia
                    ? _fetchGeneralMedia(loader, query, feed, request)
                    : _fetchSearch(loader, query, category, feed.nextOffset)
              : Future.value(skipped),
          loadNovel
              ? _fetchSearch(
                  api.searchTabs,
                  query,
                  SearchCategory.book,
                  feed.nextNovelOffset,
                )
              : Future.value(skipped),
        ).wait,
      );
      if (!mounted || generation != _requestGeneration) return;

      _updateResultFilters(index);
      final before = feed.results.visibleItems.length;
      setState(() {
        for (final item in [
          ...?main.page?.items.where(
            (item) => !_usesNovelPlugins || item.kind != 'book',
          ),
          ...?novel.page?.items.where((item) => item.kind == 'book'),
        ]) {
          if (item.id.isEmpty ||
              (category.kind != null && category.kind != item.kind)) {
            continue;
          }
          feed.results.add(item);
        }
        if (combinedMedia && loadMain) {
          feed.mainExhausted = feed.mediaOffsets.isEmpty;
        } else if (main.page case final page?) {
          final next = page.nextOffset;
          feed.mainExhausted =
              page.hasMore == false || next == null || next <= feed.nextOffset;
          if (!feed.mainExhausted) feed.nextOffset = next!;
        }
        if (novel.page case final page?) {
          final next = page.nextOffset;
          feed.novelExhausted =
              page.hasMore == false ||
              next == null ||
              next <= feed.nextNovelOffset;
          if (!feed.novelExhausted) feed.nextNovelOffset = next!;
        }
        feed.hasMore =
            (loadMain && !feed.mainExhausted) ||
            (loadNovel && !feed.novelExhausted);
        final error = main.error ?? novel.error;
        feed.error = error == null ? null : userFacingError(error);
        feed.initialized =
            feed.initialized ||
            main.page != null ||
            novel.page != null ||
            error == null;
        feed.loading = false;
      });
      // A filtered-empty or duplicate page can still advance. Leave a manual
      // continuation instead of chaining requests without new visible results.
      if (feed.results.visibleItems.length > before) {
        _scheduleLoadMoreIfNeeded(index, generation);
      }
    } catch (e) {
      if (!mounted || generation != _requestGeneration) return;
      setState(() {
        feed.loading = false;
        feed.error = userFacingError(e);
      });
    }
  }

  Future<void> _loadPluginTab(int index) async {
    final plugin = _searchPlugin;
    final feed = _feeds[index];
    final query = _query;
    if (plugin == null ||
        query.isEmpty ||
        feed.loading ||
        (feed.initialized && !feed.hasMore)) {
      return;
    }
    final category = _categories[index];
    final generation = _requestGeneration;
    final id = _idQuery;
    final source = _plugins.source(plugin.id);
    final request = feed.pluginRequest = BackendRequest();
    final selections = Map<String, String>.of(
      _pluginSelections[category] ?? const {},
    );
    final mediaFilters = remoteNovelFilterSelections([
      for (final filter in plugin.searchFilters)
        if (filter.categories?.contains(category.name) == true) filter,
    ], selections);
    final combined = category == SearchCategory.general;
    final mediaApi = combined
        ? _plugins.mediaApi(plugin.id) ??
              _plugins.mediaApi(plugin.id, kind: 'audio')
        : category.kind == null || category == SearchCategory.book
        ? null
        : _plugins.mediaApi(plugin.id, kind: category.kind!);

    if (combined) {
      feed.mediaOffsets.removeWhere((type, _) => !_categories.contains(type));
    }
    setState(() {
      feed.loading = true;
      feed.error = null;
    });

    Future<List<SearchTab>> loadMedia(
      String query, {
      required int tabType,
      required int offset,
    }) => mediaApi!.searchTabs(
      query,
      tabType: tabType,
      offset: offset,
      pluginMedia: true,
      filters: mediaFilters,
    );

    try {
      final (books, media) = await ApiClient.instance.withCancellation(
        request,
        () => (
          (combined || category == SearchCategory.book) && !feed.novelExhausted
              ? _fetchPluginBooks(source, query, category, feed, selections, id)
              : Future.value((page: null, error: null)),
          mediaApi == null || feed.mainExhausted
              ? Future.value((page: null, error: null))
              : id != null && !combined
              ? mediaApi
                    .lookupMediaById(id, mediaTab: category.title)
                    .then(
                      (item) => (
                        page: SearchTab(title: category.title, items: [?item]),
                        error: null,
                      ),
                    )
              : combined
              ? _fetchGeneralMedia(loadMedia, query, feed, request)
              : _fetchSearch(loadMedia, query, category, feed.nextOffset),
        ).wait,
      );
      if (!mounted || request.isCancelled || generation != _requestGeneration) {
        return;
      }
      _updateResultFilters(index);
      final before = feed.results.visibleItems.length;
      setState(() {
        for (final item in [...?books.page?.items, ...?media.page?.items]) {
          if (item.id.isEmpty ||
              (category.kind != null && item.kind != category.kind) ||
              (id != null &&
                  item.id != id &&
                  item.seriesId != id &&
                  item.episodeId != id)) {
            continue;
          }
          feed.results.add(item.copyWith(source: plugin.id));
        }
        if (books.page case final page?) {
          final next = page.nextCursor;
          feed.novelExhausted = next == null || !feed.pluginCursors.add(next);
          feed.pluginCursor = feed.novelExhausted ? null : next;
        }
        if (media.page case final page?) {
          if (combined) {
            feed.mainExhausted = feed.mediaOffsets.isEmpty;
          } else {
            final next = page.nextOffset;
            feed.mainExhausted =
                page.hasMore == false ||
                next == null ||
                next <= feed.nextOffset;
            if (!feed.mainExhausted) feed.nextOffset = next!;
          }
        }
        final error = books.error ?? media.error;
        feed.hasMore =
            id == null &&
            ((mediaApi != null && !feed.mainExhausted) ||
                ((combined || category == SearchCategory.book) &&
                    !feed.novelExhausted));
        feed.initialized =
            feed.initialized || books.page != null || media.page != null;
        feed.error = error == null ? null : userFacingError(error);
        feed.loading = false;
      });
      if (index == _tabIndex && feed.results.visibleItems.length > before) {
        _scheduleLoadMoreIfNeeded(index, generation);
      }
    } catch (error) {
      if (!mounted || request.isCancelled || generation != _requestGeneration) {
        return;
      }
      setState(() {
        feed.loading = false;
        feed.error = userFacingError(error);
      });
    }
  }

  Future<({NovelSearchPage? page, Object? error})> _fetchPluginBooks(
    NovelSource source,
    String query,
    SearchCategory category,
    _SearchFeed feed,
    Map<String, String> selections,
    String? id,
  ) async {
    try {
      final api = source.fullApi;
      if (id != null && api != null) {
        final book = await api.lookupMediaById(id);
        return (
          page: (items: [if (book?.kind == 'book') book!], nextCursor: null),
          error: null,
        );
      }
      final page = await source.optional.search(
        query,
        cursor: feed.pluginCursor,
        selections: selections,
        category: category.name,
      );
      return (page: page, error: null);
    } catch (error) {
      return (page: null, error: error);
    }
  }

  void _onScroll() {
    if (_idQuery != null) return;
    final feed = _feeds[_tabIndex];
    if (!_scrollController.hasClients ||
        !feed.initialized ||
        feed.error != null) {
      return;
    }
    if (_scrollController.position.extentAfter < _paginationThreshold) {
      _loadMore();
    }
  }

  void _scheduleLoadMoreIfNeeded(int index, int generation) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && index == _tabIndex && generation == _requestGeneration) {
        _onScroll();
      }
    });
  }

  @override
  void dispose() {
    if (_usesNovelPlugins) _plugins.removeListener(_pluginsChanged);
    if (isWindowsDesktop) DesktopShellState.exitSearch();
    ++_requestGeneration;
    ++_suggestGeneration;
    _activeRequest?.cancel();
    for (final feed in _feeds) {
      feed.pluginRequest?.cancel();
    }
    _suggestDebounce?.cancel();
    _scrollController.dispose();
    _searchFocus.dispose();
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final feed = _feeds[_tabIndex];
    final style = AppUiScope.of(context);
    final styleChanged = _presentedStyle != null && _presentedStyle != style;
    if (styleChanged) {
      // Capture before the old tree is replaced: its render objects still show
      // which work is at the visible top and how far into that row we are.
      _captureResultAnchorForLayoutChange();
      _scheduleSearchFocusRestore();
    }
    _presentedStyle = style;
    // 经典/档案只决定展示树；输入、来源、已加载结果与请求代次都留在同一
    // State 里，换样式不会重发请求，也不会清掉输入框。
    if (style == AppThemeStyle.classic) {
      return _classicPage(context, feed);
    }
    return Builder(
      builder: (context) => WenkuPage(
        extraHeight: _tabsHeight(context),
        header: KeyedSubtree(
          key: _archiveHeaderKey,
          child: Builder(builder: (context) => _header(context)),
        ),
        child: Builder(
          builder: (context) => Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: isWindowsDesktop ? 1180 : 840,
              ),
              // Upstream pads the whole search plane by the tab height, so
              // the scroll viewport starts below the search capsule and rows
              // only pass under the segmented tabs.
              child: Padding(
                padding: EdgeInsets.only(top: _tabsHeight(context)),
                child: _content(context, feed),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Upstream `_searchTabsHeight`: a 48dp-minimum segmented row plus its
  /// vertical gutters.
  double _tabsHeight(BuildContext context) =>
      math.max(48, MediaQuery.textScalerOf(context).scale(14) * 1.4 + 12) + 16;

  /// Upstream body inset inside the padded plane (status bar + toolbar + 20).
  double _bodyTopInset(BuildContext context) =>
      MediaQuery.paddingOf(context).top + FrostedHeader.toolbarHeight + 20;

  Widget _header(BuildContext context) => Align(
    alignment: Alignment.topCenter,
    child: ConstrainedBox(
      constraints: BoxConstraints(maxWidth: isWindowsDesktop ? 1180 : 840),
      child: Column(
        children: [
          SizedBox(
            height: FrostedHeader.toolbarHeight,
            child: Row(
              children: [Expanded(child: Center(child: _searchBar(context)))],
            ),
          ),
          SizedBox(
            height: _tabsHeight(context),
            child: _searchScope(context, _tabs(context)),
          ),
        ],
      ),
    ),
  );

  String get _searchHint =>
      _pluginSearchMode &&
          _searchPlugin?.hasNativeCatalog != true &&
          _categories.length == 1
      ? '搜索书名或作者'
      : '搜索名称或作品 ID';

  Widget _searchScope(
    BuildContext context,
    Widget categories, {
    double selectorHeight = HomeHero.searchBarHeight,
  }) {
    if (!_pluginSearchMode) return categories;
    return Padding(
      padding: const EdgeInsets.only(right: homeGutter),
      child: Row(
        children: [
          Expanded(
            child: _searchPlugin == null ? const SizedBox.shrink() : categories,
          ),
          const SizedBox(width: 8),
          NovelSourceSelector(
            triggerKey: const Key('search-plugin-source'),
            height: selectorHeight,
            registry: _plugins,
            plugin: _searchPlugin,
            palette: HomePalette.of(context),
            tooltip: '切换书源',
            emptyLabel: '导入书源插件',
            onSelected: _pickSearchPlugin,
            onImport: () => openNovelPlugins(context, registry: _plugins),
          ),
        ],
      ),
    );
  }

  /// Upstream expanded search plate: one 46dp glass capsule holding a 44dp
  /// search glyph, the embedded field and a 46dp close button.
  Widget _searchBar(BuildContext context) => LiquidGlass(
    key: const ValueKey('expanded-search-bar'),
    radius: 23,
    elevated: false,
    touchPosition: .94,
    child: SizedBox(
      height: 46,
      child: Row(
        children: [
          const SizedBox(
            width: 44,
            child: ArchiveIcon(CupertinoIcons.search, size: 19),
          ),
          Expanded(
            child: AppSearchField(
              inputKey: const Key('search-input'),
              embedded: true,
              showLeading: false,
              focusNode: _searchFocus,
              controller: _ctrl,
              hint: _searchHint,
              clearTooltip: '清空',
              onChanged: _onQueryChanged,
              onSubmitted: _search,
            ),
          ),
          SizedBox(
            width: 46,
            height: 46,
            child: ArchiveIconButton(
              key: const ValueKey('inline-search-close'),
              tooltip: '收起搜索',
              onPressed: () => Navigator.maybePop(context),
              icon: const ArchiveIcon(CupertinoIcons.xmark, size: 17),
            ),
          ),
        ],
      ),
    ),
  );

  /// Keep archive categories on one line beside the plugin selector.
  Widget _tabs(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 4, bottom: 4),
    child: LayoutBuilder(
      builder: (context, constraints) {
        // Keep labels whole when large text or a narrow screen needs scrolling.
        final labels = [for (final category in _categories) category.title];
        final scaler = MediaQuery.textScalerOf(context);
        var widest = 0.0;
        for (final label in labels) {
          final painter = TextPainter(
            text: TextSpan(
              text: label,
              style: const TextStyle(fontSize: 14, height: 1.4),
            ),
            textScaler: scaler,
            textDirection: Directionality.of(context),
            maxLines: 1,
          )..layout();
          widest = math.max(widest, painter.width);
          painter.dispose();
        }
        // AppGlassSegments cells are (width - 8 - 2 * gutter) / n wide with
        // a 4dp minimum gutter; a label needs its own width plus the 12dp
        // inset the control already budgets vertically.
        final needed = (widest + 12) * labels.length + 16;
        final segments = _segments(context);
        if (needed <= constraints.maxWidth) return segments;
        return SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: SizedBox(width: needed, child: segments),
        );
      },
    ),
  );

  Widget _segments(BuildContext context) => WenkuControls.segments<int>(
    context,
    key: const Key('search-category-tabs'),
    groupValue: _tabIndex,
    children: {
      for (var index = 0; index < _categories.length; index++)
        index: Text(_categories[index].title),
    },
    onValueChanged: (value) {
      if (value == null) return;
      _selectTab(value);
    },
  );

  Widget _content(BuildContext context, _SearchFeed feed) {
    if (_showSuggestions) {
      final filters = _filterBar(context);
      final top = _bodyTopInset(context);
      final suggestions = SearchSuggestionList(
        suggestions: _suggestions,
        onSelect: _search,
        topInset: filters == null ? top : 4,
      );
      if (filters == null) return suggestions;
      return Column(
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(homeGutter, top, homeGutter, 0),
            child: Align(alignment: Alignment.centerLeft, child: filters),
          ),
          Expanded(child: suggestions),
        ],
      );
    }
    // 输入框里的文字还没执行：只留过滤后的历史，不闪回热搜。
    if (_refining || _query.isEmpty) return _discoveryView(context);
    return LoadedContentSequence(
      generation: feed.initialized ? (_requestGeneration, _tabIndex) : null,
      child: _resultsView(context, feed),
    );
  }

  Widget _resultsView(BuildContext context, _SearchFeed feed) {
    if (!feed.initialized && feed.loading) {
      // Upstream SearchSkeleton carries its own safe-top + 76 inset.
      return const SearchSkeleton();
    }
    if (!feed.initialized && feed.error != null) {
      final notice = ContentNotice(
        icon: CupertinoIcons.wifi_exclamationmark,
        title: '搜索失败，请稍后重试',
        message: feed.error,
        onRetry: _loadMore,
      );
      if (_categoryFilters.isNotEmpty) {
        return _archiveResultsNotice(context, notice);
      }
      return _notice(context, notice);
    }
    final items = feed.results.visibleItems;
    if (items.isEmpty) {
      final filtered = _hasResultFilters;
      final notice = ContentNotice(
        icon: CupertinoIcons.search,
        title: _idQuery != null
            ? (_feeds.every((feed) => feed.results.items.isEmpty)
                  ? '未找到该 ID 对应的作品'
                  : '该分类下没有匹配的作品')
            : filtered
            ? '暂无符合筛选的作品'
            : '没有找到相关故事',
        message: _idQuery != null
            ? null
            : _hasLocalResultFilters
            ? '筛选只作用于已加载结果，可继续加载更多。'
            : '试试更短的名称或作者名',
        secondaryAction: _idQuery != null
            // A missing ID can still be searched as a keyword.
            ? GlassTextButton(
                onPressed: () => _search(_ctrl.text, asKeyword: true),
                child: const AppText('按关键词搜索'),
              )
            : feed.hasMore
            ? GlassTextButton(
                onPressed: feed.loading ? null : _loadMore,
                child: AppText(feed.loading ? '正在加载…' : '加载更多'),
              )
            : null,
      );
      // Keep the heading (and its filter controls) when filtering leaves no
      // rows, so the filters can still be changed in place.
      if (!filtered && _categoryFilters.isEmpty) {
        return _notice(context, notice);
      }
      return _archiveResultsNotice(context, notice);
    }
    return _resultItems(context, feed, items);
  }

  Widget _archiveResultsNotice(BuildContext context, Widget notice) => Padding(
    padding: EdgeInsets.only(top: _bodyTopInset(context)),
    child: Column(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 22),
          child: _resultsHeading(context, 0),
        ),
        Expanded(child: notice),
      ],
    ),
  );

  Widget _notice(BuildContext context, Widget notice) => Padding(
    padding: EdgeInsets.only(top: _bodyTopInset(context) - 20),
    child: notice,
  );

  /// 空查询时的发现区：最近搜索在前、热搜在后（版式在 [SearchDiscoveryView]）。
  Widget _discoveryView(BuildContext context) => SearchDiscoveryView(
    topInset: _bodyTopInset(context),
    leading: _filterBar(context),
    hot: _hot,
    history: _history,
    historyLoading: _historyLoading,
    filter: normalizeSearchQuery(_ctrl.text).toLowerCase(),
    onSearch: _search,
    onClearHistory: _confirmClearHistory,
    onRemoveHistory: _removeHistory,
  );

  /// Upstream `InlineSearchResults._buildResults`: a leading heading row,
  /// the responsive collection, then `FeedFooter`. fqapp's rating filter and
  /// layout switch sit on the heading row instead of a separate toolbar.
  Widget _resultItems(
    BuildContext context,
    _SearchFeed feed,
    List<MediaItem> items,
  ) => BookCollectionView.builder(
    controller: _scrollController,
    key: PageStorageKey((
      'search-results',
      _requestGeneration,
      _tabIndex,
      _searchPlugin?.id,
      _listView,
    )),
    leadingCount: 1,
    trailingCount: 1,
    grid: !_listView,
    masonry: true,
    masonryLayoutKey: _resultMasonryLayoutKey,
    physics: const AlwaysScrollableScrollPhysics(),
    padding: EdgeInsets.fromLTRB(
      22,
      _bodyTopInset(context),
      22,
      // Search covers the dock, so only the safe area is cleared (upstream
      // `InlineSearchResults`).
      MediaQuery.paddingOf(context).bottom + 24,
    ),
    itemCount: items.length + 2,
    itemBuilder: (context, index) {
      if (index == 0) {
        return LoadedContentItem(
          index: 0,
          child: _resultsHeading(context, items.length),
        );
      }
      // ID lookups have no pages, so they get no end marker.
      if (index == items.length + 1) {
        return _idQuery == null
            ? _footer(context, feed)
            : const SizedBox(height: 20);
      }
      final item = items[index - 1];
      return LoadedContentItem(
        key: ValueKey((item.kind, item.id)),
        index: index,
        placeholder: _listView
            ? const BookRowSkeleton()
            : const BookGridSkeleton(),
        child: KeyedSubtree(
          key: _resultKey(item),
          child: _listView
              ? SearchNovelRow(
                  key: ValueKey(('search-row', item.kind, item.id)),
                  item: item,
                  onTap: () => _openItem(item),
                )
              : SearchBookGridTile(
                  key: ValueKey(('search-grid', item.kind, item.id)),
                  item: item,
                  onTap: () => _openItem(item),
                ),
        ),
      );
    },
  );

  Widget? _filterBar(BuildContext context) {
    final plugin = _searchPlugin;
    final category = _categories[_tabIndex];
    final filters = _categoryFilters;
    final entryTag = _idQuery == null ? _entryTag : null;
    if (filters.isEmpty && entryTag == null) return null;
    return NovelFilterBar(
      filters: filters,
      selections: _selections,
      leadingTag: entryTag,
      onSelect: (filter, value) {
        if (!mounted ||
            !identical(plugin, _searchPlugin) ||
            _categories[_tabIndex] != category) {
          return;
        }
        _setPluginFilter(filter, value);
      },
      onClear: _clearLoadedFilters,
    );
  }

  Widget _resultsHeading(BuildContext context, int count) {
    final scheme = Theme.of(context).colorScheme;
    final secondary = TextStyle(
      color: scheme.onSurfaceVariant,
      fontSize: 13,
      height: 1.6,
    );
    return Padding(
      padding: const EdgeInsets.only(left: 6, bottom: 7),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            children: [
              Semantics(
                container: true,
                header: true,
                child: AppText(
                  // Upstream says 已显示 when results are filtered locally: the
                  // count only covers loaded pages and grows while paging.
                  _hasLocalResultFilters ? '已显示 $count 个结果' : '找到 $count 个结果',
                  maxLines: 1,
                  style: const TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 18,
                  ),
                ),
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ArchiveIconButton(
                    key: const Key('search-layout-toggle'),
                    tooltip: _listView ? '切换为封面视图' : '切换为列表视图',
                    onPressed: _toggleLayout,
                    icon: ArchiveIcon(
                      _listView
                          ? CupertinoIcons.square_grid_2x2
                          : CupertinoIcons.list_bullet,
                      size: 19,
                    ),
                  ),
                ],
              ),
            ],
          ),
          ?_filterBar(context),
          if (_idQuery != null)
            Row(
              children: [
                Expanded(child: AppText('按作品 ID 查找', style: secondary)),
                GlassTextButton(
                  compact: true,
                  onPressed: () => _search(_ctrl.text, asKeyword: true),
                  child: const AppText('按关键词搜索'),
                ),
              ],
            )
          else if (_hasLocalResultFilters)
            AppText('筛选已加载结果，可继续加载更多。', style: secondary),
        ],
      ),
    );
  }

  /// Upstream `FeedFooter`: skeleton while paging, a glass retry/continue
  /// button, and a plain 12sp end marker.
  Widget _footer(BuildContext context, _SearchFeed feed) {
    final style = TextStyle(
      color: Theme.of(context).colorScheme.onSurfaceVariant,
      fontSize: 12,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (feed.loading)
            BookCollectionSkeleton(rows: 2, label: '正在加载更多结果', grid: !_listView)
          else if (feed.error != null) ...[
            AppText('加载下一页失败', style: style),
            GlassTextButton(onPressed: _loadMore, child: const AppText('重试')),
          ] else if (_idQuery == null && feed.hasMore)
            GlassTextButton(onPressed: _loadMore, child: const AppText('加载更多'))
          else
            AppText('已经到底了', style: style),
        ],
      ),
    );
  }

  /// 经典搜索页：AppBar 里的实色搜索框 + 范围条 + 内容区。
  ///
  /// 数据仍然来自 [_SearchPageState]；这里只重排展示，不新建第二套请求、
  /// 分页或来源逻辑。
  Widget _classicPage(BuildContext context, _SearchFeed feed) {
    final palette = HomePalette.of(context);
    return Scaffold(
      backgroundColor: palette.canvas,
      appBar: AppBar(
        titleSpacing: 0,
        toolbarHeight:
            HomeHero.searchBarHeight +
            HomeHero.searchBarVerticalInsets.vertical,
        backgroundColor: palette.canvas,
        elevation: 0,
        scrolledUnderElevation: 0,
        title: Padding(
          padding: HomeHero.searchBarVerticalInsets,
          child: _classicSearchField(palette),
        ),
      ),
      body: Column(
        children: [
          ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: isWindowsDesktop ? 1180 : 840,
            ),
            child: SizedBox(
              height: ClassicSearchScopeBar.heightFor(context),
              child: _searchScope(
                context,
                ClassicSearchScopeBar(
                  categories: [
                    for (final category in _categories) category.title,
                  ],
                  selectedIndex: _tabIndex,
                  onSelectCategory: _selectTab,
                ),
                selectorHeight: ClassicSearchScopeBar.chipHeightFor(context),
              ),
            ),
          ),
          Expanded(
            child: Align(
              alignment: Alignment.topCenter,
              // 与首页同一个阅读宽度：非 Windows 压到 840dp 并居中。
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: isWindowsDesktop ? 1180 : 840,
                ),
                child: _classicContent(context, feed),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Uses the home search field's bounds with an editable input.
  Widget _classicSearchField(HomePalette palette) => Container(
    key: const ValueKey('expanded-search-bar'),
    height: HomeHero.searchBarHeight,
    margin: const EdgeInsets.only(right: homeGutter),
    decoration: BoxDecoration(
      color: palette.searchBar,
      borderRadius: BorderRadius.circular(HomeHero.searchBarRadius),
    ),
    child: TextField(
      key: const Key('search-input'),
      controller: _ctrl,
      focusNode: _searchFocus,
      textInputAction: TextInputAction.search,
      textAlignVertical: TextAlignVertical.center,
      style: TextStyle(fontSize: 14, color: palette.ink),
      decoration: InputDecoration(
        isDense: true,
        hintText: _searchHint,
        hintStyle: TextStyle(fontSize: 13.5, color: palette.muted),
        contentPadding: const EdgeInsets.symmetric(horizontal: 16),
        border: InputBorder.none,
        enabledBorder: InputBorder.none,
        focusedBorder: InputBorder.none,
        suffixIconConstraints: const BoxConstraints(
          minWidth: HomeHero.searchBarHeight,
          maxHeight: HomeHero.searchBarHeight,
        ),
        suffixIcon: ValueListenableBuilder<TextEditingValue>(
          valueListenable: _ctrl,
          builder: (context, value, _) => Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (value.text.isNotEmpty)
                IconButton(
                  tooltip: '清空',
                  icon: Icon(LucideIcons.x, size: 16, color: palette.muted),
                  onPressed: _clearSearchInput,
                ),
              IconButton(
                tooltip: '搜索',
                icon: const Icon(
                  LucideIcons.search,
                  size: 17,
                  color: HomePalette.accent,
                ),
                onPressed: () => _search(_ctrl.text),
              ),
            ],
          ),
        ),
      ),
      onChanged: _onQueryChanged,
      onSubmitted: _search,
    ),
  );

  Widget _classicContent(BuildContext context, _SearchFeed feed) {
    if (_showSuggestions) {
      final filters = _classicDraftFilters(context);
      final suggestions = ClassicSearchSuggestionList(
        suggestions: _suggestions,
        onSelect: _search,
      );
      if (filters == null) return suggestions;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          filters,
          Expanded(child: suggestions),
        ],
      );
    }
    // 输入框里的文字还没执行：只留过滤后的历史，不闪回热搜，也不显示
    // 属于结果区的工具条。
    if (_refining) {
      return _classicDiscoveryView(context, showToolbar: false);
    }
    if (_query.isEmpty) {
      return _classicDiscoveryView(context, showToolbar: true);
    }
    return _classicResultsView(context, feed);
  }

  Widget _classicToolbar(BuildContext context) => ClassicSearchContentToolbar(
    listView: _listView,
    onToggleLayout: _toggleLayout,
    showFilterHint: _hasLocalResultFilters,
    filters: _filterBar(context),
  );

  Widget _classicIdHint(BuildContext context) => ClassicSearchIdLookupHint(
    onKeywordSearch: () => _search(_ctrl.text, asKeyword: true),
  );

  Widget? _classicDraftFilters(BuildContext context) {
    final filters = _filterBar(context);
    return filters == null
        ? null
        : Padding(
            padding: const EdgeInsets.symmetric(horizontal: homeGutter),
            child: filters,
          );
  }

  /// 空查询时的发现区：搜索历史在前、热搜在后（版式在
  /// [ClassicSearchDiscoveryView]）。工具条只在真正的空查询页出现。
  Widget _classicDiscoveryView(
    BuildContext context, {
    required bool showToolbar,
  }) => ClassicSearchDiscoveryView(
    leading: showToolbar
        ? _classicToolbar(context)
        : _classicDraftFilters(context),
    hot: _hot,
    history: _history,
    historyLoading: _historyLoading,
    filter: normalizeSearchQuery(_ctrl.text).toLowerCase(),
    onSearch: _search,
    onClearHistory: _confirmClearHistory,
    onRemoveHistory: _removeHistory,
  );

  Widget _classicResultsView(BuildContext context, _SearchFeed feed) {
    if (!feed.initialized && feed.loading) {
      return _classicResultsShell(
        context,
        const Center(child: CircularProgressIndicator()),
      );
    }
    if (!feed.initialized && feed.error != null) {
      return _classicResultsShell(
        context,
        Center(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  feed.error!,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
                _classicPaginationFooter(context, feed),
              ],
            ),
          ),
        ),
      );
    }
    final items = feed.results.visibleItems;
    if (items.isEmpty) {
      return _classicResultsShell(
        context,
        Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(_classicEmptyMessage(feed)),
              if (feed.hasMore || feed.loading || feed.error != null)
                _classicPaginationFooter(context, feed),
            ],
          ),
        ),
      );
    }
    return _classicResultItems(context, feed, items);
  }

  /// 结果态的外壳：工具条是内容区第一行，ID 提示行只在结果态出现。
  /// 空结果 / 首屏加载 / 首屏失败没有可滚动内容，也沿用同一层工具条。
  Widget _classicResultsShell(BuildContext context, Widget body) => Column(
    children: [
      _classicToolbar(context),
      if (_idQuery != null) _classicIdHint(context),
      Expanded(child: body),
    ],
  );

  String _classicEmptyMessage(_SearchFeed feed) {
    if (_idQuery != null) {
      return _feeds.every((feed) => feed.results.items.isEmpty)
          ? '未找到该 ID 对应的作品'
          : '该分类下没有匹配的作品';
    }
    if (_hasResultFilters) return '暂无符合筛选的作品';
    return feed.hasMore ? '当前页暂无匹配结果' : '无结果';
  }

  Widget _classicResultItems(
    BuildContext context,
    _SearchFeed feed,
    List<MediaItem> items,
  ) {
    // 与档案主题共用同一个 PageStorageKey：切换样式后回到同样的已加载
    // 内容位置，而不是回到顶部。
    final storageKey = PageStorageKey((
      'search-results',
      _requestGeneration,
      _tabIndex,
      _searchPlugin?.id,
      _listView,
    ));
    final queryPattern = _idQuery == null
        ? RegExp(RegExp.escape(_query), caseSensitive: false, unicode: true)
        : null;
    Widget resultBuilder(BuildContext context, int index) {
      final item = items[index];
      return KeyedSubtree(
        key: _resultKey(item),
        child: _listView
            ? ClassicSearchResultRow(
                key: ValueKey(('search-row', item.kind, item.id)),
                item: item,
                queryPattern: queryPattern,
                onTap: () => _openItem(item),
              )
            : ClassicSearchResultCard(
                key: ValueKey(('search-grid', item.kind, item.id)),
                item: item,
                queryPattern: queryPattern,
                onTap: () => _openItem(item),
              ),
      );
    }

    return CustomScrollView(
      key: storageKey,
      controller: _scrollController,
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      slivers: [
        SliverToBoxAdapter(child: _classicToolbar(context)),
        if (_idQuery != null)
          SliverToBoxAdapter(child: _classicIdHint(context)),
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(homeGutter, 12, homeGutter, 0),
          sliver: _listView
              ? ClassicSearchResultSliver(
                  itemCount: items.length,
                  itemBuilder: resultBuilder,
                )
              : BookCollectionSliver(
                  grid: true,
                  masonry: true,
                  masonryLayoutKey: _resultMasonryLayoutKey,
                  gridDensity: ClassicSearchResultCard.gridDensity,
                  itemCount: items.length,
                  itemBuilder: resultBuilder,
                ),
        ),
        if (_idQuery == null)
          SliverToBoxAdapter(child: _classicPaginationFooter(context, feed)),
      ],
    );
  }

  /// 流尾三态：加载中 / 失败可重试 / 没有更多了。文字用次级色，底部让出
  /// 系统导航栏。
  Widget _classicPaginationFooter(BuildContext context, _SearchFeed feed) {
    final palette = HomePalette.of(context);
    final style = TextStyle(fontSize: 12, height: 1.2, color: palette.muted);
    final safeBottom = MediaQuery.paddingOf(context).bottom;
    if (feed.loading) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 18),
        child: Center(
          child: SizedBox.square(
            dimension: 20,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: palette.muted,
            ),
          ),
        ),
      );
    }
    if (feed.error != null) {
      return Padding(
        padding: EdgeInsets.only(top: 16, bottom: 24 + safeBottom),
        child: GestureDetector(
          onTap: _loadMore,
          behavior: HitTestBehavior.opaque,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 44),
            child: Center(child: Text('加载失败，点击重试', style: style)),
          ),
        ),
      );
    }
    if (!feed.hasMore) {
      return Padding(
        padding: EdgeInsets.only(top: 16, bottom: 24 + safeBottom),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(width: 12, height: 1, color: palette.muted),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Text('没有更多了', style: style),
              ),
              Container(width: 12, height: 1, color: palette.muted),
            ],
          ),
        ),
      );
    }
    return Padding(
      padding: EdgeInsets.only(top: 8, bottom: 24 + safeBottom),
      child: Center(
        child: TextButton(
          onPressed: _loadMore,
          style: TextButton.styleFrom(
            foregroundColor: palette.muted,
            minimumSize: const Size(0, 44),
            padding: const EdgeInsets.symmetric(horizontal: 12),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          child: const Text(
            '加载更多',
            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500),
          ),
        ),
      ),
    );
  }

  void _selectTab(int index) {
    if (index == _tabIndex) return;
    setState(() => _tabIndex = index);
    if (_query.isEmpty) return;
    final feed = _feeds[index];
    if (!feed.initialized && feed.error == null) {
      _loadTab(index);
    } else {
      _scheduleLoadMoreIfNeeded(index, _requestGeneration);
    }
  }

  void _openItem(MediaItem item) {
    openBookDetail(context, item, novelRegistry: _plugins);
  }
}

/// 搜索页可选的作品类型。
enum SearchCategory {
  general('综合', 1),
  book('小说', 3, 'book'),
  video('短剧', 11, 'video'),
  manju('漫剧', 11, 'manju'),
  manga('漫画', 8, 'manga'),
  audio('听书', 2, 'audio');

  const SearchCategory(this.title, this.tabType, [this.kind]);

  final String title;
  final int tabType;
  final String? kind;

  String get sourceTitle => switch (this) {
    book => '书籍',
    manju => '短剧',
    _ => title,
  };
}

class _SearchResultAnchor {
  const _SearchResultAnchor({
    required this.identity,
    required this.distanceAboveVisibleTop,
  });

  /// 来源限定的 `kind:id`。
  final String identity;

  /// 作品顶部在“可见内容顶”之上多少像素；负数表示作品从可见内容顶
  /// 下方开始。
  final double distanceAboveVisibleTop;
}

class _SearchFeed {
  final results = FilteredMediaResults();
  bool initialized = false;
  bool loading = false;
  bool hasMore = false;
  int nextOffset = 0;
  final mediaOffsets = {
    SearchCategory.video: 0,
    SearchCategory.manga: 0,
    SearchCategory.audio: 0,
  };
  int nextNovelOffset = 0;
  bool mainExhausted = false;
  bool novelExhausted = false;
  BackendRequest? pluginRequest;
  String? pluginCursor;
  final pluginCursors = <String>{};
  String? error;
}
