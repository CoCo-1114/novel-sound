import 'package:material_ui/material_ui.dart';

import '../../models/media_item.dart';
import '../app_ui/app_ui_scope.dart';
import '../home/home_media_card.dart';
import '../home/home_shelf.dart';
import '../home/poster_grid.dart';
import '../wenku/book_collection_layout.dart';
import 'classic_search_result_row.dart';
import 'search_media_tile.dart';
import 'expressive_search.dart';

/// Results hosted below a provider's controls. Both the grid delegate and
/// card image decoder use the same content width as the built-in search.
class SearchResultCollection extends StatelessWidget {
  const SearchResultCollection({
    super.key,
    required this.layout,
    required this.itemCount,
    required this.itemBuilder,
    this.findChildIndexCallback,
  });

  final SearchResultLayout layout;
  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;
  final int? Function(Key)? findChildIndexCallback;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      if (AppUiScope.isArchive(context) &&
          layout != SearchResultLayout.detailed) {
        return BookCollectionView.builder(
          itemCount: itemCount,
          grid: layout == SearchResultLayout.grid,
          padding: EdgeInsets.fromLTRB(
            22,
            12,
            22,
            MediaQuery.paddingOf(context).bottom + 24,
          ),
          itemBuilder: itemBuilder,
        );
      }
      final width = constraints.maxWidth - 2 * homeGutter;
      final children = SliverChildBuilderDelegate(
        itemBuilder,
        childCount: itemCount,
        findChildIndexCallback: findChildIndexCallback,
      );
      return CustomScrollView(
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        slivers: [
          SliverPadding(
            padding: EdgeInsets.fromLTRB(
              homeGutter,
              layout == SearchResultLayout.detailed ? 4 : 12,
              homeGutter,
              MediaQuery.paddingOf(context).bottom + homeGutter,
            ),
            sliver: layout == SearchResultLayout.grid
                ? SliverGrid(
                    gridDelegate: homeShelfDelegate(
                      context,
                      width,
                      titleSize: 15,
                    ),
                    delegate: children,
                  )
                : SliverList(delegate: children),
          ),
        ],
      );
    },
  );
}

/// Adapts a search provider's item to the active built-in result style.
/// The optional source action stays independent of the book's primary tap.
class SearchProviderTile extends StatelessWidget {
  const SearchProviderTile({
    super.key,
    required this.item,
    required this.layout,
    required this.query,
    required this.onTap,
    this.sourceAction,
    this.subtitle,
  });

  final MediaItem item;
  final SearchResultLayout layout;
  final String query;
  final VoidCallback onTap;
  final Widget? sourceAction;
  final String? subtitle;

  @override
  Widget build(BuildContext context) {
    final archive = AppUiScope.isArchive(context);
    if (layout == SearchResultLayout.detailed) {
      return DetailedSearchResult(
        item: item,
        query: query,
        onTap: onTap,
        sourceAction: sourceAction,
      );
    }
    if (layout == SearchResultLayout.text) {
      return LayoutBuilder(
        builder: (context, constraints) {
          final trailing = sourceAction == null
              ? null
              : ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: constraints.maxWidth * .34,
                  ),
                  child: sourceAction,
                );
          return archive
              ? SearchNovelRow(
                  item: item,
                  query: query,
                  onTap: onTap,
                  showArchiveCode: false,
                  sourceAction: trailing,
                  subtitle: subtitle,
                )
              : ClassicSearchResultRow(
                  item: item,
                  query: query,
                  onTap: onTap,
                  sourceAction: trailing,
                  subtitle: subtitle,
                );
        },
      );
    }
    return LayoutBuilder(
      builder: (context, bounds) {
        final tile = archive
            ? SearchBookGridTile(item: item, query: query, onTap: onTap)
            : HomeMediaCard(
                item: item,
                titleQuery: query,
                onTap: onTap,
                coverWidth: bounds.maxWidth,
                showLength: true,
              );
        if (sourceAction == null) return tile;
        final horizontal = !archive && PosterGrid.horizontal(context);
        final width = horizontal
            ? PosterGrid.coverWidth(context)
            : bounds.maxWidth;
        final height = archive
            ? width / BookCollectionLayout.gridCoverAspectRatio
            : width * 1.4;
        return Stack(
          children: [
            tile,
            PositionedDirectional(
              start: 0,
              top: horizontal ? (bounds.maxHeight - height) / 2 : 0,
              width: width,
              height: height,
              child: Align(
                alignment: isVideoKind(item.kind) && item.ep.isNotEmpty
                    ? AlignmentDirectional.topStart
                    : AlignmentDirectional.bottomStart,
                child: sourceAction,
              ),
            ),
          ],
        );
      },
    );
  }
}
