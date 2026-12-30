import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/models/text_replacement_rule.dart';
import 'package:fqapp/pages/reader_page.dart';
import 'package:fqapp/services/ai_reading/ai_controller.dart';
import 'package:fqapp/services/chapter_text_formatter.dart';
import 'package:fqapp/services/text_replacement_engine.dart';
import 'package:fqapp/widgets/reader/reader_paged_view.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fakes.dart';
import 'support/reader_ai_fixture.dart';

const _openBook = 'local:ai-already-open';
const _loadingBook = 'local:ai-still-loading';

void main() {
  testWidgets('AI 存储就绪后，已打开和正在合成的章节均显示缓存校对', (tester) async {
    setSingleChapterPrefs({'reader_page_mode': 'paged'});
    await prepareReaderPortTestConfiguration(tester);
    await completeReaderIo(tester, () async {
      await seedReaderAiCorrections(const [_openBook, _loadingBook]);
    });
    final controller = AiReadingController.instance;
    expect(controller.isReady, isFalse);
    final delayed = _DelayedEngine();

    Widget reader(String bookId, {TextReplacementEngine? engine}) => Expanded(
      child: ReaderPage(
        key: ValueKey(bookId),
        bookId: bookId,
        title: '本地书',
        chapters: [
          Chapter(itemId: 'a', title: readerAiChapterTitle, volumeName: ''),
        ],
        startIndex: 0,
        localOnly: true,
        chapterLoader: (_) async => readerAiOriginal,
        readerStore: MemoryReaderStore(),
        chapterCache: MemoryChapterCache(),
        replacementEngine: engine,
      ),
    );

    // 两个阅读器共享同一次冷启动。第二个在读取不到缓存后暂停替换，
    // 确保就绪通知发生在它的 _loading 阶段。
    await pumpReaderWidget(
      tester,
      MaterialApp(
        home: Row(
          children: [
            reader(_openBook),
            reader(_loadingBook, engine: delayed),
          ],
        ),
      ),
    );
    final pages = find.byType(ReaderPagedView);
    for (
      var i = 0;
      i < 100 && (pages.evaluate().isEmpty || !delayed.started);
      i++
    ) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(delayed.started, isTrue);
    expect(pages, findsOneWidget);
    String body(ReaderPagedView page) => page.layout.blocks[1].text;
    expect(body(tester.widget<ReaderPagedView>(pages)), readerAiOriginal);

    await completeReaderIo(tester, controller.init);
    expect(controller.isReady, isTrue);
    delayed.release.complete();
    await pumpReaderAndSettle(tester);
    expect(tester.widgetList<ReaderPagedView>(pages).map(body), [
      readerAiCorrected,
      readerAiCorrected,
    ]);
  });
}

class _DelayedEngine extends TextReplacementEngine {
  bool started = false;
  final release = Completer<void>();

  @override
  Future<TextReplacementResult> transform({
    required ChapterContent source,
    required String chapterTitle,
    required TextReplacementSnapshot snapshot,
    TextReplacementCancellation? cancellation,
    TextReplacementContext? context,
    TextReplacementTarget target = TextReplacementTarget.content,
    bool includeTitle = true,
  }) async {
    started = true;
    await release.future;
    return super.transform(
      source: source,
      chapterTitle: chapterTitle,
      snapshot: snapshot,
      cancellation: cancellation,
      context: context,
      target: target,
      includeTitle: includeTitle,
    );
  }
}
