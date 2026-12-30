import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/models/text_replacement_rule.dart';
import 'package:fqapp/pages/reader_page.dart';
import 'package:fqapp/services/ai_reading/ai_controller.dart';
import 'package:fqapp/services/ai_reading/ai_feedback.dart';
import 'package:fqapp/services/ai_reading/ai_models.dart';
import 'package:fqapp/services/chapter_text_formatter.dart';
import 'package:fqapp/services/listening_session.dart';
import 'package:fqapp/services/text_replacement_engine.dart';
import 'package:fqapp/services/text_replacement_store.dart';
import 'package:fqapp/widgets/reader/reader_joined_scroll.dart';
import 'package:fqapp/widgets/reader/reader_paged_view.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fakes.dart';
import 'support/reader_ai_fixture.dart';

AiEditSpan _protectedSpan(AiChapterSnapshot snapshot) {
  final start = snapshot.requestText.indexOf(readerAiOriginal);
  final paragraph = snapshot.paragraphIndexAt(start)!;
  return AiEditSpan(
    editIndex: 0,
    blockIndex: snapshot.paragraphBlockIndices[paragraph],
    paragraphIndex: paragraph,
    sourceStart: start,
    sourceEnd: start + readerAiOriginal.length,
    displayStart: start,
    displayEnd: start + readerAiCorrected.length,
    original: readerAiOriginal,
    replacement: readerAiCorrected,
    category: '错别字',
    reason: '修正',
  );
}

void main() {
  testWidgets('临时预览正确定位并退出，后台刷新后拒绝旧预览和旧修改详情', (tester) async {
    const bookId = 'ai-blocked-preview';
    final longTitle = '甲章${List.filled(120, '章节名').join()}';
    await tester.binding.setSurfaceSize(const Size(390, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final chapterText = [
      for (var i = 0; i < 50; i++) '第 $i 段：群山之间的小路通往村庄,那里的石屋已有许多年历史。',
      readerAiOriginal,
    ].join('\n');
    final chapterCache = MemoryChapterCache();
    final engine = _DelayedReportEngine();
    final replacements = TextReplacementStore();
    Completer<String>? refresh;
    late AiFeedbackCase feedback;
    setSingleChapterPrefs({'reader_page_mode': 'paged'});
    await prepareReaderPortTestConfiguration(tester);
    await completeReaderIo(tester, () async {
      await replacements.save(
        enabled: true,
        rules: const [
          TextReplacementRule(id: 'path', pattern: '小路', replacement: '山路'),
        ],
      );
      final snapshot = await seedReaderAiCorrections(const [
        bookId,
      ], chapterText: chapterText);
      await AiReadingController.instance.init();
      feedback = await AiFeedbackService.instance.addFromEdit(
        bookId: bookId,
        chapterId: 'a',
        snapshot: snapshot,
        span: _protectedSpan(snapshot),
        kind: AiFeedbackKind.shouldNotChange,
      );
    });

    await pumpReaderWidget(
      tester,
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => Navigator.of(context).push<void>(
                MaterialPageRoute(
                  builder: (_) => ReaderPage(
                    bookId: bookId,
                    title: '本地书',
                    chapters: [
                      Chapter(itemId: 'a', title: longTitle, volumeName: ''),
                    ],
                    startIndex: 0,
                    localOnly: refresh == null,
                    chapterLoader: (_) async => refresh?.future ?? chapterText,
                    readerStore: MemoryReaderStore(),
                    chapterCache: chapterCache,
                    replacementEngine: engine,
                    replacementStore: replacements,
                  ),
                ),
              ),
              child: const Text('打开阅读器'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开阅读器'));
    await pumpReaderAndSettle(tester);
    final pager = find.byType(ReaderPagedView);
    ReaderPagedView page() => tester.widget<ReaderPagedView>(pager);
    String body() => page().layout.blocks.last.text;
    int targetPage() =>
        page().layout.pageForOffset(page().layout.blocks.last.start);
    expect(body(), readerAiOriginal);
    expect(page().pageIndex, lessThan(targetPage()));

    Future<void> openAiPanel() async {
      final aiEntry = find.byKey(const ValueKey('reader-ai'));
      if (aiEntry.hitTestable().evaluate().isEmpty) {
        await tester.tap(find.byKey(const ValueKey('reader-page-surface')));
        await pumpReaderAndSettle(tester);
      }
      await tester.tap(aiEntry);
      await pumpReaderAndSettle(tester);
    }

    Future<Finder> expandBlocked() async {
      final blocked = find.text('被保护拦截（1）');
      if (blocked.evaluate().isEmpty) {
        await tester.scrollUntilVisible(
          blocked,
          120,
          scrollable: find.descendant(
            of: find.byType(CustomScrollView).last,
            matching: find.byType(Scrollable),
          ),
        );
      }
      await tester.ensureVisible(blocked);
      await tester.tap(blocked);
      await pumpReaderAndSettle(tester);
      final preview = find.text('临时预览');
      expect(preview, findsOneWidget);
      return preview;
    }

    Future<void> startPreview() async {
      await openAiPanel();
      await tester.tap(await expandBlocked());
      await pumpReaderAndSettle(tester);
    }

    await startPreview();
    expect(find.text('打开阅读器'), findsNothing);
    expect(find.byType(ReaderPage), findsOneWidget);
    expect(find.text('本次阅读显示'), findsNothing);
    expect(find.text('正在临时预览被拦截的 AI 修改'), findsOneWidget);
    expect(body(), readerAiCorrected);
    expect(page().pageIndex, targetPage());

    await tester.tap(find.text('退出预览'));
    await pumpReaderAndSettle(tester);
    expect(body(), readerAiOriginal);
    expect(find.text('退出预览'), findsNothing);

    final displaySelector = find.text('本次阅读显示');
    Future<void> changeAiDisplay(Finder control) async {
      await openAiPanel();
      await tester.ensureVisible(control);
      await tester.tap(control);
      await pumpReaderAndSettle(tester);
      Navigator.of(tester.element(displaySelector)).pop();
      await pumpReaderAndSettle(tester);
    }

    await startPreview();
    final listening = ListeningSession.instance;
    addTearDown(listening.clear);
    listening.update(
      bookId: bookId,
      chapterId: 'a',
      chapterTitle: longTitle,
      position: Duration.zero,
      duration: const Duration(minutes: 1),
      playing: true,
    );
    await pumpReaderAndSettle(tester);
    await changeAiDisplay(find.text('原文'));
    expect(body(), readerAiOriginal);
    expect(find.text('退出预览'), findsNothing);
    expect(
      page().layout.blocks[1].text,
      contains('山路'),
      reason:
          'Preview exit preserves the body used by the playing audio queue.',
    );
    expect(find.text('等待正文更新；如果正在朗读，请先暂停朗读。'), findsOneWidget);
    listening.clear();
    await pumpReaderAndSettle(tester);
    expect(page().layout.blocks[1].text, contains('小路'));
    final releaseReport = engine.delay = Completer<void>();
    await openAiPanel();
    final punctuation = find.textContaining('标点与符号（');
    await tester.ensureVisible(punctuation);
    await tester.tap(punctuation);
    await pumpReaderAndSettle(tester);
    final reportScroll = find
        .ancestor(of: punctuation, matching: find.byType(Scrollable))
        .first;
    final reportPosition = tester.state<ScrollableState>(reportScroll).position;
    final gesture = await tester.startGesture(tester.getCenter(reportScroll));
    await gesture.moveBy(const Offset(0, -30));
    await tester.pump();
    expect(reportPosition.isScrollingNotifier.value, isTrue);
    final before = reportPosition.pixels;
    engine.delay = null;
    releaseReport.complete();
    await pumpReaderAndSettle(tester);
    expect(find.text('1 处锁定，当前显示模式不应用 AI 修改'), findsNothing);
    expect(reportPosition.pixels, before);
    await gesture.up();
    await pumpReaderAndSettle(tester);
    expect(find.text('1 处锁定，当前显示模式不应用 AI 修改'), findsOneWidget);
    final transforms = engine.calls;
    await completeReaderIo(
      tester,
      () => AiReadingController.instance.setBookDisplayMode(
        'unrelated-report-book',
        AiDisplayMode.original,
      ),
    );
    await pumpReaderAndSettle(tester);
    expect(
      engine.calls,
      transforms,
      reason:
          'Unrelated controller notifications must reuse the cached report.',
    );
    await completeReaderIo(
      tester,
      () => AiReadingController.instance.setBookDisplayMode(
        bookId,
        AiDisplayMode.aiOptimized,
      ),
    );
    await pumpReaderAndSettle(tester);
    expect(
      engine.calls,
      greaterThan(transforms),
      reason: 'Changes affecting this book must still refresh its report.',
    );
    final disabledPreview = await expandBlocked();
    expect(
      tester
          .widget<TextButton>(
            find.ancestor(
              of: disabledPreview,
              matching: find.byType(TextButton),
            ),
          )
          .onPressed,
      isNull,
    );
    expect(find.text('切换到「AI 校对＋替换」后可预览'), findsOneWidget);
    Navigator.of(tester.element(disabledPreview)).pop();
    await pumpReaderAndSettle(tester);
    await changeAiDisplay(find.text('AI 校对＋替换'));
    expect(body(), readerAiOriginal);
    expect(find.text('退出预览'), findsNothing);

    await startPreview();
    await changeAiDisplay(find.text('仅自定义替换'));
    expect(body(), readerAiOriginal);
    expect(find.text('退出预览'), findsNothing);
    await changeAiDisplay(find.text('AI 校对＋替换'));
    expect(body(), readerAiOriginal);

    await startPreview();
    Navigator.of(tester.element(find.byType(ReaderPage))).pop();
    await pumpReaderAndSettle(tester);
    expect(find.text('打开阅读器'), findsOneWidget);
    expect(find.text('正在临时预览被拦截的 AI 修改'), findsNothing);
    expect(find.text('退出预览'), findsNothing);

    chapterCache.content[bookId] = {'a': chapterText};
    refresh = Completer<String>();
    await tester.tap(find.text('打开阅读器'));
    await pumpReaderAndSettle(tester);
    await openAiPanel();
    final stalePreview = await expandBlocked();
    const updated = '甲舟停在码头。';
    refresh.complete(chapterText.replaceFirst(readerAiOriginal, updated));
    for (var attempt = 0; attempt < 30 && body() != updated; attempt++) {
      await pumpReaderAndSettle(tester);
    }
    expect(body(), updated);
    await tester.tap(stalePreview);
    await pumpReaderAndSettle(tester);
    expect(body(), updated);
    expect(find.text('退出预览'), findsNothing);
    expect(find.text('正文或显示模式已更新，请重新打开 AI 校对'), findsOneWidget);

    Navigator.of(tester.element(find.byType(ReaderPage))).pop();
    await pumpReaderAndSettle(tester);
    await completeReaderIo(tester, () async {
      await AiFeedbackService.instance.setProtectionEnabled(
        feedback: feedback,
        enabled: false,
      );
      await seedReaderAiCorrections(const [bookId], chapterText: chapterText);
    });
    chapterCache.content[bookId] = {'a': chapterText};
    refresh = Completer<String>();
    await tester.tap(find.text('打开阅读器'));
    await pumpReaderAndSettle(tester);
    expect(body(), readerAiCorrected);
    await openAiPanel();
    final edits = find.text('查看修改（1）');
    await tester.ensureVisible(edits);
    await tester.tap(edits);
    await pumpReaderAndSettle(tester);
    refresh.complete(chapterText.replaceFirst(readerAiOriginal, updated));
    for (var attempt = 0; attempt < 30 && body() != updated; attempt++) {
      await pumpReaderAndSettle(tester);
    }
    expect(body(), updated);
    final oldEdit = find.text('$readerAiOriginal → $readerAiCorrected');
    await tester.ensureVisible(oldEdit);
    await tester.tap(oldEdit);
    await pumpReaderAndSettle(tester);
    expect(find.text('AI 修改详情'), findsNothing);
    expect(find.text('正文已更新，请重新打开 AI 校对'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // Reuse the initialized cache and protected report for the joined path.
    const joinedBook = 'ai-blocked-preview-joined';
    Navigator.of(tester.element(find.byType(ReaderPage))).pop();
    await pumpReaderAndSettle(tester);
    setSingleChapterPrefs({
      'reader_page_mode': 'scroll',
      'reader_scroll_chapter_mode': 'joined',
    });
    await completeReaderIo(tester, () async {
      final snapshot = await seedReaderAiCorrections(const [
        joinedBook,
      ], chapterText: chapterText);
      await AiFeedbackService.instance.addFromEdit(
        bookId: joinedBook,
        chapterId: 'a',
        snapshot: snapshot,
        span: _protectedSpan(snapshot),
        kind: AiFeedbackKind.shouldNotChange,
      );
    });
    await pumpReaderWidget(
      tester,
      MaterialApp(
        home: ReaderPage(
          bookId: joinedBook,
          title: '本地书',
          chapters: [
            Chapter(itemId: 'a', title: longTitle, volumeName: ''),
            Chapter(itemId: 'b', title: '第二章', volumeName: ''),
          ],
          startIndex: 0,
          localOnly: true,
          chapterLoader: (chapter) async => chapter.itemId == 'a'
              ? chapterText
              : chapterText.replaceFirst(readerAiOriginal, updated),
          readerStore: MemoryReaderStore(),
          chapterCache: MemoryChapterCache(),
        ),
      ),
    );
    await pumpReaderAndSettle(tester);
    await startPreview();
    final joined = find.byType(ReaderJoinedScroll);
    final state = tester.state<ReaderJoinedScrollState>(joined);
    final scroll = tester.widget<ReaderJoinedScroll>(joined).controller;
    final bStart = state.chapterStart(1);
    expect(
      tester.widget<ReaderJoinedScroll>(joined).chapter.layout.blocks.last.text,
      readerAiCorrected,
    );
    // Cross and return without giving the delayed neighbour refresh a turn.
    scroll.jumpTo(bStart);
    await tester.pump();
    await tester.pump();
    expect(tester.widget<ReaderJoinedScroll>(joined).index, 1);
    scroll.jumpTo(bStart - 40);
    await tester.pump();
    await tester.pump();
    await pumpReaderAndSettle(tester);
    final current = tester.widget<ReaderJoinedScroll>(joined);
    expect(current.index, 0);
    expect(current.chapter.layout.blocks.last.text, readerAiOriginal);
    expect(find.text('退出预览'), findsNothing);
  });
}

class _DelayedReportEngine extends TextReplacementEngine {
  Completer<void>? delay;
  int calls = 0;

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
    calls++;
    await delay?.future;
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
