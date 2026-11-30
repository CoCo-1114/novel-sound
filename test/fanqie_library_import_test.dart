import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/models/library_backup.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/models/novel_plugin_book_id.dart';
import 'package:fqapp/models/shelf_identity.dart';
import 'package:fqapp/services/shelf_store.dart';

void main() {
  test(
    'plugin account records keep source and progress through backup restore',
    () {
      const sourceId = 'fanqie_compat';
      final item = MediaItem(
        id: '101',
        title: 'Saved novel',
        cover: '',
        author: 'Author',
        kind: 'book',
        badge: '',
        ep: '',
        source: sourceId,
      );
      final backup = LibraryBackup.capture(
        shelf: [
          ShelfRecord(
            item: item,
            addedAt: DateTime.fromMillisecondsSinceEpoch(1),
          ),
        ],
        history: [
          {
            'id': item.id,
            'bookId': item.id,
            'kind': 'book',
            'title': item.title,
            'author': item.author,
            'source': sourceId,
            'novelPlugin': true,
            'accountImported': true,
            'chapterId': '201',
            'episode': 3,
            'time': 200,
          },
        ],
        watched: const {},
      );

      final restored = LibraryBackup.decode(backup.encode());
      final restoredItem = restored.shelf.single.item;
      final restoredHistory = restored.history.single;

      expect(backup.toJson()['version'], 3);
      expect(
        ShelfIdentity.contentKeyOf(restoredItem),
        'fanqie_compat/book:101',
      );
      expect(ShelfStore.keyOf(restoredItem), 'shelf_v1:fanqie_compat/book:101');
      expect(novelBookCacheId(sourceId, item.id), 'plugin:fanqie_compat:101');
      expect(restoredHistory['source'], sourceId);
      expect(restoredHistory['id'], '101');
      expect(restoredHistory['bookId'], '101');
      expect(restoredHistory['chapterId'], '201');
      expect(restoredHistory['episode'], 3);
      expect(restoredHistory['novelPlugin'], isTrue);
      expect(restoredHistory['accountImported'], isTrue);
    },
  );
}
