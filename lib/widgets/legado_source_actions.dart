import 'package:material_ui/material_ui.dart';

import '../models/legado_book_source.dart';
import '../services/legado_source_probe.dart';
import 'home/home_sheet.dart';

enum LegadoCheckMode {
  quick('快速检测'),
  standard('标准检测'),
  deep('深度检测'),
  custom('按设置校验');

  const LegadoCheckMode(this.label);
  final String label;

  String get scopeDescription => switch (this) {
    quick => '仅已启用的可搜索文本书源',
    standard => '可搜索文本书源，包含已禁用书源',
    deep || custom => '全部文本书源，包含已禁用书源',
  };

  LegadoCheckOptions options(LegadoCheckOptions saved) => switch (this) {
    quick => LegadoCheckOptions.quick.copyWith(keyword: saved.keyword),
    standard => LegadoCheckOptions.standard.copyWith(
      keyword: saved.keyword,
      markGroups: saved.markGroups,
    ),
    deep => LegadoCheckOptions.deep.copyWith(
      keyword: saved.keyword,
      markGroups: saved.markGroups,
    ),
    custom => saved,
  };

  bool accepts(LegadoBookSource source) => switch (this) {
    quick => source.canSearchNovels,
    standard => source.isTextSource && source.supportsSearch,
    deep || custom => source.isTextSource,
  };
}

Future<LegadoCheckMode?> showLegadoCheckModes(
  BuildContext context,
  List<LegadoBookSource> sources,
  LegadoCheckOptions saved,
) {
  final counts = {
    for (final mode in LegadoCheckMode.values)
      mode: sources.where(mode.accepts).length,
  };
  return showHomeSheet<LegadoCheckMode>(
    context: context,
    title: '书源检测',
    closeTooltip: '关闭书源检测',
    contentPadding: const EdgeInsets.fromLTRB(0, 4, 0, 16),
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
        child: Text('当前范围 ${sources.length} 个书源。同一主机最多同时检测 2 个书源。'),
      ),
      for (final mode in LegadoCheckMode.values)
        Builder(
          builder: (context) {
            final options = mode.options(saved);
            final steps = LegadoCheckStep.values
                .where(options.steps.contains)
                .map((step) => step.label)
                .join('、');
            return ListTile(
              key: ValueKey('legado-check-mode-${mode.name}'),
              title: Text(
                mode.label,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              subtitle: Text(
                '${mode.scopeDescription}\n'
                '检测步骤 $steps\n'
                '符合范围 ${counts[mode]} 个 · 并发 ${options.concurrency}\n'
                '单源超时 ${options.timeout.inSeconds} 秒',
              ),
              enabled: counts[mode]! > 0,
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.pop(context, mode),
            );
          },
        ),
    ],
  );
}

enum LegadoProcessAction {
  all('全部书源'),
  passed('检测通过'),
  failed('规则失效'),
  network('网络或站点异常'),
  verification('需要登录或验证'),
  missed('搜索未命中'),
  disabled('已禁用'),
  unchecked('暂无检测记录'),
  disable('禁用失效书源'),
  remove('复检并删除失效书源'),
  duplicates('删除重复书源');

  const LegadoProcessAction(this.label);
  final String label;
}

/// The sheet holds a fixed snapshot. The caller verifies it again before
/// selecting or writing, even if a source is re-imported under the same URL.
Future<LegadoProcessAction?> showLegadoSourceActions(
  BuildContext context, {
  required Map<LegadoProcessAction, List<LegadoBookSource>> groups,
  required bool batch,
}) => showHomeSheet<LegadoProcessAction>(
  context: context,
  title: '书源处理',
  closeTooltip: '关闭书源处理',
  contentPadding: const EdgeInsets.fromLTRB(0, 4, 0, 16),
  children: [
    Builder(
      builder: (ctx) {
        final theme = Theme.of(ctx);
        final count = groups[LegadoProcessAction.all]!.length;
        Widget action(LegadoProcessAction action, IconData icon, String hint) {
          final size = groups[action]!.length;
          final destructive = action != LegadoProcessAction.disable;
          return ListTile(
            key: ValueKey('legado-process-${action.name}'),
            enabled: size > 0,
            leading: Icon(
              icon,
              color: destructive && size > 0 ? theme.colorScheme.error : null,
            ),
            title: Text(
              action.label,
              style: destructive && size > 0
                  ? TextStyle(color: theme.colorScheme.error)
                  : null,
            ),
            subtitle: Text(hint),
            trailing: Text('$size'),
            onTap: () => Navigator.pop(ctx, action),
          );
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
              child: Text(
                '${batch ? "本次已检测" : "当前列表"} $count 个，按状态选择后可批量编辑或导出。',
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Wrap(
                spacing: 8,
                children: [
                  for (final entry in groups.entries)
                    if (entry.key.index < LegadoProcessAction.disable.index)
                      ActionChip(
                        key: ValueKey('legado-process-${entry.key.name}'),
                        label: Text('${entry.key.label} ${entry.value.length}'),
                        onPressed: entry.value.isEmpty
                            ? null
                            : () => Navigator.pop(ctx, entry.key),
                      ),
                ],
              ),
            ),
            const Divider(),
            action(LegadoProcessAction.disable, Icons.block, '仅禁用已启用且规则失效的来源'),
            action(
              LegadoProcessAction.remove,
              Icons.playlist_remove,
              '深度复检，仅列出仍然失效的规则，勾选确认后删除',
            ),
            if (!batch)
              action(
                LegadoProcessAction.duplicates,
                Icons.file_copy_outlined,
                '保留原件，仅列出同址且规则相同的副本',
              ),
          ],
        );
      },
    ),
  ],
);

/// Let the user review every candidate without building a row per source.
Future<List<LegadoBookSource>?> reviewLegadoRemoval(
  BuildContext context, {
  required String title,
  required List<LegadoBookSource> sources,
  required String Function(LegadoBookSource) description,
  required Future<void> Function(List<LegadoBookSource>) export,
}) {
  return showHomeSheet<List<LegadoBookSource>>(
    context: context,
    title: title,
    closeTooltip: '取消删除',
    maxHeightFactor: .92,
    body: _LegadoRemovalBody(
      sources: sources,
      description: description,
      export: export,
    ),
  );
}

class _LegadoRemovalBody extends StatefulWidget {
  const _LegadoRemovalBody({
    required this.sources,
    required this.description,
    required this.export,
  });

  final List<LegadoBookSource> sources;
  final String Function(LegadoBookSource) description;
  final Future<void> Function(List<LegadoBookSource>) export;

  @override
  State<_LegadoRemovalBody> createState() => _LegadoRemovalBodyState();
}

class _LegadoRemovalBodyState extends State<_LegadoRemovalBody> {
  late final _selected = widget.sources.toSet();
  final _scroll = ScrollController();
  bool _exporting = false;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _export() async {
    setState(() => _exporting = true);
    try {
      await widget.export(_selected.toList());
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final all = _selected.length == widget.sources.length;
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxHeight < 180;
        return Column(
          children: [
            Expanded(
              child: Scrollbar(
                controller: _scroll,
                child: CustomScrollView(
                  key: const Key('legado-removal-list'),
                  controller: _scroll,
                  slivers: [
                    const SliverToBoxAdapter(
                      child: Padding(
                        padding: EdgeInsets.fromLTRB(20, 4, 20, 12),
                        child: Text('将清除所选书源和独立登录态。书架记录会保留，联网阅读需重新导入。'),
                      ),
                    ),
                    SliverList.builder(
                      itemCount: widget.sources.length,
                      itemBuilder: (context, index) {
                        final source = widget.sources[index];
                        return CheckboxListTile(
                          key: ValueKey(
                            'legado-removal-source-${source.sourceId}',
                          ),
                          title: Text(source.bookSourceName),
                          subtitle: Text(widget.description(source)),
                          controlAffinity: ListTileControlAffinity.leading,
                          value: _selected.contains(source),
                          onChanged: _exporting
                              ? null
                              : (value) => setState(() {
                                  if (value == true) {
                                    _selected.add(source);
                                  } else {
                                    _selected.remove(source);
                                  }
                                }),
                        );
                      },
                    ),
                    const SliverToBoxAdapter(child: SizedBox(height: 8)),
                  ],
                ),
              ),
            ),
            DecoratedBox(
              decoration: BoxDecoration(
                border: Border(top: BorderSide(color: colors.outlineVariant)),
              ),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (!compact) ...[
                      Semantics(
                        liveRegion: true,
                        child: Text(
                          '已选 ${_selected.length} / ${widget.sources.length}',
                          key: const Key('legado-removal-count'),
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                      const SizedBox(height: 4),
                    ],
                    Row(
                      children: [
                        IconButton(
                          key: const Key('legado-removal-toggle-all'),
                          tooltip: all ? '清空选择' : '全选',
                          onPressed: _exporting
                              ? null
                              : () => setState(() {
                                  if (all) {
                                    _selected.clear();
                                  } else {
                                    _selected.addAll(widget.sources);
                                  }
                                }),
                          icon: Icon(all ? Icons.deselect : Icons.select_all),
                        ),
                        IconButton(
                          key: const Key('legado-removal-export'),
                          tooltip: _exporting ? '正在导出所选' : '导出所选',
                          onPressed: _exporting || _selected.isEmpty
                              ? null
                              : _export,
                          icon: Icon(
                            _exporting ? Icons.hourglass_top : Icons.save_alt,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Semantics(
                            key: const Key('legado-removal-confirm-status'),
                            liveRegion: compact,
                            value: compact
                                ? '已选 ${_selected.length} / ${widget.sources.length}'
                                : null,
                            child: FilledButton(
                              key: const Key('legado-removal-confirm'),
                              style: FilledButton.styleFrom(
                                backgroundColor: colors.error,
                                foregroundColor: colors.onError,
                              ),
                              onPressed: _exporting || _selected.isEmpty
                                  ? null
                                  : () => Navigator.pop(
                                      context,
                                      _selected.toList(),
                                    ),
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text('删除 ${_selected.length} 个'),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}
