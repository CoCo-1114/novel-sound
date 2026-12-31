import 'search_title_span.dart';
import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import '../../models/media_item.dart';
import '../../models/search_scope.dart';
import '../../models/shuqi_book.dart';
import '../../services/app_style_tokens.dart';
import '../home/home_design.dart';
import '../home/home_media_card.dart';
import '../media_card.dart';
import '../wenku/wenku_archive.dart';
import '../wenku/wenku_glass.dart';
import '../wenku/wenku_icons.dart';

String _fileCode(MediaItem item) {
  final prefix = isShuqiItem(item)
      ? SearchScope.shuqiLabel
      : SearchScope.fanqieLabel;
  final numeric = int.tryParse(item.id);
  if (numeric != null) {
    return '$prefix-${numeric.toString().padLeft(5, '0')}';
  }
  final id = item.id.trim();
  return id.isEmpty ? '$prefix-UNFILED' : '$prefix-$id';
}

String searchMediaMeta(MediaItem item) => joinMetaSegments([
  if (item.author.isNotEmpty) item.author,
  kindLabels[item.kind] ?? item.kind,
  mediaLengthLabel(item),
  if (item.score != null)
    '${item.score!.toStringAsFixed(1)}分'
  else if (!isShuqiItem(item))
    '暂无评分',
]);

/// MediaItem adapter for the upstream `NovelRow` result grammar.
class SearchNovelRow extends StatelessWidget {
  const SearchNovelRow({
    super.key,
    required this.item,
    this.query = "",
    this.showArchiveCode = true,
    this.sourceAction,
    this.subtitle,
    required this.onTap,
  });

  final bool showArchiveCode;
  final Widget? sourceAction;
  final String? subtitle;
  final MediaItem item;
  final String query;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final style = AppStyleTokens.of(context);
    final palette = HomePalette.of(context);
    final archive = palette.useArchiveLayout(context);
    final pixelRatio = MediaQuery.devicePixelRatioOf(context);
    return Semantics(
      button: true,
      label: item.title,
      child: JellyTapSurface(
        onTap: onTap,
        child: Container(
          padding: EdgeInsets.symmetric(
            vertical: style.isClassic ? style.entryGap : 13,
          ),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(color: Theme.of(context).dividerColor),
            ),
          ),
          child: Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(style.coverRadius),
                child: SizedBox(
                  width: 56,
                  height: 76,
                  child: StoryCover(
                    item: item,
                    cacheWidth: math.max(1, (56 * pixelRatio).ceil()),
                  ),
                ),
              ),
              SizedBox(width: style.isClassic ? style.panelPadding : 15),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (showArchiveCode &&
                        style.showDecorativeCodes &&
                        !archive) ...[
                      ArchiveCode(_fileCode(item)),
                      const SizedBox(height: 4),
                    ],
                    searchTitleText(
                      context,
                      item.title,
                      query,
                      style: const TextStyle(
                        fontSize: 15,
                        height: 1.4,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 7),
                    Text(
                      subtitle ??
                          joinMetaSegments([
                            shuqiMarker(item, isClassic: style.isClassic) ?? '',
                            searchMediaMeta(item),
                          ]),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.4,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    if (showArchiveCode &&
                        archive &&
                        style.showDecorativeCodes) ...[
                      const SizedBox(height: 6),
                      ArchiveCode(_fileCode(item), color: palette.muted),
                    ],
                  ],
                ),
              ),
              sourceAction ??
                  const ArchiveIcon(CupertinoIcons.chevron_right, size: 15),
            ],
          ),
        ),
      ),
    );
  }
}

/// MediaItem adapter for the upstream `BookGridTile` result grammar.
class SearchBookGridTile extends StatelessWidget {
  const SearchBookGridTile({
    super.key,
    required this.item,
    this.query = "",
    required this.onTap,
  });

  final MediaItem item;
  final String query;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final style = AppStyleTokens.of(context);
    return Semantics(
      button: true,
      label: item.title,
      child: JellyTapSurface(
        onTap: onTap,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final width = constraints.maxWidth;
            final coverHeight = width / (30 / 41);
            final pixelRatio = MediaQuery.devicePixelRatioOf(context);
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(style.coverRadius),
                  child: SizedBox(
                    height: coverHeight,
                    child: StoryCover(
                      item: item,
                      cacheWidth: math.max(1, (width * pixelRatio).ceil()),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                searchTitleText(
                  context,
                  item.title,
                  query,
                  style: const TextStyle(
                    fontSize: 14,
                    height: 1.4,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  joinMetaSegments([
                    shuqiMarker(item, isClassic: style.isClassic) ?? '',
                    searchMediaMeta(item),
                  ]),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.4,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}
