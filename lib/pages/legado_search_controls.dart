part of 'legado_book_pages.dart';

extension _AggregateSearchControls on _LegadoSearchPageState {
  List<Widget> _searchFilterActions() => [
    Tooltip(
      message: '只显示书名或作者完全匹配的结果',
      child: FilterChip(
        key: const Key('novel-search-exact-only-mode'),
        label: const Text('精确匹配'),
        selected: _exactOnly,
        onSelected: (value) => _changeControls(() {
          _pinnedOrder = null;
          _exactOnly = value;
        }),
      ),
    ),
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
      onSelected: (value) => _changeControls(() {
        _sort = value;
        _pinnedOrder = null;
        _sorted = null;
      }),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [Text(_sort.label), const Icon(Icons.arrow_drop_down)],
        ),
      ),
    ),
    if (_embedded)
      FilterChip(
        label: const Text('简繁同搜'),
        selected: _searchVariants,
        onSelected: _searchPreferencesLoaded ? _setSearchVariants : null,
      ),
    if (_source == null)
      PopupMenuButton<int>(
        tooltip: '搜索并发数',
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
          _changeControls(() => _parallelism = value);
          // A retry keeps its original failed-source set. The limit applies
          // to the next search or retry without widening the active request.
          if (_searching && _beforeRetry == null) unawaited(_doSearch());
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.tune, size: 18),
              const SizedBox(width: 4),
              Text('并发 $_parallelism'),
            ],
          ),
        ),
      ),
  ];

  Widget _embeddedControls(BuildContext context, int count) {
    final palette = HomePalette.of(context);
    final filterCount =
        (_exactOnly ? 1 : 0) +
        (_sort != _NovelSearchSort.relevance ? 1 : 0) +
        (_contentKind != null ? 1 : 0);
    final status = _total > 0
        ? '共 $count 本 · ${_beforeRetry == null ? "" : "重试 "}$_completed/$_total 个来源${_failed == 0 ? "" : " · 失败 $_failed"}'
        : _searching
        ? '正在读取来源'
        : _failures.isNotEmpty
        ? '来源加载失败'
        : null;
    return _AggregateEmbeddedControls(
      activeFilters: filterCount,
      filterPanel: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: _searchFilterActions(),
          ),
          if (_resultKinds.length > 1 || _contentKind != null)
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                ChoiceChip(
                  label: const Text('全部类型'),
                  selected: _contentKind == null,
                  onSelected: (_) => _changeControls(() {
                    _contentKind = null;
                    _pinnedOrder = null;
                  }),
                ),
                for (final kind in _resultKinds)
                  ChoiceChip(
                    label: Text(_kindTitle(kind)),
                    selected: _contentKind == kind,
                    onSelected: (_) => _changeControls(() {
                      _contentKind = kind;
                      _pinnedOrder = null;
                    }),
                  ),
              ],
            ),
        ],
      ),
      layoutToggle: widget.onToggleLayout == null
          ? null
          : SearchLayoutToggle(
              layout: widget.resultLayout,
              onToggle: widget.onToggleLayout!,
            ),
      status: status,
      onSourceStatus: _sourceStatuses.isEmpty ? null : _showSourceProgress,
      onStop: _searching ? _cancelSearch : null,
      onFailures: !_searching && _failures.isNotEmpty ? _showFailures : null,
      onRetry: !_searching && _failures.any((item) => item.target != null)
          ? () => _doSearch(retryAll: true)
          : null,
      progress: _searching
          ? _progress(context)
          : ColoredBox(color: palette.line),
    );
  }
}

enum _AggregateSourceAction { failures, retry }

class _AggregateEmbeddedControls extends StatefulWidget {
  const _AggregateEmbeddedControls({
    required this.activeFilters,
    required this.filterPanel,
    required this.layoutToggle,
    required this.status,
    required this.onSourceStatus,
    required this.onStop,
    required this.onFailures,
    required this.onRetry,
    required this.progress,
  });

  final int activeFilters;
  final Widget filterPanel;
  final Widget? layoutToggle;
  final String? status;
  final VoidCallback? onSourceStatus;
  final VoidCallback? onStop;
  final VoidCallback? onFailures;
  final VoidCallback? onRetry;
  final Widget progress;

  @override
  State<_AggregateEmbeddedControls> createState() =>
      _AggregateEmbeddedControlsState();
}

class _AggregateEmbeddedControlsState
    extends State<_AggregateEmbeddedControls> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    void toggle() => setState(() => _expanded = !_expanded);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsetsDirectional.only(
            start: homeGutter,
            end: homeGutter - 8,
          ),
          child: Row(
            children: [
              Expanded(
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: SearchFilterToggle(
                    activeCount: widget.activeFilters,
                    expanded: _expanded,
                    onToggleExpanded: toggle,
                  ),
                ),
              ),
              ?widget.layoutToggle,
            ],
          ),
        ),
        if (_expanded)
          Container(
            key: const Key('search-filter-panel'),
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(context).height * .28,
            ),
            margin: const EdgeInsets.symmetric(
              horizontal: homeGutter,
              vertical: 4,
            ),
            decoration: BoxDecoration(
              color: palette.surface,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: palette.line),
            ),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(10),
              child: widget.filterPanel,
            ),
          ),
        if (widget.status case final status?)
          Padding(
            padding: const EdgeInsetsDirectional.only(
              start: homeGutter,
              end: homeGutter - 8,
            ),
            child: Row(
              children: [
                Expanded(
                  child: Tooltip(
                    message: '来源状态',
                    child: InkWell(
                      onTap: widget.onSourceStatus,
                      borderRadius: BorderRadius.circular(8),
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(minHeight: 44),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                status,
                                maxLines:
                                    MediaQuery.textScalerOf(context).scale(12) >
                                        16
                                    ? 2
                                    : 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: palette.muted,
                                ),
                              ),
                            ),
                            if (widget.onSourceStatus != null)
                              Icon(
                                LucideIcons.chevron_down,
                                size: 14,
                                color: palette.muted,
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                if (widget.onStop != null)
                  TextButton(onPressed: widget.onStop, child: const Text('停止')),
                if (widget.onFailures != null)
                  PopupMenuButton<_AggregateSourceAction>(
                    tooltip: '来源操作',
                    icon: Icon(
                      LucideIcons.ellipsis,
                      size: 18,
                      color: palette.muted,
                    ),
                    itemBuilder: (_) => [
                      const PopupMenuItem(
                        value: _AggregateSourceAction.failures,
                        child: Text('查看失败来源'),
                      ),
                      if (widget.onRetry != null)
                        const PopupMenuItem(
                          value: _AggregateSourceAction.retry,
                          child: Text('仅重试失败项'),
                        ),
                    ],
                    onSelected: (action) => switch (action) {
                      _AggregateSourceAction.failures =>
                        widget.onFailures?.call(),
                      _AggregateSourceAction.retry => widget.onRetry?.call(),
                    },
                  ),
              ],
            ),
          ),
        SizedBox(height: 2, child: widget.progress),
      ],
    );
  }
}
