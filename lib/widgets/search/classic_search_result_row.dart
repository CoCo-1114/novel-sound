import 'package:material_ui/material_ui.dart';

import '../../models/media_item.dart';
import '../home/home_design.dart';
import '../home/home_media_card.dart' show StoryCover;
import '../media_card.dart' show formatScore;
import '../wenku/book_collection_layout.dart';
import '../work_card_details.dart';

/// Shared panel and row spacing for the classic search and category lists.
class ClassicSearchResultSliver extends StatelessWidget {
  const ClassicSearchResultSliver({
    super.key,
    required this.itemCount,
    required this.itemBuilder,
  });

  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    return DecoratedSliver(
      decoration: BoxDecoration(
        color: palette.surface,
        borderRadius: BorderRadius.circular(12),
        border: palette.eink ? Border.all(color: palette.line) : null,
      ),
      sliver: SliverPadding(
        padding: const EdgeInsets.fromLTRB(12, 3, 12, 3),
        sliver: SliverList.separated(
          itemCount: itemCount,
          separatorBuilder: (_, _) =>
              Divider(height: 1, thickness: .5, color: palette.line),
          itemBuilder: itemBuilder,
        ),
      ),
    );
  }
}

/// Cover and work details for the classic search list.
class ClassicSearchResultRow extends StatelessWidget {
  const ClassicSearchResultRow({
    super.key,
    required this.item,
    required this.onTap,
    this.queryPattern,
  });

  final MediaItem item;
  final VoidCallback onTap;
  final RegExp? queryPattern;

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    child: Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _ResultCover(item: item, width: 66, height: 94),
              const SizedBox(width: 12),
              Expanded(
                child: WorkCardDetails(item: item, queryPattern: queryPattern),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

class ClassicSearchResultCard extends StatelessWidget {
  const ClassicSearchResultCard({
    super.key,
    required this.item,
    required this.onTap,
    this.queryPattern,
  });

  static const gridDensity = BookGridDensity.sized(BookGridSize.medium);

  final MediaItem item;
  final VoidCallback onTap;
  final RegExp? queryPattern;

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    return Semantics(
      button: true,
      child: Material(
        color: palette.surface,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: palette.eink
              ? BorderSide(color: palette.line)
              : BorderSide.none,
        ),
        child: InkWell(
          onTap: onTap,
          child: LayoutBuilder(
            builder: (context, constraints) => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _ResultCover(
                  item: item,
                  width: constraints.maxWidth,
                  height: constraints.maxWidth * 1.4,
                ),
                Padding(
                  padding: const EdgeInsets.all(10),
                  child: WorkCardDetails(
                    item: item,
                    queryPattern: queryPattern,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ResultCover extends StatelessWidget {
  const _ResultCover({
    required this.item,
    required this.width,
    required this.height,
  });

  final MediaItem item;
  final double width;
  final double height;

  @override
  Widget build(BuildContext context) => ClipRRect(
    borderRadius: BorderRadius.circular(7),
    child: SizedBox(
      width: width,
      height: height,
      child: Stack(
        fit: StackFit.expand,
        children: [
          StoryCover(
            item: item,
            cacheWidth: (width * MediaQuery.devicePixelRatioOf(context)).ceil(),
          ),
          if (item.score case final score?)
            PositionedDirectional(
              start: 4,
              bottom: 4,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: const Color(0xBF000000),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 4,
                    vertical: 2,
                  ),
                  child: Text(
                    formatScore(score),
                    maxLines: 1,
                    textScaler: MediaQuery.textScalerOf(
                      context,
                    ).clamp(maxScaleFactor: 1.5),
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    ),
  );
}
