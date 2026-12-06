import '../models/book_detail.dart' show formatWordCount;
import '../models/media_item.dart';
import '../services/novel_plugins.dart';

/// Kind labels shared by the detail page and the search result rows.
///
/// The old `MediaCard` tile lived here too; the author page was its last
/// caller and now renders `HomeMediaCard` like every other grid, so the tile
/// (and its grid delegates) are gone. The two helpers below still drive the
/// detail page's tab label and the search row's length caption, which are
/// outside this change.
const kindLabels = {
  'book': '小说',
  'video': '短剧',
  'manju': '漫剧',
  'manga': '漫画',
  'audio': '听书',
};

/// Formats a score using one decimal place when needed.
String formatScore(double score) => score == score.roundToDouble()
    ? '${score.toStringAsFixed(0)}分'
    : '${score.toStringAsFixed(1)}分';

/// Compact length caption for books and media with known episode counts.
String mediaLengthLabel(MediaItem item) {
  if (item.kind == 'book') return formatWordCount(item.wordNumber);
  final episodes = int.tryParse(item.ep.trim());
  if (episodes == null || episodes <= 0) return '';
  final unit = item.kind == 'manga' ? '话' : '集';
  return '共$episodes$unit';
}

/// Joins the segments of a card's metadata line with the middle dot.
///
/// The separator is one definition because the same line is built in three
/// places (the archive list row, the archive grid footer and the two search
/// tiles) and the rules about which segments exist differ per surface — but
/// not the way they are joined.
String joinMetaSegments(List<String> segments) =>
    segments.where((s) => s.isNotEmpty).join(' · ');

String? sourceMarker(MediaItem item, {required bool isClassic}) =>
    isClassic ? NovelPluginRegistry.instance.plugin(item.source)?.name : null;
