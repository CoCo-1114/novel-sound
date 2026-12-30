import '../models/legado_book_source.dart';
import 'aggregated_novel_search.dart';
import 'legado_book_service.dart';
import 'legado_candidates.dart';
import 'legado_source_store.dart';
import 'legado_text_cleanup.dart';

typedef LegadoCoverChoice = ({String source, String url});

/// Cover lookups may read existing editions. Never write a search, switch the
/// active edition, or remove candidates that lack a cover.
class LegadoCoverSearch {
  LegadoCoverSearch(this.book, {AggregatedNovelSearchService? search})
    : _search = search ?? AggregatedNovelSearchService();

  final LegadoBookItem book;
  final AggregatedNovelSearchService _search;
  final _hits = <String, String>{};
  // Retain only URLs, not complete books or scripts, between editor visits.
  static final _recent = <(String, String, String), Map<String, String>>{};
  (String, String, String) get _identity => (
    book.scopedBookId,
    LegadoCandidates.titleKey(book.name),
    LegadoCandidates.authorKey(book.author),
  );

  bool get canMatch => LegadoCandidates.sameWork(book, book);

  static bool _eligible(LegadoBookSource source) {
    if (!source.canSearchNovels) return false;
    // Normal list hits are never followed to their detail pages here. A
    // direct detail response uses ruleBookInfo on the search response itself.
    final list = source.ruleSearch;
    if (list != null && list.bookList.trim().isNotEmpty) {
      if (list.coverUrl.trim().isNotEmpty) return true;
      if (source.bookUrlPattern.trim().isEmpty) return false;
    }
    final detail = source.ruleBookInfo;
    return detail != null &&
        detail.name.trim().isNotEmpty &&
        detail.coverUrl.trim().isNotEmpty;
  }

  Iterable<LegadoBookSource> get sources =>
      LegadoSourceStore.instance.enabledSources.where(
        (source) =>
            source.isTextSource &&
            (_eligible(source) || _hits.containsKey(source.sourceId)),
      );

  bool canSearch(String? group) => sources.any(
    (source) =>
        _eligible(source) && (group == null || source.groups.contains(group)),
  );

  Future<void> load() async {
    if (!canMatch) return;
    for (final candidate in await LegadoCandidates.load(book)) {
      if (_cover(candidate) case final url?) {
        _hits.putIfAbsent(candidate.sourceUrl, () => url);
      }
    }
    _hits.addAll(_recent[_identity] ?? const {});
  }

  String? _cover(LegadoBookItem candidate) {
    if (!LegadoCandidates.sameWork(book, candidate)) return null;
    final url = Uri.tryParse(candidate.coverUrl.trim());
    if (url == null ||
        url.host.isEmpty ||
        url.userInfo.isNotEmpty ||
        !const {'http', 'https'}.contains(url.scheme)) {
      return null;
    }
    return url.removeFragment().toString();
  }

  List<LegadoCoverChoice> visible(String? group) {
    final seen = <String>{};
    final covers = <LegadoCoverChoice>[];
    for (final source in sources) {
      if (group != null && !source.groups.contains(group)) continue;
      final url = _hits[source.sourceId];
      if (url == null || !seen.add(url)) continue;
      covers.add((source: source.bookSourceName, url: url));
    }
    return covers;
  }

  Future<int> refresh({
    required String? group,
    required AggregatedNovelSearchCancellation cancellation,
    required void Function(int done, int total) progress,
  }) async {
    if (!canMatch || cancellation.isCancelled) return 0;
    final fresh = <String>{};
    final response = await _search.search(
      cleanLegadoBookName(book.name),
      legadoOnly: true,
      cancellation: cancellation,
      includeLegado: (s) =>
          _eligible(s) && (group == null || s.groups.contains(group)),
      onProgress: (done, total, rows, _) {
        if (cancellation.isCancelled) return;
        for (final row in rows) {
          final candidate = row.legadoBook;
          if (candidate == null ||
              candidate.sourceUrl != row.legadoSource?.sourceId ||
              fresh.contains(candidate.sourceUrl)) {
            continue;
          }
          if (_cover(candidate) case final url?) {
            fresh.add(candidate.sourceUrl);
            _hits[candidate.sourceUrl] = url;
          }
        }
        progress(done, total);
      },
    );
    if (!cancellation.isCancelled && fresh.isNotEmpty) {
      _recent.remove(_identity);
      if (_recent.length >= 20) _recent.remove(_recent.keys.first);
      _recent[_identity] = Map.fromEntries(_hits.entries.take(80));
    }
    return response.failures.length;
  }
}
