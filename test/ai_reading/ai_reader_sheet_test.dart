import 'dart:async';
import 'dart:ui' show SemanticsAction, Tristate;

import 'package:flutter/gestures.dart' show PointerScrollEvent;
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:fqapp/pages/ai_reading/ai_reader_sheet.dart';
import 'package:fqapp/services/ai_reading/ai_apply.dart';
import 'package:fqapp/services/ai_reading/ai_chapter_snapshot.dart';
import 'package:fqapp/services/ai_reading/ai_comment_hints.dart';
import 'package:fqapp/services/ai_reading/ai_controller.dart';
import 'package:fqapp/services/ai_reading/ai_coordinator.dart';
import 'package:fqapp/services/ai_reading/ai_display_composition.dart';
import 'package:fqapp/services/ai_reading/ai_models.dart';
import 'package:fqapp/services/chapter_text_formatter.dart';
import 'package:fqapp/services/reader_preferences.dart';
import 'package:fqapp/services/text_replacement_engine.dart';

const _feedbackQuote = '屋里静得可怕。窗台上有一盏孤零零的灯，远处的声音越来越近。';
final _feedbackLoading = find.byKey(
  const ValueKey('ai_reader_feedback_loading'),
);
const _longFeedback = AiCommentHint(
  paragraphIndex: 0,
  start: 5,
  end: 34,
  quoted: _feedbackQuote,
  comment: '这里是不是写错了？前一章好像不是这样说的，结果这一章的人物突然出现在了这里，再往下读也很难弄明白到底发生了什么。',
  isAuthor: true,
);
const _shortFeedback = AiCommentHint(
  paragraphIndex: 0,
  start: 0,
  end: 4,
  quoted: '他推开门',
  comment: '下一句接得有点突然。',
  isAuthor: false,
);
const _blockedEdit = AiBlockedEdit(
  span: AiEditSpan(
    editIndex: 0,
    blockIndex: 0,
    paragraphIndex: 0,
    sourceStart: 0,
    sourceEnd: 4,
    displayStart: 0,
    displayEnd: 4,
    original: '他推开门',
    replacement: '他拉开门',
    category: '错字',
    reason: '测试',
  ),
  protectionIds: ['test'],
  keepOriginal: true,
);

AiChapterView _view(
  List<ChapterParagraph> paragraphs, {
  List<AiBlockedEdit> blockedEdits = const [],
}) {
  final content = ChapterContent(blocks: paragraphs);
  final snapshot = AiChapterSnapshotBuilder.fromContent(content, '');
  return AiChapterView(
    bookId: 'book',
    chapterId: 'chapter',
    snapshot: snapshot,
    composition: AiCompositionResult(
      replacement: TextReplacementResult(
        source: content,
        content: content,
        snapshotRevision: 0,
      ),
      snapshot: snapshot,
      displayRevision: 0,
      skippedByProtection: blockedEdits.length,
      blockedEdits: blockedEdits,
    ),
    mode: AiDisplayMode.aiOptimized,
    status: 'AI 校对完成',
    aiEnabled: true,
    consent: true,
  );
}

Future<void> _openSheet(
  WidgetTester tester,
  AiChapterView view, {
  void Function()? onQuality,
  void Function()? onPunctuation,
  Future<AiTaskResult?> Function(bool forceRefresh)? onRefresh,
  Future<List<AiCommentHint>> Function()? commentHintsLoader,
  Future<List<String>> Function()? previousParagraphsLoader,
  Future<void> Function(AiCommentHint hint)? onSaveCommentHint,
  TextScaler textScaler = TextScaler.noScaling,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(textScaler: textScaler),
        child: child!,
      ),
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showAiReaderSheet(
              context,
              controller: AiReadingController.instance,
              view: view,
              preset: ReaderThemePreset.light,
              bookId: 'book',
              bookTitle: '书名',
              chapterId: 'chapter',
              chapterTitle: '第一章',
              onRefresh: onRefresh ?? (_) async => null,
              onModeChanged: (_) async {},
              onOpenEdit: (_, _) {},
              onPreviewBlocked: (_, _) {},
              onOpenQualityIssue: (_) => onQuality?.call(),
              onOpenPunctuationIssue: (_) => onPunctuation?.call(),
              commentHintsLoader: commentHintsLoader,
              previousParagraphsLoader: previousParagraphsLoader,
              onSaveCommentHint: onSaveCommentHint,
            ),
            child: const Text('打开'),
          ),
        ),
      ),
    ),
  );

  await tester.tap(find.text('打开'));
  await tester.pumpAndSettle();
}

Future<void> _toggleSection(WidgetTester tester, String label) async {
  final header = find.text(label);
  await tester.ensureVisible(header);
  await tester.pumpAndSettle();
  await tester.tap(header);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('重复与冗余默认折叠，展开后可以定位', (tester) async {
    var opened = 0;
    await _openSheet(
      tester,
      _view(const [
        ChapterParagraph('经过不懈的努力a升到了15级。'),
        ChapterParagraph('它终于经过不懈的努力a升到了15级。'),
      ]),
      onQuality: () => opened++,
    );

    const header = '重复与冗余（1）';
    expect(find.text(header), findsOneWidget);
    expect(find.textContaining('重复表达'), findsNothing);
    await _toggleSection(tester, header);
    expect(find.textContaining('重复表达'), findsOneWidget);
    expect(find.textContaining('与正文第1段重复'), findsOneWidget);

    await tester.tap(find.textContaining('重复表达'));
    await tester.pumpAndSettle();
    expect(opened, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('同段内相邻句冗余不显示成与正文同一段重复', (tester) async {
    await _openSheet(
      tester,
      _view(const [ChapterParagraph('他抬头看了看窗外的天色，心里很不安。他抬头看了看窗外的天色，心里很焦躁。')]),
    );

    await _toggleSection(tester, '重复与冗余（1）');
    expect(find.textContaining('信息重复'), findsOneWidget);
    expect(find.textContaining('与同段上一句重复'), findsOneWidget);
    expect(find.textContaining('与正文第1段重复'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('标点与符号可以反复展开和折叠，展开后可以定位', (tester) async {
    var opened = 0;
    await _openSheet(
      tester,
      _view(const [ChapterParagraph('他推开门,屋里静得可怕。')]),
      onPunctuation: () => opened++,
    );

    const header = '标点与符号（1）';
    final issue = find.textContaining('半角标点');
    expect(find.text(header), findsOneWidget);
    expect(issue, findsNothing);
    await _toggleSection(tester, header);
    expect(issue, findsOneWidget);
    await _toggleSection(tester, header);
    expect(issue, findsNothing);
    await _toggleSection(tester, header);
    await tester.tap(issue);
    await tester.pumpAndSettle();
    expect(opened, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('同一帧内的两次点击分别切换报告分组', (tester) async {
    await _openSheet(tester, _view(const [ChapterParagraph('他推开门,屋里静得可怕。')]));
    const label = '标点与符号（1）';
    final header = find.text(label);
    final issue = find.textContaining('半角标点');
    await tester.ensureVisible(header);
    await tester.pumpAndSettle();
    expect(header.hitTestable(), findsOneWidget);

    await tester.tap(header);
    await tester.tap(header);
    await tester.pumpAndSettle();
    expect(issue, findsNothing);

    await _toggleSection(tester, label);
    expect(issue, findsOneWidget);
  });

  testWidgets('问题过多时面板只列前 12 条并提示剩余数量', (tester) async {
    tester.view.physicalSize = const Size(800, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await _openSheet(
      tester,
      _view(<ChapterParagraph>[
        for (var i = 0; i < 16; i++) const ChapterParagraph('他走进房间，看到了满地的血迹。'),
      ]),
    );

    await _toggleSection(tester, '重复与冗余（15）');
    expect(find.textContaining('与正文第1段重复'), findsNWidgets(12));
    expect(find.textContaining('还有 3 处未列出'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('标点问题过多时同样限制展示条数', (tester) async {
    tester.view.physicalSize = const Size(800, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await _openSheet(
      tester,
      _view(<ChapterParagraph>[
        for (var i = 0; i < 16; i++) ChapterParagraph('第$i个场景他推开门,屋里静得可怕。'),
      ]),
    );

    await _toggleSection(tester, '标点与符号（16）');
    expect(find.textContaining('半角标点'), findsNWidgets(12));
    expect(find.textContaining('还有 4 处未列出'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('被校验丢弃的修改会在面板里说明', (tester) async {
    final content = ChapterContent(blocks: const [ChapterParagraph('他推开门。')]);
    final snapshot = AiChapterSnapshotBuilder.fromContent(content, '');
    final view = AiChapterView(
      bookId: 'book',
      chapterId: 'chapter',
      snapshot: snapshot,
      composition: AiCompositionResult(
        replacement: TextReplacementResult(
          source: content,
          content: content,
          snapshotRevision: 0,
        ),
        snapshot: snapshot,
        displayRevision: 0,
        guardDroppedEdits: const [
          AiRawEdit(
            original: '他推开门。',
            replacement: '他推开。',
            category: '错别字',
            reason: '测试',
          ),
        ],
      ),
      mode: AiDisplayMode.aiOptimized,
      status: '修改未通过校验，已显示原文',
      aiEnabled: true,
      consent: true,
    );
    await _openSheet(tester, view);

    expect(
      find.byKey(const ValueKey('ai_guard_dropped_notice')),
      findsOneWidget,
    );
    expect(find.textContaining('未通过校验'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('读者反馈可以记为反馈', (tester) async {
    AiCommentHint? saved;
    await _openSheet(
      tester,
      _view(const [ChapterParagraph('他推开门，屋里静得可怕。')]),
      commentHintsLoader: () async => const [
        AiCommentHint(
          paragraphIndex: 0,
          start: 4,
          end: 10,
          quoted: '屋里静得可怕',
          comment: '这里是不是写错了？',
          isAuthor: true,
        ),
      ],
      onSaveCommentHint: (hint) async {
        saved = hint;
      },
    );
    await tester.pumpAndSettle();

    const header = '读者反馈（1）';
    expect(find.text(header), findsOneWidget);
    expect(find.text('记为反馈'), findsNothing);
    await _toggleSection(tester, header);
    expect(find.text('记为反馈'), findsOneWidget);
    await tester.tap(find.text('记为反馈'));
    await tester.pumpAndSettle();

    expect(saved, isNotNull);
    expect(saved!.quoted, '屋里静得可怕');
    expect(find.text('已记录'), findsOneWidget);
    expect(find.text('已记为反馈'), findsOneWidget);
    await _toggleSection(tester, header);
    expect(find.text('已记录'), findsNothing);
    await _toggleSection(tester, header);
    expect(find.text('已记录'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('短屏上用键盘展开底部分组会露出首条明细', (tester) async {
    tester.view.physicalSize = const Size(360, 480);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const hint = AiCommentHint(
      paragraphIndex: 0,
      start: 5,
      end: 11,
      quoted: '屋里静得可怕',
      comment: '这里是不是写错了？',
      isAuthor: true,
    );
    await _openSheet(
      tester,
      _view(const [ChapterParagraph('他推开门,屋里静得可怕。')]),
      commentHintsLoader: () async => const [hint],
    );
    final header = find.text('读者反馈（1）');
    final detail = find.text(hint.comment);
    await tester.ensureVisible(header);
    final focus = Focus.of(tester.element(header));
    focus.requestFocus();
    await tester.pumpAndSettle();
    expect(detail, findsNothing);

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(detail.hitTestable(), findsOneWidget);
    expect(focus.hasFocus, isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(detail, findsNothing);
  });

  testWidgets('横屏大字号下展开长反馈，保留可点击的标题并露出明细开头', (tester) async {
    tester.view.physicalSize = const Size(640, 280);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await _openSheet(
      tester,
      _view(const [ChapterParagraph('他推开门,$_feedbackQuote')]),
      commentHintsLoader: () async => const [_longFeedback],
      onSaveCommentHint: (_) async {},
      textScaler: const TextScaler.linear(2),
    );

    const label = '读者反馈（1）';
    final header = find.text(label);
    final detail = find.text('读者反馈 · 正文第1段');
    await tester.scrollUntilVisible(header, 120);
    await _toggleSection(tester, label);
    expect(header.hitTestable(), findsOneWidget);
    expect(detail.hitTestable(), findsOneWidget);

    await tester.tap(header);
    await tester.pumpAndSettle();
    expect(detail, findsNothing);
  });

  for (final nudged in [false, true]) {
    testWidgets('面板${nudged ? '轻滚后仍' : ''}在顶部时，插入跨章报告不会滚走关闭按钮', (tester) async {
      tester.view.physicalSize = const Size(360, 510);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final previous = Completer<List<String>>();
      await _openSheet(
        tester,
        _view(const [ChapterParagraph('他推开门,$_feedbackQuote')]),
        commentHintsLoader: () async => const [_longFeedback],
        previousParagraphsLoader: () => previous.future,
      );
      final scrollable = find.byType(Scrollable);
      final position = tester.state<ScrollableState>(scrollable).position;
      if (nudged) {
        await tester.sendEventToBinding(
          PointerScrollEvent(
            position: tester.getCenter(scrollable),
            scrollDelta: const Offset(0, 20),
          ),
        );
        await tester.pumpAndSettle();
        expect(position.pixels, greaterThan(position.minScrollExtent));
      }
      final before = position.pixels;
      final close = find.byTooltip('关闭');
      expect(close.hitTestable(), findsOneWidget);

      previous.complete(const ['他推开门,$_feedbackQuote']);
      await tester.pumpAndSettle();
      expect(find.textContaining('重复与冗余（'), findsOneWidget);
      expect(position.pixels, before);
      expect(close.hitTestable(), findsOneWidget);
    });
  }

  testWidgets('插入跨章报告的首帧保持已经露出的读者反馈位置', (tester) async {
    tester.view.physicalSize = const Size(360, 480);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final previous = Completer<List<String>>();
    AiCommentHint? saved;
    await _openSheet(
      tester,
      _view(const [ChapterParagraph('他推开门,$_feedbackQuote')]),
      commentHintsLoader: () async => const [_longFeedback],
      previousParagraphsLoader: () => previous.future,
      onSaveCommentHint: (hint) async => saved = hint,
    );

    const label = '读者反馈（1）';
    await tester.scrollUntilVisible(find.text(label), 120);
    await _toggleSection(tester, label);
    final save = find.text('记为反馈');
    expect(save.hitTestable(), findsOneWidget);
    final before = tester.getTopLeft(save);

    previous.complete(const ['他推开门,$_feedbackQuote']);
    await tester.idle();
    await tester.pump();
    expect(find.textContaining('重复与冗余（'), findsOneWidget);
    expect(save.hitTestable(), findsOneWidget);
    expect(tester.getTopLeft(save).dy, closeTo(before.dy, 0.01));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(save).dy, closeTo(before.dy, 0.01));
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(saved, same(_longFeedback));
    await tester.pump(const Duration(seconds: 3));
  });

  for (final closeClipped in [false, true]) {
    testWidgets('跨章报告插入时，视口下缘的折叠标题保持原位（关闭按钮部分露出：$closeClipped）', (
      tester,
    ) async {
      tester.view.physicalSize = closeClipped
          ? const Size(360, 480)
          : const Size(640, 320);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final previous = Completer<List<String>>();
      await _openSheet(
        tester,
        _view(
          const [ChapterParagraph('他推开门,$_feedbackQuote')],
          blockedEdits: const [_blockedEdit],
        ),
        previousParagraphsLoader: () => previous.future,
      );
      final header = find.text('被保护拦截（1）');
      final scrollable = find.byType(Scrollable);
      await tester.scrollUntilVisible(header, 120);
      final position = tester.state<ScrollableState>(scrollable).position;
      position.jumpTo(position.maxScrollExtent - (closeClipped ? 0 : 20));
      await tester.pumpAndSettle();
      if (closeClipped) {
        final close = find.byTooltip('关闭');
        final viewport = tester.getRect(scrollable);
        expect(tester.getRect(close).overlaps(viewport), isTrue);
        expect(viewport.contains(tester.getCenter(close)), isFalse);
      }
      expect(header.hitTestable(), findsOneWidget);
      final before = tester.getTopLeft(header).dy;
      expect(before, greaterThan(tester.getCenter(scrollable).dy));

      previous.complete(const ['他推开门,$_feedbackQuote']);
      await tester.idle();
      await tester.pump();
      expect(find.textContaining('重复与冗余（'), findsOneWidget);
      expect(header.hitTestable(), findsOneWidget);
      expect(tester.getTopLeft(header).dy, closeTo(before, 0.01));
    });
  }

  testWidgets('未出现滚动条时展开的反馈也能保持操作按钮的位置', (tester) async {
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final previous = Completer<List<String>>();
    await _openSheet(
      tester,
      _view(const [ChapterParagraph('他推开门,$_feedbackQuote')]),
      commentHintsLoader: () async => const [_longFeedback],
      previousParagraphsLoader: () => previous.future,
      onSaveCommentHint: (_) async {},
    );

    await _toggleSection(tester, '读者反馈（1）');
    final position = tester
        .state<ScrollableState>(find.byType(Scrollable))
        .position;
    final save = find.text('记为反馈');
    expect(position.maxScrollExtent, position.minScrollExtent);
    expect(save.hitTestable(), findsOneWidget);
    final before = tester.getTopLeft(save);

    previous.complete(const ['他推开门,$_feedbackQuote']);
    await tester.idle();
    await tester.pump();
    expect(find.textContaining('重复与冗余（'), findsOneWidget);
    expect(position.outOfRange, isFalse);
    expect(save.hitTestable(), findsOneWidget);
    expect(tester.getTopLeft(save).dy, closeTo(before.dy, 0.01));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(save).dy, closeTo(before.dy, 0.01));
  });

  testWidgets('布局前滚动滚轮时保留用户滚动并补偿跨章报告插入', (tester) async {
    tester.view.physicalSize = const Size(360, 480);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final previous = Completer<List<String>>();
    await _openSheet(
      tester,
      _view(const [ChapterParagraph('他推开门,$_feedbackQuote')]),
      commentHintsLoader: () async => const [_longFeedback, _shortFeedback],
      previousParagraphsLoader: () => previous.future,
      onSaveCommentHint: (_) async {},
    );

    const label = '读者反馈（2）';
    await tester.scrollUntilVisible(find.text(label), 120);
    await _toggleSection(tester, label);
    final scrollable = find.byType(Scrollable);
    final position = tester.state<ScrollableState>(scrollable).position;
    final detail = find.text(_longFeedback.comment);
    final before = tester.getTopLeft(detail).dy;
    final start = position.pixels;
    const wheelDelta = 12.0;

    previous.complete(const ['他推开门,$_feedbackQuote']);
    await tester.idle();
    await tester.sendEventToBinding(
      PointerScrollEvent(
        position: tester.getCenter(scrollable),
        scrollDelta: const Offset(0, wheelDelta),
      ),
    );
    expect(position.pixels, start + wheelDelta);
    await tester.pump();
    expect(find.textContaining('重复与冗余（'), findsOneWidget);
    expect(tester.getTopLeft(detail).dy, closeTo(before - wheelDelta, 0.01));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(detail).dy, closeTo(before - wheelDelta, 0.01));
  });

  for (final scrolling in [false, true]) {
    testWidgets('跨章报告和空反馈${scrolling ? '在键盘滚动中' : '在静止时'}同时到达，拦截条目不会跳动', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 480);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final previous = Completer<List<String>>();
      final hints = Completer<List<AiCommentHint>>();
      await _openSheet(
        tester,
        _view(
          const [ChapterParagraph('他推开门,$_feedbackQuote')],
          blockedEdits: const [_blockedEdit, _blockedEdit, _blockedEdit],
        ),
        commentHintsLoader: () => hints.future,
        previousParagraphsLoader: () => previous.future,
      );

      const label = '被保护拦截（3）';
      final header = find.text(label);
      await tester.scrollUntilVisible(header, 120);
      await _toggleSection(tester, label);
      final loading = _feedbackLoading;
      final empty = find.text('读者反馈（无结果）');
      final preview = find.text('临时预览').first;
      final report = find.textContaining('重复与冗余（');
      expect(loading, findsOneWidget);
      expect(preview.hitTestable(), findsOneWidget);
      final before = tester.getTopLeft(preview).dy;
      final scrollable = tester.state<ScrollableState>(find.byType(Scrollable));
      final position = scrollable.position;
      final start = position.pixels;
      var increment = 0.0;
      if (scrolling) {
        const intent = ScrollIntent(direction: AxisDirection.down);
        increment = ScrollAction.getDirectionalIncrement(scrollable, intent);
        expect(position.maxScrollExtent - start, greaterThan(increment));
        ScrollAction().invoke(intent, tester.element(header));
        await tester.pump();
      }

      previous.complete(const ['他推开门,$_feedbackQuote']);
      hints.complete(const []);
      await tester.idle();
      if (scrolling) {
        await tester.pump(const Duration(milliseconds: 16));
        expect(position.pixels, greaterThan(start));
        expect(loading, findsNothing);
        expect(empty, findsOneWidget);
        expect(report, findsNothing);
        expect(
          tester.getTopLeft(preview).dy,
          closeTo(before - (position.pixels - start), 0.01),
        );
        await tester.pumpAndSettle();
      } else {
        await tester.pump();
      }
      expect(loading, findsNothing);
      expect(empty, findsOneWidget);
      expect(report, findsOneWidget);
      expect(preview.hitTestable(), findsOneWidget);
      expect(tester.getTopLeft(preview).dy, closeTo(before - increment, 0.01));
    });
  }

  for (final reportArrivesFirst in [false, true]) {
    testWidgets(
      '跨章报告${reportArrivesFirst ? '先到达、后启动键盘滚动' : '在键盘滚动中到达'}时无跳动地插入',
      (tester) async {
        tester.view.physicalSize = const Size(360, 480);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final previous = Completer<List<String>>();
        await _openSheet(
          tester,
          _view(const [ChapterParagraph('他推开门,$_feedbackQuote')]),
          commentHintsLoader: () async => const [_longFeedback, _shortFeedback],
          previousParagraphsLoader: () => previous.future,
          onSaveCommentHint: (_) async {},
        );

        const label = '读者反馈（2）';
        final header = find.text(label);
        await tester.scrollUntilVisible(header, 120);
        await _toggleSection(tester, label);
        final scrollable = tester.state<ScrollableState>(
          find.byType(Scrollable),
        );
        final position = scrollable.position;
        final detail = find.text(_longFeedback.comment);
        final start = position.pixels;
        final before = tester.getTopLeft(detail).dy;
        const intent = ScrollIntent(direction: AxisDirection.down);
        final increment = ScrollAction.getDirectionalIncrement(
          scrollable,
          intent,
        );
        expect(position.maxScrollExtent - start, greaterThan(increment));
        if (reportArrivesFirst) {
          previous.complete(const ['他推开门,$_feedbackQuote']);
          await tester.idle();
        }
        ScrollAction().invoke(intent, tester.element(header));
        await tester.pump();

        if (!reportArrivesFirst) {
          previous.complete(const ['他推开门,$_feedbackQuote']);
          await tester.idle();
        }
        await tester.pump(const Duration(milliseconds: 16));
        final report = find.textContaining('重复与冗余（');
        expect(report, findsNothing);
        expect(position.pixels, greaterThan(start));
        expect(
          tester.getTopLeft(detail).dy,
          closeTo(before - (position.pixels - start), 0.01),
        );

        await tester.pumpAndSettle();
        expect(report, findsOneWidget);
        expect(tester.getTopLeft(detail).dy, closeTo(before - increment, 0.01));
      },
    );
  }

  for (final largeText in [false, true]) {
    testWidgets('触屏拖动未松手时，非空反馈就地替换加载提示（大字号：$largeText）', (tester) async {
      tester.view.physicalSize = largeText
          ? const Size(280, 640)
          : const Size(360, 480);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final hints = Completer<List<AiCommentHint>>();
      await _openSheet(
        tester,
        _view(
          List.generate(3, (index) => ChapterParagraph('第$index段,屋里静得可怕。')),
        ),
        commentHintsLoader: () => hints.future,
        textScaler: largeText
            ? const TextScaler.linear(2.5)
            : TextScaler.noScaling,
      );
      await tester.scrollUntilVisible(find.text('标点与符号（3）'), 120);
      await _toggleSection(tester, '标点与符号（3）');
      final loading = _feedbackLoading;
      await tester.scrollUntilVisible(loading, 120);
      await tester.pumpAndSettle();
      final scroll = find.byType(Scrollable);
      final position = tester.state<ScrollableState>(scroll).position;
      final gesture = await tester.startGesture(tester.getCenter(scroll));
      await gesture.moveBy(const Offset(0, -40));
      await tester.pump();
      expect(position.isScrollingNotifier.value, isTrue);
      Finder rowOf(Finder text) =>
          find.ancestor(of: text, matching: find.byType(Row)).first;
      final before = tester.getRect(rowOf(loading));
      expect(
        tester.renderObject<RenderParagraph>(loading).didExceedMaxLines,
        isFalse,
      );
      final pixels = position.pixels;
      final extent = position.maxScrollExtent;

      final count = largeText ? 20 : 1;
      hints.complete(List.filled(count, _shortFeedback));
      await tester.idle();
      await tester.pump();
      final feedback = find.text('读者反馈（$count）');
      expect(loading, findsNothing);
      expect(feedback, findsOneWidget);
      expect(position.isScrollingNotifier.value, isTrue);
      expect(position.pixels, pixels);
      expect(position.maxScrollExtent, extent);
      expect(
        tester.renderObject<RenderParagraph>(feedback).didExceedMaxLines,
        isFalse,
      );
      expect(tester.getRect(rowOf(feedback)), before);
      expect(find.text(_shortFeedback.comment), findsNothing);
      await gesture.up();
      await tester.pumpAndSettle();
    });
  }

  for (final centerAboveLoading in [false, true]) {
    testWidgets(
      '加载行消失时保持可见的拦截标题位置（视口中点在加载行${centerAboveLoading ? '上方' : '内'}）',
      (tester) async {
        tester.view.physicalSize = Size(640, centerAboveLoading ? 320 : 230);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final hints = Completer<List<AiCommentHint>>();
        await _openSheet(
          tester,
          _view(
            const [ChapterParagraph('他推开门,$_feedbackQuote')],
            blockedEdits: const [_blockedEdit],
          ),
          commentHintsLoader: () => hints.future,
        );
        final header = find.text('被保护拦截（1）');
        final loading = _feedbackLoading;
        final scroll = find.byType(Scrollable);
        final position = tester.state<ScrollableState>(scroll).position;
        await tester.scrollUntilVisible(header, 120);
        position.jumpTo(position.maxScrollExtent - 20);
        await tester.pumpAndSettle();
        final loadingRow = find
            .ancestor(of: loading, matching: find.byType(Row))
            .first;
        final center = tester.getCenter(scroll);
        final loadingRect = tester.getRect(loadingRow);
        if (centerAboveLoading) {
          expect(center.dy, lessThan(loadingRect.top));
        } else {
          expect(loadingRect.contains(center), isTrue);
        }
        expect(header.hitTestable(), findsOneWidget);
        final before = tester.getTopLeft(header).dy;

        hints.complete(const []);
        await tester.idle();
        await tester.pump();
        expect(loading, findsNothing);
        expect(header.hitTestable(), findsOneWidget);
        expect(tester.getTopLeft(header).dy, closeTo(before, 0.01));
        await tester.pumpAndSettle();
        expect(tester.getTopLeft(header).dy, closeTo(before, 0.01));
      },
    );
  }

  testWidgets('反馈读取中只显示状态，返回空数据后显示无结果', (tester) async {
    final pending = Completer<List<AiCommentHint>>();
    await _openSheet(
      tester,
      _view(const [ChapterParagraph('他推开门。')]),
      commentHintsLoader: () => pending.future,
    );
    final loading = _feedbackLoading;
    final semantics = tester.getSemantics(loading).getSemanticsData();
    expect(semantics.hasAction(SemanticsAction.tap), isFalse);
    expect(semantics.hasAction(SemanticsAction.focus), isFalse);
    expect(semantics.flagsCollection.isExpanded, Tristate.none);

    pending.complete(const []);
    await tester.pumpAndSettle();
    expect(loading, findsNothing);
    expect(find.text('读者反馈（无结果）'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final loadFails in [false, true]) {
    testWidgets('拖动期间反馈${loadFails ? '读取失败' : '返回空列表'}时显示无结果，松手后保留状态', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(280, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final hints = Completer<List<AiCommentHint>>();
      await _openSheet(
        tester,
        _view(
          List.generate(3, (index) => ChapterParagraph('第$index段,屋里静得可怕。')),
        ),
        commentHintsLoader: () => hints.future,
        textScaler: const TextScaler.linear(2.5),
      );
      await tester.scrollUntilVisible(find.text('标点与符号（3）'), 120);
      await _toggleSection(tester, '标点与符号（3）');
      await tester.scrollUntilVisible(_feedbackLoading, 120);
      await tester.pumpAndSettle();
      final scrollable = find.byType(Scrollable);
      final position = tester.state<ScrollableState>(scrollable).position;
      final gesture = await tester.startGesture(tester.getCenter(scrollable));
      await gesture.moveBy(const Offset(0, -40));
      await tester.pump();
      expect(position.isScrollingNotifier.value, isTrue);
      final pixels = position.pixels;
      final extent = position.maxScrollExtent;

      if (loadFails) {
        hints.completeError(StateError('反馈接口不可用'));
      } else {
        hints.complete(const []);
      }
      await tester.idle();
      await tester.pump();
      final empty = find.text('读者反馈（无结果）');
      expect(
        tester.getRect(scrollable).overlaps(tester.getRect(empty)),
        isTrue,
      );
      expect(_feedbackLoading, findsNothing);
      expect(
        tester
            .getSemantics(empty)
            .getSemanticsData()
            .hasAction(SemanticsAction.tap),
        isFalse,
      );
      expect(position.isScrollingNotifier.value, isTrue);
      expect(position.pixels, pixels);
      expect(position.maxScrollExtent, extent);

      await gesture.up();
      await tester.pumpAndSettle();
      expect(empty, findsOneWidget);
      expect(position.maxScrollExtent, extent);
    });
  }

  testWidgets('报告分组独立展开，异步加载和重新打开不会自动展开', (tester) async {
    tester.view.physicalSize = const Size(450, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final pending = Completer<List<AiCommentHint>>();
    await _openSheet(
      tester,
      _view(const [ChapterParagraph('他推开门,屋里静得可怕。')]),
      commentHintsLoader: () => pending.future,
    );
    const punctuation = '标点与符号（1）';
    const feedback = '读者反馈（1）';
    final issue = find.textContaining('半角标点');
    final comment = find.textContaining('这里是不是写错了？');
    expect(_feedbackLoading, findsOneWidget);
    await _toggleSection(tester, punctuation);

    pending.complete(const [
      AiCommentHint(
        paragraphIndex: 0,
        start: 5,
        end: 11,
        quoted: '屋里静得可怕',
        comment: '这里是不是写错了？',
        isAuthor: true,
      ),
    ]);
    await tester.pumpAndSettle();
    expect(issue, findsOneWidget);
    expect(find.text(feedback), findsOneWidget);
    expect(comment, findsNothing);
    await _toggleSection(tester, feedback);
    expect(issue, findsOneWidget);
    expect(comment, findsOneWidget);
    await _toggleSection(tester, punctuation);
    expect(issue, findsNothing);
    expect(comment, findsOneWidget);

    final close = find.byTooltip('关闭');
    await tester.ensureVisible(close);
    await tester.tap(close);
    await tester.pumpAndSettle();
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(find.text(punctuation), findsOneWidget);
    expect(find.text(feedback), findsOneWidget);
    expect(issue, findsNothing);
    expect(comment, findsNothing);
  });

  testWidgets('刷新抛异常时只提示失败，不再追加授权提示', (tester) async {
    await _openSheet(
      tester,
      _view(const [ChapterParagraph('他推开门。')]),
      onRefresh: (_) async => throw StateError('网络错误'),
    );

    await tester.tap(find.text('立即校对'));
    await tester.pump();
    await tester.pump();

    expect(find.textContaining('校对失败：'), findsOneWidget);
    expect(find.textContaining('同意上传章节正文与读者评论'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 3));
  });

  for (final longChapter in [false, true]) {
    testWidgets('上一章正文加载后会列出跨章重复（长章=$longChapter）', (tester) async {
      const repeated = '他走进房间，看到了满地的血迹。';
      await _openSheet(
        tester,
        _view(const [ChapterParagraph(repeated)]),
        previousParagraphsLoader: () async => [
          repeated,
          if (longChapter) ...List.filled(240, '好。'),
        ],
      );
      const header = '重复与冗余（1）';
      if (longChapter) {
        final waiting = Stopwatch()..start();
        while (find.text(header).evaluate().isEmpty &&
            waiting.elapsed < const Duration(seconds: 5)) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump();
        }
      }
      await _toggleSection(tester, header);
      expect(find.textContaining('重复句'), findsOneWidget);
      expect(find.textContaining('与上一章第1段重复'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('超长章节限制重复分析范围并标注报告截断', (tester) async {
    const repeated = '他走进房间，看到了满地的血迹。';
    await _openSheet(
      tester,
      _view(const [ChapterParagraph(repeated)]),
      previousParagraphsLoader: () async => [
        repeated,
        ...List.filled(1300, '好。'),
      ],
    );
    final notice = find.text('章节过长，重复与冗余报告仅分析了部分正文。');
    final waiting = Stopwatch()..start();
    while (notice.evaluate().isEmpty &&
        waiting.elapsed < const Duration(seconds: 5)) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump();
    }
    expect(notice, findsOneWidget);
    expect(find.text('重复与冗余（1）'), findsOneWidget);
  });

  testWidgets('面板统计按最终生效条数展示，不重复计回放剔除项', (tester) async {
    final content = ChapterContent(blocks: const [ChapterParagraph('他推开门。')]);
    final snapshot = AiChapterSnapshotBuilder.fromContent(content, '');
    const edit = AiRawEdit(
      original: '开',
      replacement: '关',
      category: '改写',
      reason: '测试',
    );
    const blockedEdit = AiRawEdit(
      original: '门',
      replacement: '窗',
      category: '错字',
      reason: '测试',
    );
    final formal = AiFormalCacheEntry(
      bookId: 'book',
      canonicalHash: snapshot.canonicalHash,
      canonicalVersion: snapshot.canonicalVersion,
      activeRunId: 'run',
      edits: const [edit, blockedEdit],
      status: 'success',
      generation: 1,
      updatedAt: DateTime(2026),
      sourceUtf16Length: snapshot.sourceUtf16Length,
      paragraphBoundaryFingerprint: snapshot.paragraphBoundaryFingerprint,
      integrityHash: 'hash',
    );
    const appliedSpans = [
      AiEditSpan(
        editIndex: 0,
        blockIndex: 0,
        paragraphIndex: 0,
        sourceStart: 0,
        sourceEnd: 1,
        displayStart: 0,
        displayEnd: 1,
        original: '他',
        replacement: '他',
        category: '测试',
        reason: '测试',
      ),
      AiEditSpan(
        editIndex: 1,
        blockIndex: 0,
        paragraphIndex: 0,
        sourceStart: 1,
        sourceEnd: 2,
        displayStart: 1,
        displayEnd: 2,
        original: '推',
        replacement: '推',
        category: '测试',
        reason: '测试',
      ),
    ];
    final view = AiChapterView(
      bookId: 'book',
      chapterId: 'chapter',
      snapshot: snapshot,
      composition: AiCompositionResult(
        replacement: TextReplacementResult(
          source: content,
          content: content,
          snapshotRevision: 0,
        ),
        snapshot: snapshot,
        displayRevision: 0,
        applied: AiApplyResult(
          content: content,
          spans: appliedSpans,
          paragraphMaps: const {},
          finalText: '他推开门。',
          paragraphDisplayStarts: const [0],
        ),
        formal: formal,
        rawCount: 2,
        approvedCount: 2,
        skippedByProtection: 1,
        blockedEdits: const [
          AiBlockedEdit(
            span: AiEditSpan(
              editIndex: 1,
              blockIndex: 0,
              paragraphIndex: 0,
              sourceStart: 3,
              sourceEnd: 4,
              displayStart: 3,
              displayEnd: 4,
              original: '门',
              replacement: '窗',
              category: '错字',
              reason: '测试',
            ),
            protectionIds: ['test'],
            keepOriginal: true,
          ),
        ],
        guardDroppedEdits: const [edit],
      ),
      mode: AiDisplayMode.aiOptimized,
      status: '已应用 2 处修改，1 处未通过校验',
      aiEnabled: true,
      consent: true,
    );
    await _openSheet(tester, view);

    expect(find.text('1 处锁定，2 处生效，1 处未通过校验'), findsOneWidget);
    expect(find.textContaining('回放 2 处'), findsNothing);
    const edits = '查看修改（2）';
    const blocked = '被保护拦截（1）';
    expect(find.text(edits), findsOneWidget);
    expect(find.text(blocked), findsOneWidget);
    expect(find.text('他 → 他'), findsNothing);
    expect(find.text('已锁定原文'), findsNothing);
    await _toggleSection(tester, blocked);
    expect(find.text('已锁定原文'), findsOneWidget);
    await _toggleSection(tester, blocked);
    expect(find.text('已锁定原文'), findsNothing);
    await _toggleSection(tester, edits);
    expect(find.text('他 → 他'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
