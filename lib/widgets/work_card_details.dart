import 'package:material_ui/material_ui.dart';

import '../models/book_detail.dart' show formatCounter;
import '../models/media_item.dart';
import 'home/home_design.dart';
import 'media_card.dart' show formatScore, kindLabels, mediaLengthLabel;

/// Text and metadata shared by a work's cover card and result row.
class WorkCardDetails extends StatelessWidget {
  const WorkCardDetails({
    super.key,
    required this.item,
    this.queryPattern,
    this.titleSize = 16,
    this.showFeedLabels = false,
  });

  final MediaItem item;
  final RegExp? queryPattern;
  final double titleSize;
  final bool showFeedLabels;

  static final _whitespace = RegExp(r'\s+');
  static final _audienceCount = RegExp(r'^\d+(?:\.\d+)?[万亿]?$');

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    final author = item.author.trim();
    final intro = item.intro.replaceAll(_whitespace, ' ').trim();
    final description = [
      if (author.isNotEmpty) '作者 $author',
      if (intro.isNotEmpty) intro,
    ].join(' · ');
    final labels = _labels();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text.rich(
          _highlight(item.title, palette.accentText),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: palette.ink,
            fontSize: titleSize,
            fontWeight: FontWeight.w600,
            height: 1.35,
          ),
        ),
        if (description.isNotEmpty) ...[
          const SizedBox(height: 5),
          Text.rich(
            _highlight(description, palette.accentText),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: palette.muted, fontSize: 12.5, height: 1.4),
          ),
        ],
        if (labels.isNotEmpty) ...[
          const SizedBox(height: 7),
          Wrap(
            spacing: 4,
            runSpacing: 4,
            children: [
              for (final label in labels)
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: palette.soft,
                    borderRadius: BorderRadius.circular(5),
                    border: palette.eink
                        ? Border.all(color: palette.line, width: .5)
                        : null,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5,
                      vertical: 2,
                    ),
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: palette.muted,
                        fontSize: 11,
                        height: 1.3,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ],
    );
  }

  List<String> _labels() {
    final status = item.kind != 'book'
        ? ''
        : switch (item.creationStatus) {
            0 => '已完结',
            1 => '连载中',
            4 => '已停更',
            _ => '',
          };
    final length = mediaLengthLabel(item);
    final audience = _audienceLabel();
    final category = item.categories
        .map((tag) => tag.trim())
        .where((tag) => tag.isNotEmpty)
        .firstOrNull;
    return [
      if (item.kind != 'book') ?kindLabels[item.kind],
      if (status.isNotEmpty) status,
      if (length.isNotEmpty) length,
      if (audience.isNotEmpty) audience,
      ?category,
      if (showFeedLabels) ...[
        if (item.recTags.firstOrNull case final tag?) tag.text,
        if (item.badge.trim().isNotEmpty && item.badge.trim() != category)
          item.badge.trim(),
        if (item.score case final score?) formatScore(score),
      ],
    ];
  }

  String _audienceLabel() {
    final raw = item.readCount.trim();
    if (raw.isEmpty || (int.tryParse(raw) ?? 1) <= 0) return '';
    final count = formatCounter(raw);
    if (!_audienceCount.hasMatch(count)) return count;
    final action = switch (item.kind) {
      'video' || 'manju' => '看',
      'audio' => '听',
      _ => '读',
    };
    return '$count人在$action';
  }

  TextSpan _highlight(String text, Color color) {
    final matches = queryPattern?.allMatches(text).iterator;
    if (matches == null || !matches.moveNext()) return TextSpan(text: text);

    final spans = <TextSpan>[];
    var end = 0;
    do {
      final match = matches.current;
      if (match.start > end) {
        spans.add(TextSpan(text: text.substring(end, match.start)));
      }
      spans.add(
        TextSpan(
          text: match[0],
          style: TextStyle(color: color),
        ),
      );
      end = match.end;
    } while (matches.moveNext());
    if (end < text.length) spans.add(TextSpan(text: text.substring(end)));
    return TextSpan(children: spans);
  }
}
