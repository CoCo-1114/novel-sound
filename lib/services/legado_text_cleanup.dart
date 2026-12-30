import 'chapter_text_formatter.dart';

// BookHelp formats these two fields before later rules can read book.name
// or book.author. Java's default \s only includes ASCII whitespace.
final _nameByline = RegExp(
  r'[\t-\r ]+作[\t-\r ]*者.*|[\t-\r ]+[^\t-\r ]+[\t-\r ]+著',
);
final _authorLabel = RegExp(r'^[\t-\r ]*作[\t-\r ]*者[:：\t-\r ]+|[\t-\r ]+著');

String cleanLegadoBookName(String raw) =>
    raw.replaceAll(_nameByline, '').trim();

String cleanLegadoBookAuthor(String raw) =>
    raw.replaceAll(_authorLabel, '').trim();

// Avoid HTML parsing for ordinary search results and literal tags like <NPC>.
final _introMarkup = RegExp(
  r'</[a-z]|<(?:p|br|hr|div|span|img|li|h[1-6]|script|style)\b'
  r'|<!--|&(?:#\d+|#x[\da-f]+|[a-z][a-z\d]+);',
  caseSensitive: false,
);

/// Search, exploration and book details can return the same HTML fragment.
String cleanLegadoIntro(String raw) {
  return _introMarkup.hasMatch(raw)
      ? normalizeChapterText(raw)
      : splitChapterParagraphs(raw).join('\n');
}

/// Source rules own content changes. User replacements run later on the
/// original cached paragraphs, so disabling them can restore the full text.
List<String> cleanLegadoParagraphs(String text) =>
    splitChapterParagraphs(text, preserveBom: true);
