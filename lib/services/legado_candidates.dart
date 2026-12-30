import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/legado_book_source.dart';
import 'aggregated_novel_search.dart';
import 'legado_book_service.dart';
import 'legado_source_store.dart';
import 'legado_text_cleanup.dart';

enum LegadoSwitchSort {
  score('评分优先'),
  chapters('章节最多'),
  speed('响应最快');

  const LegadoSwitchSort(this.label);
  final String label;
}

class LegadoCandidateStats {
  const LegadoCandidateStats({
    required this.chapters,
    required this.latest,
    this.elapsedMs,
  });

  factory LegadoCandidateStats.fromToc(
    Iterable<LegadoChapterItem> toc, {
    int? elapsedMs,
  }) {
    var count = 0;
    var latest = '';
    for (final entry in toc) {
      if (entry.isVolume) continue;
      count++;
      latest = entry.title;
    }
    return LegadoCandidateStats(
      chapters: count,
      latest: latest,
      elapsedMs: elapsedMs,
    );
  }

  final int chapters;
  final String latest;
  // A local directory hit cannot tell us how fast the network is.
  final int? elapsedMs;
}

/// Only book locators are cached. Rules and enabled state always come from
/// the live catalogue, including after a source is removed or updated.
abstract final class LegadoCandidates {
  static const _maxCandidates = 80;
  static const _key = 'legado.switch.candidates.v1';
  static const _ratings = 'legado.switch.ratings.v1.';

  static bool readable(LegadoBookSource source) =>
      source.enabled &&
      source.isTextSource &&
      (source.ruleToc?.chapterList.trim().isNotEmpty ?? false) &&
      (source.ruleContent?.content.trim().isNotEmpty ?? false);

  // Older shelf and candidate records can predate BookHelp's byline cleanup.
  // Apply it only to Legado comparisons, leaving the original edition intact.
  static String titleKey(String name) =>
      novelTitleKey(cleanLegadoBookName(name));
  static String authorKey(String author) =>
      novelAuthorKey(cleanLegadoBookAuthor(author));

  static String _work(LegadoBookItem book) =>
      jsonEncode([titleKey(book.name), authorKey(book.author)]);

  static String _oldKey(String name, String author) =>
      jsonEncode([novelTitleKey(name), novelAuthorKey(author)]);

  static bool sameWork(LegadoBookItem a, LegadoBookItem b) {
    final name = titleKey(a.name);
    final author = authorKey(a.author);
    return name.isNotEmpty &&
        author.isNotEmpty &&
        (identical(a, b) ||
            (name == titleKey(b.name) && author == authorKey(b.author)));
  }

  /// Missing authors still need a manual chapter choice. Two known,
  /// different authors are never interchangeable, even if titles match.
  static bool conflicts(LegadoBookItem a, LegadoBookItem b) =>
      metadataConflicts(a.name, a.author, b.name, b.author);

  static bool metadataConflicts(
    String name,
    String author,
    String otherName,
    String otherAuthor,
  ) {
    final first = authorKey(author);
    final second = authorKey(otherAuthor);
    if (first.isEmpty || second.isEmpty) {
      // A byline may be the only evidence that a URL was reused.
      return novelTitleKey(name) != novelTitleKey(otherName);
    }
    return first != second || titleKey(name) != titleKey(otherName);
  }

  // Old rating keys lost whitespace, so the original byline cannot safely
  // be guessed. A legacy alias needs a verified candidate entry.
  static Set<String> _ratingKeys(
    SharedPreferences prefs,
    LegadoBookItem book, {
    Set<String>? storedKeys,
  }) {
    if (!sameWork(book, book)) return {_ratings + book.scopedBookId};
    final keys = storedKeys ?? _storedKeys(prefs, _readCache(prefs), book);
    final work = keys.first;
    return {
      for (final key in keys)
        if (key != work && prefs.containsKey(_ratings + key)) _ratings + key,
      _ratings + work,
    };
  }

  static Map<String, int> _readScores(SharedPreferences prefs, String key) {
    try {
      final raw = prefs.get(key);
      if (raw is! String) return {};
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return {
          for (final row in decoded.entries)
            if (row.value == 1 || row.value == -1)
              row.key: row.value == 1 ? 1 : -1,
        };
      }
    } on FormatException {
      // A damaged preference must not prevent switching editions.
    }
    return {};
  }

  static Map<String, int> _mergedScores(
    SharedPreferences prefs,
    Set<String> keys,
  ) => {for (final key in keys) ..._readScores(prefs, key)};

  static Future<Map<String, int>> scores(LegadoBookItem book) async {
    final prefs = await SharedPreferences.getInstance();
    return _mergedScores(prefs, _ratingKeys(prefs, book));
  }

  static Future<void> rate(
    LegadoBookItem book,
    String sourceId,
    int score,
  ) async {
    RangeError.checkValueInInterval(score, -1, 1, 'score');
    final prefs = await SharedPreferences.getInstance();
    final keys = _ratingKeys(prefs, book);
    final scores = _mergedScores(prefs, keys);
    if (score == 0) {
      scores.remove(sourceId);
    } else {
      scores[sourceId] = score;
    }
    await _saveScores(prefs, keys, scores);
  }

  static Future<void> _saveScores(
    SharedPreferences prefs,
    Set<String> keys,
    Map<String, int> scores,
  ) async {
    final key = keys.last;
    final saved = scores.isEmpty
        ? await prefs.remove(key)
        : await prefs.setString(key, jsonEncode(scores));
    if (!saved) throw StateError('未能保存书源评分');
    for (final previous in keys) {
      if (previous != key && !await prefs.remove(previous)) {
        throw StateError('未能迁移书源评分');
      }
    }
  }

  /// Keep unconfirmed authors separate. Missing measurements rank below
  /// measured values, and equal ranks preserve the search's original order.
  static List<LegadoBookItem> ranked(
    LegadoBookItem current,
    Iterable<LegadoBookItem> choices, {
    required LegadoSwitchSort order,
    required Map<String, int> scores,
    required Map<String, LegadoCandidateStats> stats,
  }) {
    final rows = [
      for (final (index, book) in choices.indexed)
        (
          book: book,
          index: index,
          uncertain: !sameWork(current, book),
          score: scores[book.sourceUrl] ?? 0,
          info: stats[book.scopedBookId],
        ),
    ];
    rows.sort((a, b) {
      if (a.uncertain != b.uncertain) return a.uncertain ? 1 : -1;
      final rating = b.score.compareTo(a.score);
      final chapters = (b.info?.chapters ?? -1).compareTo(
        a.info?.chapters ?? -1,
      );
      final speed = (a.info?.elapsedMs ?? double.infinity).compareTo(
        b.info?.elapsedMs ?? double.infinity,
      );
      final primary = switch (order) {
        LegadoSwitchSort.score => rating,
        LegadoSwitchSort.chapters => chapters,
        LegadoSwitchSort.speed => speed,
      };
      if (primary != 0) return primary;
      if (rating != 0) return rating;
      if (chapters != 0) return chapters;
      if (speed != 0) return speed;
      return a.index.compareTo(b.index);
    });
    return [for (final row in rows) row.book];
  }

  static Map<String, dynamic> _readCache(SharedPreferences prefs) {
    final saved = prefs.get(_key);
    if (saved is! String) return {};
    try {
      final decoded = jsonDecode(saved);
      return decoded is Map<String, dynamic> ? decoded : {};
    } on FormatException {
      // A malformed discovery cache can be rebuilt from search results.
      return {};
    }
  }

  // The first v1 format predates width and punctuation normalization.
  static String _originalKey(String name, String author) => jsonEncode([
    name.toLowerCase().replaceAll(RegExp(r'[\s《》【】()（）]'), ''),
    author
        .trim()
        .toLowerCase()
        .replaceFirst(RegExp(r'^(作者|著)\s*[：:]'), '')
        .replaceAll(RegExp(r'\s+'), ''),
  ]);

  // A work may span several v1 groups. Prefer the canonical group, and
  // require both matching metadata and a reproducible key for old groups.
  static Set<String> _storedKeys(
    SharedPreferences prefs,
    Map<String, dynamic> cache,
    LegadoBookItem book,
  ) {
    final title = titleKey(book.name);
    final writer = authorKey(book.author);
    final work = _work(book);
    // A literal pen name can equal the whitespace-stripped byline of
    // another writer. Leave that v1 group and its ratings with its owner.
    final distinct = 'v2.$work';
    var collision =
        cache.containsKey(distinct) || prefs.containsKey(_ratings + distinct);
    final group = cache[work];
    if (group is List && group.isNotEmpty) {
      if (group.first case {'name': String name, 'author': String author}) {
        if ((titleKey(name) != title || authorKey(author) != writer) &&
            (work == _oldKey(name, author) ||
                work == _originalKey(name, author))) {
          collision = true;
        }
      }
    }
    final keys = {collision ? distinct : work};
    if (title.isEmpty || writer.isEmpty) return keys;
    for (final entry in cache.entries) {
      final rows = entry.value;
      if (keys.contains(entry.key) || rows is! List || rows.isEmpty) continue;
      if (rows.first case {'name': String name, 'author': String author}) {
        if (titleKey(name) == title &&
            authorKey(author) == writer &&
            (entry.key == _oldKey(name, author) ||
                entry.key == _originalKey(name, author))) {
          keys.add(entry.key);
        }
      }
    }
    return keys;
  }

  static List<LegadoBookItem> _mergedCandidates(
    Map<String, dynamic> cache,
    Set<String> keys,
    LegadoBookItem book,
  ) {
    final unique = <String, LegadoBookItem>{};
    for (final key in keys) {
      for (final candidate in _candidates(cache[key], book)) {
        unique.putIfAbsent(candidate.scopedBookId, () => candidate);
      }
      if (unique.length >= _maxCandidates) break;
    }
    return unique.values.take(_maxCandidates).toList();
  }

  static List<LegadoBookItem> _candidates(Object? rows, LegadoBookItem book) {
    if (rows is! List) return [];
    final store = LegadoSourceStore.instance;
    final result = <LegadoBookItem>[];
    for (final row in rows) {
      if (row is! Map || row['source'] is! String || row['url'] is! String) {
        continue;
      }
      final source = store.findByUrl(row['source'] as String);
      if (source == null || !readable(source)) continue;
      String field(String k) => row[k] is String ? row[k] as String : '';
      final candidate = LegadoBookItem(
        sourceUrl: source.sourceId,
        sourceName: source.bookSourceName,
        bookUrl: field('url'),
        name: field('name'),
        author: field('author'),
        kind: field('kind'),
        intro: field('intro'),
        wordCount: field('wordCount'),
        wordCountLiteral: row['wordCountLiteral'] == true,
        reverseToc: row['reverseToc'] == true,
        coverUrl: field('cover'),
        lastChapter: field('last'),
        tocUrl: field('toc'),
        listOrigin: field('listOrigin'),
      );
      if (candidate.bookUrl.trim().isNotEmpty &&
          ((candidate.scopedBookId == book.scopedBookId &&
                  !conflicts(book, candidate)) ||
              sameWork(book, candidate))) {
        result.add(candidate);
      }
    }
    return result;
  }

  static Future<List<LegadoBookItem>> load(LegadoBookItem book) async {
    await LegadoSourceStore.instance.init();
    final prefs = await SharedPreferences.getInstance();
    final cache = _readCache(prefs);
    return _mergedCandidates(cache, _storedKeys(prefs, cache, book), book);
  }

  /// Ordinary searches only supply positive matches. Only an explicit,
  /// complete switch-list refresh can invalidate undiscovered editions.
  static Future<void> save(
    LegadoBookItem book,
    Iterable<LegadoBookItem> matches, {
    bool replace = false,
  }) async {
    if (!sameWork(book, book)) return;
    final fresh = {
      book.scopedBookId: book,
      for (final item in matches)
        if (item.bookUrl.trim().isNotEmpty && sameWork(book, item))
          item.scopedBookId: item,
    };
    if (replace && fresh.length < 2) return;
    await LegadoSourceStore.instance.init();
    final prefs = await SharedPreferences.getInstance();
    // Read and update the same preference snapshot without yielding. Concurrent
    // search taps and switch-list results must see one another's additions.
    final map = _readCache(prefs);
    final storedKeys = _storedKeys(prefs, map, book);
    final previous = replace
        ? const <LegadoBookItem>[]
        : _mergedCandidates(map, storedKeys, book);
    // Keep the previous order on partial refresh, updating duplicates in place.
    // When full, evict only unconfirmed old entries from the tail first.
    final items = {
      book.scopedBookId: book,
      for (final item in previous)
        if (sameWork(book, item)) item.scopedBookId: item,
      ...fresh,
    };
    if (items.length < 2) return;
    for (final item in previous.reversed) {
      if (items.length <= _maxCandidates) break;
      final id = item.scopedBookId;
      if (!fresh.containsKey(id)) items.remove(id);
    }
    final keys = _ratingKeys(prefs, book, storedKeys: storedKeys);
    if (replace) {
      for (final key in storedKeys.skip(1)) {
        map.remove(key);
      }
    }
    map.remove(storedKeys.first);
    map[storedKeys.first] = [
      for (final item in items.values.take(_maxCandidates))
        {
          'source': item.sourceUrl,
          'url': item.bookUrl,
          'name': item.name,
          'author': item.author,
          if (item.kind.isNotEmpty) 'kind': item.kind,
          if (item.intro.isNotEmpty) 'intro': item.intro,
          if (item.wordCount.isNotEmpty) 'wordCount': item.wordCount,
          if (item.wordCountLiteral) 'wordCountLiteral': true,
          if (item.reverseToc) 'reverseToc': true,
          'cover': item.coverUrl,
          'last': item.lastChapter,
          'toc': item.tocUrl,
          if (item.listOrigin.isNotEmpty) 'listOrigin': item.listOrigin,
        },
    ];
    while (map.length > 40) {
      map.remove(map.keys.first);
    }
    if (!await prefs.setString(_key, jsonEncode(map))) {
      throw StateError('候选书源保存失败');
    }
    if (keys.length > 1) {
      await _saveScores(prefs, keys, _mergedScores(prefs, keys));
    }
  }
}
