import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';

import '../services/legado_source_io.dart';
import '../services/legado_source_store.dart';

typedef LegadoImportSelection = ({
  List<LegadoImportRow> rows,
  LegadoImportOptions options,
});

/// File, clipboard, network and QR imports share one confirmation boundary.
/// Dismissing the sheet cancels pending downloads and never touches the store.
Future<LegadoImportSelection?> showLegadoImportPreview(
  BuildContext context, {
  required Future<String> Function() read,
}) => showModalBottomSheet<LegadoImportSelection>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  showDragHandle: true,
  builder: (ctx) => Padding(
    padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(ctx).bottom),
    child: _PreviewSheet(read: read),
  ),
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
  List<LegadoImportRow> _rows = const [];
  bool _keepName = true;
  bool _keepGroup = true;
  bool _keepEnabled = true;
  String _group = '';
  bool _append = false;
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
        _selected.addAll(
          _rows
              .where((row) => row.selectedByDefault)
              .map((row) => row.incoming.bookSourceUrl),
        );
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
    final matched = rows.where((s) => s.local != null).length;
    final updates = rows
        .where((s) => s.local != null && s.selectedByDefault)
        .length;
    final all = rows.length == _selected.length;
    return SafeArea(
      top: false,
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * .78,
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
                              '新增 ${rows.length - matched} · 更新 $updates · 跳过 ${preview.skipped}',
                              style: theme.textTheme.titleSmall,
                            ),
                            if (matched > 0)
                              const Text('按地址匹配，默认只勾选新增或更新时间较新的书源。'),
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
                      child: ExpansionTile(
                        title: const Text('导入设置'),
                        children: [
                          if (matched > 0) ...[
                            SwitchListTile(
                              title: const Text('保留本地名称'),
                              value: _keepName,
                              onChanged: (v) => setState(() => _keepName = v),
                            ),
                            SwitchListTile(
                              title: const Text('保留本地分组'),
                              value: _keepGroup,
                              onChanged: (v) => setState(() => _keepGroup = v),
                            ),
                            SwitchListTile(
                              title: const Text('保留启用和发现开关'),
                              value: _keepEnabled,
                              onChanged: (v) =>
                                  setState(() => _keepEnabled = v),
                            ),
                          ],
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 16),
                            child: TextFormField(
                              initialValue: _group,
                              decoration: const InputDecoration(
                                labelText: '统一分组（可选）',
                                hintText: '多个分组用逗号分隔',
                              ),
                              onChanged: (value) =>
                                  setState(() => _group = value),
                            ),
                          ),
                          if (_group.trim().isNotEmpty)
                            SwitchListTile(
                              title: const Text('追加到已有分组'),
                              subtitle: const Text('关闭时将替换分组'),
                              value: _append,
                              onChanged: (v) => setState(() => _append = v),
                            ),
                        ],
                      ),
                    ),
                    SliverToBoxAdapter(
                      child: CheckboxListTile(
                        title: const Text('全选'),
                        controlAffinity: ListTileControlAffinity.leading,
                        value: all,
                        onChanged: (include) => setState(() {
                          _selected.clear();
                          if (include == true) {
                            _selected.addAll(
                              rows.map((s) => s.incoming.bookSourceUrl),
                            );
                          }
                        }),
                      ),
                    ),
                    const SliverToBoxAdapter(child: Divider(height: 1)),
                    SliverList.builder(
                      itemCount: rows.length,
                      itemBuilder: (context, index) {
                        final row = rows[index];
                        final source = row.incoming;
                        final url = source.bookSourceUrl;
                        final local = row.local;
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
                            local != null &&
                                    local.bookSourceName !=
                                        source.bookSourceName
                                ? '本地：${local.bookSourceName}\n$url'
                                : url,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          secondary: Text(
                            local == null
                                ? '新增'
                                : row.selectedByDefault
                                ? '更新'
                                : source.lastUpdateTime == local.lastUpdateTime
                                ? '同版本'
                                : '较旧',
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
                          : () =>
                                Navigator.pop<LegadoImportSelection>(context, (
                                  rows: [
                                    for (final row in rows)
                                      if (_selected.contains(
                                        row.incoming.bookSourceUrl,
                                      ))
                                        row,
                                  ],
                                  options: LegadoImportOptions(
                                    keepName: _keepName,
                                    keepGroup: _keepGroup,
                                    keepEnabled: _keepEnabled,
                                    group: _group,
                                    appendGroup: _append,
                                  ),
                                )),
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
