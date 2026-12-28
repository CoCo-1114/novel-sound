import 'dart:async';

import 'package:flutter/services.dart' show FilteringTextInputFormatter;
import 'package:material_ui/material_ui.dart';

import '../models/legado_book_source.dart';
import '../models/media_item.dart';
import '../services/chapter_cache_store.dart';
import '../services/chapter_download.dart';
import '../services/chapter_text_formatter.dart';
import '../services/legado_book_service.dart';
import '../services/legado_reader_catalogue.dart';
import '../services/legado_source_store.dart';
import '../services/reader_chapter_order.dart';
import 'home/home_sheet.dart';
import 'missing_text_chapters.dart';

/// [currentIndex] is a zero-based index into the original TOC, including
/// volume headings. The user's range follows the effective reading order.
Future<void> showLegadoCacheSheet(
  BuildContext context, {
  required LegadoBookSource source,
  required LegadoBookItem book,
  required List<LegadoChapterItem> chapters,
  required int currentIndex,
  LegadoBookService? service,
  ChapterCache? cache,
}) async {
  final catalogue = LegadoReaderCatalogue(chapters);
  if (catalogue.chapters.isEmpty) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('目录中没有可缓存的章节')));
    return;
  }
  final order = ReaderChapterOrder.instance;
  await order.load();
  if (!context.mounted || ModalRoute.isCurrentOf(context) == false) return;
  final saved = catalogue.cachedBook(book);
  final ordered = order.chapters(saved.id, saved.chapters);
  final current = catalogue.readerIndex(currentIndex);
  final start = order.isReversed(saved.id)
      ? ordered.length - current - 1
      : current;
  final bookService = service ?? LegadoBookService.instance;
  Future<String> load(Chapter chapter) async {
    final text = await catalogue.load(source, book, chapter, bookService);
    // The Legado text loader already resolved the entire body. A plain string
    // would ask the shared downloader to re-fetch it for illustrations.
    return ChapterContent.fromPlainText(
      text,
      illustrationsChecked: true,
    ).toCacheText();
  }

  await showHomeSheet<void>(
    context: context,
    title: '离线缓存',
    children: [
      _LegadoCachePanel(
        source: source,
        cache: cache ?? ChapterCacheStore.instance,
        book: saved,
        ordered: ordered,
        start: start,
        loader: load,
      ),
    ],
  );
}

class _LegadoCachePanel extends StatefulWidget {
  const _LegadoCachePanel({
    required this.source,
    required this.cache,
    required this.book,
    required this.ordered,
    required this.start,
    required this.loader,
  });

  final LegadoBookSource source;
  final ChapterCache cache;
  final CachedBook book;
  final List<Chapter> ordered;
  final int start;
  final Future<String> Function(Chapter) loader;

  @override
  State<_LegadoCachePanel> createState() => _LegadoCachePanelState();
}

class _LegadoCachePanelState extends State<_LegadoCachePanel> {
  late final _first = TextEditingController(text: '${widget.start + 1}');
  late final _last = TextEditingController(text: '${widget.ordered.length}');
  int? _cached;
  bool _readFailed = false;
  int _request = 0;

  String get _id => widget.book.id;
  ChapterDownloadState? get _state => WholeBookDownload.taskForBook(_id)?.value;
  bool get _enabled => LegadoReaderCatalogue.isEnabled(widget.source);

  // WholeBookDownload.start cancels an unrelated active batch. Do not let
  // a second sheet quietly discard a task that the user paused elsewhere.
  bool get _otherTask {
    final other = WholeBookDownload.active;
    return other != null &&
        other.book.id != _id &&
        (other.value.running || other.value.paused);
  }

  @override
  void initState() {
    super.initState();
    WholeBookDownload.changes.addListener(_changed);
    LegadoSourceStore.instance.addListener(_changed);
    unawaited(_refreshCount());
  }

  @override
  void dispose() {
    WholeBookDownload.changes.removeListener(_changed);
    LegadoSourceStore.instance.removeListener(_changed);
    _first.dispose();
    _last.dispose();
    super.dispose();
  }

  void _changed() {
    setState(() {});
    if (_state?.running != true && !_otherTask) unawaited(_refreshCount());
  }

  Future<void> _refreshCount() async {
    final request = ++_request;
    try {
      final cached = await widget.cache.cachedChapterIds(_id);
      if (!mounted || request != _request) return;
      setState(() {
        _cached = widget.ordered.where((c) => cached.contains(c.itemId)).length;
        _readFailed = false;
      });
    } catch (_) {
      if (mounted && request == _request) setState(() => _readFailed = true);
    }
  }

  void _start(int first, int last) {
    if (!_enabled ||
        _otherTask ||
        _state?.running == true ||
        _state?.paused == true) {
      return;
    }
    FocusScope.of(context).unfocus();
    WholeBookDownload.start(
      cache: widget.cache,
      book: widget.book,
      readingOrder: widget.ordered,
      loader: widget.loader,
      startIndex: first,
      count: last - first + 1,
    );
  }

  Widget _field(TextEditingController controller, String key, String label) =>
      TextField(
        key: ValueKey(key),
        controller: controller,
        keyboardType: TextInputType.number,
        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
        decoration: InputDecoration(
          labelText: label,
          border: const OutlineInputBorder(),
        ),
        onChanged: (_) => setState(() {}),
      );

  Widget _rangeFields() => LayoutBuilder(
    builder: (context, constraints) {
      final first = _field(_first, 'legado-cache-start', '起始章');
      final last = _field(_last, 'legado-cache-end', '结束章');
      if (constraints.maxWidth < 240 ||
          MediaQuery.textScalerOf(context).scale(16) * 11 >
              constraints.maxWidth) {
        return Column(children: [first, const SizedBox(height: 12), last]);
      }
      return Row(
        children: [
          Expanded(child: first),
          const SizedBox(width: 12),
          Expanded(child: last),
        ],
      );
    },
  );

  @override
  Widget build(BuildContext context) {
    final total = widget.ordered.length;
    final state = _state;
    final ready = _enabled && !_otherTask;
    final first = int.tryParse(_first.text) ?? 0;
    final last = int.tryParse(_last.text) ?? 0;
    final valid = first >= 1 && first <= last && last <= total;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(widget.book.title, style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 6),
        if (_readFailed)
          TextButton(onPressed: _refreshCount, child: const Text('读取缓存失败，点击重试'))
        else if (state?.running != true)
          Text('已缓存 ${_cached ?? '…'} / $total 章'),
        if (!_enabled)
          const Text('原书源已禁用或删除，已保存的章节仍可离线阅读。')
        else if (_otherTask)
          const Text('另一本书正在缓存或已暂停，请先到下载管理处理该任务。'),
        if (state != null) ...[
          const SizedBox(height: 12),
          LinearProgressIndicator(value: state.fraction),
          const SizedBox(height: 6),
          Text('本次已保存 ${state.completed} / ${state.total} 章'),
          if (state.message != null) Text(state.message!),
          Wrap(
            spacing: 8,
            children: [
              if (state.running)
                OutlinedButton(
                  onPressed: () => WholeBookDownload.pause(_id),
                  child: const Text('暂停'),
                ),
              if (state.paused && ready)
                FilledButton(
                  onPressed: () => WholeBookDownload.resume(_id),
                  child: const Text('继续缓存'),
                ),
              if (state.running || state.paused)
                TextButton(
                  onPressed: () => WholeBookDownload.cancel(_id),
                  child: const Text('停止缓存'),
                ),
              if (state.failed && ready)
                FilledButton(
                  onPressed: () => WholeBookDownload.retry(_id),
                  child: const Text('重试'),
                ),
            ],
          ),
          if (state.incomplete)
            MissingTextChapters(
              chapters: state.missingTextChapters,
              onRetry: ready
                  ? (chapter) => WholeBookDownload.retry(_id, chapter: chapter)
                  : null,
              onRetryAll: ready ? () => WholeBookDownload.retry(_id) : null,
            ),
        ],
        if (ready && state?.running != true && state?.paused != true) ...[
          const SizedBox(height: 14),
          Text(
            '当前第 ${widget.start + 1} 章 · ${widget.ordered[widget.start].title}',
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton(
                onPressed: () => _start(widget.start, total - 1),
                child: const Text('从当前章到末章'),
              ),
              OutlinedButton(
                onPressed: () => _start(0, total - 1),
                child: const Text('缓存全本'),
              ),
            ],
          ),
          const SizedBox(height: 18),
          _rangeFields(),
          const SizedBox(height: 8),
          if (!valid)
            Text('请输入 1 到 $total 之间的章号，结束章不能小于起始章。')
          else
            Text(
              '${widget.ordered[first - 1].title} 至 ${widget.ordered[last - 1].title}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          FilledButton(
            onPressed: valid ? () => _start(first - 1, last - 1) : null,
            child: const Text('缓存所选范围'),
          ),
        ],
        const SizedBox(height: 8),
        const Text('章号按阅读顺序计算，不含分卷标题。关闭面板后可在下载管理查看任务。'),
      ],
    );
  }
}
