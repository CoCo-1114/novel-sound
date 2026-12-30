import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/rendering.dart'
    show RenderAbstractViewport, RenderBox, RenderSliver;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_lucide/flutter_lucide.dart';

import '../../models/text_replacement_rule.dart';
import '../../services/ai_reading/ai_comment_hints.dart';
import '../../services/ai_reading/ai_controller.dart';
import '../../services/ai_reading/ai_coordinator.dart';
import '../../services/ai_reading/ai_display_composition.dart';
import '../../services/ai_reading/ai_feedback.dart';
import '../../services/ai_reading/ai_models.dart';
import '../../services/ai_reading/ai_punctuation.dart';
import '../../services/ai_reading/ai_text_quality.dart';
import '../../services/reader_preferences.dart';
import '../../services/reader_search_isolate.dart';
import '../../services/text_replacement_engine.dart';
import '../../widgets/ai_reading/ai_ui.dart';
import '../../widgets/reader/reader_scroll_anchor.dart';
import '../../widgets/reader/reader_theme.dart';
import 'settings/ai_book_settings_page.dart';

/// 面板里每一类本地报告最多列出的条数，与提示词侧上限一致。
const int kAiReaderSheetMaxVisibleIssues = 12;

Future<void> showAiReaderSheet(
  BuildContext context, {
  required AiReadingController controller,
  required AiChapterView view,
  required ReaderThemePreset preset,
  required String bookId,
  required String bookTitle,
  required String chapterId,
  required String chapterTitle,
  AiDisplayMode? displayModeOverride,
  ValueListenable<bool>? displayModePending,
  bool previewActive = false,
  required Future<AiTaskResult?> Function(bool forceRefresh) onRefresh,
  required Future<void> Function(AiDisplayMode mode) onModeChanged,
  required void Function(AiEditSpan, AiChapterSnapshot) onOpenEdit,
  required void Function(AiBlockedEdit, AiChapterSnapshot) onPreviewBlocked,
  required void Function(AiTextQualityIssue issue) onOpenQualityIssue,
  required void Function(AiPunctuationIssue issue) onOpenPunctuationIssue,
  Future<List<AiCommentHint>> Function()? commentHintsLoader,
  Future<List<String>> Function()? previousParagraphsLoader,
  void Function(AiCommentHint hint)? onOpenCommentHint,
  Future<void> Function(AiCommentHint hint)? onSaveCommentHint,
  TextReplacementSnapshot? customSnapshot,
  TextReplacementEngine? replacementEngine,
  TextReplacementContext? replacementContext,
}) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (context) => _AiReaderSheet(
      controller: controller,
      view: view,
      preset: preset,
      bookId: bookId,
      bookTitle: bookTitle,
      chapterId: chapterId,
      chapterTitle: chapterTitle,
      displayModeOverride: displayModeOverride,
      displayModePending: displayModePending,
      previewActive: previewActive,
      onRefresh: onRefresh,
      onModeChanged: onModeChanged,
      onOpenEdit: onOpenEdit,
      onPreviewBlocked: onPreviewBlocked,
      onOpenQualityIssue: onOpenQualityIssue,
      onOpenPunctuationIssue: onOpenPunctuationIssue,
      commentHintsLoader: commentHintsLoader,
      previousParagraphsLoader: previousParagraphsLoader,
      onOpenCommentHint: onOpenCommentHint,
      onSaveCommentHint: onSaveCommentHint,
      customSnapshot: customSnapshot,
      replacementEngine: replacementEngine,
      replacementContext: replacementContext,
    ),
  );
}

class _AiReaderSheet extends StatefulWidget {
  const _AiReaderSheet({
    required this.controller,
    required this.view,
    required this.preset,
    required this.bookId,
    required this.bookTitle,
    required this.chapterId,
    required this.chapterTitle,
    required this.displayModeOverride,
    required this.displayModePending,
    required this.previewActive,
    required this.onRefresh,
    required this.onModeChanged,
    required this.onOpenEdit,
    required this.onPreviewBlocked,
    required this.onOpenQualityIssue,
    required this.onOpenPunctuationIssue,
    this.commentHintsLoader,
    this.previousParagraphsLoader,
    this.onOpenCommentHint,
    this.onSaveCommentHint,
    this.customSnapshot,
    this.replacementEngine,
    this.replacementContext,
  });

  final AiReadingController controller;
  final AiChapterView view;
  final ReaderThemePreset preset;
  final String bookId;
  final String bookTitle;
  final String chapterId;
  final String chapterTitle;
  final AiDisplayMode? displayModeOverride;
  final ValueListenable<bool>? displayModePending;
  final bool previewActive;
  final Future<AiTaskResult?> Function(bool forceRefresh) onRefresh;
  final Future<void> Function(AiDisplayMode mode) onModeChanged;
  final void Function(AiEditSpan, AiChapterSnapshot) onOpenEdit;
  final void Function(AiBlockedEdit, AiChapterSnapshot) onPreviewBlocked;
  final void Function(AiTextQualityIssue issue) onOpenQualityIssue;

  /// 点开一处标点问题时的回调。
  final void Function(AiPunctuationIssue issue) onOpenPunctuationIssue;

  /// 拉本章的读者反馈候选；为空就不拉。
  final Future<List<AiCommentHint>> Function()? commentHintsLoader;

  /// 拉上一章的正文，用来发现跨章重复；为空就不拉。
  final Future<List<String>> Function()? previousParagraphsLoader;

  /// 点开一条读者反馈时的回调。
  final void Function(AiCommentHint hint)? onOpenCommentHint;

  /// 把一条读者反馈记入反馈用例；为空时不显示操作入口。
  final Future<void> Function(AiCommentHint hint)? onSaveCommentHint;

  /// 阅读器当前生效的自定义替换快照，面板重新组装时保持与阅读器一致。
  final TextReplacementSnapshot? customSnapshot;

  /// 自定义替换引擎与上下文，与阅读器共用同一套替换结果。
  final TextReplacementEngine? replacementEngine;
  final TextReplacementContext? replacementContext;

  @override
  State<_AiReaderSheet> createState() => _AiReaderSheetState();
}

enum _ReportSection { edits, quality, punctuation, hints, blocked }

const _laterReportSections = [
  _ReportSection.quality,
  _ReportSection.punctuation,
  _ReportSection.hints,
  _ReportSection.blocked,
];
const _feedbackLoadingTitle = '读者反馈（读取中…）';
const _feedbackUnavailableTitle = '读者反馈（无结果）';

class _AiReaderSheetState extends State<_AiReaderSheet> {
  late AiChapterView _view = widget.view;
  AiCompositionResult? _cachedReport;
  late AiDisplayMode? _displayModeOverride = widget.displayModeOverride;
  int _viewRequest = 0;
  (int, int, int, int)? _reportGeneration;
  (bool, bool, String?, AiRunState?)? _reportStatus;
  bool get _modePending => widget.displayModePending?.value ?? false;
  AiDisplayMode get _selectedMode => _displayModeOverride == null
      ? _view.mode
      : widget.controller
            .configFor(widget.bookId, displayModeOverride: _displayModeOverride)
            .effectiveMode;
  late final ValueNotifier<AiStreamProgress?> _progressNotifier;
  AiStreamProgress? _progress;
  String? _lastNotice;
  bool _busy = false;
  bool _changingMode = false;
  bool _stopping = false;
  final _expandedSections = <_ReportSection>{};
  final _sectionKeys = {
    for (final section in _ReportSection.values) section: GlobalKey(),
  };
  final _firstItemKeys = {
    for (final section in _ReportSection.values) section: GlobalKey(),
  };
  final _laterReportKeys = {
    for (final section in _laterReportSections) section: GlobalKey(),
  };
  final _closeButtonKey = GlobalKey();
  final _reportEndKey = GlobalKey();
  AiTextQualityReport? _readyQuality;
  ({AiChapterView view, AiCompositionResult report})? _readyCachedReport;
  ReaderSearchCancellation? _qualityAnalysis;
  String? _qualityNotice;
  String? _readyQualityNotice;
  List<AiCommentHint>? _readyHints;
  ({
    ScrollPosition position,
    _ReportSection section,
    double reportsStart,
    double reportsEnd,
  })?
  _reportUpdateAnchor;
  VoidCallback? _cancelReportUpdateWait;

  void _toggleSection(_ReportSection section) {
    setState(() {
      if (_expandedSections.remove(section)) return;
      _expandedSections.add(section);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _expandedSections.contains(section)) {
          _revealFirstItem(section);
        }
      });
    });
  }

  void _revealFirstItem(_ReportSection section) {
    final context = _firstItemKeys[section]?.currentContext;
    final item = context?.findRenderObject();
    final group = _sectionKeys[section]?.currentContext?.findRenderObject();
    if (context == null || item == null || group == null) return;
    final viewport = RenderAbstractViewport.of(item);
    final position = Scrollable.of(context).position;
    final groupStart = viewport.getOffsetToReveal(group, 0).offset;
    final itemEnd = viewport.getOffsetToReveal(item, 1).offset;
    // When the whole card cannot fit, keep the header on screen for collapse.
    final offset = itemEnd
        .clamp(double.negativeInfinity, groupStart)
        .clamp(position.minScrollExtent, position.maxScrollExtent)
        .toDouble();
    if (offset > position.pixels) position.jumpTo(offset);
  }

  void _captureReportUpdateAnchor(ScrollPosition position) {
    final end = _reportSliver(_reportEndKey);
    if (end == null) return;
    final pixels = position.pixels;
    final visibleEnd = pixels + position.viewportDimension;
    final center = (pixels + visibleEnd) / 2;

    _ReportSection? section;
    // Opening a detail is a stronger signal than the viewport midpoint,
    // especially when the entire panel fitted before the report arrived.
    for (final opened in _expandedSections.toList().reversed) {
      if (!_laterReportKeys.containsKey(opened)) continue;
      if (_isBoxVisible(_firstItemKeys[opened], pixels, visibleEnd)) {
        section = opened;
        break;
      }
    }

    if (section == null && pixels > position.minScrollExtent) {
      final insertingQuality =
          _quality.isEmpty && _readyQuality?.isEmpty == false;
      _ReportSection? firstVisible;
      for (final candidate in _laterReportSections) {
        final sliver = _reportSliver(_laterReportKeys[candidate]);
        if (sliver == null) continue;
        final start = sliver.constraints.precedingScrollExtent;
        final end = start + sliver.geometry!.scrollExtent;
        if (end <= start) continue;
        final visible = start < visibleEnd && end > pixels;
        if (start <= center && center < end) {
          section = candidate;
        }
        if (visible) firstVisible ??= candidate;
      }
      // The midpoint can be above every report even when an affected title
      // is visible. Avoid using it when the opening controls are still visible.
      final keepVisibleTitle =
          (insertingQuality || _readyCachedReport != null) &&
          !_isBoxVisible(_closeButtonKey, pixels, visibleEnd, centerOnly: true);
      if (keepVisibleTitle) section ??= firstVisible;
    }
    if (section == null) return;
    final sliver = _reportSliver(_laterReportKeys[section]);
    if (sliver == null) return;
    _reportUpdateAnchor = (
      position: position,
      section: section,
      reportsStart: sliver.constraints.precedingScrollExtent,
      reportsEnd: end.constraints.precedingScrollExtent,
    );
  }

  bool _isBoxVisible(
    GlobalKey? key,
    double pixels,
    double visibleEnd, {
    bool centerOnly = false,
  }) {
    final box = key?.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return false;
    final viewport = RenderAbstractViewport.of(box);
    final start = viewport.getOffsetToReveal(box, 0).offset;
    if (centerOnly) {
      final center = start + box.size.height / 2;
      return pixels <= center && center < visibleEnd;
    }
    return start < visibleEnd && start + box.size.height > pixels;
  }

  RenderSliver? _reportSliver(GlobalKey? key) {
    final sliver = key?.currentContext?.findRenderObject();
    return sliver is RenderSliver && sliver.geometry != null ? sliver : null;
  }

  double _takeReportUpdateCorrection() {
    final anchor = _reportUpdateAnchor;
    _reportUpdateAnchor = null;
    if (anchor == null) return 0;
    final position = anchor.position;
    final sliver = _reportSliver(_laterReportKeys[anchor.section]);
    final end = _reportEndKey.currentContext?.findRenderObject();
    if (sliver == null ||
        sliver.geometry!.scrollExtent == 0 ||
        end is! RenderSliver) {
      return 0;
    }
    final renderViewport = RenderAbstractViewport.of(sliver);
    if (renderViewport is! RenderBox) return 0;
    final viewport = renderViewport as RenderBox;
    // All report slivers have laid out. Use their net movement, including any
    // other sections that appeared or disappeared in this same frame.
    final oldHeight = position.viewportDimension;
    final oldExtent = oldHeight + position.maxScrollExtent;
    final extentChange =
        end.constraints.precedingScrollExtent - anchor.reportsEnd;
    final newExtent = oldExtent + extentChange;
    final newHeight = viewport.constraints.constrainHeight(newExtent);
    final movement =
        sliver.constraints.precedingScrollExtent - anchor.reportsStart;
    final target = (position.pixels + movement - (newHeight - oldHeight)).clamp(
      0.0,
      (newExtent - newHeight).clamp(0.0, double.infinity),
    );
    return target - position.pixels;
  }

  Iterable<Widget> _reportSection(
    _ReportSection section,
    String title,
    List<Widget> Function() buildItems,
  ) sync* {
    final expanded = _expandedSections.contains(section);
    final items = expanded ? buildItems() : const <Widget>[];
    yield Column(
      key: _sectionKeys[section],
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _sectionHeader(
          title,
          expanded: expanded,
          feedback: section == _ReportSection.hints,
          onTap: () => _toggleSection(section),
        ),
        // Lay out the reveal target with the header even at the viewport edge.
        if (items.isNotEmpty)
          KeyedSubtree(key: _firstItemKeys[section], child: items.first),
      ],
    );
    yield* items.skip(1);
  }

  Widget _sectionHeader(
    String title, {
    bool expanded = false,
    bool feedback = false,
    VoidCallback? onTap,
  }) {
    const chevronSize = 17.0;
    const chevronGap = 8.0;
    final preset = widget.preset;
    final titleStyle = TextStyle(
      color: onTap == null ? preset.mutedTextColor : preset.textColor,
      fontSize: 13,
    );
    final label = Text(
      title,
      key: title == _feedbackLoadingTitle
          ? const ValueKey('ai_reader_feedback_loading')
          : null,
      style: titleStyle,
    );
    final row = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 48),
      child: Row(
        children: [
          Expanded(
            child: feedback && title != _feedbackLoadingTitle
                ? Stack(
                    alignment: AlignmentDirectional.centerStart,
                    fit: StackFit.passthrough,
                    children: [
                      // Keep the space needed by the loading label, including
                      // when it wraps at large text scales.
                      IgnorePointer(
                        child: Opacity(
                          opacity: 0,
                          child: Text(_feedbackLoadingTitle, style: titleStyle),
                        ),
                      ),
                      label,
                    ],
                  )
                : label,
          ),
          if (onTap != null) ...[
            const SizedBox(width: chevronGap),
            Icon(
              expanded ? LucideIcons.chevron_up : LucideIcons.chevron_down,
              size: chevronSize,
              color: preset.mutedTextColor,
            ),
          ] else if (feedback)
            const SizedBox(width: chevronGap + chevronSize),
        ],
      ),
    );
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: onTap == null
          ? row
          : Semantics(
              button: true,
              expanded: expanded,
              child: InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: onTap,
                child: row,
              ),
            ),
    );
  }

  Widget _unlistedIssues(int count) => Padding(
    padding: const EdgeInsets.only(top: 4),
    child: Text(
      '还有 ${count - kAiReaderSheetMaxVisibleIssues} 处未列出',
      style: TextStyle(color: widget.preset.mutedTextColor, fontSize: 12),
    ),
  );

  /// 本章的重复与冗余：本地判定，不请求模型。
  AiTextQualityReport _quality = const AiTextQualityReport.empty();

  /// 本章的标点与符号问题：本地判定，不请求模型。
  AiPunctuationReport _punctuation = const AiPunctuationReport.empty();

  /// 上次本地重复分析用的输入指纹：正文哈希 + 上一章正文内容指纹。
  String? _analysisKey;

  /// 上次标点分析用的正文哈希：标点只依赖本章正文，上一章到达时不必重算。
  String? _punctuationKey;

  /// 上一章正文是否还在加载。在加载完成前先跳过重复分析，避免刚打开面板
  /// 时把全量重复分析先空跑一遍再带上一章重跑。
  bool _previousPending = false;

  /// 上一章的正文：跨章重复只在报告里出现，不交给模型改写。
  List<String> _previousParagraphs = const [];

  int _previousTextLength = 0;

  /// 仅在正文或上一章变化时重算本地报告，避免每次 controller 通知
  /// 都重跑全量质检（含 O(n²) 重复分析）。
  void _ensureAnalysis({bool deferQuality = false}) {
    _ensurePunctuation();
    if (_previousPending) return;
    // The previous chapter is loaded only once for this panel.
    final key = _view.snapshot.canonicalHash;
    if (_analysisKey == key) return;
    _analysisKey = key;
    _qualityAnalysis?.cancel();
    final paragraphs = _view.snapshot.paragraphs;
    final previous = _previousParagraphs;
    // Long chapters can require a quadratic number of sentence comparisons.
    // Keep this work off the UI isolate on native platforms.
    if (paragraphs.length + previous.length >= 240 ||
        _view.snapshot.sourceUtf16Length + _previousTextLength >= 12000) {
      _readyQuality = null;
      unawaited(_analyzeLongChapter(key, paragraphs, previous));
      return;
    }
    final quality = analyzeAiTextQuality(
      paragraphs,
      previousParagraphs: previous,
    );
    if (deferQuality || _readyQuality != null) {
      _readyQuality = quality;
    } else {
      _quality = quality;
    }
  }

  Future<void> _analyzeLongChapter(
    String key,
    List<String> paragraphs,
    List<String> previous,
  ) async {
    final cancellation = _qualityAnalysis = ReaderSearchCancellation();
    final current = _limitQualityInput(paragraphs);
    final prior = _limitQualityInput(previous);
    final partial =
        current.length != paragraphs.length || prior.length != previous.length;
    try {
      final quality = await runReaderSearchBounded<AiTextQualityReport>(
        _analyzeReport,
        (current, prior),
        deadline: const Duration(seconds: 3),
        cancellation: cancellation,
      );
      if (mounted && _analysisKey == key) {
        setState(() {
          _readyQuality = quality;
          _readyQualityNotice = partial ? '章节过长，重复与冗余报告仅分析了部分正文。' : null;
        });
      }
    } catch (error, stack) {
      if (!mounted || cancellation.cancelled || _analysisKey != key) return;
      setState(() {
        _readyQuality = const AiTextQualityReport.empty();
        _readyQualityNotice = error is TimeoutException
            ? '章节过长，重复与冗余分析已超时。'
            : '暂时无法分析重复与冗余。';
      });
      if (error is! TimeoutException) {
        FlutterError.reportError(
          FlutterErrorDetails(exception: error, stack: stack),
        );
      }
    }
  }

  void _ensurePunctuation() {
    final hash = _view.snapshot.canonicalHash;
    if (_punctuationKey == hash) return;
    _punctuationKey = hash;
    _punctuation = analyzeAiPunctuation(_view.snapshot.paragraphs);
  }

  /// 读者反馈候选：在本地比对外，评论正文也会随校对请求作为参考数据发出。
  List<AiCommentHint> _hints = const [];
  bool _hintsLoading = false;
  final _savedHints = <String>{};

  String _hintKey(AiCommentHint hint) =>
      '${hint.paragraphIndex}:${hint.start}:${hint.end}:${hint.comment}';

  Future<void> _saveHint(AiCommentHint hint) async {
    final save = widget.onSaveCommentHint;
    if (save == null) return;
    final key = _hintKey(hint);
    if (_savedHints.contains(key)) return;
    try {
      await save(hint);
      if (!mounted) return;
      setState(() => _savedHints.add(key));
      showAiTopToast(context, '已记为反馈');
    } on AiFeedbackConflict catch (error) {
      if (mounted) showAiTopToast(context, error.message);
    } catch (error) {
      if (mounted) showAiTopToast(context, '记入反馈失败：$error');
    }
  }

  @override
  void initState() {
    super.initState();
    _previousPending = widget.previousParagraphsLoader != null;
    _hintsLoading = widget.commentHintsLoader != null;
    _progressNotifier = widget.controller.progressFor(
      widget.bookId,
      widget.chapterId,
    );
    _progress = _progressNotifier.value;
    widget.controller.addListener(_onChanged);
    _progressNotifier.addListener(_onProgress);
    widget.displayModePending?.addListener(_onDisplayModePendingChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // 首次本地分析延后到面板首帧之后，避免打开面板时同步卡顿。
      setState(_ensureAnalysis);
      unawaited(_loadExtras());
      if (_modePending ||
          widget.previewActive ||
          (_view.mode != AiDisplayMode.aiOptimized && _view.hasCache)) {
        unawaited(_onChanged(force: true));
      }
    });
  }

  /// 补齐报告要用的两份额外数据：上一章正文与本章的读者反馈。
  ///
  /// 上一章正文来自本地缓存，读者反馈来自段评接口；这里只做本地匹配展示，
  /// 校对发请求时另外按授权范围附带读者评论作为参考数据。
  Future<void> _loadExtras() async {
    final previousLoader = widget.previousParagraphsLoader;
    final hintsLoader = widget.commentHintsLoader;
    // 独立加载上一章正文和读者反馈，避免慢的评论请求拖住跨章重复分析。
    if (previousLoader == null) {
      _previousPending = false;
    } else {
      final previousFuture = Future<List<String>>.sync(previousLoader)
          .then<List<String>>(
            (value) => value,
            onError: (Object _, StackTrace _) => const <String>[],
          );
      unawaited(
        previousFuture.then((previous) {
          if (!mounted) return;
          setState(() {
            _previousPending = false;
            _previousParagraphs = previous;
            _previousTextLength = previous.fold(
              0,
              (size, text) => size + text.length,
            );
            // Compute on arrival; the next build only publishes the result.
            _ensureAnalysis(deferQuality: true);
          });
        }),
      );
    }
    if (hintsLoader == null) return;
    final hints = await Future<List<AiCommentHint>>.sync(hintsLoader)
        .then<List<AiCommentHint>>(
          (value) => value,
          onError: (Object _, StackTrace _) => const <AiCommentHint>[],
        );
    if (!mounted) return;
    setState(() => _readyHints = hints);
  }

  void _applyReadyReports() {
    final quality = _readyQuality;
    // Both result states reserve the loading label's height and can update
    // in place even while the user is holding a scroll gesture.
    if (_readyHints case final hints?) {
      _hints = hints;
      _hintsLoading = false;
      _readyHints = null;
    }
    final cached = _readyCachedReport;
    if (quality == null && cached == null) return;
    final context = _reportEndKey.currentContext;
    final position = context == null ? null : Scrollable.of(context).position;
    final scrolling = position?.isScrollingNotifier;
    if (scrolling != null && scrolling.value) {
      if (_cancelReportUpdateWait != null) return;
      // Publish the ready reports together after scrolling settles so that
      // replacing a loading row cannot shift the active scroll target either.
      void onScrollChanged() {
        if (scrolling.value) return;
        _cancelReportUpdateWait?.call();
        // A scroll can end during layout; update the widget outside layout.
        scheduleMicrotask(() {
          if (mounted &&
              (_readyQuality != null || _readyCachedReport != null)) {
            setState(() {});
          }
        });
      }

      scrolling.addListener(onScrollChanged);
      _cancelReportUpdateWait = () {
        scrolling.removeListener(onScrollChanged);
        _cancelReportUpdateWait = null;
      };
      return;
    }

    _cancelReportUpdateWait?.call();
    if (position != null) {
      _captureReportUpdateAnchor(position);
    }
    if (quality != null) {
      _quality = quality;
      _qualityNotice = _readyQualityNotice;
      _readyQuality = null;
    }
    if (cached != null) {
      _view = cached.view;
      _cachedReport = cached.report;
      _readyCachedReport = null;
    }
  }

  @override
  void dispose() {
    _qualityAnalysis?.cancel();
    _cancelReportUpdateWait?.call();
    widget.controller.removeListener(_onChanged);
    _progressNotifier.removeListener(_onProgress);
    widget.displayModePending?.removeListener(_onDisplayModePendingChanged);
    super.dispose();
  }

  void _onProgress() {
    if (!mounted) return;
    final progress = _progressNotifier.value;
    setState(() => _progress = progress);
    final notice = progress?.notice;
    if (notice == null) {
      _lastNotice = null;
      return;
    }
    if (notice == _lastNotice) return;
    _lastNotice = notice;
    showAiTopToast(context, notice);
  }

  void _onDisplayModePendingChanged() => setState(() {});

  Future<void> _onChanged({bool force = false}) async {
    if (!mounted) return;
    if (!force &&
        widget.controller.statusFor(widget.bookId, widget.chapterId).running) {
      setState(() {});
      return;
    }
    if (!_running) _stopping = false;
    final generation = widget.controller.displayGenerationFor(
      widget.bookId,
      _view.snapshot.canonicalHash,
    );
    final status = widget.controller.statusFor(widget.bookId, widget.chapterId);
    final reportStatus = (
      status.running,
      status.success,
      status.error,
      status.state,
    );
    if (!force &&
        generation == _reportGeneration &&
        reportStatus == _reportStatus) {
      setState(() {});
      return;
    }
    _reportGeneration = generation;
    _reportStatus = reportStatus;
    final request = ++_viewRequest;
    _readyCachedReport = null;
    final view = await widget.controller.viewFor(
      bookId: widget.bookId,
      chapterId: widget.chapterId,
      chapterTitle: widget.chapterTitle,
      content: _view.composition.replacement.source,
      customSnapshot: _customSnapshot(),
      displayModeOverride: _displayModeOverride,
      replacementEngine: widget.replacementEngine,
      replacementContext: widget.replacementContext,
      recordStatus: false,
    );
    if (!mounted || request != _viewRequest) return;
    final report = view.mode == AiDisplayMode.aiOptimized || !view.hasCache
        ? view.composition
        : await widget.controller.cachedReportFor(
            view: view,
            chapterTitle: widget.chapterTitle,
            customSnapshot: _customSnapshot(),
            replacementEngine: widget.replacementEngine,
            replacementContext: widget.replacementContext,
          );
    if (!mounted || request != _viewRequest) return;
    setState(() {
      _readyCachedReport = (view: view, report: report);
    });
  }

  Future<void> _changeMode(AiDisplayMode mode) async {
    if (_busy || _changingMode || mode == _selectedMode) return;
    setState(() {
      _displayModeOverride = mode;
      _viewRequest++;
      _readyCachedReport = null;
      _changingMode = true;
    });
    try {
      await widget.onModeChanged(mode);
      await _onChanged(force: true);
    } catch (error) {
      if (!mounted) return;
      showAiTopToast(context, '切换正文显示失败：$error');
    } finally {
      if (mounted) setState(() => _changingMode = false);
    }
  }

  TextReplacementSnapshot _customSnapshot() {
    // 面板与阅读器共用同一份自定义替换快照与替换引擎，重新组装时不会
    // 因空快照丢失替换规则；未传入时退回空快照（仅阅读器内部调用才传）。
    return widget.customSnapshot ?? TextReplacementSnapshot();
  }

  Future<void> _refresh({bool force = false}) async {
    if (_busy ||
        widget.controller.statusFor(widget.bookId, widget.chapterId).running) {
      return;
    }
    setState(() => _busy = true);
    AiTaskResult? result;
    try {
      result = await widget.onRefresh(force);
    } catch (error) {
      if (mounted) showAiTopToast(context, '校对失败：$error');
      return;
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _stopping = false;
        });
      }
    }
    if (!mounted) return;
    if (result == null) {
      // 关闭 AI、停用本机或旧版授权未续期时 controller 会静默返回 null，
      // 这里把原因告诉用户，避免点了「立即校对」后没有任何反馈。
      final device = widget.controller.settings.device;
      final reason = device.deviceDisabled
          ? '本机已停用 AI 请求'
          : device.cloudConsentBlockedReason;
      if (reason != null) showAiTopToast(context, reason);
      return;
    }
    if (!result.ok) {
      if (result.errorCodes.contains('REQUEST_ABORTED')) {
        showAiTopToast(context, '已停止本次校对');
        return;
      }
      showAiTopToast(context, '校对失败：${result.error ?? '未知错误'}');
      return;
    }
    final edits = result.formal?.edits.length ?? 0;
    showAiTopToast(context, edits == 0 ? '校对完成，本章无需修改' : '校对完成，已保存 $edits 处修改');
  }

  bool get _running =>
      widget.controller.statusFor(widget.bookId, widget.chapterId).running;

  void _stop() {
    if (!_running || _stopping) return;
    setState(() => _stopping = true);
    widget.controller.cancelChapterRequest(widget.bookId, widget.chapterId);
  }

  /// 旧授权未覆盖当前范围时重新同意（与设置页同一套弹窗）。
  Future<void> _renewConsent() async {
    final settings = widget.controller.settings;
    final effective = settings.resolve(widget.bookId);
    final profile = settings.provider(effective.providerId);
    final agreed = await showAiConsentDialog(
      context,
      host: profile?.host ?? '尚未配置的提供商',
      model: effective.modelId,
    );
    if (!agreed || !mounted) return;
    try {
      await widget.controller.setCloudConsent(true);
    } catch (error) {
      if (mounted) showAiTopToast(context, '保存云端同意失败：$error');
    }
  }

  String _buttonLabel(bool hasFormal) {
    if (_running) {
      if (_stopping) return '正在停止…';
      final progress = _progress;
      if (progress == null) return '准备中…';
      final attempt = progress.attempt > 1 ? '第 ${progress.attempt} 次 · ' : '';
      final prefix = progress.exact ? '' : '~';
      return '$attempt$prefix${_formatTokens(progress.estimatedTokens)} tokens';
    }
    return hasFormal ? '重新校对' : '立即校对';
  }

  String _statusText() {
    if (_stopping) return '正在停止…';
    if (_running) {
      final progress = _progress;
      if (progress == null) return '正在连接…';
      if (progress.notice != null) return progress.notice!;
      if (progress.contentChars == 0 && progress.reasoningChars > 0) {
        return '正在思考…';
      }
      return '正在生成修改…';
    }
    final progress = _progress;
    if (progress != null && progress.estimatedTokens > 0) {
      final prefix = progress.exact ? '' : '~';
      return '${_view.status} · $prefix${_formatTokens(progress.estimatedTokens)} tokens';
    }
    return _view.status;
  }

  static String _formatTokens(int value) {
    final text = value.toString();
    final out = StringBuffer();
    for (var index = 0; index < text.length; index++) {
      if (index > 0 && (text.length - index) % 3 == 0) out.write(',');
      out.write(text[index]);
    }
    return out.toString();
  }

  @override
  Widget build(BuildContext context) {
    _applyReadyReports();
    final preset = widget.preset;
    final snapshot = _view.snapshot;
    final report = _cachedReport ?? _view.composition;
    final formal = report.formal;
    final spans = report.applied?.spans ?? const <AiEditSpan>[];
    final showsAi = _selectedMode == AiDisplayMode.aiOptimized;
    final appliedStatus = _modePending || _view.mode != _selectedMode
        ? '正文等待更新'
        : showsAi
        ? '${spans.length} 处生效'
        : '当前显示模式不应用 AI 修改';
    final bottom = MediaQuery.paddingOf(context).bottom;
    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.82,
      ),
      child: Material(
        color: preset.panelColor,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
        child: SafeArea(
          top: false,
          minimum: EdgeInsets.fromLTRB(16, 12, 16, 12 + bottom),
          child: _reportList(
            controls: [
              Row(
                children: [
                  Icon(
                    LucideIcons.sparkles,
                    size: 18,
                    color: preset.accentColor,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'AI 校对',
                      style: TextStyle(
                        color: preset.textColor,
                        fontSize: 17,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  IconButton(
                    key: _closeButtonKey,
                    tooltip: '关闭',
                    onPressed: () => Navigator.pop(context),
                    icon: Icon(LucideIcons.x, color: preset.mutedTextColor),
                  ),
                ],
              ),
              Text(
                _statusText(),
                style: TextStyle(color: preset.mutedTextColor, fontSize: 12.5),
              ),
              if (formal != null &&
                  formal.edits.isNotEmpty &&
                  (showsAi || _cachedReport != null)) ...[
                const SizedBox(height: 6),
                Text(
                  '${report.skippedByProtection} 处锁定，$appliedStatus'
                  '${report.guardDroppedEdits.isNotEmpty ? '，${report.guardDroppedEdits.length} 处未通过校验' : ''}',
                  style: TextStyle(color: preset.mutedTextColor, fontSize: 12),
                ),
              ],
              const SizedBox(height: 14),
              Text(
                '本次阅读显示',
                style: TextStyle(color: preset.textColor, fontSize: 13),
              ),
              const SizedBox(height: 4),
              _ModeRow(
                mode: _selectedMode,
                preset: preset,
                enabled: !_busy && !_changingMode,
                aiEnabled: _view.aiEnabled,
                onChanged: _changeMode,
              ),
              const SizedBox(height: 4),
              Text(switch (_selectedMode) {
                AiDisplayMode.original => '不应用 AI 修改或自定义替换',
                AiDisplayMode.customOnly => '只应用你设置的替换规则',
                AiDisplayMode.aiOptimized => '应用 AI 修改和自定义替换',
              }, style: TextStyle(color: preset.mutedTextColor, fontSize: 12)),
              if (_modePending)
                Semantics(
                  liveRegion: true,
                  child: Text(
                    '等待正文更新；如果正在朗读，请先暂停朗读。',
                    style: TextStyle(
                      color: preset.mutedTextColor,
                      fontSize: 12,
                    ),
                  ),
                ),
              const SizedBox(height: 6),
              Builder(
                builder: (context) {
                  final device = widget.controller.settings.device;
                  final canRequest = _view.consent && _view.aiEnabled;
                  // 具体原因已由上方状态行给出（关闭/停用/未同意），这里只在
                  // 旧授权需要续期时补一条操作提示，避免重复文案。
                  final needsRenewal =
                      !canRequest && device.needsConsentRenewal;
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (needsRenewal) ...[
                        Container(
                          key: const ValueKey('ai_reader_consent_hint'),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 8,
                          ),
                          decoration: BoxDecoration(
                            color: preset.fieldColor,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  '重新同意后才能继续校对',
                                  style: TextStyle(
                                    color: preset.mutedTextColor,
                                    fontSize: 12,
                                  ),
                                ),
                              ),
                              TextButton(
                                key: const ValueKey('ai_consent_renew'),
                                onPressed: _busy ? null : _renewConsent,
                                child: const Text('重新同意'),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 6),
                      ],
                      Row(
                        children: [
                          Expanded(
                            child: FilledButton.icon(
                              onPressed:
                                  _busy ||
                                      _changingMode ||
                                      _running ||
                                      !canRequest
                                  ? null
                                  : () => _refresh(force: formal != null),
                              icon: _busy || _running
                                  ? const SizedBox(
                                      width: 14,
                                      height: 14,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  : const Icon(
                                      LucideIcons.refresh_cw,
                                      size: 16,
                                    ),
                              label: Text(_buttonLabel(formal != null)),
                            ),
                          ),
                        ],
                      ),
                    ],
                  );
                },
              ),
              if (_running) ...[
                const SizedBox(height: 2),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: _stopping ? null : _stop,
                    style: TextButton.styleFrom(
                      foregroundColor: preset.mutedTextColor,
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                    ),
                    icon: const Icon(LucideIcons.circle_stop, size: 15),
                    label: Text(_stopping ? '正在停止…' : '停止校对'),
                  ),
                ),
              ],
              const SizedBox(height: 4),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: () {
                    Navigator.of(context).pushReplacement(
                      MaterialPageRoute(
                        builder: (_) => AiBookSettingsPage(
                          bookId: widget.bookId,
                          title: widget.bookTitle,
                        ),
                      ),
                    );
                  },
                  style: TextButton.styleFrom(
                    foregroundColor: preset.accentColor,
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                  ),
                  icon: const Icon(LucideIcons.settings_2, size: 15),
                  label: const Text('本书 AI 设置'),
                ),
              ),
              if (spans.isNotEmpty)
                ..._reportSection(
                  _ReportSection.edits,
                  '查看修改（${spans.length}）',
                  () => [
                    for (final span in spans)
                      _EditTile(
                        span: span,
                        preset: preset,
                        onTap: () {
                          Navigator.pop(context);
                          widget.onOpenEdit(span, snapshot);
                        },
                      ),
                  ],
                ),
            ],
            quality: [
              if (_qualityNotice case final notice?)
                Text(notice, style: TextStyle(color: preset.mutedTextColor)),
              if (!_quality.isEmpty)
                ..._reportSection(
                  _ReportSection.quality,
                  '重复与冗余（${_quality.issues.length}）',
                  () => [
                    for (final issue in _quality.issues.take(
                      kAiReaderSheetMaxVisibleIssues,
                    ))
                      _QualityTile(
                        issue: issue,
                        preset: preset,
                        onTap: () {
                          Navigator.pop(context);
                          widget.onOpenQualityIssue(issue);
                        },
                      ),
                    if (_quality.issues.length > kAiReaderSheetMaxVisibleIssues)
                      _unlistedIssues(_quality.issues.length),
                  ],
                ),
            ],
            punctuation: [
              if (!_punctuation.isEmpty)
                ..._reportSection(
                  _ReportSection.punctuation,
                  '标点与符号（${_punctuation.issues.length}）',
                  () => [
                    for (final issue in _punctuation.issues.take(
                      kAiReaderSheetMaxVisibleIssues,
                    ))
                      _PunctuationTile(
                        issue: issue,
                        preset: preset,
                        onTap: () {
                          Navigator.pop(context);
                          widget.onOpenPunctuationIssue(issue);
                        },
                      ),
                    if (_punctuation.issues.length >
                        kAiReaderSheetMaxVisibleIssues)
                      _unlistedIssues(_punctuation.issues.length),
                  ],
                ),
            ],
            hints: [
              if (_hintsLoading)
                _sectionHeader(_feedbackLoadingTitle, feedback: true)
              else if (_hints.isNotEmpty)
                ..._reportSection(
                  _ReportSection.hints,
                  '读者反馈（${_hints.length}）',
                  () => [
                    for (final hint in _hints)
                      _CommentHintTile(
                        hint: hint,
                        preset: preset,
                        saved: _savedHints.contains(_hintKey(hint)),
                        onTap: () {
                          Navigator.pop(context);
                          widget.onOpenCommentHint?.call(hint);
                        },
                        onSave: widget.onSaveCommentHint == null
                            ? null
                            : () => _saveHint(hint),
                      ),
                  ],
                )
              else if (widget.commentHintsLoader != null)
                _sectionHeader(_feedbackUnavailableTitle, feedback: true),
            ],
            blocked: [
              if (report.blockedEdits.isNotEmpty)
                ..._reportSection(
                  _ReportSection.blocked,
                  '被保护拦截（${report.blockedEdits.length}）',
                  () => [
                    for (final blocked in report.blockedEdits)
                      _BlockedTile(
                        blocked: blocked,
                        preset: preset,
                        previewUnavailableMessage: showsAi
                            ? '正文更新后可预览'
                            : '切换到「AI 校对＋替换」后可预览',
                        onPreview: showsAi && !_modePending
                            ? () {
                                Navigator.pop(context);
                                widget.onPreviewBlocked(blocked, snapshot);
                              }
                            : null,
                      ),
                  ],
                ),
              if (report.guardDroppedEdits.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  '${report.guardDroppedEdits.length} 处修改未通过校验，已保留原文',
                  key: const ValueKey('ai_guard_dropped_notice'),
                  style: TextStyle(color: preset.mutedTextColor, fontSize: 12),
                ),
              ],
              if (formal != null && formal.edits.isEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 16),
                  child: Text(
                    '本章没有需要修改的地方。',
                    style: TextStyle(
                      color: preset.mutedTextColor,
                      fontSize: 12.5,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _reportList({
    required List<Widget> controls,
    required List<Widget> quality,
    required List<Widget> punctuation,
    required List<Widget> hints,
    required List<Widget> blocked,
  }) {
    final reports = [
      (key: null, children: controls),
      (key: _laterReportKeys[_ReportSection.quality], children: quality),
      (
        key: _laterReportKeys[_ReportSection.punctuation],
        children: punctuation,
      ),
      (key: _laterReportKeys[_ReportSection.hints], children: hints),
      (key: _laterReportKeys[_ReportSection.blocked], children: blocked),
    ];
    var semanticChildCount = 0;
    final slivers = <Widget>[];
    for (final (:key, :children) in reports) {
      slivers.add(
        SliverList(
          key: key,
          delegate: SliverChildListDelegate(
            children,
            semanticIndexOffset: semanticChildCount,
          ),
        ),
      );
      semanticChildCount += children.length;
    }
    // Run the correction after the preceding slivers have measured this frame,
    // but before the viewport paints. The marker adds no height or semantics.
    slivers.add(
      ReaderScrollAnchor(
        key: _reportEndKey,
        takeCorrection: _takeReportUpdateCorrection,
        hasPendingCorrection: _reportUpdateAnchor != null,
        sliver: const SliverToBoxAdapter(),
      ),
    );
    return CustomScrollView(
      shrinkWrap: true,
      semanticChildCount: semanticChildCount,
      slivers: [SliverSafeArea(sliver: SliverMainAxisGroup(slivers: slivers))],
    );
  }
}

AiTextQualityReport _analyzeReport(Object? input) {
  final (current, previous) = input as (List<String>, List<String>);
  return analyzeAiTextQuality(current, previousParagraphs: previous);
}

List<String> _limitQualityInput(List<String> paragraphs) {
  const maxParagraphs = 1200;
  var remaining = 48000;
  final bounded = <String>[];
  for (final paragraph in paragraphs.take(maxParagraphs)) {
    // Keep complete paragraphs so truncated sentences cannot become matches.
    if (paragraph.length > remaining) break;
    bounded.add(paragraph);
    remaining -= paragraph.length + 1;
    if (remaining <= 0) break;
  }
  return bounded;
}

class _ModeRow extends StatelessWidget {
  const _ModeRow({
    required this.mode,
    required this.preset,
    required this.enabled,
    required this.aiEnabled,
    required this.onChanged,
  });

  final AiDisplayMode mode;
  final ReaderThemePreset preset;
  final bool enabled;
  final bool aiEnabled;
  final ValueChanged<AiDisplayMode> onChanged;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: preset.isDark
            ? Colors.white.withValues(alpha: 0.06)
            : Colors.black.withValues(alpha: 0.04),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          for (final item in AiDisplayMode.values)
            Expanded(
              child: Semantics(
                key: ValueKey('ai_reader_mode_${item.name}'),
                button: true,
                selected: mode == item,
                enabled:
                    enabled && (item != AiDisplayMode.aiOptimized || aiEnabled),
                child: InkWell(
                  onTap:
                      enabled &&
                          (item != AiDisplayMode.aiOptimized || aiEnabled)
                      ? () => onChanged(item)
                      : null,
                  borderRadius: BorderRadius.circular(8),
                  child: Container(
                    constraints: const BoxConstraints(minHeight: 44),
                    alignment: Alignment.center,
                    padding: const EdgeInsets.symmetric(
                      vertical: 8,
                      horizontal: 3,
                    ),
                    decoration: BoxDecoration(
                      color: mode == item
                          ? preset.panelColor
                          : Colors.transparent,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: mode == item
                            ? preset.mutedTextColor.withValues(alpha: 0.25)
                            : Colors.transparent,
                        width: 0.6,
                      ),
                    ),
                    child: Text(
                      aiDisplayModeLabel(item),
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: mode == item
                            ? preset.textColor
                            : item == AiDisplayMode.aiOptimized && !aiEnabled
                            ? preset.mutedTextColor.withValues(alpha: 0.55)
                            : preset.mutedTextColor,
                        fontSize: 12.5,
                        fontWeight: mode == item
                            ? FontWeight.w600
                            : FontWeight.w500,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _EditTile extends StatelessWidget {
  const _EditTile({
    required this.span,
    required this.preset,
    required this.onTap,
  });
  final AiEditSpan span;
  final ReaderThemePreset preset;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: preset.panelColor,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: preset.isDark
                ? Colors.white.withValues(alpha: 0.10)
                : Colors.black.withValues(alpha: 0.08),
            width: 0.6,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    span.category,
                    style: TextStyle(
                      color: preset.accentColor,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (span.approved)
                  Text(
                    '认可改法',
                    style: TextStyle(
                      color: preset.mutedTextColor,
                      fontSize: 11,
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              '${span.original} → ${span.replacement.isEmpty ? '（删除）' : span.replacement}',
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: preset.textColor,
                fontSize: 12.5,
                height: 1.4,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 一处重复或冗余。点按后在正文里查找重复的那一句。
class _QualityTile extends StatelessWidget {
  const _QualityTile({
    required this.issue,
    required this.preset,
    required this.onTap,
  });

  final AiTextQualityIssue issue;
  final ReaderThemePreset preset;
  final VoidCallback onTap;

  static const _labels = {
    AiTextQualityKind.duplicateSentence: '重复句',
    AiTextQualityKind.repeatedContent: '重复表达',
    AiTextQualityKind.repeatedParenthetical: '括号重复',
    AiTextQualityKind.redundantSentence: '信息重复',
  };

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: preset.panelColor,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: preset.isDark
                ? Colors.white.withValues(alpha: 0.10)
                : Colors.black.withValues(alpha: 0.08),
            width: 0.6,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '${_labels[issue.kind]} · 正文第${issue.paragraphIndex + 1}段',
                    style: TextStyle(
                      color: preset.accentColor,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                Text(
                  '在正文中查找',
                  style: TextStyle(color: preset.mutedTextColor, fontSize: 11),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              issue.text,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: preset.textColor,
                fontSize: 12.5,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              issue.crossChapter
                  ? '与上一章第${issue.peerParagraphIndex + 1}段重复'
                  : issue.peerParagraphIndex == issue.paragraphIndex
                  ? '与同段上一句重复'
                  : '与正文第${issue.peerParagraphIndex + 1}段重复',
              style: TextStyle(color: preset.mutedTextColor, fontSize: 11.5),
            ),
          ],
        ),
      ),
    );
  }
}

/// 一处标点或符号问题。点按后在正文里查找那一处。
class _PunctuationTile extends StatelessWidget {
  const _PunctuationTile({
    required this.issue,
    required this.preset,
    required this.onTap,
  });

  final AiPunctuationIssue issue;
  final ReaderThemePreset preset;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final excerpt = issue.text.trim().isNotEmpty
        ? issue.text.trim()
        : issue.context;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: preset.panelColor,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: preset.isDark
                ? Colors.white.withValues(alpha: 0.10)
                : Colors.black.withValues(alpha: 0.08),
            width: 0.6,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '${issue.detail} · 正文第${issue.paragraphIndex + 1}段',
                    style: TextStyle(
                      color: preset.accentColor,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                Text(
                  '在正文中查找',
                  style: TextStyle(color: preset.mutedTextColor, fontSize: 11),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              excerpt,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: preset.textColor,
                fontSize: 12.5,
                height: 1.4,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 一条读者反馈：读者在评论里引用了正文里的某一段。
///
/// 点按后在正文里查找引用的那一段。校对请求会按授权范围把读者评论作为
/// 参考数据一并发给模型，这里只负责本地定位。
class _CommentHintTile extends StatelessWidget {
  const _CommentHintTile({
    required this.hint,
    required this.preset,
    required this.onTap,
    this.onSave,
    this.saved = false,
  });

  final AiCommentHint hint;
  final ReaderThemePreset preset;
  final VoidCallback onTap;
  final VoidCallback? onSave;
  final bool saved;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: preset.panelColor,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: preset.isDark
                ? Colors.white.withValues(alpha: 0.10)
                : Colors.black.withValues(alpha: 0.08),
            width: 0.6,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '读者反馈 · 正文第${hint.paragraphIndex + 1}段',
                    style: TextStyle(
                      color: preset.accentColor,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (hint.isAuthor) ...[
                  Text(
                    '作者',
                    style: TextStyle(
                      color: preset.mutedTextColor,
                      fontSize: 11,
                    ),
                  ),
                  const SizedBox(width: 6),
                ],
                Text(
                  '在正文中查找',
                  style: TextStyle(color: preset.mutedTextColor, fontSize: 11),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              '「${hint.quoted}」',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: preset.textColor,
                fontSize: 12.5,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              hint.comment,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: preset.mutedTextColor,
                fontSize: 11.5,
                height: 1.4,
              ),
            ),
            if (onSave != null) ...[
              const SizedBox(height: 4),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  key: ValueKey(
                    'ai_comment_hint_save_${hint.paragraphIndex}_${hint.start}'
                    '_${hint.end}_${hint.comment.hashCode}',
                  ),
                  onPressed: saved ? null : onSave,
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: const Size(0, 30),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  child: Text(saved ? '已记录' : '记为反馈'),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _BlockedTile extends StatelessWidget {
  const _BlockedTile({
    required this.blocked,
    required this.preset,
    required this.onPreview,
    required this.previewUnavailableMessage,
  });

  final AiBlockedEdit blocked;
  final ReaderThemePreset preset;
  final VoidCallback? onPreview;
  final String previewUnavailableMessage;

  @override
  Widget build(BuildContext context) {
    final span = blocked.span;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: preset.panelColor,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: preset.isDark
              ? Colors.white.withValues(alpha: 0.10)
              : Colors.black.withValues(alpha: 0.08),
          width: 0.6,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  blocked.keepOriginal ? '已锁定原文' : '已锁定认可改法',
                  style: TextStyle(
                    color: preset.mutedTextColor,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              TextButton(
                onPressed: onPreview,
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  minimumSize: const Size(0, 30),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: const Text('临时预览'),
              ),
            ],
          ),
          if (onPreview == null)
            Text(
              previewUnavailableMessage,
              style: TextStyle(color: preset.mutedTextColor, fontSize: 11.5),
            ),
          Text(
            '原文：${span.original}',
            style: TextStyle(
              color: preset.textColor,
              fontSize: 12.5,
              height: 1.4,
            ),
          ),
          Text(
            'AI 改为：${span.replacement.isEmpty ? '（删除）' : span.replacement}',
            style: TextStyle(
              color: preset.textColor,
              fontSize: 12.5,
              height: 1.4,
            ),
          ),
          if (span.reason.isNotEmpty)
            Text(
              span.reason,
              style: TextStyle(
                color: preset.mutedTextColor,
                fontSize: 11.5,
                height: 1.4,
              ),
            ),
        ],
      ),
    );
  }
}
