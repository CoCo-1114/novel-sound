import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';

import '../models/legado_book_source.dart';
import '../services/legado_source_io.dart';
import '../services/legado_source_store.dart';

/// File, clipboard, network and QR imports share one confirmation boundary.
/// Dismissing the sheet cancels pending downloads and never touches the store.
Future<List<LegadoBookSource>?> showLegadoImportPreview(
  BuildContext context, {
  required Future<String> Function() read,
}) => showModalBottomSheet<List<LegadoBookSource>>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  showDragHandle: true,
  builder: (_) => _PreviewSheet(read: read),
);

class _PreviewSheet extends StatefulWidget {
  const _PreviewSheet({required this.read});
  final Future<String> Function() read;

  @override
  State<_PreviewSheet> createState() => _PreviewSheetState();
}

class _PreviewSheetState extends State<_PreviewSheet> {
  final _selected = <String>{};
  final _client = http.Client();
  LegadoSourcePreview? _preview;
  List<LegadoBookSource> _rows = const [];
  Object? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _client.close();
    super.dispose();
  }

  Future<void> _load() async {
    if (_error != null) setState(() => _error = null);
    try {
      final text = await widget.read();
      if (!mounted) return;
      final result = await LegadoSourceIo.preview(
        text,
        client: _client,
        cancelled: () => !mounted,
      );
      if (!mounted) return;
      setState(() {
        _preview = result;
        _rows = LegadoSourceStore.instance.prepareImport(result.sources);
        _selected.addAll(_rows.map((s) => s.sourceId));
      });
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is FormatException ? error.message : error,
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final preview = _preview;
    final rows = _rows;
    final current = {
      for (final s in LegadoSourceStore.instance.sources) s.sourceId,
    };
    final updates = rows.where((s) => current.contains(s.sourceId)).length;
    final all = rows.length == _selected.length;
    return SafeArea(
      top: false,
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * .72,
        child: Column(
          children: [
            Expanded(
              child: CustomScrollView(
                slivers: [
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 20),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('导入书源', style: theme.textTheme.titleLarge),
                          const SizedBox(height: 10),
                          if (_error != null) ...[
                            Text(
                              '导入失败，$_error',
                              style: TextStyle(color: theme.colorScheme.error),
                            ),
                            TextButton(
                              onPressed: _load,
                              child: const Text('重试'),
                            ),
                          ] else if (preview == null) ...[
                            const LinearProgressIndicator(),
                            const SizedBox(height: 12),
                            const Text('正在读取书源…'),
                          ] else ...[
                            Text(
                              '新增 ${rows.length - updates} · 更新 $updates · 跳过 ${preview.skipped}',
                              style: theme.textTheme.titleSmall,
                            ),
                            if (updates > 0 ||
                                rows.any((s) => s.variantName != null))
                              const Text('同地址的不同名称分别保存。更新时保留启用状态和分组。'),
                            for (final reason in preview.skippedReasons.entries)
                              Text(
                                '${reason.key} · ${reason.value}',
                                style: theme.textTheme.bodySmall,
                              ),
                            if (rows.isEmpty)
                              const Text('没有可导入的 Legado 书源，请检查内容。'),
                          ],
                        ],
                      ),
                    ),
                  ),
                  if (rows.isNotEmpty) ...[
                    SliverToBoxAdapter(
                      child: CheckboxListTile(
                        title: const Text('全选'),
                        controlAffinity: ListTileControlAffinity.leading,
                        value: all,
                        onChanged: (include) => setState(() {
                          _selected.clear();
                          if (include == true) {
                            _selected.addAll(rows.map((s) => s.sourceId));
                          }
                        }),
                      ),
                    ),
                    const SliverToBoxAdapter(child: Divider(height: 1)),
                    SliverList.builder(
                      itemCount: rows.length,
                      itemBuilder: (context, index) {
                        final source = rows[index];
                        final url = source.sourceId;
                        return CheckboxListTile(
                          key: ValueKey('preview-$url'),
                          controlAffinity: ListTileControlAffinity.leading,
                          value: _selected.contains(url),
                          title: Text(
                            source.bookSourceName,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            source.bookSourceUrl,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          secondary: Text(
                            current.contains(url) ? '更新' : '新增',
                            style: theme.textTheme.labelLarge?.copyWith(
                              color: theme.colorScheme.primary,
                            ),
                          ),
                          onChanged: (include) => setState(() {
                            if (include == true) {
                              _selected.add(url);
                            } else {
                              _selected.remove(url);
                            }
                          }),
                        );
                      },
                    ),
                  ],
                ],
              ),
            ),
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 16),
              child: Row(
                children: [
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('取消'),
                  ),
                  const SizedBox(width: 16),
                  Expanded(
                    child: FilledButton(
                      onPressed: _selected.isEmpty
                          ? null
                          : () => Navigator.pop(context, [
                              for (final s in rows)
                                if (_selected.contains(s.sourceId)) s,
                            ]),
                      child: Text('导入 (${_selected.length})'),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
