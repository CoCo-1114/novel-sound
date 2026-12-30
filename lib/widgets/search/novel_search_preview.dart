import 'package:material_ui/material_ui.dart';

import '../../models/legado_book_source.dart';
import '../../services/aggregated_novel_search.dart' show novelSourceError;
import '../../services/legado_book_service.dart';
import '../../services/legado_source_store.dart';
import '../../services/legado_webview_client.dart';

/// Read a chapter without adding the book, changing progress or committing a
/// source switch. The request is cancelled when the sheet closes.
Future<void> showNovelSearchPreview(
  BuildContext context, {
  required LegadoBookSource source,
  required LegadoBookItem book,
  LegadoBookService? service,
}) => showModalBottomSheet<void>(
  context: context,
  useSafeArea: true,
  isScrollControlled: true,
  builder: (_) => FractionallySizedBox(
    heightFactor: .85,
    child: _NovelSearchPreview(
      source: source,
      book: book,
      service: service ?? LegadoBookService.instance,
    ),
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
      identical(
        LegadoSourceStore.instance.findByUrl(widget.source.sourceId),
        widget.source,
      );

  Future<void> _load() async {
    _probe?.cancel();
    final probe = LegadoBackgroundProbe(() => _isCurrent);
    _probe = probe;
    if (mounted) setState(() => _error = null);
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
  Widget build(BuildContext context) => Column(
    children: [
      ListTile(
        title: Text('试读 · ${_content?.title ?? widget.book.name}'),
        subtitle: Text(widget.source.bookSourceName),
        trailing: IconButton(
          tooltip: '关闭试读',
          onPressed: () => Navigator.pop(context),
          icon: const Icon(Icons.close),
        ),
      ),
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
            ? ListView.builder(
                padding: const EdgeInsets.all(20),
                itemCount: _content!.paragraphs.length,
                itemBuilder: (_, index) => Padding(
                  padding: const EdgeInsets.only(bottom: 14),
                  child: SelectableText(
                    _content!.paragraphs[index],
                    style: Theme.of(
                      context,
                    ).textTheme.bodyLarge?.copyWith(height: 1.7),
                  ),
                ),
              )
            : const Center(child: CircularProgressIndicator()),
      ),
    ],
  );
}
