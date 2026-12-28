import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/legado_book_source.dart';
import 'aggregated_novel_search.dart';
import 'legado_book_service.dart';
import 'legado_source_store.dart';

/// Only book locators are cached. Rules and enabled state always come from
/// the live catalogue, including after a source is removed or updated.
abstract final class LegadoCandidates {
  static const _key = 'legado.switch.candidates.v1';

  static bool readable(LegadoBookSource source) =>
      source.enabled &&
      source.bookSourceType == 0 &&
      (source.ruleToc?.chapterList.trim().isNotEmpty ?? false) &&
      (source.ruleContent?.content.trim().isNotEmpty ?? false);

  static String _work(LegadoBookItem book) =>
      jsonEncode([novelTitleKey(book.name), novelAuthorKey(book.author)]);

  static bool sameWork(LegadoBookItem a, LegadoBookItem b) =>
      novelTitleKey(a.name).isNotEmpty &&
      novelAuthorKey(a.author).isNotEmpty &&
      _work(a) == _work(b);

  static Future<List<LegadoBookItem>> load(LegadoBookItem book) async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_key);
    if (saved == null) return [];
    try {
      final decoded = jsonDecode(saved);
      if (decoded is! Map || decoded[_work(book)] is! List) return [];
      final store = LegadoSourceStore.instance;
      await store.init();
      final result = <LegadoBookItem>[];
      for (final row in decoded[_work(book)] as List) {
        if (row is! Map || row['source'] is! String || row['url'] is! String) {
          continue;
        }
        final source = store.findByUrl(row['source'] as String);
        if (source == null || !readable(source)) continue;
        String field(String k) => row[k] is String ? row[k] as String : '';
        final candidate = LegadoBookItem(
          sourceUrl: source.bookSourceUrl,
          sourceName: source.bookSourceName,
          bookUrl: field('url'),
          name: field('name'),
          author: field('author'),
          coverUrl: field('cover'),
          lastChapter: field('last'),
          tocUrl: field('toc'),
        );
        if (candidate.bookUrl.isNotEmpty &&
            (candidate.scopedBookId == book.scopedBookId ||
                sameWork(book, candidate))) {
          result.add(candidate);
        }
      }
      return result;
    } on FormatException {
      return [];
    }
  }

  static Future<void> save(
    LegadoBookItem book,
    Iterable<LegadoBookItem> matches,
  ) async {
    final items = {
      book.scopedBookId: book,
      for (final item in matches)
        if (sameWork(book, item)) item.scopedBookId: item,
    };
    if (items.length < 2) return;
    final prefs = await SharedPreferences.getInstance();
    final map = <String, dynamic>{};
    try {
      final existing = jsonDecode(prefs.getString(_key) ?? '{}');
      if (existing is Map<String, dynamic>) map.addAll(existing);
    } on FormatException {
      // A malformed discovery cache can be rebuilt from search results.
    }
    final key = _work(book);
    map.remove(key);
    map[key] = [
      for (final item in items.values.take(80))
        {
          'source': item.sourceUrl,
          'url': item.bookUrl,
          'name': item.name,
          'author': item.author,
          'cover': item.coverUrl,
          'last': item.lastChapter,
          'toc': item.tocUrl,
        },
    ];
    while (map.length > 40) {
      map.remove(map.keys.first);
    }
    await prefs.setString(_key, jsonEncode(map));
  }
}
