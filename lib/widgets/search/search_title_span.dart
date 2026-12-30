import 'package:material_ui/material_ui.dart';

TextSpan searchTitleSpan(String title, String query, Color color) {
  final keyword = query.trim();
  if (keyword.isEmpty) return TextSpan(text: title);
  final matches = RegExp(
    RegExp.escape(keyword),
    caseSensitive: false,
  ).allMatches(title);
  final spans = <InlineSpan>[];
  var start = 0;
  for (final match in matches) {
    if (match.start > start) {
      spans.add(TextSpan(text: title.substring(start, match.start)));
    }
    spans.add(
      TextSpan(
        text: title.substring(match.start, match.end),
        style: TextStyle(color: color, fontWeight: FontWeight.w700),
      ),
    );
    start = match.end;
  }
  if (start == 0) return TextSpan(text: title);
  if (start < title.length) {
    spans.add(TextSpan(text: title.substring(start)));
  }
  return TextSpan(children: spans);
}

/// Shared by home and search. Keep plain titles when there is no match.
Text searchTitleText(
  BuildContext context,
  String title,
  String query, {
  required TextStyle style,
}) {
  final span = query.isEmpty
      ? null
      : searchTitleSpan(title, query, Theme.of(context).colorScheme.primary);
  if (span == null || span.children == null) {
    return Text(
      title,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      style: style,
    );
  }
  return Text.rich(
    span,
    maxLines: 2,
    overflow: TextOverflow.ellipsis,
    style: style,
  );
}
