import 'search_title_span.dart';

import 'package:material_ui/material_ui.dart';

import '../../models/media_item.dart';
import '../../models/search_scope.dart';
import '../../models/shuqi_book.dart';
import '../expressive/expressive_motion.dart';
import '../home/home_skeleton.dart';
import '../home/home_design.dart';
import '../home/home_media_card.dart';
import '../media_card.dart';

bool useExpressivePhoneSearch(BuildContext context) =>
    HomePalette.of(context).builtInExpressive &&
    MediaQuery.sizeOf(context).width < 600;

enum SearchResultLayout { detailed, grid, text }

bool _compactResult(BuildContext context) =>
    MediaQuery.sizeOf(context).width < 360 ||
    MediaQuery.textScalerOf(context).scale(14) > 18;

/// Match the real rows without requesting images or keeping a shimmer running.
class DetailedSearchSkeleton extends StatelessWidget {
  const DetailedSearchSkeleton({super.key});

  @override
  Widget build(BuildContext context) {
    final compact = _compactResult(context);
    final width = compact ? 72.0 : 90.0;
    return Semantics(
      liveRegion: true,
      label: '正在加载搜索结果',
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Row(
          children: [
            HomeSkeletonBar(width: width, height: width * 1.35, radius: 10),
            SizedBox(width: compact ? 10 : 14),
            const Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  FractionallySizedBox(
                    widthFactor: .68,
                    child: HomeSkeletonBar(height: 17),
                  ),
                  SizedBox(height: 10),
                  FractionallySizedBox(
                    widthFactor: .48,
                    child: HomeSkeletonBar(height: 12),
                  ),
                  SizedBox(height: 14),
                  HomeSkeletonBar(height: 12, width: double.infinity),
                  SizedBox(height: 7),
                  FractionallySizedBox(
                    widthFactor: .8,
                    child: HomeSkeletonBar(height: 12),
                  ),
                  SizedBox(height: 10),
                  HomeSkeletonBar(width: 78, height: 18, radius: 8),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class DetailedSearchResult extends StatelessWidget {
  const DetailedSearchResult({
    super.key,
    required this.item,
    required this.query,
    this.coverTag,
    this.titleTrailing,
    this.sourceAction,
    required this.onTap,
  });
  final MediaItem item;
  final String query;
  final Object? coverTag;
  final Widget? titleTrailing;
  final Widget? sourceAction;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    final score = item.score;
    final meta = joinMetaSegments([
      if (sourceAction == null && isShuqiItem(item)) SearchScope.shuqiLabel,
      item.author,
      if (item.kind != 'book') kindLabels[item.kind] ?? item.kind,
      mediaLengthLabel(item),
      switch (item.creationStatus) {
        0 => '已完结',
        1 => '连载中',
        4 => '已停更',
        _ => '',
      },
    ]);
    final tags = {
      ...item.categories,
      item.badge,
    }.where((tag) => tag.trim().isNotEmpty).take(2);
    final narrow = _compactResult(context);
    final cover = StoryCover(
      item: item,
      cacheWidth: ((narrow ? 72 : 90) * MediaQuery.devicePixelRatioOf(context))
          .ceil(),
    );
    final width = narrow ? 72.0 : 90.0;
    return HomePressable(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 10),
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: palette.line, width: .5)),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: SizedBox(
                width: width,
                height: width * 1.35,
                child:
                    coverTag != null && useExpressiveControls(context, palette)
                    ? Hero(tag: coverTag!, child: cover)
                    : cover,
              ),
            ),
            SizedBox(width: narrow ? 10 : 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Text.rich(
                          searchTitleSpan(
                            item.title,
                            query,
                            palette.accentText,
                          ),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 17,
                            height: 1.3,
                            fontWeight: FontWeight.w700,
                            color: palette.ink,
                          ),
                        ),
                      ),
                      if (titleTrailing != null) ...[
                        const SizedBox(width: 6),
                        titleTrailing!,
                      ] else if (score != null && score > 0 && score <= 10) ...[
                        const SizedBox(width: 6),
                        const Icon(
                          Icons.star_rounded,
                          color: Color(0xfff4aa21),
                          size: 18,
                        ),
                        Text(
                          score.toStringAsFixed(1),
                          semanticsLabel: '评分 ${score.toStringAsFixed(1)}',
                          style: TextStyle(
                            color: palette.ink,
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ],
                  ),
                  if (meta.isNotEmpty) ...[
                    const SizedBox(height: 5),
                    Text(
                      meta,
                      style: TextStyle(fontSize: 12, color: palette.muted),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                  if (item.intro.trim().isNotEmpty) ...[
                    const SizedBox(height: 7),
                    Text(
                      item.intro.trim(),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        height: 1.5,
                        color: palette.ink,
                      ),
                    ),
                  ],
                  if (tags.isNotEmpty || sourceAction != null) ...[
                    const SizedBox(height: 9),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        ?sourceAction,
                        for (final tag in tags)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 3,
                            ),
                            decoration: BoxDecoration(
                              color: palette.soft,
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Text(
                              tag,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11,
                                color: palette.muted,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
