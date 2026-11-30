import 'package:material_ui/material_ui.dart';

import '../../models/chapter_ideas.dart';
import '../../services/reader_preferences.dart';
import 'reader_theme.dart';

/// Geometry and artwork of an in-text paragraph-comment bubble.
@immutable
class ReaderBubbleMetrics {
  const ReaderBubbleMetrics({
    required this.textSize,
    required this.width,
    required this.height,
    required this.asset,
  });

  final double textSize;

  final double width;
  final double height;
  final String asset;

  /// Horizontal gap between the paragraph's last glyph and the bubble.
  static const gap = 8.0;

  factory ReaderBubbleMetrics.forFontSize(
    double fontSize, {
    ParagraphBubbleVariant variant = ParagraphBubbleVariant.plain,
  }) {
    final sizeClass = fontSize <= 19
        ? 0
        : fontSize <= 29
        ? 1
        : 2;
    final (textSize, width, height) = switch (variant) {
      ParagraphBubbleVariant.plain => switch (sizeClass) {
        0 => (8.0, 24.0, 24.0),
        1 => (9.0, 26.0, 26.0),
        _ => (10.0, 30.0, 30.0),
      },
      ParagraphBubbleVariant.users => switch (sizeClass) {
        0 => (8.0, 26.0, 24.0),
        1 => (9.0, 28.0, 26.0),
        _ => (10.0, 97 / 3, 30.0),
      },
      ParagraphBubbleVariant.author => switch (sizeClass) {
        0 => (8.0, 26.0, 24.0),
        1 => (9.0, 28.0, 26.0),
        _ => (10.0, 32.0, 30.0),
      },
    };
    final group = switch (variant) {
      ParagraphBubbleVariant.plain => 'plain',
      ParagraphBubbleVariant.users => 'users',
      ParagraphBubbleVariant.author => 'author',
    };
    final suffix = switch (sizeClass) {
      0 => 'small',
      1 => 'normal',
      _ => 'large',
    };
    return ReaderBubbleMetrics(
      textSize: textSize,
      width: width,
      height: height,
      asset: 'assets/images/bubble/para_bubble_${group}_$suffix.webp',
    );
  }

  ReaderBubbleMetrics forCount(int count) {
    if (count <= overflowThreshold) return this;
    if (textSize <= 8) return this;
    return ReaderBubbleMetrics(
      textSize: textSize - 1,
      width: width,
      height: height,
      asset: asset,
    );
  }

  /// Counts above this are shown as `99+`.
  static const overflowThreshold = 99;
}

class ReaderParagraphBubble extends StatelessWidget {
  final int count;
  final ReaderBubbleMetrics metrics;
  final ReaderThemePreset preset;
  final VoidCallback? onTap;

  const ReaderParagraphBubble({
    super.key,
    required this.count,
    required this.metrics,
    required this.preset,
    this.onTap,
  });

  String get label => count > ReaderBubbleMetrics.overflowThreshold
      ? '${ReaderBubbleMetrics.overflowThreshold}+'
      : '$count';

  @override
  Widget build(BuildContext context) {
    final size = metrics.forCount(count);
    final color = preset.mutedTextColor;
    final bubble = SizedBox(
      width: size.width,
      height: size.height,
      child: Stack(
        alignment: Alignment.center,
        children: [
          Image.asset(
            size.asset,
            width: size.width,
            height: size.height,
            fit: BoxFit.fill,
            color: color,
            colorBlendMode: BlendMode.srcIn,
            gaplessPlayback: true,
            semanticLabel: null,
          ),
          Text(
            label,
            maxLines: 1,
            textAlign: TextAlign.center,
            style: TextStyle(
              color: color,
              fontSize: size.textSize,
              height: 1,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
    if (onTap == null) {
      return Padding(
        padding: const EdgeInsets.only(left: ReaderBubbleMetrics.gap),
        child: bubble,
      );
    }
    return Padding(
      padding: const EdgeInsets.only(left: ReaderBubbleMetrics.gap),
      child: GestureDetector(
        key: ValueKey('reader-para-bubble-$count'),
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: bubble,
      ),
    );
  }
}
