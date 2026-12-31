import 'package:material_ui/material_ui.dart';

import '../../models/media_item.dart';
import '../../models/search_scope.dart';
import '../../models/shuqi_book.dart';
import '../home/home_design.dart';
import 'search_media_tile.dart';
import 'search_title_span.dart';

/// 经典搜索的列表行：无封面，书名 + 一行次级信息。
///
/// 长度信息放在种类旁边：500 章的长篇和 100 章的短篇差别很大，扫结果时就
/// 应该看得出来。文字格式与档案主题的 [SearchNovelRow] 共用
/// [searchMediaMeta]，两种版式不会对同一本书给出不同的信息。
class ClassicSearchResultRow extends StatelessWidget {
  final MediaItem item;
  final VoidCallback onTap;
  final String query;
  final Widget? sourceAction;
  final String? subtitle;

  const ClassicSearchResultRow({
    super.key,
    required this.item,
    required this.onTap,
    this.query = '',
    this.sourceAction,
    this.subtitle,
  });

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    final meta =
        subtitle ??
        [
          if (sourceAction == null && isShuqiItem(item)) SearchScope.shuqiLabel,
          searchMediaMeta(item),
        ].join(' · ');
    Widget withSource(Widget content) => sourceAction == null
        ? content
        : Row(
            children: [
              Expanded(child: content),
              sourceAction!,
            ],
          );
    if (palette.isMinimal) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Material(
          color: palette.surface,
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(
              palette.custom != null ? HomePalette.panelRadiusOf(context) : 16,
            ),
            side: BorderSide(
              color: palette.line,
              width: palette.eink ? 1 : 0.6,
            ),
          ),
          child: InkWell(
            onTap: onTap,
            splashColor: palette.accentText.withValues(alpha: 0.08),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              child: withSource(
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    searchTitleText(
                      context,
                      item.title,
                      query,
                      style: TextStyle(
                        color: palette.ink,
                        fontSize: 15,
                        height: 1.35,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      meta,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: palette.muted, fontSize: 12),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }
    final classic = palette.useClassicLayout(context);
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 13),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: palette.line, width: 0.5)),
          ),
          child: withSource(
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text.rich(
                  searchTitleSpan(item.title, query, palette.accentText),
                  semanticsLabel: item.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: palette.ink,
                    fontSize: 15,
                    height: classic ? 1.4 : null,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  meta,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: classic && palette.dark
                        ? const Color(0xFFB5B1AC)
                        : palette.muted,
                    fontSize: classic ? 12 : 11.5,
                    height: classic ? 1.35 : null,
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
