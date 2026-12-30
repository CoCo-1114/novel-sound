import 'dart:convert';

import 'package:fqapp/services/ai_reading/ai_chapter_snapshot.dart';
import 'package:fqapp/services/ai_reading/ai_models.dart';
import 'package:fqapp/services/ai_reading/ai_settings.dart';
import 'package:fqapp/services/ai_reading/ai_store.dart';
import 'package:fqapp/services/chapter_text_formatter.dart';
import 'package:hive_ce/hive.dart';

const readerAiChapterTitle = '甲章';
const readerAiOriginal = '甲舟停在岸边。';
const readerAiCorrected = '甲舟停在河边。';

Future<AiChapterSnapshot> seedReaderAiCorrections(
  List<String> bookIds, {
  String chapterText = readerAiOriginal,
}) async {
  final snapshot = AiChapterSnapshotBuilder.fromContent(
    ChapterContent.fromPlainText(chapterText, illustrationsChecked: true),
    readerAiChapterTitle,
  );
  const edits = [
    AiRawEdit(
      original: readerAiOriginal,
      replacement: readerAiCorrected,
      category: '错别字',
      reason: '修正',
    ),
  ];
  // Write the cache without initializing the controller for the cold-start test.
  final box = await Hive.openBox<dynamic>(AiStore.formalBoxName);
  for (final bookId in bookIds) {
    await AiSettingsStore.instance.setBookOverride(bookId, 'enabled', true);
    final entry = AiFormalCacheEntry(
      bookId: bookId,
      canonicalHash: snapshot.canonicalHash,
      canonicalVersion: snapshot.canonicalVersion,
      activeRunId: 'cached',
      edits: edits,
      status: 'success',
      generation: 1,
      updatedAt: DateTime.now(),
      sourceUtf16Length: snapshot.sourceUtf16Length,
      paragraphBoundaryFingerprint: snapshot.paragraphBoundaryFingerprint,
      integrityHash: aiIntegrityHash(
        jsonEncode(edits.map((edit) => edit.toJson()).toList()),
      ),
    );
    await box.put(
      AiStore.instance.formalKey(bookId, snapshot.canonicalHash),
      entry.toJson(),
    );
  }
  return snapshot;
}
