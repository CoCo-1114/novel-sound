import 'package:material_ui/material_ui.dart';

import '../../models/legado_book_source.dart';
import '../../services/aggregated_novel_search.dart' show novelSourceError;
import '../../services/legado_book_service.dart';
import '../../services/legado_source_store.dart';
import '../../services/legado_webview_client.dart';
import '../detail/legado_chapter_preview.dart';
import '../detail/detail_style.dart';
import '../home/home_design.dart';
import '../home/home_sheet.dart';

enum NovelSearchPreviewAction { details, read }

/// Read a chapter without adding the book, changing progress or committing a
/// source switch. The request is cancelled when the sheet closes.
Future<NovelSearchPreviewAction?> showNovelSearchPreview(
  BuildContext context, {
  required LegadoBookSource source,
  required LegadoBookItem book,
  LegadoBookService? service,
}) => showHomeSheet<NovelSearchPreviewAction>(
  context: context,
  title: '试读 · ${book.name}',
  closeTooltip: '关闭试读',
  maxHeightFactor: .88,
  body: _NovelSearchPreview(
    source: source,
    book: book,
    service: service ?? LegadoBookService.instance,
  ),
);

class _NovelSearchPreview extends StatefulWidget {
  const _NovelSearchPreview({
    required this.source,
    required this.book,
    required this.service,
  });
  final LegadoBookSource source;
  final LegadoBookItem book;
  final LegadoBookService service;

  @override
  State<_NovelSearchPreview> createState() => _NovelSearchPreviewState();
}

class _NovelSearchPreviewState extends State<_NovelSearchPreview> {
  LegadoBackgroundProbe? _probe;
  LegadoChapterContent? _content;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  bool get _isCurrent =>
      mounted &&
      widget.source.enabled &&
      identical(
        LegadoSourceStore.instance.findByUrl(widget.source.sourceId),
        widget.source,
      );

  Future<void> _load() async {
    _probe?.cancel();
    final probe = LegadoBackgroundProbe(() => _isCurrent);
    _probe = probe;
    if (mounted) {
      setState(() {
        _error = null;
        _content = null;
      });
    }
    try {
      final content = await LegadoBookService.withSession(
        widget.source,
        () => probe.run(const Duration(seconds: 15), () async {
          probe.check();
          final book = await widget.service.bookInfo(
            widget.source,
            widget.book,
          );
          probe.check();
          final chapters = await widget.service.toc(widget.source, book);
          probe.check();
          final chapter = chapters
              .where((chapter) => !chapter.isVolume)
              .firstOrNull;
          if (chapter == null) throw StateError('目录没有可试读的章节');
          final text = await widget.service.content(
            widget.source,
            book,
            chapter,
          );
          probe.check();
          if (text.isEmpty) throw StateError('章节正文为空');
          if (text.onlyPictureLinks(chapter.title)) {
            throw StateError(LegadoChapterContent.unverifiedPictures);
          }
          return text;
        }),
      );
      if (_isCurrent && identical(probe, _probe)) {
        setState(() => _content = content);
      }
    } catch (error) {
      if (mounted && identical(probe, _probe)) {
        setState(
          () =>
              _error = _isCurrent ? novelSourceError(error) : '书源已更新或停用，请重新搜索',
        );
      }
    }
  }

  @override
  void dispose() {
    _probe?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    final scaled = MediaQuery.textScalerOf(context).scale(14);
    final compact = MediaQuery.sizeOf(context).height < scaled * 30;
    final actions = Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
      child: OverflowBar(
        spacing: 8,
        overflowSpacing: 6,
        alignment: MainAxisAlignment.end,
        children: [
          OutlinedButton.icon(
            key: const Key('novel-preview-details'),
            style: detailOutlineButtonStyle(palette),
            onPressed: _isCurrent
                ? () => Navigator.pop(context, NovelSearchPreviewAction.details)
                : null,
            icon: const Icon(Icons.info_outline, size: 18),
            label: const Text('查看详情'),
          ),
          FilledButton.icon(
            key: const Key('novel-preview-read'),
            style: detailPrimaryButtonStyle(palette),
            onPressed: _isCurrent && _content != null
                ? () => Navigator.pop(context, NovelSearchPreviewAction.read)
                : null,
            icon: const Icon(Icons.menu_book_outlined, size: 18),
            label: const Text('开始阅读'),
          ),
        ],
      ),
    );
    final heading = ListTile(
      dense: true,
      title: _content == null
          ? null
          : Text(_content!.title, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        '${widget.source.bookSourceName} · 试读不会保存阅读进度',
        style: TextStyle(color: palette.muted, fontSize: 12, height: 1.5),
      ),
    );
    final body = Column(
      children: [
        heading,
        const Divider(height: 1),
        Expanded(
          child: _error != null
              ? Center(
                  child: SingleChildScrollView(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(_error!, textAlign: TextAlign.center),
                          const SizedBox(height: 12),
                          TextButton.icon(
                            onPressed: _load,
                            icon: const Icon(Icons.refresh),
                            label: const Text('重试试读'),
                          ),
                        ],
                      ),
                    ),
                  ),
                )
              : _content != null
              ? LegadoChapterPreviewText(paragraphs: _content!.paragraphs)
              : const Center(child: CircularProgressIndicator()),
        ),
        const Divider(height: 1),
        actions,
      ],
    );
    if (!compact) return body;
    // Let large action labels scroll on short landscape displays.
    return SingleChildScrollView(
      child: SizedBox(height: scaled * 30, child: body),
    );
  }
}
