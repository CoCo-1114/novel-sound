import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../models/legado_book_source.dart';
import '../models/media_item.dart';
import '../services/aggregated_novel_search.dart';
import '../services/legado_book_service.dart';
import '../services/legado_candidates.dart';
import '../services/legado_reader_bridge.dart';
import '../services/legado_source_store.dart';
import '../services/legado_switch.dart';
import '../services/library_store.dart';
import '../services/reader_history.dart';
import '../services/shelf_store.dart';

Future<void> switchLegadoShelfBook(BuildContext context, MediaItem item) async {
  final book = await LegadoReaderBridge.loadRememberedBook(item.id);
  if (!context.mounted) return;
  if (book == null) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('缺少原书资料，请重新搜索该书')));
    return;
  }
  final source =
      LegadoSourceStore.instance.findByUrl(book.sourceUrl) ??
      LegadoBookSource(
        bookSourceUrl: book.sourceUrl,
        bookSourceName: book.sourceName,
        enabled: false,
      );
  await showLegadoSwitchSheet(context, source: source, book: book);
}

Future<void> showLegadoSwitchSheet(
  BuildContext context, {
  required LegadoBookSource source,
  required LegadoBookItem book,
  Chapter? currentChapter,
  bool fromReader = false,
  LegadoBookService? service,
  AggregatedNovelSearchService? search,
}) async {
  final target = await showModalBottomSheet<LegadoSwitchTarget>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (_) => _SwitchSheet(
      source: source,
      book: book,
      chapter: currentChapter,
      service: LegadoSwitch(service: service),
      search: search ?? AggregatedNovelSearchService(),
    ),
  );
  if (target == null ||
      !context.mounted ||
      ModalRoute.isCurrentOf(context) == false) {
    return;
  }
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(
      content: Text(
        '已切换至 ${target.source.bookSourceName} · ${target.chapters[target.index].title}',
      ),
    ),
  );
  if (fromReader) {
    await LegadoReaderBridge.openInMainReader(
      context,
      source: target.source,
      book: target.book,
      chapters: target.chapters,
      startIndex: target.index,
      replace: true,
      service: service,
    );
  }
}

class _SwitchSheet extends StatefulWidget {
  const _SwitchSheet({
    required this.source,
    required this.book,
    required this.chapter,
    required this.service,
    required this.search,
  });
  final LegadoBookSource source;
  final LegadoBookItem book;
  final Chapter? chapter;
  final LegadoSwitch service;
  final AggregatedNovelSearchService search;
  @override
  State<_SwitchSheet> createState() => _SwitchSheetState();
}

class _SwitchSheetState extends State<_SwitchSheet> {
  final matches = <String, LegadoBookItem>{};
  AggregatedNovelSearchCancellation? _cancel;
  bool _loading = true, _saving = false;
  String? _error;
  int _completed = 0, _total = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _cancel?.cancel();
    super.dispose();
  }

  Future<void> _load({bool refresh = false}) async {
    final current = widget.book;
    setState(() {
      _loading = true;
      _error = null;
      _completed = _total = 0;
    });
    final token = _cancel = AggregatedNovelSearchCancellation();
    try {
      if (!refresh) {
        final saved = await LegadoCandidates.load(current);
        if (!mounted) return;
        for (final item in saved) {
          if (item.scopedBookId != current.scopedBookId) {
            matches[item.scopedBookId] = item;
          }
        }
        if (matches.isNotEmpty) return;
      }
      final fresh = <String, LegadoBookItem>{};
      final response = await widget.search.search(
        current.name,
        legadoOnly: true,
        includeLegado: LegadoCandidates.readable,
        cancellation: token,
        onProgress: (done, total, rows, failed) {
          if (!mounted || token.isCancelled) return;
          setState(() {
            _total = total;
            _completed = done;
            for (final row in rows) {
              final item = row.legadoBook;
              if (item == null ||
                  item.scopedBookId == current.scopedBookId ||
                  novelTitleKey(item.name) != novelTitleKey(current.name)) {
                continue;
              }
              fresh[item.scopedBookId] = item;
              matches[item.scopedBookId] = item;
            }
          });
        },
      );
      if (!mounted || token.isCancelled) return;
      if (fresh.isNotEmpty) {
        matches
          ..clear()
          ..addAll(fresh);
        await LegadoCandidates.save(current, fresh.values);
      } else if (response.failures.isNotEmpty) {
        _error = '有 ${response.failures.length} 个来源未响应，请稍后刷新';
      } else if (refresh && matches.isNotEmpty) {
        _error = '本次未找到匹配书源，已保留上次结果';
      }
    } catch (e) {
      if (mounted) _error = '查找书源失败，$e';
    } finally {
      if (mounted && !token.isCancelled) setState(() => _loading = false);
    }
  }

  Future<int?> _choose(
    List<LegadoChapterItem> chapters,
    String? title,
    int suggested,
  ) {
    if (!mounted) return Future.value(null);
    // The suggested index is just a starting point, never an automatic fallback.
    final list = ScrollController(
      initialScrollOffset: suggested > 1 ? (suggested - 1) * 56.0 : 0,
    );
    return showModalBottomSheet<int>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => SafeArea(
        child: FractionallySizedBox(
          heightFactor: 0.8,
          child: Column(
            children: [
              ListTile(
                title: const Text('确认切换后的章节'),
                subtitle: Text(
                  title == null ? '请选择起始章节' : '原章节 · $title',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Expanded(
                child: ListView.builder(
                  controller: list,
                  itemExtent: 56,
                  itemCount: chapters.length,
                  itemBuilder: (_, i) => ListTile(
                    selected: i == suggested,
                    enabled: !chapters[i].isVolume,
                    title: Text(
                      chapters[i].title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    onTap: () => Navigator.pop(ctx, i),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    ).whenComplete(list.dispose);
  }

  Future<void> _select(LegadoBookItem candidate) async {
    if (_saving) return;
    _cancel?.cancel();
    setState(() {
      _saving = true;
      _loading = false;
      _error = null;
    });
    try {
      final target = await widget.service.prepare(
        current: widget.book,
        candidate: candidate,
        currentChapter: widget.chapter,
        choose: _choose,
      );
      if (!mounted || target == null) return;
      final item = LegadoReaderBridge.toShelfMediaItem(
        target.source,
        target.book,
      );
      if (ShelfStore.instance.containsItem(item)) {
        throw StateError('此版本已在书架中，请直接打开，原进度已保留');
      }
      final prior = await ReaderHistory(LibraryStore.instance).load(item.id);
      if (!mounted) return;
      if (prior != null) {
        final ok = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('目标书源已有阅读记录'),
            content: Text(
              '切换后将从「${target.chapters[target.index].title}」章首继续，替换该版本的阅读进度。',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('继续换源'),
              ),
            ],
          ),
        );
        if (ok != true || !mounted) return;
      }
      if (ModalRoute.isCurrentOf(context) != true) return;
      await widget.service.commit(
        widget.source,
        widget.book,
        target,
        expectedProgress: prior,
      );
      if (mounted) Navigator.pop(context, target);
    } catch (e) {
      if (mounted) {
        final reason = e is StateError ? e.message : e.toString();
        setState(() => _error = '换源未完成，$reason');
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final book = widget.book;
    final choices = [
      ...matches.values.where((item) => LegadoCandidates.sameWork(book, item)),
      ...matches.values.where((item) => !LegadoCandidates.sameWork(book, item)),
    ];
    return PopScope(
      canPop: !_saving,
      child: SafeArea(
        child: FractionallySizedBox(
          heightFactor: 0.72,
          child: Column(
            children: [
              ListTile(
                title: Text(
                  '换源 · ${book.name}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  _saving
                      ? '正在校验目标章节…'
                      : _loading
                      ? '正在搜索 $_completed/$_total 个来源'
                      : '${choices.length} 个候选来源',
                ),
                trailing: IconButton(
                  tooltip: '刷新书源列表',
                  icon: const Icon(Icons.refresh),
                  onPressed: _loading || _saving
                      ? null
                      : () => _load(refresh: true),
                ),
              ),
              if (_loading || _saving)
                LinearProgressIndicator(
                  value: _saving || _total == 0 ? null : _completed / _total,
                ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: Text(
                    _error!,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              Expanded(
                child: ListView.builder(
                  itemCount: choices.length + 1,
                  itemBuilder: (ctx, i) {
                    final item = i == 0 ? book : choices[i - 1];
                    final uncertain =
                        i > 0 && !LegadoCandidates.sameWork(book, item);
                    return ListTile(
                      key: ValueKey('switch-${item.scopedBookId}'),
                      selected: i == 0,
                      title: Text(item.sourceName),
                      subtitle: Text(
                        [
                          if (uncertain) '作者未核实，请确认章节',
                          if (item.author.isNotEmpty) item.author,
                          if (item.lastChapter.isNotEmpty) item.lastChapter,
                        ].join(' · '),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: i == 0
                          ? const Text('当前')
                          : const Icon(Icons.chevron_right),
                      onTap: i == 0 || _saving ? null : () => _select(item),
                    );
                  },
                ),
              ),
              if (!_loading && !_saving && choices.isEmpty)
                const Padding(
                  padding: EdgeInsets.all(20),
                  child: Text('暂无其他可用版本，请启用支持搜索、目录和正文的文本书源。'),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
