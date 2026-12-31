part of 'legado_book_pages.dart';

enum _EmbeddedCandidateAction { open, details, preview }

extension _EmbeddedSearchResults on _LegadoSearchPageState {
  Widget _embeddedResult(
    BuildContext context,
    AggregatedNovelSearchCandidateGroup group,
  ) {
    final preferred = group.candidates.firstWhere(
      (entry) => ShelfStore.instance.containsItem(_shelfItemFor(entry)),
      orElse: () => group.candidates.first,
    );
    final original = _shelfItemFor(preferred);
    String summary(String Function(AggregatedNovelSearchEntry) read) {
      final value = read(preferred).trim();
      if (value.isNotEmpty) return value;
      for (final entry in group.candidates) {
        final fallback = read(entry).trim();
        if (fallback.isNotEmpty) return fallback;
      }
      return '';
    }

    final category = summary((entry) => entry.category);
    final words = summary((entry) => entry.legadoBook?.wordCount ?? '');
    // Borrow display fields only. The callbacks and shelf identity continue
    // to use the selected source's original entry.
    final item = original.copyWith(
      title: group.title,
      author: group.author,
      cover: summary((entry) => entry.coverUrl),
      intro: summary((entry) => entry.intro),
      badge: original.badge == preferred.sourceLabel
          ? category
          : original.badge,
      categories: {
        ...original.categories,
        if (category.isNotEmpty) category,
        if (words.isNotEmpty) words,
      }.toList(growable: false),
    );
    final metadata = [
      group.author,
      words,
      category,
      preferred.latestChapter,
    ].where((field) => field.isNotEmpty).join(' · ');
    final action = _EmbeddedSourceButton(
      key: ValueKey(('search-result-sources', group.key)),
      title: group.title,
      count: group.candidates.length,
      source: preferred.sourceLabel,
      onPressed: () => _showEmbeddedCandidates(group),
      overlay: widget.resultLayout == SearchResultLayout.grid,
    );
    return SearchProviderTile(
      item: item,
      layout: widget.resultLayout,
      query: _searchedQuery,
      onTap: () => _openResult(context, preferred),
      sourceAction: action,
      subtitle: preferred.legadoBook != null && metadata.isNotEmpty
          ? metadata
          : null,
    );
  }

  Future<void> _showEmbeddedCandidates(
    AggregatedNovelSearchCandidateGroup group,
  ) async {
    final candidates = List<AggregatedNovelSearchEntry>.of(group.candidates);
    final query = _searchedQuery;
    final palette = HomePalette.of(context);
    final choice =
        await showModalBottomSheet<
          ({AggregatedNovelSearchEntry entry, _EmbeddedCandidateAction action})
        >(
          context: context,
          isScrollControlled: true,
          useSafeArea: true,
          backgroundColor: palette.surface,
          builder: (sheetContext) => FractionallySizedBox(
            heightFactor: .75,
            child: SafeArea(
              top: false,
              child: ValueListenableBuilder<int>(
                key: ValueKey(('search-source-sheet', group.key)),
                valueListenable: ShelfStore.instance.listenable,
                builder: (context, _, _) => ListView.separated(
                  itemCount: candidates.length + 1,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (_, index) {
                    if (index == 0) {
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Padding(
                            padding: const EdgeInsetsDirectional.fromSTEB(
                              16,
                              12,
                              8,
                              4,
                            ),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    group.title,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: Theme.of(
                                      sheetContext,
                                    ).textTheme.titleMedium,
                                  ),
                                ),
                                IconButton(
                                  tooltip: '关闭书源选择',
                                  onPressed: () => Navigator.pop(sheetContext),
                                  icon: const Icon(Icons.close),
                                ),
                              ],
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                            child: Text(
                              '${candidates.length} 个书源，选择来源查看',
                              style: TextStyle(
                                color: palette.muted,
                                fontSize: 12,
                              ),
                            ),
                          ),
                        ],
                      );
                    }
                    final entry = candidates[index - 1];
                    void select(_EmbeddedCandidateAction action) =>
                        Navigator.pop(sheetContext, (
                          entry: entry,
                          action: action,
                        ));
                    return KeyedSubtree(
                      key: ValueKey((
                        'search-source-candidate',
                        entry.identityKey,
                      )),
                      child: _NovelSearchCandidateRow(
                        entry: entry,
                        showIds: false,
                        exactField: entry.exactMatchField(query),
                        inShelf: ShelfStore.instance.containsItem(
                          _shelfItemFor(entry),
                        ),
                        onTap: () => select(_EmbeddedCandidateAction.open),
                        onPreview: entry.legadoBook == null
                            ? null
                            : () => select(_EmbeddedCandidateAction.preview),
                        onDetails: entry.legadoBook == null
                            ? null
                            : () => select(_EmbeddedCandidateAction.details),
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        );
    if (choice == null || !mounted || query != _searchedQuery) return;
    final entry = choice.entry;
    if (choice.action != _EmbeddedCandidateAction.preview) {
      _openResult(
        context,
        entry,
        detailsOnly: choice.action == _EmbeddedCandidateAction.details,
      );
      return;
    }
    await _previewResult(entry);
  }

  Future<void> _previewResult(AggregatedNovelSearchEntry entry) async {
    final query = _searchedQuery;
    final source = _listedSource(context, entry.legadoSource!, search: true);
    if (source == null) return;
    final action = await showNovelSearchPreview(
      context,
      source: source,
      book: entry.legadoBook!,
      service: widget.detailService,
    );
    if (action == null || !mounted || query != _searchedQuery) return;
    _openResult(
      context,
      entry,
      detailsOnly: action == NovelSearchPreviewAction.details,
      readNow: action == NovelSearchPreviewAction.read,
    );
  }
}

class _EmbeddedSourceButton extends StatelessWidget {
  const _EmbeddedSourceButton({
    super.key,
    required this.title,
    required this.count,
    required this.source,
    required this.onPressed,
    required this.overlay,
  });

  final String title;
  final int count;
  final String source;
  final VoidCallback onPressed;
  final bool overlay;

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    final label = count > 1 ? '$count 个书源' : source;
    return Tooltip(
      message: '$count 个书源 · $source',
      excludeFromSemantics: true,
      child: Semantics(
        button: true,
        label: '$title，$count 个书源，当前来源 $source，选择书源',
        excludeSemantics: true,
        onTap: onPressed,
        child: TextButton(
          onPressed: onPressed,
          style: TextButton.styleFrom(
            foregroundColor: overlay ? palette.ink : palette.accentText,
            minimumSize: const Size(44, 44),
            padding: const EdgeInsets.symmetric(horizontal: 4),
            visualDensity: VisualDensity.standard,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            alignment: overlay
                ? AlignmentDirectional.bottomStart
                : AlignmentDirectional.centerEnd,
          ),
          child: Container(
            margin: overlay ? const EdgeInsets.only(bottom: 5) : null,
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
            decoration: BoxDecoration(
              color: overlay ? palette.surface : palette.soft,
              border: palette.eink ? Border.all(color: palette.line) : null,
              borderRadius: BorderRadius.circular(7),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 11, height: 1.25),
                  ),
                ),
                const SizedBox(width: 2),
                const Icon(Icons.expand_more, size: 13),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
