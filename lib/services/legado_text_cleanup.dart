import 'chapter_text_formatter.dart';

// Avoid HTML parsing for ordinary search results and literal tags like <NPC>.
final _introMarkup = RegExp(
  r'</[a-z]|<(?:p|br|hr|div|span|img|li|h[1-6]|script|style)\b'
  r'|<!--|&(?:#\d+|#x[\da-f]+|[a-z][a-z\d]+);',
  caseSensitive: false,
);

/// Search, exploration and book details can return the same HTML fragment.
String cleanLegadoIntro(String raw) {
  final lines = _introMarkup.hasMatch(raw)
      ? normalizeChapterText(raw).split('\n')
      : splitChapterParagraphs(raw);
  return lines.where((line) => !_isSiteWatermark(line)).join('\n');
}

/// Input is already decoded by the content rule. Do not interpret literal
/// angle brackets or character entities in novel text as HTML a second time.
List<String> cleanLegadoParagraphs(String text) => splitChapterParagraphs(
  text,
).map(_cleanParagraph).where((line) => line.isNotEmpty).toList(growable: false);

// A site may append an obfuscated name and URL before the paragraph's <br>.
// Only trim this suffix at a sentence boundary, leaving the punctuation intact.
final _attachedMark = RegExp(r'[。！？!?…]\s*新?笔[%％·*＊]趣[%％·*＊]阁');

String _cleanParagraph(String line) {
  if (_isSiteWatermark(line)) return '';
  if (!line.contains('趣')) return line;
  final match = _attachedMark.firstMatch(line);
  if (match == null) return line;
  final end = match.start + 1;
  return _isSiteWatermark(line.substring(end)) ? line.substring(0, end) : line;
}

final _spacing = RegExp(r'[\s\u200b\ufeff]+');
final _fullWidthAscii = RegExp(r'[！-～]');
const _siteAddress = r'(?:https?://)?(?:[a-z0-9-]+\.)+[a-z]{2,24}/?';
final _siteWatermark = RegExp(
  r'^(?:新?笔[%·*]?趣[%·*]?阁|飘然文学|'
  r'(?:请记住|请牢记|请收藏|一秒记住)(?:本站(?:域名|网址)?|本书首发域名)|'
  r'本站(?:最新|永久)网址|手机版阅读网址)'
  ':?$_siteAddress(?:。?手机版阅读网址:?$_siteAddress)?'
  r'[。!]?$',
  caseSensitive: false,
);

bool _isSiteWatermark(String line) {
  // Only compare a compact copy of a short, complete site notice. A URL by
  // itself, an author's note and narrative mentioning a site all stay intact.
  if (line.length > 256 || (!line.contains('.') && !line.contains('．'))) {
    return false;
  }
  final key = line
      .replaceAll(_spacing, '')
      .replaceAllMapped(
        _fullWidthAscii,
        (m) => String.fromCharCode(m[0]!.codeUnitAt(0) - 0xfee0),
      );
  return _siteWatermark.hasMatch(key);
}
