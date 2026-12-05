import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/models/novel_filter.dart';
import 'package:fqapp/services/search_filters.dart';

void main() {
  test(
    'pagination reuses matching results until a selected threshold changes',
    () {
      MediaItem book(String id, double score) => MediaItem(
        id: id,
        title: id,
        cover: '',
        author: '',
        kind: 'book',
        badge: '',
        ep: '',
        score: score,
      );

      final results = FilteredMediaResults();
      void selectScore(num min) => results.updateFilters(
        [
          NovelSearchFilter('score', '评分', 'score', [
            NovelSearchFilterOption('high', '高分', min, null),
          ]),
        ],
        const {'score': 'high'},
      );

      selectScore(9);
      results.addAll([book('first-hidden', 8.5), book('first-visible', 9.5)]);
      final visible = results.visibleItems;
      final revision = results.layoutRevision;

      selectScore(9);
      results.addAll([
        book('second-hidden', 8.1),
        book('first-visible', 9.5),
        book('second-visible', 9.1),
      ]);
      expect(results.visibleItems, same(visible));
      expect(results.visibleItems.map((item) => item.id), [
        'first-visible',
        'second-visible',
      ]);
      expect(results.layoutRevision, revision);

      selectScore(8);
      expect(results.visibleItems.map((item) => item.id), [
        'first-hidden',
        'first-visible',
        'second-hidden',
        'second-visible',
      ]);
      expect(results.layoutRevision, revision + 1);

      selectScore(7);
      expect(results.layoutRevision, revision + 1);
    },
  );
}
