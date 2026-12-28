part of 'library_page.dart';

/// Folders have no book identity. Only real, directly visible books may enter
/// selection, removal, export or the 3D carousel.
sealed class _ShelfCell {}

final class _ShelfFolder implements _ShelfCell {
  const _ShelfFolder(
    this.id,
    this.name,
    this.count,
    this.pinnedAt,
    this.preview,
  );
  final List<MediaItem> preview;
  final String id;
  final String name;
  final int count;
  final int? pinnedAt;
}

final class _ShelfContent {
  const _ShelfContent.plain(this.books) : cells = books, _total = null;
  const _ShelfContent._(this.cells, this.books, this._total);

  final List<_ShelfCell> cells;
  final List<_ShelfEntry> books;
  final int? _total;
  int get bookCount => _total ?? books.length;

  /// Collapse the already filtered, sorted projection in one pass. An ordinary
  /// folder occupies its first book's slot, after directly pinned books.
  /// Empty folders follow in creation order unless a filter excludes them.
  factory _ShelfContent.grouped(
    List<_ShelfEntry> entries,
    ShelfGroupStore store, {
    required bool includeEmpty,
  }) {
    final groups = store.groups;
    if (groups.isEmpty) return _ShelfContent.plain(entries);
    final previews = <String, List<MediaItem>>{};
    final counts = <String, int>{};
    final books = <_ShelfEntry>[];
    final positions = <String, int>{};
    var pinnedBooks = 0;
    for (final entry in entries) {
      final id = store.groupOfKey(entry.contentKey);
      if (id == ShelfCategory.unfiled) {
        books.add(entry);
        if (entry.pinned) pinnedBooks++;
      } else {
        positions.putIfAbsent(id, () => books.length);
        final preview = previews[id] ??= <MediaItem>[];
        if (preview.length < 4) preview.add(entry.item);
        counts[id] = (counts[id] ?? 0) + 1;
      }
    }
    final pinned = <_ShelfFolder>[];
    final cells = <_ShelfCell>[];
    var cursor = 0;
    for (final id in [
      ...positions.keys,
      if (includeEmpty)
        ...groups.keys.where((id) => !positions.containsKey(id)),
    ]) {
      final folder = _ShelfFolder(
        id,
        groups[id]!,
        counts[id] ?? 0,
        store.pinnedAt(id),
        previews[id] ?? const <MediaItem>[],
      );
      if (folder.pinnedAt != null) {
        pinned.add(folder);
        continue;
      }
      final offset = positions[id] ?? books.length;
      while (cursor < pinnedBooks || cursor < offset) {
        cells.add(books[cursor++]);
      }
      cells.add(folder);
    }
    pinned.sort((a, b) {
      final order = b.pinnedAt!.compareTo(a.pinnedAt!);
      return order != 0 ? order : a.id.compareTo(b.id);
    });
    cells.addAll(books.skip(cursor));
    cells.insertAll(0, pinned);
    return _ShelfContent._(cells, books, entries.length);
  }
}

enum _FolderLayout { list, grid, doubleColumn, horizontal }

class _FolderTile extends StatelessWidget {
  const _FolderTile({
    super.key,
    required this.folder,
    required this.layout,
    required this.onOpen,
    required this.onPin,
  });
  final _ShelfFolder folder;
  final _FolderLayout layout;
  final VoidCallback? onOpen;
  final VoidCallback? onPin;

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    final grid = layout != _FolderLayout.list;
    final pinned = folder.pinnedAt != null;
    final accent = palette.accentText;
    final pin = IconButton(
      key: ValueKey('shelf-folder-pin-${folder.id}'),
      tooltip: '${pinned ? '取消置顶' : '置顶'}文件夹 ${folder.name}',
      onPressed: onPin,
      color: pinned ? accent : palette.muted,
      iconSize: 18,
      padding: grid ? EdgeInsets.zero : null,
      icon: Icon(pinned ? Icons.push_pin : Icons.push_pin_outlined),
    );
    final title = Text(
      folder.name,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        color: palette.ink,
        fontWeight: FontWeight.w600,
        fontSize: grid ? 14 : 16,
      ),
    );
    final count = Text(
      '${folder.count} 本',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(color: palette.muted, fontSize: 12),
    );
    if (grid) {
      final view = ShelfViewStore.instance.state;
      final geometry = BookGridScope.of(context);
      final fixed = geometry?.fixed == true;
      return Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onOpen,
          child: MediaQuery.withClampedTextScaling(
            maxScaleFactor: 1.35,
            child: LayoutBuilder(
              builder: (context, bounds) {
                final gap = palette.isClassic
                    ? shelfGridTitleGap(context)
                    : 10.0;
                final scaler = MediaQuery.textScalerOf(context);
                final textHeight = math.max(
                  44.0,
                  scaler.scale(14) * 1.4 + scaler.scale(12) * 1.4 + 3,
                );
                final details = SizedBox(
                  height: textHeight,
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [title, const SizedBox(height: 3), count],
                        ),
                      ),
                      SizedBox(width: 32, child: pin),
                    ],
                  ),
                );
                Widget cover(double width, double height) => SizedBox(
                  width: width,
                  height: height,
                  child: ExcludeSemantics(
                    child: ShelfFolderPreview(
                      style: view.folderStyle,
                      books: folder.preview,
                    ),
                  ),
                );
                if (layout == _FolderLayout.horizontal ||
                    layout == _FolderLayout.doubleColumn) {
                  final horizontal = layout == _FolderLayout.horizontal;
                  final width = horizontal
                      ? shelfHorizontalCoverWidth(bounds.maxHeight)
                      : math.max(
                          1.0,
                          math.min(
                            bounds.maxWidth - 2 * ShelfTokens.doubleCardPadding,
                            (bounds.maxHeight -
                                    shelfDoubleTextHeight(context)) /
                                ShelfTokens.doubleCoverRatio,
                          ),
                        );
                  final preview = cover(
                    width,
                    width * ShelfTokens.doubleCoverRatio,
                  );
                  return Padding(
                    padding: const EdgeInsets.all(
                      ShelfTokens.doubleCardPadding,
                    ),
                    child: horizontal
                        ? Row(
                            children: [
                              preview,
                              const SizedBox(width: ShelfTokens.spaceM),
                              Expanded(child: details),
                            ],
                          )
                        : Column(
                            children: [
                              preview,
                              const SizedBox(height: ShelfTokens.spaceS),
                              details,
                            ],
                          ),
                  );
                }
                final reserved = palette.isClassic
                    ? math.max(
                        shelfGridTextHeight(context, !view.showUnreadCount),
                        textHeight + gap,
                      )
                    : textHeight + gap;
                final ratio = palette.isClassic
                    ? ShelfTokens.gridCoverRatio
                    : 1 / BookCollectionLayout.gridCoverAspectRatio;
                final width = fixed
                    ? geometry!.coverWidth
                    : math.min(
                        bounds.maxWidth,
                        math.max(1.0, (bounds.maxHeight - reserved) / ratio),
                      );
                return SizedBox(
                  height: fixed ? geometry!.rowHeight : null,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Center(
                        child: cover(
                          width,
                          fixed ? geometry!.coverHeight : width * ratio,
                        ),
                      ),
                      SizedBox(height: gap),
                      details,
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      );
    }
    return Material(
      color: palette.surface,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(HomePalette.panelRadiusOf(context)),
        side: BorderSide(color: palette.line, width: palette.eink ? 1 : .6),
      ),
      child: InkWell(
        onTap: onOpen,
        child: MediaQuery.withClampedTextScaling(
          maxScaleFactor: 1.35,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 6, 16),
            child: Row(
              children: [
                Icon(
                  folder.count == 0
                      ? Icons.folder_open_rounded
                      : Icons.folder_rounded,
                  color: accent,
                  size: 42,
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [title, const SizedBox(height: 4), count],
                  ),
                ),
                pin,
              ],
            ),
          ),
        ),
      ),
    );
  }
}
