import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../models/search_discovery.dart';
import '../wenku/wenku_ui.dart';
import 'search_discovery_controls.dart';

const double _searchGutter = 24;

/// Query suggestions follow the archive's plain 48dp result rows.
class SearchSuggestionList extends StatelessWidget {
  final List<SearchSuggestion> suggestions;
  final ValueChanged<String> onSelect;
  final double topInset;
  final bool embedded;

  const SearchSuggestionList({
    super.key,
    required this.suggestions,
    required this.onSelect,
    this.topInset = 0,
    this.embedded = false,
  });

  @override
  Widget build(BuildContext context) {
    if (suggestions.isEmpty) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    return ListView.separated(
      key: const Key('search_suggestions'),
      primary: false,
      physics: embedded ? const NeverScrollableScrollPhysics() : null,
      shrinkWrap: embedded,
      padding: EdgeInsets.only(top: topInset),
      itemCount: suggestions.length,
      separatorBuilder: (context, _) => Divider(
        height: 1,
        thickness: .7,
        indent: _searchGutter,
        endIndent: _searchGutter,
      ),
      itemBuilder: (context, index) {
        final suggestion = suggestions[index];
        return JellyTapSurface(
          key: ValueKey('search_suggestion_${suggestion.text}'),
          onTap: () => onSelect(suggestion.text),
          child: SizedBox(
            height: 48,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: _searchGutter),
              child: Row(
                children: [
                  ArchiveIcon(
                    CupertinoIcons.search,
                    size: 15,
                    color: scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 12),
                  Expanded(child: _SuggestionText(suggestion: suggestion)),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Keeps the upstream `<em>` match emphasis without introducing a second accent.
class _SuggestionText extends StatelessWidget {
  final SearchSuggestion suggestion;

  const _SuggestionText({required this.suggestion});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final base = TextStyle(
      color: scheme.onSurfaceVariant,
      fontSize: 14,
      height: 1.4,
    );
    final marked = base.copyWith(
      color: scheme.onSurface,
      fontWeight: FontWeight.w600,
    );
    final parts = splitSearchHighlight(suggestion.highlighted);
    if (parts.isEmpty) {
      return Text(
        suggestion.text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: base,
      );
    }
    return RichText(
      maxLines: 1,
      textScaler: MediaQuery.textScalerOf(context),
      overflow: TextOverflow.ellipsis,
      text: TextSpan(
        style: base,
        children: [
          for (final part in parts)
            TextSpan(text: part.$1, style: part.$2 ? marked : base),
        ],
      ),
    );
  }
}

/// Splits `<em>x</em>` into (text, isHighlighted) runs; the tags are dropped.
List<(String, bool)> splitSearchHighlight(String raw) {
  if (raw.isEmpty || !raw.contains('<em>')) return const [];
  final out = <(String, bool)>[];
  var rest = raw;
  while (rest.isNotEmpty) {
    final start = rest.indexOf('<em>');
    if (start < 0) {
      out.add((rest, false));
      break;
    }
    if (start > 0) out.add((rest.substring(0, start), false));
    final end = rest.indexOf('</em>', start);
    if (end < 0) {
      out.add((rest.substring(start + 4), true));
      break;
    }
    out.add((rest.substring(start + 4, end), true));
    rest = rest.substring(end + 5);
  }
  return out.where((part) => part.$1.isNotEmpty).toList();
}

/// The hot board keeps fqapp's live discovery data in the upstream index style.
class HotSearchBoard extends StatelessWidget {
  static const maxRows = 10;

  final HotSearch hot;
  final ValueChanged<String> onSelect;

  const HotSearchBoard({super.key, required this.hot, required this.onSelect});

  @override
  Widget build(BuildContext context) {
    if (hot.isEmpty) return const SizedBox.shrink();
    return SearchHotBoardPanel(
      hot: hot,
      builder: (entries, start, actions) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const ArchiveSection(
            title: '热搜榜',
            code: '02 / TRENDING INDEX',
            subtitle: '按当前热度排列',
          ),
          Align(alignment: Alignment.centerRight, child: actions),
          const SizedBox(height: 10),
          Column(
            key: const Key('search_hot_words'),
            children: [
              for (var index = 0; index < entries.length; index++)
                _HotRow(
                  entry: entries[index],
                  rank: start + index + 1,
                  onTap: () => onSelect(entries[index].title),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Theme-specific boards share the same visibility preference and rotate the
/// already fetched ranking. Changing a batch never issues another web request.
class SearchHotBoardPanel extends StatefulWidget {
  const SearchHotBoardPanel({
    super.key,
    required this.hot,
    required this.builder,
  });
  final HotSearch hot;
  final Widget Function(List<HotSearchEntry> entries, int start, Widget actions)
  builder;

  @override
  State<SearchHotBoardPanel> createState() => _SearchHotBoardPanelState();
}

class _SearchHotBoardPanelState extends State<SearchHotBoardPanel> {
  static const _key = 'search.showHotBoard.v1';
  static Future<void> _writes = Future.value();
  static Zone _writeZone = Zone.current;
  static int _pendingWrites = 0;
  bool _visible = true;
  int _page = 0;
  int _changes = 0;
  String? _preferenceError;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final generation = _changes;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (mounted && generation == _changes) {
        setState(() => _visible = prefs.getBool(_key) ?? true);
      }
    } catch (error) {
      if (mounted) setState(() => _preferenceError = '热搜显示设置暂不可用');
    }
  }

  void _visibility(bool visible) {
    ++_changes;
    setState(() {
      _visible = visible;
      _preferenceError = null;
    });
    if (!identical(_writeZone, Zone.current) && _pendingWrites == 0) {
      _writeZone = Zone.current;
      _writes = Future.value();
    }
    ++_pendingWrites;
    final operation = _writes.then((_) async {
      final prefs = await SharedPreferences.getInstance();
      if (!await prefs.setBool(_key, visible)) throw StateError('热搜显示设置保存失败');
    });
    _writes = operation.whenComplete(() => --_pendingWrites).catchError((
      Object error,
    ) {
      if (mounted) setState(() => _preferenceError = '热搜显示设置未保存，下次打开可能恢复');
    });
  }

  @override
  Widget build(BuildContext context) {
    final entries = widget.hot.entries;
    if (entries.isEmpty) return const SizedBox.shrink();
    if (!_visible) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextButton.icon(
            onPressed: () => _visibility(true),
            icon: const Icon(Icons.trending_up, size: 18),
            label: const Text('显示热搜榜'),
          ),
          if (_preferenceError case final message?) Text(message),
        ],
      );
    }
    final pages = (entries.length / HotSearchBoard.maxRows).ceil();
    final page = _page % pages;
    final start = page * HotSearchBoard.maxRows;
    final visible = entries
        .skip(start)
        .take(HotSearchBoard.maxRows)
        .toList(growable: false);
    final actions = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (pages > 1)
          TextButton.icon(
            key: const Key('search_hot_next'),
            onPressed: () => setState(() => _page = (page + 1) % pages),
            icon: const Icon(Icons.refresh, size: 16),
            label: const Text('换一换'),
          ),
        IconButton(
          tooltip: '隐藏热搜榜',
          onPressed: () => _visibility(false),
          icon: const Icon(Icons.close, size: 18),
        ),
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        widget.builder(visible, start, actions),
        if (_preferenceError case final message?)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(message),
          ),
      ],
    );
  }
}

class _HotRow extends StatelessWidget {
  final HotSearchEntry entry;
  final int rank;
  final VoidCallback onTap;

  const _HotRow({required this.entry, required this.rank, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final top = rank <= 3;
    return JellyTapSurface(
      key: ValueKey('search_hot_${entry.title}'),
      onTap: onTap,
      child: SizedBox(
        height: 44,
        child: Row(
          children: [
            SizedBox(
              width:
                  MediaQuery.textScalerOf(
                    context,
                  ).scale(13.5).clamp(22, 64).toDouble() *
                  1.25,
              child: Text(
                '$rank',
                style: TextStyle(
                  color: top ? scheme.onSurface : scheme.onSurfaceVariant,
                  fontSize: top ? 14 : 12.5,
                  height: 1.2,
                  fontWeight: top ? FontWeight.w700 : FontWeight.w500,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
            Expanded(
              child: Text(
                entry.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: scheme.onSurface,
                  fontSize: 13.5,
                  height: 1.4,
                  fontWeight: top ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ),
            if (entry.badge.isNotEmpty) ...[
              const SizedBox(width: 8),
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: MediaQuery.sizeOf(context).width * .22,
                ),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 5,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.onSurface.withValues(alpha: .055),
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Text(
                    entry.badge,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: scheme.onSurfaceVariant,
                      fontSize: 9.5,
                      height: 1.2,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ],
            if (entry.hotValue.isNotEmpty) ...[
              const SizedBox(width: 8),
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: MediaQuery.sizeOf(context).width * .27,
                ),
                child: Text(
                  entry.hotValue,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: scheme.onSurfaceVariant,
                    fontSize: 11,
                    height: 1.2,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Search landing content: the upstream `RecentSearches` block first (omitted
/// when empty, as upstream), then fqapp's live hot index.
class SearchDiscoveryView extends StatelessWidget {
  final HotSearch hot;
  final Widget? actions;
  final Widget? placeholder;
  final List<String> history;
  final bool historyLoading;
  final String filter;
  final ValueChanged<String> onSearch;
  final VoidCallback onClearHistory;
  final ValueChanged<String> onRemoveHistory;
  final double topInset;

  const SearchDiscoveryView({
    super.key,
    required this.hot,
    this.actions,
    this.placeholder,
    required this.history,
    required this.historyLoading,
    required this.filter,
    required this.onSearch,
    required this.onClearHistory,
    required this.onRemoveHistory,
    this.topInset = 0,
  });

  @override
  Widget build(BuildContext context) {
    final visible = filter.isEmpty
        ? history
        : history
              .where((item) => item.toLowerCase().contains(filter))
              .toList(growable: false);
    final showHot = filter.isEmpty && hot.isNotEmpty;
    return ListView(
      padding: EdgeInsets.fromLTRB(
        _searchGutter,
        topInset,
        _searchGutter,
        // Search covers the dock, so only the safe area is cleared (upstream
        // `InlineSearchResults`).
        MediaQuery.paddingOf(context).bottom + 24,
      ),
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      children: [
        if (!historyLoading && visible.isNotEmpty)
          _RecentSearches(
            queries: visible,
            filtering: filter.isNotEmpty,
            onRecall: onSearch,
            onClear: onClearHistory,
            onRemove: onRemoveHistory,
          ),
        ?actions,
        if (showHot)
          HotSearchBoard(hot: hot, onSelect: onSearch)
        else if (!historyLoading && visible.isEmpty && actions == null)
          placeholder ??
              AppText(
                filter.isEmpty ? '搜索名称或作品 ID，开始寻找故事。' : '没有匹配的搜索记录',
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
      ],
    );
  }
}

/// Upstream `recent_searches.dart`. fqapp keeps per-query removal: a long
/// press removes one entry instead of a permanent × on every chip.
class _RecentSearches extends StatelessWidget {
  const _RecentSearches({
    required this.queries,
    required this.filtering,
    required this.onRecall,
    required this.onClear,
    required this.onRemove,
  });

  final List<String> queries;
  final bool filtering;
  final ValueChanged<String> onRecall;
  final VoidCallback onClear;
  final ValueChanged<String> onRemove;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 22),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            const Expanded(
              child: AppText(
                '最近搜索',
                style: TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
            GlassIconButton(
              icon: CupertinoIcons.trash,
              label: '清空最近搜索',
              onPressed: onClear,
            ),
          ],
        ),
        SearchHistoryWrap(
          entries: queries,
          filtering: filtering,
          builder: (query) => Semantics(
            onLongPressHint: '删除这条记录',
            child: GestureDetector(
              onLongPress: () {
                AppHaptics.play(context, HapticCue.action);
                onRemove(query);
              },
              child: JellyTapSurface(
                key: ValueKey('search_history_$query'),
                onTap: () => onRecall(query),
                child: Container(
                  constraints: const BoxConstraints(minHeight: 44),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 11,
                  ),
                  decoration: BoxDecoration(
                    color: Theme.of(
                      context,
                    ).colorScheme.onSurface.withValues(alpha: .055),
                    borderRadius: BorderRadius.circular(18),
                  ),
                  child: AppText(
                    query,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    ),
  );
}
