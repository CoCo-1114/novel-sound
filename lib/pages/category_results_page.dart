import 'dart:async';

import 'package:flutter_lucide/flutter_lucide.dart';
import 'package:material_ui/material_ui.dart';

import '../models/media_item.dart';
import '../services/desktop_platform.dart';
import '../services/novel_plugins.dart';
import '../widgets/app_ui/app_ui_scope.dart';
import '../widgets/home/home_design.dart';
import '../widgets/home/home_feed_states.dart';
import '../widgets/home/home_shelf.dart' show homeGutter;
import '../widgets/home/home_stream_footer.dart';
import '../widgets/search/classic_search_content_toolbar.dart';
import '../widgets/search/classic_search_result_row.dart';
import '../widgets/search/novel_filter_bar.dart';
import '../widgets/search/search_media_tile.dart';
import '../widgets/wenku/book_collection_layout.dart';
import 'detail_page.dart';

typedef CategoryResultsLoader =
    Future<NovelCategoryResultsPage> Function({
      String? cursor,
      Map<String, String> filters,
    });

/// Displays paginated works for a selected category tag and optional filter
/// dimensions returned by the plugin.
class CategoryResultsPage extends StatefulWidget {
  const CategoryResultsPage({
    super.key,
    required this.title,
    required this.loader,
    required this.registry,
    this.initialFilters = const [],
  });

  final String title;
  final CategoryResultsLoader loader;
  final NovelPluginRegistry registry;
  final List<NovelSearchFilter> initialFilters;

  @override
  State<CategoryResultsPage> createState() => _CategoryResultsPageState();
}

class _CategoryResultsPageState extends State<CategoryResultsPage> {
  final _items = <MediaItem>[];
  late List<NovelSearchFilter> _filters = widget.initialFilters;
  final _selections = <String, String>{};
  String? _cursor;
  bool _loading = false;
  bool _failed = false;
  bool _listView = true;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Map<String, String> get _remoteSelections =>
      remoteNovelFilterSelections(_filters, _selections);

  bool _matchesLocalFilters(MediaItem item) =>
      matchesLocalNovelFilters(item, _filters, _selections);

  void _adoptFilters(List<NovelSearchFilter>? nextFilters) {
    if (nextFilters == null || nextFilters.isEmpty) return;
    _filters = nextFilters;
    reconcileNovelFilterSelections(nextFilters, _selections);
  }

  Future<void> _load() async {
    if (_loading) return;
    final generation = _generation;
    final cursor = _cursor;
    final remoteFilters = _remoteSelections;
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final page = await widget.loader(cursor: cursor, filters: remoteFilters);
      if (!mounted || generation != _generation) return;
      final keys = {for (final item in _items) (item.kind, item.id)};
      setState(() {
        _items.addAll(
          page.items.where((item) => keys.add((item.kind, item.id))),
        );
        _cursor = page.nextCursor == cursor ? null : page.nextCursor;
        _adoptFilters(page.filters);
        _loading = false;
      });
    } catch (_) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _failed = true;
        _loading = false;
      });
    }
  }

  void _reloadFromStart() {
    ++_generation;
    setState(() {
      _items.clear();
      _cursor = null;
      _loading = false;
      _failed = false;
    });
    unawaited(_load());
  }

  void _setFilter(NovelSearchFilter filter, String value) {
    if ((_selections[filter.id] ?? '') == value) return;
    setState(() {
      if (value.isEmpty) {
        _selections.remove(filter.id);
      } else {
        _selections[filter.id] = value;
      }
    });
    if (filter.field == null) {
      _reloadFromStart();
    }
  }

  void _clearFilters() {
    if (_selections.isEmpty) return;
    final reload = _remoteSelections.isNotEmpty;
    setState(() => _selections.clear());
    if (reload) _reloadFromStart();
  }

  Widget _content(List<MediaItem> visibleItems, {required bool classic}) {
    if (_items.isEmpty && _loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_items.isEmpty && _failed) {
      return HomeStateView(
        icon: LucideIcons.cloud_off,
        title: '分类结果加载失败',
        actionLabel: '重试',
        onAction: _load,
        scrollable: true,
      );
    }
    if (visibleItems.isEmpty) {
      return HomeStateView(
        icon: LucideIcons.search,
        title: _selections.isNotEmpty ? '暂无符合筛选条件的作品' : '暂无符合条件的作品',
        actionLabel: _cursor != null ? '加载更多' : null,
        onAction: _cursor != null ? _load : null,
        scrollable: true,
      );
    }
    Widget resultRow(BuildContext context, int index) {
      final item = visibleItems[index];
      void open() => unawaited(
        openBookDetail(context, item, novelRegistry: widget.registry),
      );
      if (classic) {
        return _listView
            ? ClassicSearchResultRow(item: item, onTap: open)
            : ClassicSearchResultCard(item: item, onTap: open);
      }
      return _listView
          ? SearchNovelRow(item: item, onTap: open)
          : SearchBookGridTile(item: item, onTap: open);
    }

    final gutter = classic ? homeGutter : 20.0;
    return CustomScrollView(
      slivers: [
        SliverPadding(
          padding: EdgeInsets.symmetric(horizontal: gutter, vertical: 8),
          sliver: SliverMainAxisGroup(
            slivers: [
              if (!_listView)
                BookCollectionSliver(
                  grid: true,
                  masonry: true,
                  gridDensity: classic
                      ? ClassicSearchResultCard.gridDensity
                      : const BookGridDensity.auto(),
                  masonryLayoutKey: (
                    _generation,
                    Object.hashAllUnordered(
                      _selections.entries.map(
                        (entry) => (entry.key, entry.value),
                      ),
                    ),
                  ),
                  itemCount: visibleItems.length,
                  itemBuilder: resultRow,
                )
              else if (classic)
                ClassicSearchResultSliver(
                  itemCount: visibleItems.length,
                  itemBuilder: resultRow,
                )
              else
                SliverList.builder(
                  itemCount: visibleItems.length,
                  itemBuilder: resultRow,
                ),
              SliverToBoxAdapter(child: _footer()),
            ],
          ),
        ),
      ],
    );
  }

  Widget _footer() {
    if (_loading) return const HomeStreamFooter.loading();
    if (_failed) return HomeStreamFooter.retry(onRetry: _load);
    if (_cursor == null) return const HomeStreamFooter.done();
    return Center(
      child: TextButton(onPressed: _load, child: const Text('加载更多')),
    );
  }

  @override
  Widget build(BuildContext context) {
    final visibleItems = _items
        .where(_matchesLocalFilters)
        .toList(growable: false);
    final classic = AppUiScope.isClassic(context);
    final palette = HomePalette.of(context);
    return Scaffold(
      backgroundColor: classic ? palette.canvas : null,
      appBar: AppBar(
        title: Text(widget.title),
        backgroundColor: classic ? palette.canvas : null,
        scrolledUnderElevation: classic ? 0 : null,
      ),
      body: SafeArea(
        top: false,
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: isWindowsDesktop ? 1180 : 840,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ClassicSearchContentToolbar(
                  listView: _listView,
                  onToggleLayout: () => setState(() => _listView = !_listView),
                  filters: _filters.isEmpty
                      ? null
                      : NovelFilterBar(
                          filters: _filters,
                          selections: _selections,
                          onSelect: _setFilter,
                          onClear: _clearFilters,
                        ),
                ),
                Expanded(child: _content(visibleItems, classic: classic)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
