import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../models/legado_book_source.dart';
import '../../services/legado_book_download.dart';
import '../../services/legado_book_service.dart';
import '../../services/legado_source_store.dart';

Future<void> showLegadoFileDownload(
  BuildContext context, {
  required LegadoBookSource source,
  LegadoBookItem? book,
}) async {
  final title = await showModalBottomSheet<String>(
    context: context,
    useSafeArea: true,
    isScrollControlled: true,
    enableDrag: false,
    isDismissible: false,
    builder: (_) => _FileDownload(source: source, book: book),
  );
  if (!context.mounted || title == null) return;
  ScaffoldMessenger.of(
    context,
  ).showSnackBar(SnackBar(content: Text('已将《$title》导入本地书架')));
}

class _FileDownload extends StatefulWidget {
  const _FileDownload({required this.source, required this.book});

  final LegadoBookSource source;
  final LegadoBookItem? book;

  @override
  State<_FileDownload> createState() => _FileDownloadState();
}

class _FileDownloadState extends State<_FileDownload> {
  final _input = TextEditingController();
  final _download = LegadoBookDownload();
  late LegadoBookItem? _book = widget.book;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  Future<void> _run([Uri? file]) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final source = widget.source;
      final installed = LegadoSourceStore.instance.findByUrl(source.sourceId);
      if (!source.enabled ||
          installed?.enabled != true ||
          installed?.bookSourceType != source.bookSourceType) {
        throw const FormatException('书源已停用或变更，请重新打开');
      }
      if (file == null) {
        final book = await _download.resolveFileSource(source, _input.text);
        if (mounted) setState(() => _book = book);
      } else {
        final saved = await _download.importBook(
          file.toString(),
          title: _book!.name,
        );
        if (mounted) Navigator.of(context).pop(saved.title);
      }
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = switch (error) {
          TimeoutException() => '下载超时，请重试',
          FormatException(:final message)
              when message.isNotEmpty && !message.contains('://') =>
            message,
          _ => '无法下载或导入文件，请核对文件地址、格式和网络',
        };
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final book = _book;
    final links = {
      for (final raw in book?.downloadUrls ?? const <String>[])
        ?LegadoBookDownload.publicLink(raw),
    };
    return PopScope(
      canPop: !_busy,
      child: SafeArea(
        child: SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(
            20,
            16,
            20,
            20 + MediaQuery.viewInsetsOf(context).bottom,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      book != null && book.name.isNotEmpty
                          ? '下载《${book.name}》'
                          : '下载电子书',
                      style: Theme.of(context).textTheme.titleLarge,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    onPressed: _busy ? null : () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              const Text(
                '支持 TXT、EPUB、PDF、MOBI 和 AZW3，文件不超过 32 MB。请选择你有权下载的文件。',
              ),
              const SizedBox(height: 12),
              if (book == null) ...[
                TextField(
                  key: const Key('legado-file-url'),
                  controller: _input,
                  enabled: !_busy,
                  keyboardType: TextInputType.url,
                  decoration: InputDecoration(
                    labelText:
                        widget.source.ruleBookInfo?.downloadUrls
                                .trim()
                                .isNotEmpty ==
                            true
                        ? '书籍详情页或文件网址'
                        : '电子书文件网址',
                  ),
                ),
                const SizedBox(height: 12),
                FilledButton(
                  onPressed: _busy ? null : _run,
                  child: const Text('查看下载地址'),
                ),
              ] else ...[
                if (links.isEmpty) const Text('未找到可用的公网下载地址，请核对书源规则。'),
                for (final (index, uri) in links.indexed)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.download_outlined),
                    title: Text(
                      '${index + 1}. ${uri.host}${uri.path}',
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: const Text('下载并加入本地书架'),
                    onTap: _busy ? null : () => _run(uri),
                  ),
                if (widget.book == null)
                  TextButton(
                    onPressed: _busy
                        ? null
                        : () => setState(() {
                            _book = null;
                            _error = null;
                          }),
                    child: const Text('更换网址'),
                  ),
              ],
              if (_busy)
                const LinearProgressIndicator(semanticsLabel: '正在处理电子书'),
              if (_error case final message?)
                Semantics(
                  liveRegion: true,
                  child: Text(
                    message,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
