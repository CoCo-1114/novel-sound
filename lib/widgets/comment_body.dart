import 'package:material_ui/material_ui.dart';

import '../models/comment_emoji.dart';

class CommentBody extends StatelessWidget {
  const CommentBody(
    this.text, {
    super.key,
    this.textKey,
    this.emoji,
    required this.style,
    this.maxLines,
    this.overflow,
  });

  final String text;
  final Key? textKey;
  final CommentEmoji? emoji;
  final TextStyle style;
  final int? maxLines;
  final TextOverflow? overflow;

  @override
  Widget build(BuildContext context) {
    final source = emoji;
    if (source != null) {
      final size = (style.fontSize ?? 16) * 1.4;
      final spans = <InlineSpan>[];
      var start = 0;
      for (final match in CommentEmoji.tokenPattern.allMatches(source.text)) {
        final token = match[0]!;
        final image = source.images[token];
        if (image == null) continue;
        if (start < match.start) {
          spans.add(TextSpan(text: source.text.substring(start, match.start)));
        }
        spans.add(
          WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: Image.memory(
              image,
              width: size,
              height: size,
              semanticLabel: token,
              errorBuilder: (_, _, _) => Text(token, style: style),
            ),
          ),
        );
        start = match.end;
      }
      if (spans.isNotEmpty) {
        if (start < source.text.length) {
          spans.add(TextSpan(text: source.text.substring(start)));
        }
        return Text.rich(
          TextSpan(children: spans),
          key: textKey,
          style: style,
          maxLines: maxLines,
          overflow: overflow,
        );
      }
    }
    return Text(
      text,
      key: textKey,
      style: style,
      maxLines: maxLines,
      overflow: overflow,
    );
  }
}
